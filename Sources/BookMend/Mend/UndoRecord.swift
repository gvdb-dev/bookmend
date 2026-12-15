import Foundation

/// One top-level box of the file as it was before a mend, in order.
/// `stored == nil` means "the same bytes as the current file's top-level box of this type
/// and occurrence number (the n-th box of that type)"; otherwise the box's whole original
/// bytes, header included. The occurrence number counts every box of that type in the
/// original layout, stored or not: the second `free` entry is the second `free` of the
/// current file whether or not the first one is stored.
public struct UndoBox: Codable, Equatable, Sendable {
    public var type: String
    public var stored: Data?

    public init(type: String, stored: Data? = nil) {
        self.type = type
        self.stored = stored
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
}

public enum Undo {
    /// Puts the file back byte for byte. Refuses unless the file is exactly as the mend left it,
    /// and leaves it as it was unless the result has the SHA-256 recorded before the mend.
    public static func revert(_ url: URL, with record: UndoRecord) throws {
        guard try SafeUpdate.sha256(of: url) == record.sha256After else { throw UndoError.fileChangedSince }
        try SafeUpdate.update(url, change: { copy in
            if let layout = record.originalLayout {
                try rebuild(copy, layout: layout)
            }
            try writeSound(record.soundChanges, to: copy)
        }, verify: { copy in
            guard try SafeUpdate.sha256(of: copy) == record.sha256Before else { throw UndoError.didNotRestore }
        })
    }

    private static let chunk = 4 * 1024 * 1024

    /// Replaces the contents of `copy` with the boxes of `layout`, in order.
    private static func rebuild(_ copy: URL, layout: [UndoBox]) throws {
        let rebuilt = copy.appendingPathExtension("rebuild")
        do {
            try writeRebuilt(rebuilt, from: copy, layout: layout)
        } catch {
            if !SafeUpdate.discard(rebuilt) { throw SafeUpdateError.cleanupFailed(rebuilt.path, after: "\(error)") }
            throw error
        }
    }

    private static func writeRebuilt(_ rebuilt: URL, from copy: URL, layout: [UndoBox]) throws {
        guard FileManager.default.createFile(atPath: rebuilt.path, contents: nil) else { throw UndoError.didNotRestore }
        let out = try FileHandle(forWritingTo: rebuilt)
        defer { try? out.close() }
        do { // the mapping ends here, before the copy is replaced
            let current = try MappedFile(copy)
            let boxes = try Boxes.children(of: 0..<current.count, in: current)
            var seen: [String: Int] = [:]
            for entry in layout {
                let n = seen[entry.type, default: 0]
                seen[entry.type] = n + 1
                if let stored = entry.stored {
                    try out.write(contentsOf: stored)
                    continue
                }
                guard let box = boxes.filter({ $0.type == entry.type }).dropFirst(n).first else {
                    throw UndoError.didNotRestore
                }
                var pos = box.start
                while pos < box.start + box.size {
                    let end = min(pos + chunk, box.start + box.size)
                    try out.write(contentsOf: try current.bytes(pos..<end))
                    pos = end
                }
            }
        }
        try out.close()
        try SafeUpdate.copyAttributes(from: copy, to: rebuilt)
        let fm = FileManager.default
        try fm.removeItem(at: copy)
        try fm.moveItem(at: rebuilt, to: copy)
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
