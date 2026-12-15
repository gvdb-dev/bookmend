import Foundation

public struct PartsOutcome {
    /// The renames done (or planned), old name and new name.
    public var renames: [(from: String, to: String)]
    /// Names of the duplicate files sent (or to be sent) to the Trash.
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

/// The journal in `.bookmend-parts-undo.json`. It is written before the first change and says
/// where every file can be: the undo works from any point, even after an interruption.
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
    var version = 2
    /// The id in this mend's temporary names, `<name> (bookmend <id>).<ext>`. They are visible, so
    /// no failure can leave a part hidden.
    var tempID: String
    var phase: Phase
    var renames: [Rename]
    var trashed: [Trashed]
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

    /// Puts the parts of a book in order by renaming them `NN - name`, and sends the extra
    /// copies of parts that appear twice to the Trash. Missing parts and mixed formats are not
    /// mended. Writes `.bookmend-parts-undo.json` first and keeps it up to date, and
    /// `unmendParts` reads it. Refuses when an undo file is already there, or when a final name
    /// is taken by a file that is not a part.
    public static func mendParts(in folder: URL, order: PartOrder, dryRun: Bool) throws -> PartsOutcome {
        try mendParts(in: folder, order: order, dryRun: dryRun, hook: nil)
    }

    static func mendParts(in folder: URL, order: PartOrder, dryRun: Bool,
                          hook: ((PartsStage) throws -> Void)?) throws -> PartsOutcome {
        let fm = FileManager.default
        let undoURL = folder.appendingPathComponent(partsUndoName)
        if fm.fileExists(atPath: undoURL.path) { throw PartsError.undoFirst }

        var parts: [Part] = []
        for url in try Parts.files(in: folder) {
            do { parts.append(try Parts.load(url)) } catch {
                throw PartsError.unreadable(url.lastPathComponent, Self.reason(error))
            }
        }
        let extras: [String]
        extras = try Parts.duplicates(parts).map(\.extra.name)
        let kept = parts.filter { !extras.contains($0.name) }
        let ordered = try sorted(kept, by: order)

        let digits = String(ordered.count).count
        var renames: [(from: String, to: String)] = []
        for (i, part) in ordered.enumerated() {
            let ext = part.url.pathExtension
            let stem = String(part.name.dropLast(ext.isEmpty ? 0 : ext.count + 1))
            let number = String(i + 1).leftPad(to: digits)
            let new = "\(number) - \(restOfName(stem))" + (ext.isEmpty ? "" : "." + ext)
            if new != part.name { renames.append((part.name, new)) }
        }

        // A final name may only be taken by a part (it is renamed too, or is a copy that goes).
        let partNames = Set(parts.map { $0.name.lowercased() })
        let sidecarNames = Set(parts.map { ($0.name + sidecarSuffix).lowercased() })
        let everything = try fm.contentsOfDirectory(atPath: folder.path)
        let others = Set(everything.filter { !partNames.contains($0.lowercased()) && !sidecarNames.contains($0.lowercased()) }
            .map { $0.lowercased() })
        func hasSidecar(_ name: String) -> Bool { fm.fileExists(atPath: folder.appendingPathComponent(name + sidecarSuffix).path) }
        for r in renames where others.contains(r.to.lowercased()) { throw PartsError.nameTaken(r.to) }
        // A part's undo file moves with it, so its new name must be free too.
        for r in renames where hasSidecar(r.from) && others.contains((r.to + sidecarSuffix).lowercased()) {
            throw PartsError.nameTaken(r.to + sidecarSuffix)
        }

        if dryRun { return PartsOutcome(renames: renames, trashed: extras) }
        if renames.isEmpty && extras.isEmpty { return PartsOutcome() }

        let taken = Set(everything.map { $0.lowercased() } + renames.map { $0.to.lowercased() })
        func temp(_ name: String, _ id: String) -> String {
            let ext = (name as NSString).pathExtension
            let stem = ext.isEmpty ? name : String(name.dropLast(ext.count + 1))
            return "\(stem) (bookmend \(id))" + (ext.isEmpty ? "" : "." + ext)
        }
        let letters = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        var id = ""
        repeat {
            id = String((0..<6).map { _ in letters.randomElement()! })
        } while renames.contains { taken.contains(temp($0.from, id).lowercased()) }
        var record = PartsUndoFile(
            tempID: id,
            phase: .planned,
            renames: renames.map { .init(from: $0.from, temp: temp($0.from, id), to: $0.to, sidecar: hasSidecar($0.from) ? true : nil) },
            trashed: extras.map { .init(name: $0, trashURL: nil, sidecar: hasSidecar($0) ? true : nil) })
        do { try write(record, to: undoURL) } catch {
            throw PartsError.failed("Nothing was changed: the undo file could not be written (\(Self.reason(error))).")
        }

        do {
            // Copies first (their names may be wanted), then the renames in two phases.
            for i in record.trashed.indices {
                var result: NSURL?
                try fm.trashItem(at: folder.appendingPathComponent(record.trashed[i].name), resultingItemURL: &result)
                record.trashed[i].trashURL = (result as URL?)?.absoluteString
                if record.trashed[i].trashURL == nil { record.trashed[i].note = "moved to the Trash, location unknown" }
                try write(record, to: undoURL)
                if record.trashed[i].sidecar == true {
                    var side: NSURL?
                    let source = folder.appendingPathComponent(record.trashed[i].name + sidecarSuffix)
                    if fm.fileExists(atPath: source.path) {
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
                try fm.moveItem(at: folder.appendingPathComponent(r.from), to: folder.appendingPathComponent(r.temp))
                try moveSidecar(r.sidecar, r.from, r.temp, in: folder)
            }
            try hook?(.afterPhase1)
            record.phase = .toFinal
            try write(record, to: undoURL)
            for (i, r) in record.renames.enumerated() {
                try hook?(.beforeFinal(i))
                if fm.fileExists(atPath: folder.appendingPathComponent(r.to).path) { throw PartsError.nameTaken(r.to) }
                try fm.moveItem(at: folder.appendingPathComponent(r.temp), to: folder.appendingPathComponent(r.to))
                try moveSidecar(r.sidecar, r.temp, r.to, in: folder)
            }
        } catch let interrupted as PartsInterrupted {
            throw interrupted
        } catch {
            let why = (error as? PartsError)?.errorDescription ?? "The mend failed (\(Self.reason(error)))."
            let back = restore(record, in: folder)
            if back.stranded.isEmpty, back.remaining.trashed.isEmpty {
                try? fm.removeItem(at: undoURL)
                throw (error as? PartsError) ?? PartsError.failed(why + " Everything was put back.")
            }
            try? write(back.remaining, to: undoURL)
            throw PartsError.rollbackFailed(why, back.stranded + back.notes)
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
        let fm = FileManager.default
        let undoURL = folder.appendingPathComponent(partsUndoName)
        struct Version: Decodable { var version: Int }
        let record: PartsUndoFile
        let data: Data
        let version: Int
        do {
            data = try Data(contentsOf: undoURL)
            version = try JSONDecoder().decode(Version.self, from: data).version
        } catch {
            throw PartsError.failed("There is no readable undo file in this folder.")
        }
        guard version == 2 else { throw PartsError.failed("This undo file is from another version of BookMend.") }
        do { record = try JSONDecoder().decode(PartsUndoFile.self, from: data) } catch {
            throw PartsError.failed("There is no readable undo file in this folder.")
        }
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
        func exists(_ n: String) -> Bool { fm.fileExists(atPath: url(n).path) }
        var remaining = record
        remaining.renames = []
        remaining.trashed = []
        var stranded: [String] = []
        var notes: [String] = []

        // Where each part is now. The phase says which names to look under.
        struct Located { var rename: PartsUndoFile.Rename; var current: String; var hidden: Bool }
        var moving: [Located] = []
        for r in record.renames where record.phase != .planned {
            if exists(r.temp) { moving.append(Located(rename: r, current: r.temp, hidden: true)); continue }
            let other = record.phase == .toTemp ? r.from : r.to
            if exists(other) {
                if record.phase == .toFinal { moving.append(Located(rename: r, current: r.to, hidden: false)) }
            } else {
                stranded.append("\(r.from) cannot be found, neither as \(r.temp) nor as \(other)")
                remaining.renames.append(r)
            }
        }
        // A part whose old name has been taken since stays where it is. Names this undo frees
        // (the final names of parts it moves) count as free, so cycles still work.
        var blocked: [Located] = []
        while true {
            let freed = Set(moving.filter { !$0.hidden }.map { $0.current.lowercased() })
            let now = moving.filter { exists($0.rename.from) && !freed.contains($0.rename.from.lowercased()) }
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
            if m.hidden, record.phase == .toFinal, !exists(r.to), (try? fm.moveItem(at: url(r.temp), to: url(r.to))) != nil {
                try? moveSidecar(r.sidecar, r.temp, r.to, in: folder)
                where_ = r.to
            }
            stranded.append("\(r.from) was not put back and stays as \(where_), because the name \(r.from) is now used by another file")
        }

        for t in record.trashed {
            if t.trashURL == nil, let note = t.note {
                notes.append("\(t.name) was \(note), so it was not put back.")
                remaining.trashed.append(t)
                continue
            }
            guard let text = t.trashURL else { continue }  // never trashed
            guard let from = URL(string: text), fm.fileExists(atPath: from.path) else {
                notes.append("\(t.name) is no longer in the Trash, so it was not put back.")
                continue
            }
            if exists(t.name) {
                notes.append("\(t.name) was not put back: a file with that name is already in the folder.")
                remaining.trashed.append(t)
                continue
            }
            do { try fm.moveItem(at: from, to: url(t.name)) } catch {
                notes.append("\(t.name) could not be put back: \(reason(error))")
                remaining.trashed.append(t)
                continue
            }
            if let side = t.sidecarTrashURL.flatMap({ URL(string: $0) }), fm.fileExists(atPath: side.path) {
                if exists(t.name + sidecarSuffix) {
                    notes.append("The undo file of \(t.name) was not put back: a file with that name is already in the folder.")
                } else {
                    do { try fm.moveItem(at: side, to: url(t.name + sidecarSuffix)) } catch {
                        notes.append("The undo file of \(t.name) could not be put back: \(reason(error))")
                    }
                }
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
        guard fm.fileExists(atPath: source.path), !fm.fileExists(atPath: target.path) else { return }
        try fm.moveItem(at: source, to: target)
    }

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
                guard let track = p.number.track else { throw PartsError.noTrackNumber(p.name) }
                guard seen.insert([p.number.disc ?? 0, track]).inserted else { throw PartsError.trackNumbersRepeat(p.name) }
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
