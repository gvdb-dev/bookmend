import Foundation
import Testing
@testable import BookMend
import BookMendFixtures

private func makeFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("bookmend-library-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@discardableResult
private func m4b(_ folder: URL, _ name: String, album: String? = nil, track: Int? = nil, total: Int = 0,
                 chapters: Bool = false) throws -> URL {
    let url = folder.appendingPathComponent(name)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Fixtures.makeAAC(at: url, seconds: 2)
    if let track { try Fixtures.setMP4TrackNumbers(url, track: track, total: total) }
    if let album { try Fixtures.setMP4Album(url, album) }
    if chapters { try Fixtures.addNeroChapters(url, [(0, "One"), (1, "Two")]) }
    return url
}

@discardableResult
private func mp3(_ folder: URL, _ name: String, track: String? = nil) throws -> URL {
    let url = folder.appendingPathComponent(name)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Fixtures.makeMP3(frames: 40).write(to: url)
    if let track { try Fixtures.setID3Numbers(url, track: track) }
    return url
}

@Test func looseBooksWithTheirOwnAlbumsAreSingleBooks() throws {
    let folder = try makeFolder()
    for a in ["A", "B", "C"] { try m4b(folder, "\(a).m4b", album: a) }
    let walk = Library.books(at: folder)
    #expect(walk.books.count == 3)
    #expect(walk.books.allSatisfy { !$0.isParts })
    #expect(walk.books.map(\.title) == ["A", "B", "C"])
    #expect(walk.problems.isEmpty)
}

@Test func numberedSeriesWithChaptersIsNotJoined() throws {
    let folder = try makeFolder()
    try m4b(folder, "Book 1.m4b", chapters: true)
    try m4b(folder, "Book 2.m4b", chapters: true)
    let books = Library.books(at: folder).books
    #expect(books.count == 2)
    #expect(books.map(\.title) == ["Book 1", "Book 2"])
}

@Test func numberedSeriesWithChaptersAndTracksIsNotJoined() throws {
    let folder = try makeFolder()
    for n in 1...3 { try m4b(folder, "Book \(n).m4b", track: n, chapters: true) }
    let books = Library.books(at: folder).books
    #expect(books.count == 3)
    #expect(books.allSatisfy { !$0.isParts })
}

@Test func partsInOneFolderAreOneBook() throws {
    let folder = try makeFolder()
    for n in [3, 1, 2] { try mp3(folder, "Part 0\(n).mp3") }
    let books = Library.books(at: folder).books
    #expect(books.count == 1)
    #expect(books.first?.isParts == true)
    #expect(books.first?.files.map(\.lastPathComponent) == ["Part 01.mp3", "Part 02.mp3", "Part 03.mp3"])
    #expect(books.first?.root.lastPathComponent == folder.lastPathComponent)
    #expect(books.first?.title == folder.lastPathComponent)
}

@Test func sameAlbumIsOneBook() throws {
    let folder = try makeFolder()
    try m4b(folder, "x.m4a", album: "Emma")
    try m4b(folder, "y.m4a", album: "EMMA")
    let books = Library.books(at: folder).books
    #expect(books.count == 1)
    #expect(books.first?.title == "Emma")
    #expect(books.first?.relativePaths == ["x.m4a", "y.m4a"])
}

@Test func seriesAlbumWithChaptersIsNotJoined() throws {
    let folder = try makeFolder()
    try m4b(folder, "First.m4b", album: "The Series", chapters: true)
    try m4b(folder, "Second.m4b", album: "The Series", chapters: true)
    let books = Library.books(at: folder).books
    #expect(books.count == 2)
    #expect(books.allSatisfy { !$0.isParts })
}

@Test func trackNumbersMakeOneBook() throws {
    let folder = try makeFolder()
    try mp3(folder, "Intro.mp3", track: "1")
    try mp3(folder, "The Road.mp3", track: "2")
    let books = Library.books(at: folder).books
    #expect(books.count == 1)
    #expect(books.first?.isParts == true)
}

@Test func allTrackOneIsNotABook() throws {
    let folder = try makeFolder()
    try mp3(folder, "Emma.mp3", track: "1/1")
    try mp3(folder, "Walden.mp3", track: "1/1")
    let books = Library.books(at: folder).books
    #expect(books.count == 2)
    #expect(books.allSatisfy { !$0.isParts })
}

@Test func partsPlusStrayFile() throws {
    let folder = try makeFolder()
    for n in 1...3 { try m4b(folder, "Part \(n).m4b") }
    try m4b(folder, "Notes.m4b", album: "Other")
    let books = Library.books(at: folder).books
    #expect(books.count == 2)
    #expect(books.map(\.files.count).sorted() == [1, 3])
    #expect(books.first { !$0.isParts }?.title == "Other")
}

@Test func discFoldersAreOneBook() throws {
    let folder = try makeFolder()
    let dracula = folder.appendingPathComponent("Dracula")
    for disc in ["CD2", "CD1"] {
        for name in ["02.mp3", "01.mp3"] { try mp3(dracula.appendingPathComponent(disc), name) }
    }
    let books = Library.books(at: folder).books
    #expect(books.count == 1)
    #expect(books.first?.root.lastPathComponent == "Dracula")
    #expect(books.first?.title == "Dracula")
    #expect(books.first?.relativePaths == ["CD1/01.mp3", "CD1/02.mp3", "CD2/01.mp3", "CD2/02.mp3"])
}

@Test func discFoldersOrderByNumberNotName() throws {
    let folder = try makeFolder()
    try mp3(folder.appendingPathComponent("Disc 10"), "a.mp3")
    try mp3(folder.appendingPathComponent("Disc 2"), "a.mp3")
    // Name order alone would put "Disc 10" first.
    try mp3(folder.appendingPathComponent("Part 1"), "a.mp3")
    let books = Library.books(at: folder).books
    #expect(books.count == 1)
    #expect(books.first?.relativePaths == ["Part 1/a.mp3", "Disc 2/a.mp3", "Disc 10/a.mp3"])
}

@Test func walksSubfoldersAndSkipsHiddenAndKept() throws {
    let folder = try makeFolder()
    try m4b(folder, "Top.m4b", album: "Top")
    try m4b(folder.appendingPathComponent("Authors/Austen"), "Emma.m4b", album: "Emma")
    try m4b(folder.appendingPathComponent("Authors/Thoreau/Walden"), "Walden.m4b", album: "Walden")
    try m4b(folder, ".hidden.m4b", album: "Hidden")
    try m4b(folder, "x.before-bookmend.m4b", album: "Kept")
    try m4b(folder.appendingPathComponent(".cache"), "In Hidden.m4b", album: "Hidden folder")
    try "notes".write(to: folder.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
    let walk = Library.books(at: folder)
    #expect(walk.books.map(\.title) == ["Emma", "Walden", "Top"])
    #expect(walk.problems.isEmpty)
}

@Test func aFileIsOneBook() throws {
    let folder = try makeFolder()
    let url = try m4b(folder, "Emma.m4b")
    try m4b(folder, "Emma 2.m4b")
    let books = Library.books(at: url).books
    #expect(books.count == 1)
    #expect(books.first?.files == [url])
    #expect(books.first?.root == url)
    #expect(books.first?.relativePaths == ["Emma.m4b"])
    #expect(books.first?.title == "Emma")
}

@Test func bytesAddUp() throws {
    let folder = try makeFolder()
    let urls = [try m4b(folder, "A.m4b", album: "A"), try mp3(folder.appendingPathComponent("B"), "Part 1.mp3"),
                try mp3(folder.appendingPathComponent("B"), "Part 2.mp3")]
    let total = try urls.reduce(0) { $0 + (try $1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
    let walk = Library.books(at: folder)
    #expect(walk.books.count == 2)
    #expect(walk.bytes == total)
}

@Test func identityChangesWhenTheFileDoes() throws {
    let folder = try makeFolder()
    let url = try m4b(folder, "A.m4b")
    let book = Book(root: url, files: [url])
    let before = try book.identity()
    #expect(before == (try book.identity()))
    let handle = try FileHandle(forWritingTo: url)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data([0]))
    try handle.close()
    let after = try book.identity()
    #expect(after != before)
    #expect(after.first?.path == url.path)
}

@Test func unreadableFolderIsAProblem() throws {
    let folder = try makeFolder()
    try m4b(folder, "A.m4b", album: "A")
    let locked = folder.appendingPathComponent("Locked")
    try m4b(locked, "B.m4b", album: "B")
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
    let walk = Library.books(at: folder)
    #expect(walk.books.map(\.title) == ["A"])
    #expect(walk.problems.map(\.path) == [locked.path])
}

@Test func identitySurvivesAnISO8601RoundTrip() throws {
    let folder = try makeFolder()
    let url = try m4b(folder, "A.m4b")
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000.678)],
                                          ofItemAtPath: url.path)
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let stored = try decoder.decode([FileIdentity].self, from: try encoder.encode(try Book(root: url, files: [url]).identity()))
    #expect(stored == (try Book(root: url, files: [url]).identity()))
}

@Test func aRetaggedBookIsTheSameBook() throws {
    let folder = try makeFolder()
    let url = try m4b(folder, "A.m4b")
    let before = Book(root: url, files: [url])
    try Fixtures.setMP4Album(url, "Emma")
    let after = Book(root: url, files: [url])
    #expect(before.title != after.title)
    #expect(before == after)
    #expect(Set([before, after]).count == 1)
    #expect(before != Book(root: folder, files: [url]))
}

// MARK: Progress and stopping

private func progressLibrary() throws -> URL {
    let folder = try makeFolder()
    try m4b(folder, "Top.m4b", album: "Top")
    try m4b(folder.appendingPathComponent("Authors/Austen"), "Emma.m4b", album: "Emma")
    try m4b(folder.appendingPathComponent("Authors/Austen"), "Persuasion.m4b", album: "Persuasion")
    for n in 1...3 { try mp3(folder.appendingPathComponent("Parts"), "Part 0\(n).mp3") }
    for disc in ["CD1", "CD2"] { try mp3(folder.appendingPathComponent("Dracula/\(disc)"), "01.mp3") }
    return folder
}

@Test func progressCountsFoldersFilesAndBooks() throws {
    let folder = try progressLibrary()
    var seen: [LibraryProgress] = []
    let walk = Library.books(at: folder, progress: { seen.append($0) })
    #expect(walk.completed)
    #expect(walk.books == Library.books(at: folder).books)
    // The folder, Authors, Austen, Parts, Dracula, CD1, CD2.
    #expect(seen.last == LibraryProgress(folders: 7, files: 8, books: 5))
    for (a, b) in zip(seen, seen.dropFirst()) {
        #expect(a.folders <= b.folders && a.files <= b.files && a.books <= b.books)
    }
}

@Test func stoppingAtOnceFindsNothing() throws {
    let folder = try progressLibrary()
    var calls = 0
    let walk = Library.books(at: folder, progress: { _ in calls += 1 }, isCancelled: { true })
    #expect(!walk.completed)
    #expect(walk.books.isEmpty)
    #expect(walk.problems.isEmpty)
    #expect(walk.bytes == 0)
    #expect(calls == 0)
    let file = folder.appendingPathComponent("Top.m4b")
    let one = Library.books(at: file, progress: { _ in }, isCancelled: { true })
    #expect(!one.completed && one.books.isEmpty)
}

@Test func stoppingPartWayKeepsOnlyWholeBooks() throws {
    let folder = try progressLibrary()
    let all = Library.books(at: folder)
    var stoppedSomewhere = false
    for limit in 0...40 {
        var asked = 0
        let walk = Library.books(at: folder, progress: { _ in }, isCancelled: { asked += 1; return asked > limit })
        if walk.completed {
            #expect(walk.books == all.books && walk.books.map(\.title) == all.books.map(\.title))
            #expect(walk.bytes == all.bytes)
            continue
        }
        stoppedSomewhere = true
        // Every book found is one the whole walk finds, with all its files, in the same order.
        let sameTitles = walk.books.allSatisfy { book in all.books.contains { $0 == book && $0.title == book.title } }
        #expect(sameTitles, "stopped after \(limit)")
        #expect(walk.books == all.books.filter { walk.books.contains($0) })
        let bytes = try walk.books.flatMap(\.files).reduce(0) { $0 + (try FileIdentity($1).size) }
        #expect(walk.bytes == bytes)
    }
    #expect(stoppedSomewhere)
}

@Test func stoppingWhileReadingTagsDropsTheFolder() throws {
    let folder = try makeFolder()
    for a in ["A", "B", "C", "D"] { try m4b(folder, "\(a).m4b", album: a) }
    var asked = 0
    // Asked once for the folder, then before each file's tags are read.
    let walk = Library.books(at: folder, progress: { _ in }, isCancelled: { asked += 1; return asked > 3 })
    #expect(!walk.completed)
    #expect(walk.books.isEmpty)
}

@Test func aSizeTheListingDoesNotGiveIsReadFromTheFile() throws {
    let folder = try makeFolder()
    let url = try m4b(folder, "A.m4b", album: "A")
    var entries = try FolderEntries(folder)
    #expect(entries.sizes[url] == (try FileIdentity(url).size))
    // A file system that reports no size: nothing is stored, so the walk reads the file, as 0.2.1 did.
    entries.record(size: nil, of: url)
    #expect(entries.sizes[url] == nil)
    let book = Book(root: url, files: [url])
    #expect(Library.bytes(of: [book], listed: entries.sizes) == (try FileIdentity(url).size))
    #expect(Library.bytes(of: [book], listed: [url: 7]) == 7)
}
