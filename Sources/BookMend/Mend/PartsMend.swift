import CryptoKit
import Foundation

public struct PartsOutcome: Sendable {
    /// The renames done (or planned), old path and new path, relative to the book's folder.
    public var renames: [(from: String, to: String)]
    /// Paths of the duplicate files sent (or to be sent) to the Trash, relative to the book's folder.
    public var trashed: [String]
    /// The undo file written; nil for a dry run, or when nothing was changed.
    public var undoFile: URL?

    public init(renames: [(from: String, to: String)] = [], trashed: [String] = [], undoFile: URL? = nil) {
        self.renames = renames
        self.trashed = trashed
        self.undoFile = undoFile
    }
}

public enum PartsError: Error, Equatable, LocalizedError {
    /// An undo file is already in the folder.
    case undoFirst
    /// A final name is already used by something that is not one of the parts.
    case nameTaken(String)
    /// `.tracks` order needs a track number on every part, and none repeated within a disc.
    case noTrackNumber(String)
    case trackNumbersRepeat(String)
    case unreadable(String, String)
    case failed(String)
    /// A mend failed and putting things back failed too: each line names a file and where it is.
    case rollbackFailed(String, [String])
    /// An undo could not put every file back: each line names a file and where it is.
    case stranded([String])

    public var errorDescription: String? {
        switch self {
        case .undoFirst:
            return "This folder has an undo file from an earlier mend. Undo that first."
        case .nameTaken(let n):
            return "Nothing was changed: the name \"\(n)\" is already used by a file that is not one of the parts."
        case .noTrackNumber(let n):
            return "\"\(n)\" has no track number, so the parts cannot be put in track order. Use name order instead."
        case .trackNumbersRepeat(let n):
            return "\"\(n)\" has the same disc and track number as another part, so track order is not clear. Use name order instead."
        case .unreadable(let n, let why):
            return "\"\(n)\" cannot be read (\(why)), so nothing was changed."
        case .failed(let why):
            return why
        case .rollbackFailed(let why, let files):
            return why + " Putting things back did not finish. Still out of place: " + files.joined(separator: "; ")
                + ". The undo file is kept; run the undo again once the cause is fixed."
        case .stranded(let files):
            return "Not every file could be put back: " + files.joined(separator: "; ") + ". The undo file is kept."
        }
    }
}

/// The journal of a parts mend, `.bookmend-parts-undo.json` for a folder or
/// `.bookmend-parts-undo.<key>.json` for a book. It is written before the first change and says
/// where every file can be: the undo works from any point, even after an interruption. Paths
/// are relative to the journal's folder (version 2 has bare names, which read the same way).
struct PartsUndoFile: Codable, Equatable {
    struct Rename: Codable, Equatable {
        var from: String; var temp: String; var to: String
        /// The part had a `<name>.bookmend-undo.json` beside it, which moves with it.
        var sidecar: Bool?
    }
    /// `trashURL` is nil until the file has been moved to the Trash.
    struct Trashed: Codable, Equatable {
        var name: String
        var trashURL: String?
        /// Set when the file was moved to the Trash but the system did not say where.
        var note: String?
        /// The file had an undo file beside it, which went to the Trash too.
        var sidecar: Bool?
        var sidecarTrashURL: String?
    }
    /// planned: nothing moved. toTemp: files are at their old or temporary names.
    /// toFinal: files are at their temporary or final names.
    enum Phase: String, Codable { case planned, toTemp, toFinal }
    var version = 3
    /// The id in this mend's temporary names, `<name> (bookmend <id>).<ext>`. They are visible, so
    /// no failure can leave a part hidden.
    var tempID: String
    var phase: Phase
    var renames: [Rename]
    var trashed: [Trashed]
    /// The book's files after the mend, the copies sent to the Trash left out. Nil in journals
    /// written before 0.2.0.
    var book: [String]? = nil

    /// Where the journal's parts can be now, lowercased: old names until they move, then
    /// temporary names, then final names, and the book's files after the mend. A mend that
    /// only sent copies to the Trash is found by the files it kept.
    var paths: Set<String> {
        var out = Set((book ?? []).map { $0.lowercased() })
        for r in renames {
            switch phase {
            case .planned: out.insert(r.from.lowercased())
            case .toTemp: out.formUnion([r.from.lowercased(), r.temp.lowercased()])
            case .toFinal: out.formUnion([r.temp.lowercased(), r.to.lowercased()])
            }
        }
        return out
    }

    /// True when every path stays inside the journal's folder and no rename leaves its own folder.
    var isSafe: Bool {
        func safe(_ p: String) -> Bool {
            !p.hasPrefix("/") && !p.split(separator: "/", omittingEmptySubsequences: false).contains { $0.isEmpty || $0 == "." || $0 == ".." }
        }
        func folder(_ p: String) -> String { (p as NSString).deletingLastPathComponent }
        return renames.allSatisfy { r in
            [r.from, r.temp, r.to].allSatisfy(safe) && folder(r.temp) == folder(r.from) && folder(r.to) == folder(r.from)
        } && trashed.allSatisfy { safe($0.name) } && (book ?? []).allSatisfy(safe)
    }

    /// True when the file at `text` is one the undo may bring back as `name`: `name` is a part
    /// (an audio file) or a part's undo file, and `text` is a place in one of `trashes` of the
    /// same kind. Checked for each entry, so a place that fails (planted, or a drive that came
    /// back under another name) is never moved, and the rest of the journal is still undone.
    static func canBringBack(_ text: String, as name: String, trashes: [String]) -> Bool {
        let part = name.hasSuffix(Mender.sidecarSuffix) ? String(name.dropLast(Mender.sidecarSuffix.count)) : name
        return Parts.extensions.contains((part as NSString).pathExtension.lowercased()) && inTrash(text, like: name, trashes: trashes)
    }

    /// The Trash folders a part of a book in `folder` can be sent to: the one the system names
    /// for that place (`~/.Trash`, iCloud Drive's own, or a volume's `.Trashes/<uid>`), and the
    /// user's own `~/.Trash`, from the user records, which is the real one inside a sandbox too.
    /// Paths are resolved, so a linked home compares as itself.
    static func trashFolders(for folder: URL) -> [String] {
        var out: [URL] = []
        if let named = try? FileManager.default.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: folder, create: false) {
            out.append(named)
        }
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            out.append(URL(fileURLWithPath: String(cString: dir)).appendingPathComponent(".Trash"))
        }
        return out.map(resolved)
    }

    private static func resolved(_ url: URL) -> String { url.resolvingSymlinksInPath().standardizedFileURL.path }

    /// True when `text` is a file URL of a file directly in one of `trashes`, with the extension
    /// of `name`. The Trash may have renamed the file ("a 2.mp3"), but not changed its kind. A
    /// folder is a Trash only when the system names it: one called `.Trashes/<uid>` is not enough.
    static func inTrash(_ text: String, like name: String, trashes: [String]) -> Bool {
        guard let url = URL(string: text), url.isFileURL else { return false }
        let parts = url.path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 3, parts.first == "", !parts.dropFirst().contains(where: { $0.isEmpty || $0 == "." || $0 == ".." })
        else { return false }
        guard url.pathExtension.lowercased() == (name as NSString).pathExtension.lowercased() else { return false }
        return trashes.contains(resolved(url.deletingLastPathComponent()))
    }
}

/// Points in a mend where a test can fail it or stop it.
enum PartsStage: Equatable {
    case afterTrash, afterPhase1, beforeFinal(Int)
}

/// Thrown from a test hook to simulate an interruption: nothing is rolled back.
struct PartsInterrupted: Error {}

extension Mender {
    static let partsUndoName = ".bookmend-parts-undo.json"
    /// The undo file a mend of one file writes beside it. It follows the file when it is renamed.
    static let sidecarSuffix = ".bookmend-undo.json"

    /// The journal a mend of this book writes: `<root>/.bookmend-parts-undo.<key>.json`, key = the
    /// first 12 hex digits of SHA-256 of the book's sorted relative paths before the mend.
    public static func newPartsJournal(for book: Book) -> URL {
        let digest = SHA256.hash(data: Data(book.relativePaths.sorted().joined(separator: "\n").utf8))
        let key = digest.map { String(format: "%02x", $0) }.joined().prefix(12)
        return Parts.folder(of: book).appendingPathComponent(".bookmend-parts-undo.\(key).json")
    }

    /// Every parts journal in a folder, 0.1.0's `.bookmend-parts-undo.json` included.
    public static func partsJournals(in folder: URL) -> [URL] {
        (try? journals(in: folder)) ?? []
    }

    /// As `partsJournals`, but a folder that is there and cannot be listed throws.
    package static func journals(in folder: URL) throws -> [URL] {
        try ReadProbe.current?.asking(folder.path)
        let names: [String]
        do { names = try FileManager.default.contentsOfDirectory(atPath: folder.path) } catch {
            if FileCheck.saysMissing(error) { return [] }
            throw error
        }
        return names.filter {
            $0 == partsUndoName || $0.range(of: #"^\.bookmend-parts-undo\.[0-9a-f]{12}\.json$"#, options: .regularExpression) != nil
        }.sorted().map { folder.appendingPathComponent($0) }
    }

    /// The journal of an earlier mend of this book, if any: one in the book's folder, or in a
    /// folder of its files, that says one of its parts or kept files can be where a file of the
    /// book is now.
    /// A journal that makes no sense counts, so nothing is mended over it. Used by
    /// `unmendParts(of:)` and to refuse a second mend, since renames change the paths. Nil too
    /// when the folders cannot be listed now: the mend and the checks ask again, and throw.
    public static func existingPartsJournal(for book: Book) -> URL? { (try? partsJournal(for: book)) ?? nil }

    /// As `existingPartsJournal`, but throws when a folder or a journal in it cannot be read
    /// now: then it is not known whether there is one.
    static func partsJournal(for book: Book) throws -> URL? {
        var folders = [Parts.folder(of: book)]
        for file in book.files {
            let folder = file.deletingLastPathComponent()
            if !folders.contains(where: { $0.standardizedFileURL == folder.standardizedFileURL }) { folders.append(folder) }
        }
        for folder in folders {
            let mine = Set(book.files.compactMap { Parts.relativePath($0, in: folder)?.lowercased() })
            for journal in try journals(in: folder) {
                let record: PartsUndoFile
                do { record = try readJournal(journal) } catch is PartsError { return journal }
                if !record.paths.isDisjoint(with: mine) { return journal }
            }
        }
        return nil
    }

    /// Puts the parts of the book in the folder in order, as `mendParts(of:order:dryRun:)` with
    /// the audio files directly in the folder as the book. The journal is `.bookmend-parts-undo.json`.
    public static func mendParts(in folder: URL, order: PartOrder, dryRun: Bool) throws -> PartsOutcome {
        try mendParts(in: folder, order: order, dryRun: dryRun, hook: nil)
    }

    static func mendParts(in folder: URL, order: PartOrder, dryRun: Bool,
                          hook: ((PartsStage) throws -> Void)?) throws -> PartsOutcome {
        let undoURL = folder.appendingPathComponent(partsUndoName)
        if try FileCheck.exists(undoURL) { throw PartsError.undoFirst }
        return try mendParts(of: Book(root: folder, files: Parts.files(in: folder), album: nil), order: order, dryRun: dryRun,
                             journal: undoURL, hook: hook)
    }

    /// Puts the parts of a book in order by renaming them `NN - name`, numbered across the
    /// book, each in its own folder, and sends the extra copies of parts that appear twice to
    /// the Trash. Files beside the book that are not its parts are not touched. Missing parts
    /// and mixed formats are not mended. Writes `newPartsJournal(for:)` first and keeps it up
    /// to date, and `unmendParts` reads it. Refuses when the book has a journal already, or
    /// when a final name is taken by a file that is not a part.
    public static func mendParts(of book: Book, order: PartOrder, dryRun: Bool) throws -> PartsOutcome {
        try mendParts(of: book, order: order, dryRun: dryRun, journal: newPartsJournal(for: book), hook: nil)
    }

    static func mendParts(of book: Book, order: PartOrder, dryRun: Bool, journal undoURL: URL,
                          hook: ((PartsStage) throws -> Void)?) throws -> PartsOutcome {
        let fm = FileManager.default
        if try FileCheck.exists(undoURL) || partsJournal(for: book) != nil { throw PartsError.undoFirst }
        let (folder, paths) = try Parts.layout(of: book)
        func url(_ path: String) -> URL { folder.appendingPathComponent(path) }

        var parts: [Part] = []
        for (file, path) in zip(book.files, paths) {
            do { parts.append(try Parts.load(file, path: path)) } catch {
                throw PartsError.unreadable(path, Self.reason(error))
            }
        }
        let extras = try Parts.duplicates(parts) { PartsError.unreadable($0.path, reason($1)) }.map(\.extra.path)
        let kept = parts.filter { !extras.contains($0.path) }
        let ordered = try sorted(kept, by: order)

        // A part is renamed in its own folder, so the order must keep the folders in the book's order.
        var folderIndex: [String: Int] = [:]
        for p in kept where folderIndex[folderOf(p.path)] == nil { folderIndex[folderOf(p.path)] = folderIndex.count }
        for (a, b) in zip(ordered, ordered.dropFirst()) where folderIndex[folderOf(b.path)]! < folderIndex[folderOf(a.path)]! {
            throw PartsError.failed("Nothing was changed: \"\(b.path)\" comes after \"\(a.path)\" in this order, "
                + "and a mend does not move parts between folders. Use name order instead.")
        }

        let digits = String(ordered.count).count
        var renames: [(from: String, to: String)] = []
        for (i, part) in ordered.enumerated() {
            let ext = part.url.pathExtension
            let stem = String(part.name.dropLast(ext.isEmpty ? 0 : ext.count + 1))
            let number = String(i + 1).leftPad(to: digits)
            let new = "\(number) - \(restOfName(stem))" + (ext.isEmpty ? "" : "." + ext)
            if new != part.name { renames.append((part.path, join(folderOf(part.path), new))) }
        }

        // A final name may only be taken by a part (it is renamed too, or is a copy that goes).
        let partPaths = Set(parts.map { $0.path.lowercased() })
        let sidecarPaths = Set(parts.map { ($0.path + sidecarSuffix).lowercased() })
        var everything: [String] = []  // what the folders of the parts hold
        for sub in Set(parts.map { folderOf($0.path) }) {
            everything += try fm.contentsOfDirectory(atPath: (sub.isEmpty ? folder : url(sub)).path).map { join(sub, $0) }
        }
        let others = Set(everything.filter { !partPaths.contains($0.lowercased()) && !sidecarPaths.contains($0.lowercased()) }
            .map { $0.lowercased() })
        func hasSidecar(_ path: String) throws -> Bool { try FileCheck.exists(url(path + sidecarSuffix)) }
        for r in renames where others.contains(r.to.lowercased()) { throw PartsError.nameTaken(r.to) }
        // A part's undo file moves with it, so its new name must be free too.
        for r in renames where try hasSidecar(r.from) && others.contains((r.to + sidecarSuffix).lowercased()) {
            throw PartsError.nameTaken(r.to + sidecarSuffix)
        }

        if dryRun { return PartsOutcome(renames: renames, trashed: extras) }
        if renames.isEmpty && extras.isEmpty { return PartsOutcome() }

        let taken = Set(everything.map { $0.lowercased() } + renames.map { $0.to.lowercased() })
        func temp(_ path: String, _ id: String) -> String {
            let name = (path as NSString).lastPathComponent
            let ext = (name as NSString).pathExtension
            let stem = ext.isEmpty ? name : String(name.dropLast(ext.count + 1))
            return join(folderOf(path), "\(stem) (bookmend \(id))" + (ext.isEmpty ? "" : "." + ext))
        }
        let letters = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        var id = ""
        repeat {
            id = String((0..<6).map { _ in letters.randomElement()! })
        } while renames.contains { taken.contains(temp($0.from, id).lowercased()) }
        var record = PartsUndoFile(
            tempID: id,
            phase: .planned,
            renames: try renames.map { .init(from: $0.from, temp: temp($0.from, id), to: $0.to, sidecar: try hasSidecar($0.from) ? true : nil) },
            trashed: try extras.map { .init(name: $0, trashURL: nil, sidecar: try hasSidecar($0) ? true : nil) },
            book: kept.map { p in renames.first { $0.from == p.path }?.to ?? p.path })
        do { try write(record, to: undoURL) } catch {
            throw PartsError.failed("Nothing was changed: the undo file could not be written (\(Self.reason(error))).")
        }

        do {
            // Copies first (their names may be wanted), then the renames in two phases.
            for i in record.trashed.indices {
                var result: NSURL?
                try fm.trashItem(at: url(record.trashed[i].name), resultingItemURL: &result)
                record.trashed[i].trashURL = (result as URL?)?.absoluteString
                if record.trashed[i].trashURL == nil { record.trashed[i].note = "moved to the Trash, location unknown" }
                try write(record, to: undoURL)
                if record.trashed[i].sidecar == true {
                    var side: NSURL?
                    let source = url(record.trashed[i].name + sidecarSuffix)
                    if try FileCheck.exists(source) {
                        try fm.trashItem(at: source, resultingItemURL: &side)
                        record.trashed[i].sidecarTrashURL = (side as URL?)?.absoluteString
                        try write(record, to: undoURL)
                    }
                }
            }
            try hook?(.afterTrash)
            record.phase = .toTemp
            try write(record, to: undoURL)
            for r in record.renames {
                try fm.moveItem(at: url(r.from), to: url(r.temp))
                try moveSidecar(r.sidecar, r.from, r.temp, in: folder)
            }
            try hook?(.afterPhase1)
            record.phase = .toFinal
            try write(record, to: undoURL)
            for (i, r) in record.renames.enumerated() {
                try hook?(.beforeFinal(i))
                if try FileCheck.exists(url(r.to)) { throw PartsError.nameTaken(r.to) }
                try fm.moveItem(at: url(r.temp), to: url(r.to))
                try moveSidecar(r.sidecar, r.temp, r.to, in: folder)
            }
        } catch let interrupted as PartsInterrupted {
            throw interrupted
        } catch {
            let why = (error as? PartsError)?.errorDescription ?? "The mend failed (\(Self.reason(error)))."
            let back = restore(record, in: folder)
            var left = back.stranded + back.notes
            // The undo file goes only when nothing is left for it to put back.
            if back.remaining.renames.isEmpty, back.remaining.trashed.isEmpty {
                do { try fm.removeItem(at: undoURL) } catch {
                    left.append("the undo file \(undoURL.lastPathComponent) could not be removed (\(Self.reason(error))), "
                                + "and lists files that are back")
                }
                if left.isEmpty { throw (error as? PartsError) ?? PartsError.failed(why + " Everything was put back.") }
                throw PartsError.failed(why + " Not everything was put back: " + left.joined(separator: "; "))
            }
            do { try write(back.remaining, to: undoURL) } catch {
                left.append("the undo file could not be brought up to date (\(Self.reason(error))), so it still lists files that are back")
            }
            throw PartsError.rollbackFailed(why, left)
        }
        return PartsOutcome(renames: renames, trashed: extras, undoFile: undoURL)
    }

    /// Reverses what `mendParts` did, from wherever it got to: each part is found under its
    /// final, temporary or old name and put back, then the trashed files that are still in the
    /// Trash. Returns a line for each trashed file that could not come back. The undo file goes
    /// when everything is back; a file gone from the Trash is reported and dropped from it, one
    /// that cannot return because its name is taken stays. Throws `.stranded` for a part that
    /// could not be put back.
    @discardableResult
    public static func unmendParts(in folder: URL) throws -> [String] {
        try unmendParts(in: folder, afterCheck: nil)
    }

    /// As `unmendParts`, with a hook that runs after the names are checked and before anything
    /// moves. For tests of a name taken in between.
    static func unmendParts(in folder: URL, afterCheck: (() -> Void)?) throws -> [String] {
        try unmendParts(journal: folder.appendingPathComponent(partsUndoName), afterCheck: afterCheck)
    }

    /// Puts back the earlier mend of this book, as `unmendParts(in:)` does, from the journal
    /// `existingPartsJournal(for:)` finds.
    @discardableResult
    public static func unmendParts(of book: Book) throws -> [String] {
        guard let journal = try partsJournal(for: book) else {
            throw PartsError.failed("There is no undo file from an earlier mend of this book.")
        }
        return try unmendParts(journal: journal)
    }

    /// Puts back the mend a journal records, whatever book it was for.
    @discardableResult
    public static func unmendParts(journal: URL) throws -> [String] {
        try unmendParts(journal: journal, afterCheck: nil)
    }

    static func unmendParts(journal undoURL: URL, afterCheck: (() -> Void)?) throws -> [String] {
        let fm = FileManager.default
        let folder = undoURL.deletingLastPathComponent()
        let record = try readJournal(undoURL)
        let back = restore(record, in: folder, afterCheck: afterCheck)
        if back.remaining.renames.isEmpty, back.remaining.trashed.isEmpty {
            try fm.removeItem(at: undoURL)
        } else {
            try write(back.remaining, to: undoURL)
        }
        if !back.stranded.isEmpty { throw PartsError.stranded(back.stranded) }
        return back.notes
    }

    // MARK: Helpers

    /// Puts parts and trashed files back. `remaining` is what is still not back; `stranded`
    /// says where each part that could not be put back is; `notes` is about trashed files.
    private static func restore(_ record: PartsUndoFile, in folder: URL, afterCheck: (() -> Void)? = nil)
        -> (remaining: PartsUndoFile, stranded: [String], notes: [String]) {
        let fm = FileManager.default
        func url(_ n: String) -> URL { folder.appendingPathComponent(n) }
        func exists(_ n: String) throws -> Bool { try FileCheck.exists(url(n)) }
        var remaining = record
        remaining.renames = []
        remaining.trashed = []
        var stranded: [String] = []
        var notes: [String] = []

        // Where each part is now. The phase says which names to look under.
        // `taken` says that another file has the old name.
        struct Located { var rename: PartsUndoFile.Rename; var current: String; var hidden: Bool; var taken: Bool }
        var moving: [Located] = []
        for r in record.renames where record.phase != .planned {
            do {
                let taken = try exists(r.from)
                if try exists(r.temp) { moving.append(Located(rename: r, current: r.temp, hidden: true, taken: taken)); continue }
                let other = record.phase == .toTemp ? r.from : r.to
                if try exists(other) {
                    if record.phase == .toFinal { moving.append(Located(rename: r, current: r.to, hidden: false, taken: taken)) }
                } else {
                    stranded.append("\(r.from) cannot be found, neither as \(r.temp) nor as \(other)")
                    remaining.renames.append(r)
                }
            } catch {
                stranded.append("\(r.from) was not put back: its folder cannot be read now (\(reason(error)))")
                remaining.renames.append(r)
            }
        }
        // A part whose old name has been taken since stays where it is. Names this undo frees
        // (the final names of parts it moves) count as free, so cycles still work.
        var blocked: [Located] = []
        while true {
            let freed = Set(moving.filter { !$0.hidden }.map { $0.current.lowercased() })
            let now = moving.filter { $0.taken && !freed.contains($0.rename.from.lowercased()) }
            if now.isEmpty { break }
            blocked += now
            moving.removeAll { m in now.contains { $0.rename == m.rename } }
        }
        afterCheck?()
        // Two phases, as the mend did: finals to temporary names, then temporary names to old names.
        var atTemp = moving.filter(\.hidden)
        for m in moving where !m.hidden {
            let r = m.rename
            do { try fm.moveItem(at: url(r.to), to: url(r.temp)); try moveSidecar(r.sidecar, r.to, r.temp, in: folder); atTemp.append(m) } catch {
                stranded.append("\(r.from) is at \(r.to) and should be at \(r.from) (\(reason(error)))")
                remaining.renames.append(r)
            }
        }
        for m in atTemp {
            let r = m.rename
            do { try fm.moveItem(at: url(r.temp), to: url(r.from)); try moveSidecar(r.sidecar, r.temp, r.from, in: folder) } catch {
                stranded.append("\(r.from) is at \(r.temp) and should be at \(r.from) (\(reason(error)))")
                remaining.renames.append(r)
            }
        }
        for m in blocked {
            let r = m.rename
            remaining.renames.append(r)
            var where_ = m.current
            if m.hidden, record.phase == .toFinal, (try? exists(r.to)) == false, (try? fm.moveItem(at: url(r.temp), to: url(r.to))) != nil {
                try? moveSidecar(r.sidecar, r.temp, r.to, in: folder)
                where_ = r.to
            }
            stranded.append("\(r.from) was not put back and stays as \(where_), because the name \(r.from) is now used by another file")
        }

        let trashes = PartsUndoFile.trashFolders(for: folder)
        func notFromThere(_ name: String, _ text: String) {
            let place = URL(string: text).flatMap { $0.isFileURL ? $0.path : nil } ?? text
            notes.append("\(name) was not brought back from \(place), because that is not the Trash for this folder. "
                         + "It stays in the undo file.")
        }
        for t in record.trashed {
            if t.trashURL == nil, let note = t.note {
                notes.append("\(t.name) was \(note), so it was not put back.")
                remaining.trashed.append(t)
                continue
            }
            guard let text = t.trashURL else { continue }  // never trashed
            guard PartsUndoFile.canBringBack(text, as: t.name, trashes: trashes) else {
                notFromThere(t.name, text)
                remaining.trashed.append(t)
                continue
            }
            let from = URL(string: text)
            do {
                guard let from, try FileCheck.exists(from) else {
                    notes.append("\(t.name) is no longer in the Trash, so it was not put back.")
                    continue
                }
                if try exists(t.name) {
                    notes.append("\(t.name) was not put back: a file with that name is already in the folder.")
                    remaining.trashed.append(t)
                    continue
                }
                try fm.moveItem(at: from, to: url(t.name))
            } catch {
                notes.append("\(t.name) could not be put back: \(reason(error))")
                remaining.trashed.append(t)
                continue
            }
            // The part is back. Its undo file, when it cannot follow, stays in the journal as a
            // file of its own, so the undo can still bring it back.
            guard let text = t.sidecarTrashURL else { continue }
            let sideName = t.name + sidecarSuffix
            let stays = PartsUndoFile.Trashed(name: sideName, trashURL: text)
            guard PartsUndoFile.canBringBack(text, as: sideName, trashes: trashes) else {
                notFromThere(sideName, text)
                remaining.trashed.append(stays)
                continue
            }
            guard let side = URL(string: text) else { continue }
            do {
                guard try FileCheck.exists(side) else { continue }
                if try exists(sideName) {
                    // The journal keeps it until the name is free, so the user is told how to free it.
                    notes.append("The undo file of \(t.name) was not put back: a file with that name is already in the folder. "
                                 + "Move or remove the file at \(sideName), then unmend again.")
                    remaining.trashed.append(stays)
                } else {
                    try fm.moveItem(at: side, to: url(sideName))
                }
            } catch {
                notes.append("The undo file of \(t.name) could not be put back: \(reason(error))")
                remaining.trashed.append(stays)
            }
        }
        return (remaining, stranded, notes)
    }

    /// Moves a part's own undo file (`<name>.bookmend-undo.json`) from beside one name to
    /// beside another, when it has one and has not moved already.
    private static func moveSidecar(_ has: Bool?, _ from: String, _ to: String, in folder: URL) throws {
        guard has == true else { return }
        let fm = FileManager.default
        let source = folder.appendingPathComponent(from + sidecarSuffix)
        let target = folder.appendingPathComponent(to + sidecarSuffix)
        guard try FileCheck.exists(source), try !FileCheck.exists(target) else { return }
        try fm.moveItem(at: source, to: target)
    }

    /// A journal of version 2 or 3, its paths inside its folder. Its Trash places are checked
    /// one by one when the undo runs. One that cannot be read now throws a `POSIXError`.
    static func readJournal(_ url: URL) throws -> PartsUndoFile {
        struct Version: Decodable { var version: Int }
        let data: Data
        let version: Int
        do {
            let f = try ByteReader(url)
            data = try f.bytes(0..<f.count)
        } catch {
            guard FileCheck.saysMissing(error) else { throw error }
            throw PartsError.failed("There is no readable undo file in this folder.")
        }
        do {
            version = try JSONDecoder().decode(Version.self, from: data).version
        } catch {
            throw PartsError.failed("There is no readable undo file in this folder.")
        }
        guard version == 2 || version == 3 else { throw PartsError.failed("This undo file is from another version of BookMend.") }
        let record: PartsUndoFile
        do { record = try JSONDecoder().decode(PartsUndoFile.self, from: data) } catch {
            throw PartsError.failed("There is no readable undo file in this folder.")
        }
        guard record.isSafe else { throw PartsError.failed("The undo file names a file outside its folder, so nothing was changed.") }
        return record
    }

    private static func folderOf(_ path: String) -> String { (path as NSString).deletingLastPathComponent }

    private static func join(_ folder: String, _ name: String) -> String { folder.isEmpty ? name : folder + "/" + name }

    private static func write(_ record: PartsUndoFile, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(record).write(to: url, options: .atomic)
    }

    static func reason(_ error: Error) -> String {
        (error as? PartsError)?.errorDescription ?? (error as? MP4Error).map { "not a readable MP4 file: \($0)" }
            ?? (error as? MP3Error).map { "not a readable MP3 file: \($0)" } ?? error.localizedDescription
    }

    private static func sorted(_ parts: [Part], by order: PartOrder) throws -> [Part] {
        switch order {
        case .names:
            return parts  // already in natural order
        case .tracks:
            var seen: Set<[Int]> = []
            for p in parts {
                guard let track = p.number.track else { throw PartsError.noTrackNumber(p.path) }
                guard seen.insert([p.number.disc ?? 0, track]).inserted else { throw PartsError.trackNumbersRepeat(p.path) }
            }
            return parts.sorted { ($0.number.disc ?? 0, $0.number.track!) < ($1.number.disc ?? 0, $1.number.track!) }
        }
    }

    /// The name without its leading number and the separator after it; the whole name when
    /// nothing else is left.
    private static func restOfName(_ stem: String) -> String {
        let digits = stem.prefix { $0.unicodeScalars.allSatisfy { $0.properties.generalCategory == .decimalNumber } }
        guard !digits.isEmpty else { return stem }
        let rest = stem.dropFirst(digits.count).drop { " .-_\u{2013}\u{2014}".contains($0) }
        return rest.isEmpty ? stem : String(rest)
    }
}

private extension String {
    func leftPad(to width: Int) -> String {
        count >= width ? self : String(repeating: "0", count: width - count) + self
    }
}
