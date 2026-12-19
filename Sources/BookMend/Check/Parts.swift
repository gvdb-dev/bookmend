import CryptoKit
import Foundation

public enum PartOrder: String, Sendable {
    case tracks, names
}

/// One audio file of a book, with what the part checks need to know about it.
struct Part {
    let url: URL
    /// The path relative to the book's folder: just the name, or `CD1/01.mp3` for a disc book.
    let path: String
    var name: String { url.lastPathComponent }
    let format: Format
    /// Seconds of sound.
    let duration: Double
    let number: TrackNumber
    /// Bytes of sound that `soundHash` covers, to skip hashing files that cannot match.
    let soundBytes: Int

    struct Format: Hashable {
        let codec: String
        let sampleRate: Int
        let channels: Int

        var text: String {
            "\(codec), \(sampleRate) Hz, \(channels == 1 ? "mono" : channels == 2 ? "stereo" : "\(channels) channels")"
        }
    }
}

public enum Parts {
    static let extensions: Set<String> = ["m4b", "m4a", "mp3"]

    // MARK: Listing

    /// The audio files directly in the folder, in natural order of name. Hidden files,
    /// subfolders, and originals kept by a re-encode (`*.before-bookmend.*`) are left out.
    static func files(in folder: URL) throws -> [URL] {
        let urls = try FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
        return try urls
            .filter { extensions.contains($0.pathExtension.lowercased()) }
            .filter { !$0.lastPathComponent.contains(".before-bookmend.") }  // an original kept by a re-encode
            .filter { url in
                do { return try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true } catch {
                    if FileCheck.saysMissing(error) { return false }  // gone since the listing
                    throw error
                }
            }
            .sorted { naturalLess($0.lastPathComponent, $1.lastPathComponent) }
    }

    /// The comparison players use for names: localized, without case or width, and never
    /// "equal" for different strings. The natural order adds digit runs read as numbers.
    private static let plainOptions: String.CompareOptions = [.caseInsensitive, .widthInsensitive, .forcedOrdering]

    /// Digit runs compare as numbers: "Track 2" before "Track 10".
    static func naturalLess(_ a: String, _ b: String) -> Bool {
        let r = a.compare(b, options: plainOptions.union(.numeric), range: nil, locale: Locale.current)
        return r == .orderedSame ? a < b : r == .orderedAscending
    }

    /// What a plain sort of the names does, as a simple player would: exactly the comparison
    /// of `naturalLess` without `.numeric`, so only digit runs can make the two differ.
    static func plainLess(_ a: String, _ b: String) -> Bool {
        let r = a.compare(b, options: plainOptions, range: nil, locale: Locale.current)
        return r == .orderedSame ? a < b : r == .orderedAscending
    }

    /// True for a name that ends " (2)", " copy" or " copy 2" before the extension.
    static func hasCopySuffix(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension
        let stem = ext.isEmpty ? name : String(name.dropLast(ext.count + 1))
        return stem.range(of: #"( \(\d+\)| copy( \d+)?)$"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// The sound of a file as the byte ranges `soundHash` covers.
    private static func soundRanges(_ url: URL) throws -> (file: ByteReader, ranges: [Range<Int>]) {
        let f = try ByteReader(url)
        if url.pathExtension.lowercased() == "mp3" {
            var ranges: [Range<Int>] = []
            for frame in try MP3Audio(url).frames {
                let r = frame.offset..<(frame.offset + frame.size)
                if let last = ranges.last, last.upperBound == r.lowerBound {
                    ranges[ranges.count - 1] = last.lowerBound..<r.upperBound
                } else {
                    ranges.append(r)
                }
            }
            return (f, ranges)
        }
        guard f.count >= 8, try f.u32(at: 4) == 0x6674_7970 else { throw MP4Error.notMP4 }
        let ranges = try Boxes.children(of: 0..<f.count, in: f).filter { $0.type == "mdat" }.map(\.body)
        return (f, ranges)
    }

    /// The folder a book's paths are relative to (its root, or the folder that holds a
    /// one-file book), and the path of each file. Throws for a file outside that folder, a file
    /// listed twice, and one `files(in:)` would leave out: hidden, a link or not a file, not
    /// audio by its name, or an original kept by a re-encode.
    static func layout(of book: Book) throws -> (folder: URL, paths: [String]) {
        let folder = folder(of: book)
        var seen: Set<String> = []
        let paths = try book.files.map { file in
            guard let path = relativePath(file, in: folder) else {
                throw PartsError.failed("Nothing was changed: \(file.path) is not inside the book's folder \(folder.path).")
            }
            guard seen.insert(path.lowercased()).inserted else {
                throw PartsError.failed("Nothing was changed: \(path) is listed twice in the book.")
            }
            let name = file.lastPathComponent
            if path.split(separator: "/").contains(where: { $0.hasPrefix(".") }) || name.contains(".before-bookmend.")
                || !extensions.contains(file.pathExtension.lowercased()) {
                throw PartsError.failed("Nothing was changed: \(path) is not a part of a book (hidden, not audio, or an original kept by a re-encode).")
            }
            // Not followed: a link is refused. A missing file is left to the checks to report.
            if let type = try? FileManager.default.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType,
               type != .typeRegular {
                throw PartsError.failed("Nothing was changed: \(path) is not a plain file.")
            }
            return path
        }
        return (folder, paths)
    }

    /// The book's root when it is a folder, else the folder that holds it.
    static func folder(of book: Book) -> URL {
        var isFolder: ObjCBool = false
        let rootIsFolder = FileManager.default.fileExists(atPath: book.root.path, isDirectory: &isFolder) && isFolder.boolValue
        return rootIsFolder ? book.root : book.root.deletingLastPathComponent()
    }

    /// The file's path below the folder, nil when it is not below it.
    /// Links are resolved when the paths as given do not match (`/var` and `/private/var`).
    static func relativePath(_ file: URL, in folder: URL) -> String? {
        func below(_ file: URL, _ folder: URL) -> String? {
            let base = folder.pathComponents, parts = file.pathComponents
            guard parts.count > base.count, Array(parts.prefix(base.count)) == base else { return nil }
            return parts.dropFirst(base.count).joined(separator: "/")
        }
        return below(file.standardizedFileURL, folder.standardizedFileURL)
            ?? below(file.resolvingSymlinksInPath(), folder.resolvingSymlinksInPath())
    }

    /// A part at `path` in a disc folder with no disc number in its tags takes the folder's.
    static func load(_ url: URL, path: String? = nil) throws -> Part {
        let (_, ranges) = try soundRanges(url)
        let bytes = ranges.reduce(0) { $0 + $1.count }
        let format: Part.Format
        let duration: Double
        if url.pathExtension.lowercased() == "mp3" {
            let mp3 = try MP3Audio(url)
            format = Part.Format(codec: "mp3", sampleRate: mp3.sampleRate, channels: mp3.channels)
            duration = Double(mp3.frames.count * (mp3.sampleRate >= 32000 ? 1152 : 576)) / Double(mp3.sampleRate)
        } else {
            let mp4 = try MP4Audio(url)
            let codec = mp4.config.map { "\(mp4.codec).40.\($0.objectType)" } ?? mp4.codec
            format = Part.Format(codec: codec, sampleRate: mp4.config?.sampleRate ?? 0, channels: mp4.config?.channels ?? 0)
            duration = mp4.soundDuration
        }
        let path = path ?? url.lastPathComponent
        var number = try TrackNumbers.numbers(in: ByteReader(url))
        let folder = (path as NSString).deletingLastPathComponent
        if number.disc == nil, !folder.isEmpty { number.disc = Grouping.discNumber((folder as NSString).lastPathComponent) }
        return Part(url: url, path: path, format: format, duration: duration, number: number, soundBytes: bytes)
    }

    /// SHA-256 of the sound alone: the `mdat` bodies of an MP4 file, or the frames of an MP3
    /// file. Tags, junk and the index are left out. Read in pieces.
    public static func soundHash(_ url: URL) throws -> String {
        let (f, ranges) = try soundRanges(url)
        var hasher = SHA256()
        for r in ranges { try f.forEachPiece(of: r) { hasher.update(bufferPointer: $0) } }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Checks

    /// What a check throws: the `POSIXError` itself for a part that cannot be read now.
    private static func cannotCheck(_ part: Part, _ error: Error) -> Error {
        error is POSIXError ? error : PartsError.unreadable(part.path, Mender.reason(error))
    }

    /// Which parts are extra copies. In each group with the same sound the copy kept is the
    /// first in natural order among those without a copy suffix; when every copy has a suffix,
    /// or none does, it is the first in natural order.
    ///
    /// A part that cannot be read fails it all, with the error `failing` makes of it.
    static func duplicates(_ parts: [Part], failing: (Part, Error) -> Error = cannotCheck) throws -> [(extra: Part, kept: Part)] {
        var bySize: [Int: [Part]] = [:]
        for p in parts { bySize[p.soundBytes, default: []].append(p) }
        var out: [(Part, Part)] = []
        for (_, group) in bySize where group.count > 1 {
            var byHash: [String: [Part]] = [:]
            for p in group {  // natural order is kept
                do { byHash[try soundHash(p.url), default: []].append(p) } catch {
                    throw failing(p, error)
                }
            }
            for (_, same) in byHash where same.count > 1 {
                let kept = same.first { !hasCopySuffix($0.name) } ?? same[0]
                for p in same where p.path != kept.path { out.append((p, kept)) }
            }
        }
        // In the book's order.
        let index = Dictionary(parts.enumerated().map { ($1.path, $0) }, uniquingKeysWith: { first, _ in first })
        return out.sorted { (index[$0.0.path] ?? 0) < (index[$1.0.path] ?? 0) }
    }

    /// True when a mend of the book stopped part way: its undo file is there and a part still
    /// has a temporary name (or the undo file makes no sense). Throws when the disk cannot say.
    static func unfinishedMend(of book: Book) throws -> Bool {
        guard let file = try Mender.partsJournal(for: book) else { return false }
        let record: PartsUndoFile
        do { record = try Mender.readJournal(file) } catch is PartsError { return true }
        let folder = file.deletingLastPathComponent()
        return try record.renames.contains { try FileCheck.exists(folder.appendingPathComponent($0.temp)) }
    }

    /// The checks on the audio files directly in the folder, as one book.
    public static func findings(in folder: URL) throws -> [Finding] {
        let book = Book(root: folder, files: try files(in: folder), album: nil)
        if try unfinishedMend(of: book) {
            return [Finding(fault: .notHandled, detail: "a mend of this folder did not finish; run unmend", spans: [])]
        }
        return try findings(for: book)
    }

    /// Mixed formats, missing and repeated parts, and parts out of order in one book. Files are
    /// named by their path relative to the book's folder.
    ///
    /// A part that is not sound this can read is a finding, and the others are checked. A part
    /// that cannot be read now (its drive has gone, it is not there, it may not be opened) throws
    /// a `POSIXError` instead: without it nothing true can be said of the book.
    public static func findings(for book: Book) throws -> [Finding] {
        if try unfinishedMend(of: book) {
            return [Finding(fault: .notHandled, detail: "a mend of this book did not finish; run unmend", spans: [])]
        }
        let (_, paths) = try layout(of: book)
        var parts: [Part] = []
        var unreadable: [Finding] = []
        for (url, path) in zip(book.files, paths) {
            do { parts.append(try load(url, path: path)) } catch let error as POSIXError {
                throw error
            } catch {
                unreadable.append(Finding(fault: .notHandled, detail: "\(path) cannot be read (\(error)).", spans: []))
            }
        }
        var out: [Finding] = []
        if let f = mixedFormats(parts) { out.append(f) }
        let dups = try duplicates(parts)
        let extras = Set(dups.map(\.extra.path))
        if let f = missing(parts.filter { !extras.contains($0.path) }) { out.append(f) }
        out += dups.map {
            Finding(fault: .partDuplicated, detail: "\($0.extra.path) has the same sound as \($0.kept.path).", spans: [])
        }
        if let f = order(parts.filter { !extras.contains($0.path) }) { out.append(f) }
        return out + unreadable
    }

    /// The book's format when its parts are not all one: the one most of its sound is in, a tie
    /// going to the first part's. Nil when every part has the same format.
    static func mainFormat(_ parts: [Part]) -> Part.Format? {
        var seconds: [Part.Format: Double] = [:]
        for p in parts { seconds[p.format, default: 0] += p.duration }
        guard seconds.count > 1 else { return nil }
        return seconds.max { a, b in
            a.value != b.value ? a.value < b.value : parts.firstIndex { $0.format == a.key }! > parts.firstIndex { $0.format == b.key }!
        }!.key
    }

    private static func mixedFormats(_ parts: [Part]) -> Finding? {
        guard let book = mainFormat(parts) else { return nil }
        let odd = parts.filter { $0.format != book }
        let list = odd.map { "\($0.path) (\($0.format.text))" }.joined(separator: ", ")
        return Finding(fault: .mixedFormats, detail: "Most of the book is \(book.text); \(list) differ.", spans: [])
    }

    private static func missing(_ parts: [Part]) -> Finding? {
        var notes: [String] = []
        let byDisc = Dictionary(grouping: parts) { $0.number.disc }
        for disc in byDisc.keys.sorted(by: { ($0 ?? 0) < ($1 ?? 0) }) {
            let group = byDisc[disc]!
            let label = byDisc.count > 1 || disc != nil ? " on disc \(disc ?? 0)" : ""
            let numbers = Set(group.compactMap(\.number.track))
            let total = group.compactMap(\.number.total).max() ?? 0
            let expected = max(numbers.max() ?? 0, total)
            // Every number is at most `TrackNumbers.largest`, so counting is cheap; only the first ten are listed.
            let gapCount = expected - numbers.count
            if !numbers.isEmpty, gapCount > 0 {
                var shown: [Int] = []
                var n = 1
                while shown.count < 10, n <= expected {
                    if !numbers.contains(n) { shown.append(n) }
                    n += 1
                }
                notes.append("Track \(gapCount == 1 ? "number" : "numbers") \(shown.map(String.init).joined(separator: ", "))\(gapCount > 10 ? " and \(gapCount - 10) more" : "") missing\(label).")
            } else if total > group.count {
                notes.append("The tags say \(total) parts\(label) but only \(group.count) \(group.count == 1 ? "file is" : "files are") there.")
            }
        }
        return notes.isEmpty ? nil : Finding(fault: .partMissing, detail: notes.joined(separator: " "), spans: [])
    }

    private static func firstDifference(_ a: [Part], _ b: [Part]) -> (Part, Part)? {
        zip(a, b).first { $0.path != $1.path }
    }

    private static func order(_ parts: [Part]) -> Finding? {
        guard parts.count > 1 else { return nil }
        let natural = parts
        var reasons: [String] = []

        // Plain sorting of names against natural sorting, within each folder: a mend renames
        // parts but not folders.
        func folder(_ p: Part) -> String { (p.path as NSString).deletingLastPathComponent }
        var folderIndex: [String: Int] = [:]
        for p in parts where folderIndex[folder(p)] == nil { folderIndex[folder(p)] = folderIndex.count }
        let plain = parts.sorted { a, b in
            let fa = folderIndex[folder(a)]!, fb = folderIndex[folder(b)]!
            return fa != fb ? fa < fb : plainLess(a.name, b.name)
        }
        if let (p, n) = firstDifference(plain, natural) {
            reasons.append("Sorted plainly, \"\(p.path)\" comes where \"\(n.path)\" should.")
        }

        // Track numbers against the natural order of names, when every part has one.
        if parts.allSatisfy({ $0.number.track != nil }) {
            let byNumber = parts.enumerated().sorted { a, b in
                let ka = (a.element.number.disc ?? 0, a.element.number.track!, a.offset)
                let kb = (b.element.number.disc ?? 0, b.element.number.track!, b.offset)
                return ka < kb
            }.map(\.element)
            if let (t, n) = firstDifference(byNumber, natural) {
                reasons.append("By track number \"\(t.path)\" comes where \"\(n.path)\" does by name.")
            }
        }

        // Track numbers that start over with no disc number to say why.
        let noDisc = parts.filter { $0.number.disc == nil && $0.number.track != nil }
        for (a, b) in zip(noDisc, noDisc.dropFirst()) where b.number.track! <= a.number.track! {
            reasons.append("Track numbers start over at \"\(b.path)\" with no disc number.")
            break
        }
        return reasons.isEmpty ? nil : Finding(fault: .partsOrder, detail: reasons.joined(separator: " "), spans: [])
    }
}
