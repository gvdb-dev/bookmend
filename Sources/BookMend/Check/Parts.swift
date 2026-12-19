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
    var duration: Double
    let number: TrackNumber
    /// False when `duration` is a guess from the first bit rate (see `MP3Audio.Outline`).
    let durationIsKnown: Bool
    /// Where the sound is in the file, in order: what is compared to find copies.
    let sound: [Range<Int>]
    /// Bytes of sound, to compare only files that can match.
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
                do { return try FileCheck.values(of: url, [.isRegularFileKey]).isRegularFile == true } catch {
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

    /// The frames of an MP3 file as byte ranges, those that touch joined.
    private static func frameRanges(_ mp3: MP3Audio) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        for frame in mp3.frames {
            let r = frame.offset..<(frame.offset + frame.size)
            if let last = ranges.last, last.upperBound == r.lowerBound {
                ranges[ranges.count - 1] = last.lowerBound..<r.upperBound
            } else {
                ranges.append(r)
            }
        }
        return ranges
    }

    private static func hash(_ ranges: [Range<Int>], of f: ByteReader) throws -> String {
        var hasher = SHA256()
        for r in ranges { try f.forEachPiece(of: r) { hasher.update(bufferPointer: $0) } }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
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

    /// Reads what a mend needs to know, which for an MP3 file means every frame: its sound is then
    /// its frames alone, and its length exact.
    ///
    /// A part at `path` in a disc folder with no disc number in its tags takes the folder's.
    static func load(_ url: URL, path: String? = nil) throws -> Part {
        try part(url, path: path ?? url.lastPathComponent) { f in
            let mp3 = try MP3Audio(f)
            return (mp3.sampleRate, mp3.channels, frameRanges(mp3), seconds(mp3), true)
        }
    }

    private static func seconds(_ mp3: MP3Audio) -> Double {
        Double(mp3.frames.count * (mp3.sampleRate >= 32000 ? 1152 : 576)) / Double(mp3.sampleRate)
    }

    /// As `load`, but an MP3 file is not read through: see `MP3Audio.Outline` for what its sound
    /// and length then are. For the checks, which change nothing.
    static func outline(_ url: URL, path: String) throws -> Part {
        try part(url, path: path) { f in
            let mp3 = try MP3Audio.outline(f)
            return (mp3.sampleRate, mp3.channels, [mp3.sound], mp3.duration, mp3.statesDuration)
        }
    }

    private static func part(
        _ url: URL, path: String,
        mp3: (ByteReader) throws -> (sampleRate: Int, channels: Int, sound: [Range<Int>], duration: Double, known: Bool)
    ) throws -> Part {
        let f = try ByteReader(url)
        let format: Part.Format
        let duration: Double
        var known = true
        let sound: [Range<Int>]
        if url.pathExtension.lowercased() == "mp3" {
            let read = try mp3(f)
            format = Part.Format(codec: "mp3", sampleRate: read.sampleRate, channels: read.channels)
            duration = read.duration
            known = read.known
            sound = read.sound
        } else {
            let mp4 = try MP4Audio(url, in: f)
            let codec = mp4.config.map { "\(mp4.codec).40.\($0.objectType)" } ?? mp4.codec
            format = Part.Format(codec: codec, sampleRate: mp4.config?.sampleRate ?? 0, channels: mp4.config?.channels ?? 0)
            duration = mp4.soundDuration
            sound = mp4.topLevel.filter { $0.type == "mdat" }.map(\.body)
        }
        var number = try TrackNumbers.numbers(in: f)
        let folder = (path as NSString).deletingLastPathComponent
        if number.disc == nil, !folder.isEmpty { number.disc = Grouping.discNumber((folder as NSString).lastPathComponent) }
        return Part(url: url, path: path, format: format, duration: duration, number: number,
                    durationIsKnown: known, sound: sound,
                    soundBytes: sound.reduce(0) { $0 + $1.count })
    }

    /// SHA-256 of the sound alone: the `mdat` bodies of an MP4 file, or the frames of an MP3
    /// file. Tags, junk and the index are left out. Read in pieces.
    public static func soundHash(_ url: URL) throws -> String {
        let f = try ByteReader(url)
        if url.pathExtension.lowercased() == "mp3" { return try hash(frameRanges(MP3Audio(f)), of: f) }
        guard f.count >= 8, try f.u32(at: 4) == 0x6674_7970 else { throw MP4Error.notMP4 }
        return try hash(Boxes.children(of: 0..<f.count, in: f).filter { $0.type == "mdat" }.map(\.body), of: f)
    }

    /// Bytes of sound compared at each end of a part before any is read through.
    private static let endSize = 64 << 10

    /// The first `n` bytes of the ranges, as ranges, and the last `n`. They overlap in a short part.
    private static func ends(_ ranges: [Range<Int>], _ n: Int) -> [Range<Int>] {
        var first: [Range<Int>] = [], last: [Range<Int>] = []
        var left = n
        for r in ranges where left > 0 {
            first.append(r.prefix(left))
            left -= first.last!.count
        }
        left = n
        for r in ranges.reversed() where left > 0 {
            last.append(r.suffix(left))
            left -= last.last!.count
        }
        return first + last.reversed()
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
    /// Parts cut to one length are often all one size, so parts of one size are first told apart
    /// by their two ends, and only those that agree there are read through. Parts called copies
    /// have the same SHA-256 of all the sound `Part.sound` covers.
    ///
    /// A part that cannot be read fails it all, with the error `failing` makes of it.
    static func duplicates(_ parts: [Part], failing: (Part, Error) -> Error = cannotCheck) throws -> [(extra: Part, kept: Part)] {
        var bySize: [Int: [Part]] = [:]
        for p in parts { bySize[p.soundBytes, default: []].append(p) }
        var out: [(Part, Part)] = []
        /// Groups by the hash of the bytes `ranges` names. Natural order is kept in each group.
        func grouped(_ parts: [Part], by ranges: (Part) -> [Range<Int>]) throws -> [[Part]] {
            var byHash: [String: [Part]] = [:]
            for p in parts {
                do { byHash[try hash(ranges(p), of: ByteReader(p.url)), default: []].append(p) } catch { throw failing(p, error) }
            }
            return Array(byHash.values)
        }
        for (_, group) in bySize where group.count > 1 {
            let alike = try grouped(group) { ends($0.sound, endSize) }.filter { $0.count > 1 }
            for same in try alike.flatMap({ try grouped($0, by: \.sound) }) where same.count > 1 {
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
    /// a `POSIXError` instead, its path under `NSFilePathErrorKey`: without it nothing true can be
    /// said of the book. So does a file beside the parts that cannot be read, when a part seems
    /// missing or out of order and the names do not say which files are the book's: it may be the part.
    ///
    /// MP3 parts are not read through. Two copies of one that differ only in what is among or after
    /// the frames and is not sound (junk, a tag in the middle) are therefore not found here, where
    /// `Mender.mendParts` and `soundHash` compare the frames alone; what is called a copy here is
    /// one there too. Which format most of a mixed book is in is weighed by the lengths their tags
    /// state. Parts that state none are read through for it, in a book of more than one format only.
    /// A stated length that is wrong, but possible for the size of the file, is believed here and
    /// not by `Mender.reencodeParts`, which counts the frames of every part.
    public static func findings(for book: Book) throws -> [Finding] {
        if try unfinishedMend(of: book) {
            return [Finding(fault: .notHandled, detail: "a mend of this book did not finish; run unmend", spans: [])]
        }
        let (_, paths) = try layout(of: book)
        var parts: [Part] = []
        var unreadable: [Finding] = []
        for (url, path) in zip(book.files, paths) {
            do { parts.append(try outline(url, path: path)) } catch let error as POSIXError {
                throw error
            } catch {
                unreadable.append(Finding(fault: .notHandled, detail: "\(path) cannot be read (\(error)).", spans: []))
            }
        }
        // Only the main format of a mixed book needs the lengths.
        if Set(parts.map(\.format)).count > 1 {
            for i in parts.indices where !parts[i].durationIsKnown { parts[i].duration = seconds(try MP3Audio(parts[i].url)) }
        }
        var out: [Finding] = []
        if let f = mixedFormats(parts) { out.append(f) }
        let dups = try duplicates(parts)
        let extras = Set(dups.map(\.extra.path))
        let gaps = missing(parts.filter { !extras.contains($0.path) })
        let disorder = order(parts.filter { !extras.contains($0.path) })
        if gaps != nil || disorder != nil { try checkNeighbours(of: book) }
        if let gaps { out.append(gaps) }
        out += dups.map {
            Finding(fault: .partDuplicated, detail: "\($0.extra.path) has the same sound as \($0.kept.path).", spans: [])
        }
        if let disorder { out.append(disorder) }
        return out + unreadable
    }

    /// Throws when a file beside the parts cannot be read now and may be one of them. A library
    /// puts such a file with the parts its name fits. When the parts have no one pattern of names
    /// (they were joined by album or track number) it fits none, and is a book of its own there.
    private static func checkNeighbours(of book: Book) throws {
        let names = Set(book.files.map { Grouping.skeleton($0.lastPathComponent) })
        guard names.count > 1 || names.contains(nil) else { return }
        let folder = folder(of: book)
        let mine = Set(book.files.map(\.lastPathComponent))
        // The files of a disc book are all those of its disc folders.
        guard book.files.allSatisfy({ relativePath($0, in: folder) == $0.lastPathComponent }) else { return }
        for other in try files(in: folder) where !mine.contains(other.lastPathComponent) {
            do { _ = try ByteReader(other) } catch {
                if !FileCheck.saysMissing(error) { throw error }
            }
        }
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
