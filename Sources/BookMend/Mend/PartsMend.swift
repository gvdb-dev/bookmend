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

public enum PartsError: Error, Equatable {
    /// An undo file is already in the folder.
    case undoFirst
    /// A final name is already used by something that is not one of the parts.
    case nameTaken(String)
    /// `.tracks` order needs a track number on every part, and none repeated within a disc.
    case noTrackNumber(String)
    case trackNumbersRepeat(String)
    /// A file the undo needs is not there as the mend left it.
    case notAsMended(String)
    case failed(String)
}

struct PartsUndoFile: Codable, Equatable {
    struct Rename: Codable, Equatable { var from: String; var to: String }
    struct Trashed: Codable, Equatable { var name: String; var trashURL: String }
    var version = 1
    var renames: [Rename]
    var trashed: [Trashed]
}

extension Mender {
    static let partsUndoName = ".bookmend-parts-undo.json"

    /// Puts the parts of a book in order by renaming them `NN - name`, and sends the extra
    /// copies of parts that appear twice to the Trash. Missing parts and mixed formats are not
    /// mended. Writes `.bookmend-parts-undo.json`, which `unmendParts` reads. Refuses when an
    /// undo file is already there, or when a final name is taken by a file that is not a part.
    public static func mendParts(in folder: URL, order: PartOrder, dryRun: Bool) throws -> PartsOutcome {
        let fm = FileManager.default
        let undoURL = folder.appendingPathComponent(partsUndoName)
        if fm.fileExists(atPath: undoURL.path) { throw PartsError.undoFirst }

        var parts: [Part] = []
        for url in try Parts.files(in: folder) { parts.append(try Parts.load(url)) }
        let extras = try Parts.duplicates(parts).map(\.extra.name)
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

        // Copies first (their names may be wanted), then the renames; on any failure put it all back.
        var trashed: [PartsUndoFile.Trashed] = []
        func putTrashBack() {
            for t in trashed.reversed() {
                if let from = URL(string: t.trashURL) {
                    try? fm.moveItem(at: from, to: folder.appendingPathComponent(t.name))
                }
            }
        }
        for name in extras {
            var result: NSURL?
            do {
                try fm.trashItem(at: folder.appendingPathComponent(name), resultingItemURL: &result)
            } catch {
                putTrashBack()
                throw PartsError.failed("\(name) could not be moved to the Trash: \(error.localizedDescription)")
            }
            trashed.append(.init(name: name, trashURL: (result as URL?)?.absoluteString ?? ""))
        }
        do {
            try renameInTwoPhases(renames.map { ($0.from, $0.to) }, in: folder)
        } catch {
            putTrashBack()
            throw error
        }
        let record = PartsUndoFile(renames: renames.map { .init(from: $0.from, to: $0.to) }, trashed: trashed)
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(record).write(to: undoURL, options: .atomic)
        } catch {
            try? renameInTwoPhases(renames.map { ($0.to, $0.from) }, in: folder)
            putTrashBack()
            throw PartsError.failed("The undo file could not be written: \(error.localizedDescription)")
        }
        return PartsOutcome(renames: renames, trashed: extras, undoFile: undoURL)
    }

    /// Reverses what `mendParts` did: the renames (in two phases), then the trashed files that
    /// are still in the Trash. Returns a line for each trashed file that could not come back.
    /// The undo file goes when everything is back; a file that is gone from the Trash is
    /// reported and dropped from it, one that cannot return because its name is taken stays.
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
        try renameInTwoPhases(record.renames.map { ($0.to, $0.from) }, in: folder)

        var notes: [String] = []
        var remaining: [PartsUndoFile.Trashed] = []
        for t in record.trashed {
            let target = folder.appendingPathComponent(t.name)
            guard let from = URL(string: t.trashURL), fm.fileExists(atPath: from.path) else {
                notes.append("\(t.name) is no longer in the Trash, so it was not put back.")
                continue
            }
            if fm.fileExists(atPath: target.path) {
                notes.append("\(t.name) was not put back: a file with that name is already in the folder.")
                remaining.append(t)
                continue
            }
            do { try fm.moveItem(at: from, to: target) } catch {
                notes.append("\(t.name) could not be put back: \(error.localizedDescription)")
                remaining.append(t)
            }
        }
        if remaining.isEmpty {
            try fm.removeItem(at: undoURL)
        } else {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(PartsUndoFile(renames: [], trashed: remaining)).write(to: undoURL, options: .atomic)
        }
        return notes
    }

    // MARK: Helpers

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
        let digits = stem.prefix { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty else { return stem }
        let rest = stem.dropFirst(digits.count).drop { " .-_".contains($0) }
        return rest.isEmpty ? stem : String(rest)
    }

    /// Renames every file to a hidden temporary name, then to its final name, so a cycle is
    /// safe. If a rename fails, every rename done so far is undone.
    static func renameInTwoPhases(_ pairs: [(from: String, to: String)], in folder: URL) throws {
        let fm = FileManager.default
        func url(_ n: String) -> URL { folder.appendingPathComponent(n) }
        let token = UUID().uuidString
        let temps = pairs.indices.map { ".bookmend-tmp-\(token)-\($0)" }
        var first: [Int] = []
        var second: [Int] = []
        do {
            for p in pairs {
                guard fm.fileExists(atPath: url(p.from).path) else { throw PartsError.notAsMended(p.from) }
            }
            for (i, p) in pairs.enumerated() {
                try fm.moveItem(at: url(p.from), to: url(temps[i]))
                first.append(i)
            }
            for (i, p) in pairs.enumerated() {
                if fm.fileExists(atPath: url(p.to).path) { throw PartsError.nameTaken(p.to) }
                try fm.moveItem(at: url(temps[i]), to: url(p.to))
                second.append(i)
            }
        } catch {
            for i in second.reversed() { try? fm.moveItem(at: url(pairs[i].to), to: url(temps[i])) }
            for i in first.reversed() { try? fm.moveItem(at: url(temps[i]), to: url(pairs[i].from)) }
            if let e = error as? PartsError { throw e }
            throw PartsError.failed("A rename failed, and all renames were undone: \(error.localizedDescription)")
        }
    }
}

private extension String {
    func leftPad(to width: Int) -> String {
        count >= width ? self : String(repeating: "0", count: width - count) + self
    }
}
