import Foundation

/// How the audio files in one folder fall into books.
enum Grouping {
    /// A disc folder of a book in parts: "CD1", "Disc 2", "disk_03", "Part 4".
    struct Disc {
        let folder: URL
        let number: Int
        /// The audio files in it, in natural order of name.
        let files: [URL]
    }

    private static let discName = try! NSRegularExpression(pattern: #"^(cd|disc|disk|part)[ _-]*(\d+)\b"#, options: .caseInsensitive)

    /// The disc number a folder's name gives, nil for a name that is not a disc folder's.
    static func discNumber(_ name: String) -> Int? {
        let range = NSRange(name.startIndex..., in: name)
        guard let match = discName.firstMatch(in: name, range: range),
              let digits = Range(match.range(at: 2), in: name) else { return nil }
        return Int(name[digits].prefix(9))
    }

    /// The subfolders named as discs that hold audio files and no subfolders, in disc order
    /// (natural order of names between equal numbers). `listing` gives what a folder holds,
    /// nil when it cannot be read.
    static func discs(in folders: [URL], listing: (URL) -> FolderEntries?) -> [Disc] {
        var out: [Disc] = []
        for folder in folders {
            guard let number = discNumber(folder.lastPathComponent),
                  let entries = listing(folder), !entries.files.isEmpty, entries.folders.isEmpty else { continue }
            out.append(Disc(folder: folder, number: number, files: entries.files))
        }
        return out.sorted {
            $0.number != $1.number ? $0.number < $1.number
                : Parts.naturalLess($0.folder.lastPathComponent, $1.folder.lastPathComponent)
        }
    }

    /// The books the loose files of one folder make, each in natural order of name. `files`
    /// are in natural order of name. A file that joins no other is a book of its own.
    ///
    /// Each album tag read is put in `albums`. `isCancelled` is asked before each file whose
    /// tags are read; nil when it returned true.
    ///
    /// Files that cannot be read now are put in `unreadable` (it may hold some of `files` already).
    /// Only their names are known, so one goes where the nearest file with the same pattern of
    /// name went, if that is a book in parts or a file with no album. Any other is a book of its own.
    static func books(_ files: [URL], albums: inout [URL: String?], unreadable: inout [(url: URL, error: Error)],
                      isCancelled: () -> Bool) -> [[URL]]? {
        var lost = Set(unreadable.map(\.url))
        for url in lost { albums[url] = .some(nil) }
        // One file is a book of its own, whatever its tags say: nothing to read.
        if files.count == 1 { return [files] }
        func lose(_ url: URL, _ error: Error) {
            unreadable.append((url, error))
            lost.insert(url)
            albums[url] = .some(nil)
        }
        // A file with a chapter list is a whole book: no rule joins it to another.
        var chaptered: Set<URL> = []
        for url in files where !lost.contains(url) {
            if isCancelled() { return nil }
            do {
                if try hasChapters(url) { chaptered.insert(url) }
            } catch { lose(url, error) }
        }
        var groups: [[URL]] = []
        var left: [URL] = []

        // Same album.
        var byAlbum: [String: [URL]] = [:]
        var albumKeys: [String] = []
        for url in files where !chaptered.contains(url) && !lost.contains(url) {
            if isCancelled() { return nil }
            let read: String?
            do { read = try Album.tag(of: url) } catch {
                lose(url, error)
                continue
            }
            albums[url] = .some(read)
            guard let album = read else { left.append(url); continue }
            let key = album.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
            if byAlbum[key] == nil { albumKeys.append(key) }
            byAlbum[key, default: []].append(url)
        }
        // An album no other file shares is a book of its own.
        groups += albumKeys.map { byAlbum[$0]! }
        if !lost.isEmpty { place(lost, among: files, groups: &groups, left: &left) }

        // Same name apart from numbers.
        var bySkeleton: [String: [URL]] = [:]
        for url in left {
            if let s = skeleton(url.lastPathComponent) { bySkeleton[s, default: []].append(url) }
        }
        var joined: Set<URL> = []
        for (_, same) in bySkeleton where same.count >= 2 {
            groups.append(same)
            joined.formUnion(same)
        }
        left.removeAll { joined.contains($0) }

        // Track numbers.
        var numbered: [(URL, TrackNumber)] = []
        for url in left where !lost.contains(url) {
            if isCancelled() { return nil }
            let numbers: TrackNumber
            do { numbers = try TrackNumbers.numbers(in: ByteReader(url)) } catch {
                lose(url, error)
                continue
            }
            if numbers.track != nil { numbered.append((url, numbers)) }
        }
        let pairs = numbered.map { Pair(disc: $0.1.disc, track: $0.1.track!) }
        if numbered.count >= 2, Set(pairs).count == pairs.count, !pairs.allSatisfy({ $0.track == 1 }) {
            let urls = numbered.map(\.0)
            groups.append(urls)
            left.removeAll { urls.contains($0) }
        }

        groups += (left + chaptered).map { [$0] }
        return groups
    }

    /// Puts the files that could not be read in a group of `groups`, in `left`, or in a group of
    /// their own, by the rule of `books`.
    private static func place(_ lost: Set<URL>, among files: [URL], groups: inout [[URL]], left: inout [URL]) {
        let index = Dictionary(files.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        var home: [URL: Int] = [:]
        for (i, group) in groups.enumerated() { for url in group { home[url] = i } }
        let isLeft = Set(left)
        /// The places in `files` of those that were read, by the pattern of their names.
        var read: [String: [Int]] = [:]
        for (i, url) in files.enumerated() where !lost.contains(url) {
            if let s = skeleton(url.lastPathComponent) { read[s, default: []].append(i) }
        }
        var changed: Set<Int> = []
        for url in files where lost.contains(url) {
            let at = index[url]!
            let near = skeleton(url.lastPathComponent).flatMap { read[$0] }?.min { abs($0 - at) < abs($1 - at) }
            guard let near = near.map({ files[$0] }), !isLeft.contains(near) else {
                left.append(url) // with others of its pattern, if any
                continue
            }
            // A file that is a whole book says nothing of the next one: the names may be a series.
            if let group = home[near], groups[group].count > 1 {
                groups[group].append(url)
                changed.insert(group)
            } else {
                groups.append([url])
            }
        }
        for i in changed { groups[i].sort { index[$0]! < index[$1]! } }
        left.sort { index[$0]! < index[$1]! }
    }

    private struct Pair: Hashable {
        let disc: Int?
        let track: Int
    }

    /// The name with any copy suffix and the extension removed, digit runs as "#", lowercased.
    /// Nil when the name has no digits.
    static func skeleton(_ name: String) -> String? {
        var stem = (name as NSString).deletingPathExtension
        if let r = stem.range(of: #"( \(\d+\)| copy( \d+)?)$"#, options: [.regularExpression, .caseInsensitive]) {
            stem.removeSubrange(r)
        }
        let s = stem.replacingOccurrences(of: #"\d+"#, with: "#", options: .regularExpression).lowercased()
        return s.contains("#") ? s : nil
    }

    /// True for an MP4 file with a QuickTime or Nero chapter list.
    /// Throws only when the file cannot be read now; one whose bytes make no sense has no list.
    static func hasChapters(_ url: URL) throws -> Bool {
        guard url.pathExtension.lowercased() != "mp3" else { return false }
        let f = try ByteReader(url)
        guard let audio = try ifWellFormed({ try MP4Audio(url, in: f) }) else { return false }
        let quickTime = try ifWellFormed { try ChapterList.quickTime(f, audio) }
        let nero = try ifWellFormed { try ChapterList.nero(f, audio) }
        return !(quickTime ?? []).isEmpty || !(nero ?? []).isEmpty
    }
}
