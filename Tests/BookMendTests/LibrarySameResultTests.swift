import Foundation
import Testing
@testable import BookMend
import BookMendFixtures

/// The walk as it was before the walk was made faster (0.2.1), kept here to prove the faster
/// walk finds the same books, in the same order, with the same titles, problems and bytes.
enum LibraryBefore {
    static func books(at url: URL) -> LibraryWalk {
        var walker = Walker()
        var isDirectory: ObjCBool = false
        if !FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            walker.problems.append((url.path, "no such file or folder"))
        } else if isDirectory.boolValue {
            walker.walk(url)
        } else if Library.isAudio(url.lastPathComponent) {
            walker.books.append(Book(root: url, files: [url]))
        } else {
            walker.problems.append((url.path, "not an .m4b, .m4a or .mp3 file"))
        }
        let books = walker.books.sorted { Library.pathLess($0.files[0], $1.files[0]) }
        let bytes = books.reduce(0) { total, book in
            book.files.reduce(total) { $0 + ((try? FileIdentity($1).size) ?? 0) }
        }
        return LibraryWalk(books: books, problems: walker.problems, bytes: bytes)
    }

    struct Entries {
        var files: [URL] = []
        var folders: [URL] = []

        init(_ folder: URL) throws {
            let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]
            let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { !$0.hasPrefix(".") }
            for name in names.sorted(by: Parts.naturalLess) {
                let url = folder.appendingPathComponent(name)
                let values = try? url.resourceValues(forKeys: keys)
                if values?.isSymbolicLink == true { continue }
                if values?.isDirectory == true {
                    folders.append(url)
                } else if values?.isRegularFile == true, Library.isAudio(url.lastPathComponent) {
                    files.append(url)
                }
            }
        }
    }

    struct Walker {
        var books: [Book] = []
        var problems: [(path: String, reason: String)] = []
        var seen: Set<String> = []

        mutating func walk(_ folder: URL) {
            guard seen.insert(folder.standardizedFileURL.resolvingSymlinksInPath().path).inserted else { return }
            let entries: Entries
            do { entries = try Entries(folder) } catch {
                problems.append((folder.path, Mender.reason(error)))
                return
            }
            var subfolders = entries.folders
            let discs = LibraryBefore.discs(in: entries.folders)
            if discs.count >= 2 {
                books.append(Book(root: folder, files: discs.flatMap(\.files)))
                let taken = Set(discs.map(\.folder))
                subfolders.removeAll { taken.contains($0) }
            }
            for group in LibraryBefore.groups(entries.files) {
                books.append(Book(root: group.count == 1 ? group[0] : folder, files: group))
            }
            for sub in subfolders { walk(sub) }
        }
    }

    static func discs(in folders: [URL]) -> [Grouping.Disc] {
        var out: [Grouping.Disc] = []
        for folder in folders {
            guard let number = Grouping.discNumber(folder.lastPathComponent),
                  let entries = try? Entries(folder), !entries.files.isEmpty, entries.folders.isEmpty else { continue }
            out.append(Grouping.Disc(folder: folder, number: number, files: entries.files))
        }
        return out.sorted {
            $0.number != $1.number ? $0.number < $1.number
                : Parts.naturalLess($0.folder.lastPathComponent, $1.folder.lastPathComponent)
        }
    }

    struct Pair: Hashable { let disc: Int?; let track: Int }

    static func groups(_ files: [URL]) -> [[URL]] {
        let chaptered = Set(files.filter { (try? Grouping.hasChapters($0)) ?? false })
        var groups: [[URL]] = []
        var left: [URL] = []
        var byAlbum: [String: [URL]] = [:]
        var albumKeys: [String] = []
        for url in files where !chaptered.contains(url) {
            guard let album = Album.read(url) else { left.append(url); continue }
            let key = album.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
            if byAlbum[key] == nil { albumKeys.append(key) }
            byAlbum[key, default: []].append(url)
        }
        groups += albumKeys.map { byAlbum[$0]! }
        var bySkeleton: [String: [URL]] = [:]
        for url in left {
            if let s = Grouping.skeleton(url.lastPathComponent) { bySkeleton[s, default: []].append(url) }
        }
        var joined: Set<URL> = []
        for (_, same) in bySkeleton where same.count >= 2 {
            groups.append(same)
            joined.formUnion(same)
        }
        left.removeAll { joined.contains($0) }
        let numbered = left.map { ($0, TrackNumbers.read($0)) }.filter { $0.1.track != nil }
        let pairs = numbered.map { Pair(disc: $0.1.disc, track: $0.1.track!) }
        if numbered.count >= 2, Set(pairs).count == pairs.count, !pairs.allSatisfy({ $0.track == 1 }) {
            let urls = numbered.map(\.0)
            groups.append(urls)
            left.removeAll { urls.contains($0) }
        }
        groups += (left + chaptered).map { [$0] }
        return groups
    }
}

/// Everything a walk says, as text, so two walks compare exactly (URLs by absolute string).
private func described(_ walk: LibraryWalk) -> [String] {
    walk.books.map { book in
        "book root=\(book.root.absoluteString) title=\(book.title) files=\(book.files.map(\.absoluteString))"
    } + walk.problems.map { "problem \($0.path): \($0.reason)" } + ["bytes \(walk.bytes)"]
}

private func m4b(_ url: URL, album: String? = nil, track: Int? = nil, chapters: Bool = false, seed: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: seed, to: url)
    if let track { try Fixtures.setMP4TrackNumbers(url, track: track) }
    if let album { try Fixtures.setMP4Album(url, album) }
    if chapters { try Fixtures.addNeroChapters(url, [(0, "One"), (1, "Two")]) }
}

private func mp3(_ url: URL, track: String? = nil, album: String? = nil) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Fixtures.makeMP3(frames: 40).write(to: url)
    if let track { try Fixtures.setID3Numbers(url, track: track) }
    if let album { try Fixtures.setID3Album(url, album) }
}

/// A library with every grouping rule, disc folders taken and not, hidden and kept files, links,
/// odd names (both Unicode forms, %, #, colons), an empty file and an unreadable folder.
private func mixedLibrary() throws -> URL {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent("bookmend-same-\(UUID().uuidString)")
    let root = base.appendingPathComponent("Library")
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    let seed = base.appendingPathComponent("seed.m4b")
    try Fixtures.makeAAC(at: seed, seconds: 2, channels: 1)

    try m4b(root.appendingPathComponent("Top.m4b"), album: "Top", seed: seed)
    try m4b(root.appendingPathComponent("Untagged Top.M4B"), seed: seed)
    try m4b(root.appendingPathComponent("Authors/Austen/Emma.m4b"), album: "Emma", seed: seed)
    try m4b(root.appendingPathComponent("Authors/Austen/Persuasion.m4a"), album: " Persuasion ", seed: seed)
    try m4b(root.appendingPathComponent("Authors/Thoreau/Walden/Walden.m4b"), seed: seed)
    for n in 1...3 { try m4b(root.appendingPathComponent("Series/Book \(n).m4b"), chapters: true, seed: seed) }
    for n in 1...3 { try m4b(root.appendingPathComponent("Series Tracks/Book \(n).m4b"), track: n, chapters: true, seed: seed) }
    try m4b(root.appendingPathComponent("Albums/x.m4a"), album: "Emma", seed: seed)
    try m4b(root.appendingPathComponent("Albums/y.m4a"), album: "EMMA", seed: seed)
    try m4b(root.appendingPathComponent("Albums/z.m4a"), album: "Other", seed: seed)
    try m4b(root.appendingPathComponent("Albums/w.m4a"), album: "Emma", chapters: true, seed: seed)
    for n in [3, 1, 2, 10] { try mp3(root.appendingPathComponent("Parts/Part 0\(n).mp3")) }
    try mp3(root.appendingPathComponent("Parts/Notes.mp3"), album: "Notes")
    try mp3(root.appendingPathComponent("Tracks/Intro.mp3"), track: "1")
    try mp3(root.appendingPathComponent("Tracks/The Road.mp3"), track: "2")
    try mp3(root.appendingPathComponent("Tracks/Stray.mp3"))
    try mp3(root.appendingPathComponent("Track One/Emma.mp3"), track: "1/1")
    try mp3(root.appendingPathComponent("Track One/Walden.mp3"), track: "1/1")
    for disc in ["CD2", "CD1", "cd 10"] {
        for name in ["02.mp3", "01.mp3"] { try mp3(root.appendingPathComponent("Dracula/\(disc)/\(name)")) }
    }
    try mp3(root.appendingPathComponent("One Disc/Disc 1/a.mp3"))
    try mp3(root.appendingPathComponent("One Disc/Disc 1/b.mp3"))
    try mp3(root.appendingPathComponent("Deep Discs/Part 1/a.mp3"))
    try mp3(root.appendingPathComponent("Deep Discs/Part 2/a.mp3"))
    try mp3(root.appendingPathComponent("Deep Discs/Part 2/Extra/b.mp3"))
    try mp3(root.appendingPathComponent("Deep Discs/Part 3/a.mp3"))
    try mp3(root.appendingPathComponent("Empty Discs/CD1/a.mp3"))
    try fm.createDirectory(at: root.appendingPathComponent("Empty Discs/CD2"), withIntermediateDirectories: true)
    try m4b(root.appendingPathComponent("Names/Caf\u{E9}.m4b"), seed: seed)
    try m4b(root.appendingPathComponent("Names/Cafe\u{301} 2.m4b"), seed: seed)
    try m4b(root.appendingPathComponent("Names/100% #1: a?b.m4b"), seed: seed)
    try m4b(root.appendingPathComponent("Caf\u{E9} Folder/Book.m4b"), seed: seed)
    try m4b(root.appendingPathComponent("Cafe\u{301} Folder 2/Book.m4b"), seed: seed)
    try m4b(root.appendingPathComponent(".hidden.m4b"), album: "Hidden", seed: seed)
    try m4b(root.appendingPathComponent("x.before-bookmend.m4b"), album: "Kept", seed: seed)
    try m4b(root.appendingPathComponent(".cache/In Hidden.m4b"), album: "Hidden folder", seed: seed)
    try "notes".write(to: root.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
    try fm.createDirectory(at: root.appendingPathComponent("Empty"), withIntermediateDirectories: true)
    fm.createFile(atPath: root.appendingPathComponent("Empty/zero.mp3").path, contents: Data())
    fm.createFile(atPath: root.appendingPathComponent("Empty/zero 2.mp3").path, contents: Data())
    try fm.createSymbolicLink(at: root.appendingPathComponent("Link to Top.m4b"), withDestinationURL: root.appendingPathComponent("Top.m4b"))
    try fm.createSymbolicLink(at: root.appendingPathComponent("Link to Authors"), withDestinationURL: root.appendingPathComponent("Authors"))
    try m4b(root.appendingPathComponent("Locked/B.m4b"), album: "B", seed: seed)
    try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: root.appendingPathComponent("Locked").path)
    return root
}

private func unlock(_ root: URL) {
    try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.appendingPathComponent("Locked").path)
    try? FileManager.default.removeItem(at: root.deletingLastPathComponent())
}

@Test func theWalkFindsWhatItFoundBefore() throws {
    let root = try mixedLibrary()
    defer { unlock(root) }
    let walk = Library.books(at: root)
    #expect(walk.completed)
    #expect(walk.books.count > 25)
    #expect(walk.problems.count == 1)
    #expect(described(walk) == described(LibraryBefore.books(at: root)))
    let reported = Library.books(at: root, progress: { _ in }, isCancelled: { false })
    #expect(reported.completed && described(reported) == described(walk))

    // Each folder on its own, each file on its own, a path given with a trailing slash or with
    // ".." in it, a missing path and a file that is not audio.
    var starts = [root, URL(fileURLWithPath: root.path + "/"), root.appendingPathComponent("Authors/../Dracula"),
                  root.appendingPathComponent("missing"), root.appendingPathComponent("notes.txt"),
                  root.appendingPathComponent("Link to Authors"), root.appendingPathComponent("Link to Top.m4b")]
    let fm = FileManager.default
    for name in try fm.contentsOfDirectory(atPath: root.path) where name != "Locked" {
        starts.append(root.appendingPathComponent(name))
        let sub = root.appendingPathComponent(name)
        var isDirectory: ObjCBool = false
        if fm.fileExists(atPath: sub.path, isDirectory: &isDirectory), isDirectory.boolValue {
            for inner in try fm.contentsOfDirectory(atPath: sub.path) { starts.append(sub.appendingPathComponent(inner)) }
        }
    }
    for start in starts {
        #expect(described(Library.books(at: start)) == described(LibraryBefore.books(at: start)), "\(start.path)")
    }
}

@Test func theScaleLibraryFindsWhatItFoundBefore() throws {
    // With a short file for the single books, so the old walk is quick enough to run.
    let lib = try ScaleLibrary.make(long: false)
    defer { lib.remove() }
    let walk = Library.books(at: lib.root)
    #expect(walk.books.count == ScaleLibrary.bookCount)
    #expect(described(walk) == described(LibraryBefore.books(at: lib.root)))
}
