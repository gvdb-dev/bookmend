import CryptoKit
import Foundation

/// One top-level box of the file as it was before a mend, in order.
/// `stored == nil` means "the same bytes as the current file's top-level box of this type
/// and occurrence number (the n-th box of that type)"; otherwise the box's whole original
/// bytes, header included. The occurrence number counts every box of that type in the
/// original layout, stored or not: the second `free` entry is the second `free` of the
/// current file whether or not the first one is stored.
///
/// `header`, when set, is the box's original first bytes, put back in place of the same number
/// of first bytes of the box: a mend that only gave a size-0 box ("to the end of the file") its
/// real size keeps the old header here instead of the whole box.
public struct UndoBox: Codable, Equatable, Sendable {
    public var type: String
    public var stored: Data?
    public var header: Data?

    public init(type: String, stored: Data? = nil, header: Data? = nil) {
        self.type = type
        self.stored = stored
        self.header = header
    }
}

public struct SoundChange: Codable, Equatable, Sendable {
    /// Absolute offset in the file as it was BEFORE the mend.
    public var offset: Int
    public var original: Data

    public init(offset: Int, original: Data) {
        self.offset = offset
        self.original = original
    }
}

public struct UndoRecord: Codable, Equatable, Sendable {
    public var version = 1
    public var fileName: String
    public var sha256Before: String
    public var sha256After: String
    /// The top-level layout before the mend; nil for MP3, or when the mend changed no layout.
    public var originalLayout: [UndoBox]?
    public var soundChanges: [SoundChange]

    public init(fileName: String, sha256Before: String, sha256After: String,
                originalLayout: [UndoBox]? = nil, soundChanges: [SoundChange] = []) {
        self.fileName = fileName
        self.sha256Before = sha256Before
        self.sha256After = sha256After
        self.originalLayout = originalLayout
        self.soundChanges = soundChanges
    }
}

public enum UndoError: Error, Equatable {
    case fileChangedSince, didNotRestore
    /// The record a mend made was applied, as a check, to the mended copy and did not give the
    /// original back, so the mend was not made. Nothing was changed.
    case notProven
    /// An undo file is already at the name the new one would take.
    case undoFileExists(String)
    /// The file is as it was before the mend: the mend stopped after its undo file was written
    /// and before the mended file took the original's place. There is nothing to undo.
    case mendNeverFinished
}

public enum Undo {
    /// Where the undo file of a mend of `url` is kept: `<file name>.bookmend-undo.json` beside it.
    public static func fileURL(for url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + ".bookmend-undo.json")
    }

    /// True when the undo file at `undoFile` is from a mend that never finished: `url` still
    /// hashes to the record's `sha256Before`. An undo file that makes no sense is not; one that
    /// cannot be read now throws, as `url` does.
    public static func isUnfinished(_ undoFile: URL, for url: URL) throws -> Bool {
        guard try FileCheck.exists(undoFile, link: true) else { return false }
        var info = stat()
        guard lstat(undoFile.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return false }
        let f = try ByteReader(undoFile)
        let data = try f.bytes(0..<f.count)
        guard let record = try? JSONDecoder().decode(UndoRecord.self, from: data),
              record.sha256Before != record.sha256After else { return false }
        return try SafeUpdate.sha256(of: url) == record.sha256Before
    }

    /// Removes an undo file that `isUnfinished` found, and makes the removal durable.
    public static func removeUnfinished(_ undoFile: URL) throws {
        guard unlink(undoFile.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        SafeUpdate.flushFolder(undoFile.deletingLastPathComponent())
    }

    /// Puts the file back byte for byte. Refuses unless the file is exactly as the mend left it,
    /// and leaves it as it was unless the result has the SHA-256 recorded before the mend. A file
    /// still as it was before the mend throws `mendNeverFinished`, and the undo file is the
    /// caller's to remove.
    public static func revert(_ url: URL, with record: UndoRecord) throws {
        let now = try SafeUpdate.sha256(of: url)
        guard now == record.sha256After else {
            let unfinished = now == record.sha256Before && record.sha256Before != record.sha256After
            throw unfinished ? UndoError.mendNeverFinished : UndoError.fileChangedSince
        }
        try SafeUpdate.update(url, change: { copy in
            if record.originalLayout != nil {
                try rebuild(copy, record: record)
            } else {
                try writeSound(record.soundChanges, to: copy)
            }
        }, verify: { copy in
            guard try SafeUpdate.sha256(of: copy) == record.sha256Before else { throw UndoError.didNotRestore }
        })
    }

    /// True when `record`, applied to `file` (the mended file), gives the bytes whose SHA-256 is
    /// `sha256Before`. The bytes are made by the same code an undo writes them with, and hashed
    /// as they are made instead of written: the proof a mend runs on its copy before the swap.
    public static func restores(_ record: UndoRecord, from file: URL) throws -> Bool {
        var hasher = SHA256()
        do {
            try reconstruct(record, from: try ByteReader(file)) { hasher.update(bufferPointer: $0) }
        } catch UndoError.didNotRestore {
            return false
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined() == record.sha256Before
    }

    /// Writes `record` to `file` so that it is whole on disk before anything else happens: into a
    /// hidden file beside it, flushed, then given its name by a hard link (or, where links are not
    /// available, a rename), never over an undo file already there.
    public static func write(_ record: UndoRecord, to file: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(record)
        let folder = file.deletingLastPathComponent()
        let temp = folder.appendingPathComponent(".bookmend-\(UUID().uuidString).json")
        defer { _ = unlink(temp.path) }
        try data.write(to: temp, options: .withoutOverwriting)
        try SafeUpdate.flush(temp)
        if Darwin.link(temp.path, file.path) != 0 {
            let code = errno
            if code == EEXIST { throw UndoError.undoFileExists(file.path) }
            var info = stat()
            if lstat(file.path, &info) == 0 { throw UndoError.undoFileExists(file.path) }
            guard Darwin.rename(temp.path, file.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        SafeUpdate.flushFolder(folder)
    }

    private static let chunk = 4 * 1024 * 1024

    /// Replaces the contents of `copy` with the bytes `record` rebuilds from it.
    private static func rebuild(_ copy: URL, record: UndoRecord) throws {
        let rebuilt = copy.appendingPathExtension("rebuild")
        do {
            try writeRebuilt(rebuilt, from: copy, record: record)
        } catch {
            if !SafeUpdate.discard(rebuilt) { throw SafeUpdateError.cleanupFailed(rebuilt.path, after: "\(error)") }
            throw error
        }
    }

    private static func writeRebuilt(_ rebuilt: URL, from copy: URL, record: UndoRecord) throws {
        guard FileManager.default.createFile(atPath: rebuilt.path, contents: nil) else { throw UndoError.didNotRestore }
        let out = try FileHandle(forWritingTo: rebuilt)
        defer { try? out.close() }
        do { // the file read is closed here, before the copy is replaced
            let current = try ByteReader(copy)
            let fd = out.fileDescriptor
            try reconstruct(record, from: current) { piece in
                var done = 0
                while done < piece.count {
                    let n = Darwin.write(fd, piece.baseAddress! + done, piece.count - done)
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    done += n
                }
            }
        }
        try out.close()
        try SafeUpdate.copyAttributes(from: copy, to: rebuilt)
        let fm = FileManager.default
        try fm.removeItem(at: copy)
        try fm.moveItem(at: rebuilt, to: copy)
    }

    /// Hands the bytes of the file as it was before the mend to `sink`, in order: the boxes of
    /// the original layout (or, with no layout, the whole of `current`), with the sound changes
    /// laid over them at their offsets. Throws `didNotRestore` when the record does not fit
    /// `current`: a box it names is missing, or a change overlaps another or lies outside.
    static func reconstruct(_ record: UndoRecord, from current: ByteReader,
                            _ sink: (UnsafeRawBufferPointer) throws -> Void) throws {
        var overlay = try Overlay(record.soundChanges)
        guard let layout = record.originalLayout else {
            try current.forEachPiece(of: 0..<current.count, size: chunk) { try overlay.emit($0, sink) }
            return try overlay.finish()
        }
        let boxes = try Boxes.children(of: 0..<current.count, in: current)
        var seen: [String: Int] = [:]
        for entry in layout {
            let n = seen[entry.type, default: 0]
            seen[entry.type] = n + 1
            let skip = entry.header?.count ?? 0
            if let header = entry.header {
                try header.withUnsafeBytes { try overlay.emit($0, sink) }
            }
            if let stored = entry.stored {
                guard skip <= stored.count else { throw UndoError.didNotRestore }
                try stored.withUnsafeBytes { try overlay.emit(UnsafeRawBufferPointer(rebasing: $0[skip...]), sink) }
                continue
            }
            guard let box = boxes.filter({ $0.type == entry.type }).dropFirst(n).first, skip <= box.size else {
                throw UndoError.didNotRestore
            }
            try current.forEachPiece(of: (box.start + skip)..<(box.start + box.size), size: chunk) { try overlay.emit($0, sink) }
        }
        try overlay.finish()
    }

    /// Passes bytes on to a sink, putting each change's original bytes in place of the bytes at
    /// its offset (counted in the bytes passed on). Changes must not overlap.
    private struct Overlay {
        let changes: [SoundChange]
        var next = 0
        var position = 0

        init(_ changes: [SoundChange]) throws {
            let sorted = changes.filter { !$0.original.isEmpty }.sorted { $0.offset < $1.offset }
            for (a, b) in zip(sorted, sorted.dropFirst()) where a.offset + a.original.count > b.offset {
                throw UndoError.didNotRestore
            }
            if let first = sorted.first, first.offset < 0 { throw UndoError.didNotRestore }
            self.changes = sorted
        }

        mutating func emit(_ piece: UnsafeRawBufferPointer, _ sink: (UnsafeRawBufferPointer) throws -> Void) throws {
            var at = 0
            while at < piece.count {
                let here = position + at
                guard next < changes.count, changes[next].offset < position + piece.count else {
                    try sink(UnsafeRawBufferPointer(rebasing: piece[at...]))
                    break
                }
                let change = changes[next]
                if change.offset > here {
                    let upTo = change.offset - position
                    try sink(UnsafeRawBufferPointer(rebasing: piece[at..<upTo]))
                    at = upTo
                    continue
                }
                let end = change.offset + change.original.count
                let stop = min(end, position + piece.count)
                try change.original.withUnsafeBytes { raw in
                    try sink(UnsafeRawBufferPointer(rebasing: raw[(here - change.offset)..<(stop - change.offset)]))
                }
                at = stop - position
                if stop == end { next += 1 }
            }
            position += piece.count
        }

        /// Every change must have been laid over the bytes passed on.
        func finish() throws {
            guard next == changes.count else { throw UndoError.didNotRestore }
        }
    }

    private static func writeSound(_ changes: [SoundChange], to file: URL) throws {
        guard !changes.isEmpty else { return }
        let handle = try FileHandle(forUpdating: file)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        for change in changes {
            guard change.offset >= 0, UInt64(change.offset) + UInt64(change.original.count) <= size else {
                throw UndoError.didNotRestore
            }
            try handle.seek(toOffset: UInt64(change.offset))
            try handle.write(contentsOf: change.original)
        }
    }
}
