import CryptoKit
import Foundation

public enum PartOrder: String, Sendable {
    case tracks, names
}

/// One audio file in a book's folder, with what the part checks need to know about it.
struct Part {
    let url: URL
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
        return urls
            .filter { extensions.contains($0.pathExtension.lowercased()) }
            .filter { !$0.lastPathComponent.contains(".before-bookmend.") }  // an original kept by a re-encode
            .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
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
    private static func soundRanges(_ url: URL) throws -> (file: MappedFile, ranges: [Range<Int>]) {
        let f = try MappedFile(url)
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

    static func load(_ url: URL) throws -> Part {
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
        return Part(url: url, format: format, duration: duration, number: TrackNumbers.read(url), soundBytes: bytes)
    }

    /// SHA-256 of the sound alone: the `mdat` bodies of an MP4 file, or the frames of an MP3
    /// file. Tags, junk and the index are left out. Read in pieces from the mapped file.
    public static func soundHash(_ url: URL) throws -> String {
        let (f, ranges) = try soundRanges(url)
        var hasher = SHA256()
        for r in ranges { try f.forEachPiece(of: r) { hasher.update(bufferPointer: $0) } }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Checks

    /// Which parts are extra copies. In each group with the same sound the copy kept is the
    /// first in natural order among those without a copy suffix; when every copy has a suffix,
    /// or none does, it is the first in natural order.
    static func duplicates(_ parts: [Part]) throws -> [(extra: Part, kept: Part)] {
        var bySize: [Int: [Part]] = [:]
        for p in parts { bySize[p.soundBytes, default: []].append(p) }
        var out: [(Part, Part)] = []
        for (_, group) in bySize where group.count > 1 {
            var byHash: [String: [Part]] = [:]
            for p in group {  // natural order is kept
                do { byHash[try soundHash(p.url), default: []].append(p) } catch {
                    throw PartsError.unreadable(p.name, Mender.reason(error))
                }
            }
            for (_, same) in byHash where same.count > 1 {
                let kept = same.first { !hasCopySuffix($0.name) } ?? same[0]
                for p in same where p.name != kept.name { out.append((p, kept)) }
            }
        }
        return out.sorted { naturalLess($0.0.name, $1.0.name) }
    }

    /// True when a mend of the folder stopped part way: its undo file is there and a part still
    /// has a temporary name (or the undo file cannot be read).
    static func unfinishedMend(in folder: URL) -> Bool {
        let fm = FileManager.default
        let file = folder.appendingPathComponent(Mender.partsUndoName)
        guard fm.fileExists(atPath: file.path) else { return false }
        guard let data = try? Data(contentsOf: file),
              let record = try? JSONDecoder().decode(PartsUndoFile.self, from: data) else { return true }
        return record.renames.contains { fm.fileExists(atPath: folder.appendingPathComponent($0.temp).path) }
    }

    public static func findings(in folder: URL) throws -> [Finding] {
        if unfinishedMend(in: folder) {
            return [Finding(fault: .notHandled, detail: "a mend of this folder did not finish; run unmend", spans: [])]
        }
        var parts: [Part] = []
        var unreadable: [Finding] = []
        for url in try files(in: folder) {
            do { parts.append(try load(url)) } catch {
                unreadable.append(Finding(fault: .notHandled, detail: "\(url.lastPathComponent) cannot be read (\(error)).", spans: []))
            }
        }
        var out: [Finding] = []
        if let f = mixedFormats(parts) { out.append(f) }
        let dups = try duplicates(parts)
        let extras = Set(dups.map(\.extra.name))
        if let f = missing(parts.filter { !extras.contains($0.name) }) { out.append(f) }
        out += dups.map {
            Finding(fault: .partDuplicated, detail: "\($0.extra.name) has the same sound as \($0.kept.name).", spans: [])
        }
        if let f = order(parts.filter { !extras.contains($0.name) }) { out.append(f) }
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
        let list = odd.map { "\($0.name) (\($0.format.text))" }.joined(separator: ", ")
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
        zip(a, b).first { $0.name != $1.name }
    }

    private static func order(_ parts: [Part]) -> Finding? {
        guard parts.count > 1 else { return nil }
        let natural = parts
        var reasons: [String] = []

        // Plain sorting of names against natural sorting.
        let plain = parts.sorted { plainLess($0.name, $1.name) }
        if let (p, n) = firstDifference(plain, natural) {
            reasons.append("Sorted plainly, \"\(p.name)\" comes where \"\(n.name)\" should.")
        }

        // Track numbers against the natural order of names, when every part has one.
        if parts.allSatisfy({ $0.number.track != nil }) {
            let byNumber = parts.enumerated().sorted { a, b in
                let ka = (a.element.number.disc ?? 0, a.element.number.track!, a.offset)
                let kb = (b.element.number.disc ?? 0, b.element.number.track!, b.offset)
                return ka < kb
            }.map(\.element)
            if let (t, n) = firstDifference(byNumber, natural) {
                reasons.append("By track number \"\(t.name)\" comes where \"\(n.name)\" does by name.")
            }
        }

        // Track numbers that start over with no disc number to say why.
        let noDisc = parts.filter { $0.number.disc == nil && $0.number.track != nil }
        for (a, b) in zip(noDisc, noDisc.dropFirst()) where b.number.track! <= a.number.track! {
            reasons.append("Track numbers start over at \"\(b.name)\" with no disc number.")
            break
        }
        return reasons.isEmpty ? nil : Finding(fault: .partsOrder, detail: reasons.joined(separator: " "), spans: [])
    }
}
