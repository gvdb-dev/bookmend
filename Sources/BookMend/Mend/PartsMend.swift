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
    struct Rename: Codable, Equatable { var from: String; var temp: String; var to: String }
    /// `trashURL` is nil until the file has been moved to the Trash.
    struct Trashed: Codable, Equatable { var name: String; var trashURL: String? }
    /// planned: nothing moved. toTemp: files are at their old or temporary names.
    /// toFinal: files are at their temporary or final names.
    enum Phase: String, Codable { case planned, toTemp, toFinal }
    var version = 2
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
        do { extras = try Parts.duplicates(parts).map(\.extra.name) } catch {
            throw PartsError.unreadable(folder.lastPathComponent, Self.reason(error))
        }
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
        let everything = try fm.contentsOfDirectory(atPath: folder.path)
        let others = Set(everything.filter { !partNames.contains($0.lowercased()) }.map { $0.lowercased() })
        for r in renames where others.contains(r.to.lowercased()) { throw PartsError.nameTaken(r.to) }

        if dryRun { return PartsOutcome(renames: renames, trashed: extras) }
        if renames.isEmpty && extras.isEmpty { return PartsOutcome() }

        let token = UUID().uuidString
        var record = PartsUndoFile(
            phase: .planned,
            renames: renames.enumerated().map { .init(from: $1.from, temp: ".bookmend-tmp-\(token)-\($0)", to: $1.to) },
            trashed: extras.map { .init(name: $0, trashURL: nil) })
        do { try write(record, to: undoURL) } catch {
            throw PartsError.failed("Nothing was changed: the undo file could not be written (\(Self.reason(error))).")
        }

        do {
            // Copies first (their names may be wanted), then the renames in two phases.
            for i in record.trashed.indices {
                var result: NSURL?
                try fm.trashItem(at: folder.appendingPathComponent(record.trashed[i].name), resultingItemURL: &result)
                record.trashed[i].trashURL = (result as URL?)?.absoluteString
                try write(record, to: undoURL)
            }
            try hook?(.afterTrash)
            record.phase = .toTemp
            try write(record, to: undoURL)
            for r in record.renames {
                try fm.moveItem(at: folder.appendingPathComponent(r.from), to: folder.appendingPathComponent(r.temp))
            }
            try hook?(.afterPhase1)
            record.phase = .toFinal
            try write(record, to: undoURL)
            for (i, r) in record.renames.enumerated() {
                try hook?(.beforeFinal(i))
                if fm.fileExists(atPath: folder.appendingPathComponent(r.to).path) { throw PartsError.nameTaken(r.to) }
                try fm.moveItem(at: folder.appendingPathComponent(r.temp), to: folder.appendingPathComponent(r.to))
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
        let fm = FileManager.default
        let undoURL = folder.appendingPathComponent(partsUndoName)
        let record: PartsUndoFile
        do {
            record = try JSONDecoder().decode(PartsUndoFile.self, from: Data(contentsOf: undoURL))
        } catch {
            throw PartsError.failed("There is no readable undo file in this folder.")
        }
        let back = restore(record, in: folder)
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
    private static func restore(_ record: PartsUndoFile, in folder: URL)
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
        var atTemp: [PartsUndoFile.Rename] = []
        var atFinal: [PartsUndoFile.Rename] = []
        for r in record.renames {
            if record.phase == .planned { continue }
            if exists(r.temp) { atTemp.append(r); continue }
            let other = record.phase == .toTemp ? r.from : r.to
            if exists(other) {
                if record.phase == .toFinal { atFinal.append(r) }
            } else {
                stranded.append("\(r.from) cannot be found, neither as \(r.temp) nor as \(other)")
                remaining.renames.append(r)
            }
        }
        // Two phases, as the mend did: finals to temporary names, then temporary names to old names.
        for r in atFinal {
            do { try fm.moveItem(at: url(r.to), to: url(r.temp)); atTemp.append(r) } catch {
                stranded.append("\(r.from) is at \(r.to) and should be at \(r.from) (\(reason(error)))")
                remaining.renames.append(r)
            }
        }
        for r in atTemp {
            do { try fm.moveItem(at: url(r.temp), to: url(r.from)) } catch {
                stranded.append("\(r.from) is at \(r.temp) and should be at \(r.from) (\(reason(error)))")
                remaining.renames.append(r)
            }
        }

        for t in record.trashed {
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
            }
        }
        return (remaining, stranded, notes)
    }

    private static func write(_ record: PartsUndoFile, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(record).write(to: url, options: .atomic)
    }

    private static func reason(_ error: Error) -> String {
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
        let digits = stem.prefix { $0.wholeNumberValue != nil }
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
