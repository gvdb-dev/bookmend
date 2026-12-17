import Foundation
import Testing
@testable import BookMend
import BookMendFixtures

private func makeFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("bookmend-bookparts-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// An MP3 at `path` under `folder`, its folders made, with an album or track number when given.
@discardableResult
private func mp3(_ folder: URL, _ path: String, frames: Int, album: String? = nil, track: String? = nil,
                 disc: String? = nil) throws -> URL {
    let url = folder.appendingPathComponent(path)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Fixtures.makeMP3(frames: frames).write(to: url)
    if let album { try Fixtures.setID3Album(url, album) }
    if track != nil || disc != nil { try Fixtures.setID3Numbers(url, track: track, disc: disc) }
    return url
}

/// CD1/{a,b}.mp3 and CD2/{c,d}.mp3, a book in disc folders.
private func discBook(in dir: URL) throws {
    try mp3(dir, "CD1/a.mp3", frames: 11)
    try mp3(dir, "CD1/b.mp3", frames: 12)
    try mp3(dir, "CD2/c.mp3", frames: 13)
    try mp3(dir, "CD2/d.mp3", frames: 14)
}

private struct Injected: Error {}

/// Every file under the folder by its path relative to it, hidden files included, with its bytes.
private func contents(_ folder: URL) throws -> [String: Data] {
    var out: [String: Data] = [:]
    let base = folder.standardizedFileURL.path + "/"
    for case let url as URL in FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey])! {
        guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
        out[String(url.standardizedFileURL.path.dropFirst(base.count))] = try Data(contentsOf: url)
    }
    return out
}

private func book(in folder: URL, album: String) throws -> Book {
    try #require(Library.books(at: folder).books.first { $0.files.first.flatMap(Album.read) == album })
}

@Test func strayFileIsNotRenamed() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "Emma 1.mp3", frames: 11, album: "Emma")
    try mp3(dir, "Emma 2.mp3", frames: 12, album: "Emma")
    try mp3(dir, "Emma 10.mp3", frames: 13, album: "Emma")
    let notes = dir.appendingPathComponent("Notes.m4b")
    try Fixtures.makeAAC(at: notes, seconds: 1)
    try Fixtures.setMP4Album(notes, "Other")
    let notesBytes = try Data(contentsOf: notes)

    let parts = try book(in: dir, album: "Emma")
    #expect(parts.files.count == 3)
    let out = try Mender.mendParts(of: parts, order: .names, dryRun: false)
    #expect(out.renames.map(\.to) == ["1 - Emma 1.mp3", "2 - Emma 2.mp3", "3 - Emma 10.mp3"])
    #expect(try Data(contentsOf: notes) == notesBytes)
    #expect(try contents(dir).keys.filter { !$0.hasPrefix(".") }.sorted()
        == ["1 - Emma 1.mp3", "2 - Emma 2.mp3", "3 - Emma 10.mp3", "Notes.m4b"])
    #expect(out.undoFile == Mender.newPartsJournal(for: parts))
}

@Test func discBookRenamesInsideDiscFolders() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "CD1/a.mp3", frames: 11)
    try mp3(dir, "CD1/b.mp3", frames: 12)
    try mp3(dir, "CD2/c.mp3", frames: 13)
    try mp3(dir, "CD2/d.mp3", frames: 14)
    let discs = try #require(Library.books(at: dir).books.first)
    #expect(discs.relativePaths == ["CD1/a.mp3", "CD1/b.mp3", "CD2/c.mp3", "CD2/d.mp3"])

    let planned = try Mender.mendParts(of: discs, order: .names, dryRun: true)
    #expect(planned.renames.map(\.to) == ["CD1/1 - a.mp3", "CD1/2 - b.mp3", "CD2/3 - c.mp3", "CD2/4 - d.mp3"])
    let out = try Mender.mendParts(of: discs, order: .names, dryRun: false)
    #expect(out.renames.map(\.from) == ["CD1/a.mp3", "CD1/b.mp3", "CD2/c.mp3", "CD2/d.mp3"])
    #expect(out.renames.map(\.to) == ["CD1/1 - a.mp3", "CD1/2 - b.mp3", "CD2/3 - c.mp3", "CD2/4 - d.mp3"])
    #expect(out.undoFile?.deletingLastPathComponent().standardizedFileURL == dir.standardizedFileURL)
    #expect(try contents(dir).keys.filter { !$0.hasPrefix(".") }.sorted()
        == ["CD1/1 - a.mp3", "CD1/2 - b.mp3", "CD2/3 - c.mp3", "CD2/4 - d.mp3"])
}

@Test func discBookPutsBackExactly() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "CD1/a.mp3", frames: 11)
    try mp3(dir, "CD1/b.mp3", frames: 12)
    try mp3(dir, "CD2/c.mp3", frames: 13)
    try mp3(dir, "CD2/d.mp3", frames: 14)
    let before = try contents(dir)
    let discs = try #require(Library.books(at: dir).books.first)
    _ = try Mender.mendParts(of: discs, order: .names, dryRun: false)

    let mended = try #require(Library.books(at: dir).books.first)
    #expect(Mender.existingPartsJournal(for: mended) != nil)
    #expect(throws: PartsError.undoFirst) { try Mender.mendParts(of: mended, order: .names, dryRun: true) }
    let notes = try Mender.unmendParts(of: mended)
    #expect(notes.isEmpty)
    #expect(try contents(dir) == before)
    #expect(Mender.partsJournals(in: dir).isEmpty)
}

@Test func twoBooksShareAFolder() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    for (i, n) in [1, 2, 10].enumerated() {
        try mp3(dir, "Emma \(n).mp3", frames: 11 + i, album: "Emma")
        try mp3(dir, "Persuasion \(n).mp3", frames: 21 + i, album: "Persuasion")
    }
    let before = try contents(dir)
    _ = try Mender.mendParts(of: try book(in: dir, album: "Emma"), order: .names, dryRun: false)
    _ = try Mender.mendParts(of: try book(in: dir, album: "Persuasion"), order: .names, dryRun: false)
    #expect(Mender.partsJournals(in: dir).count == 2)
    let mended = try contents(dir)

    _ = try Mender.unmendParts(of: try book(in: dir, album: "Emma"))
    let now = try contents(dir)
    #expect(Mender.partsJournals(in: dir).count == 1)
    for (path, data) in now where !path.hasPrefix(".") {
        #expect(path.hasPrefix("Emma") ? before[path] == data : mended[path] == data, "\(path)")
    }
    #expect(now.keys.filter { !$0.hasPrefix(".") }.sorted()
        == ["1 - Persuasion 1.mp3", "2 - Persuasion 2.mp3", "3 - Persuasion 10.mp3", "Emma 1.mp3", "Emma 10.mp3", "Emma 2.mp3"])

    _ = try Mender.unmendParts(of: try book(in: dir, album: "Persuasion"))
    #expect(try contents(dir) == before)
}

@Test func journalsInFolderIncludeOld() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "1 - a.mp3", frames: 11)
    let old = dir.appendingPathComponent(".bookmend-parts-undo.json")
    try Data(#"{"version": 2, "tempID": "abc123", "phase": "toFinal", "renames": [{"from": "a.mp3", "temp": "a (bookmend abc123).mp3", "to": "1 - a.mp3"}], "trashed": []}"#.utf8)
        .write(to: old)
    let new = dir.appendingPathComponent(".bookmend-parts-undo.0123456789ab.json")
    try JSONEncoder().encode(PartsUndoFile(tempID: "def456", phase: .planned, renames: [], trashed: [])).write(to: new)
    try Data("x".utf8).write(to: dir.appendingPathComponent(".bookmend-parts-undo.notes.txt"))

    #expect(Mender.partsJournals(in: dir).map(\.lastPathComponent).sorted() == [old, new].map(\.lastPathComponent).sorted())
    // A version 2 journal still puts its part back.
    #expect(try Mender.unmendParts(journal: old).isEmpty)
    #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("a.mp3").path))
    #expect(Mender.partsJournals(in: dir) == [new])
    // A version 3 journal from before the book's files were recorded still reads.
    let earlier = dir.appendingPathComponent(".bookmend-parts-undo.ba9876543210.json")
    try Data(#"{"version": 3, "tempID": "abc123", "phase": "planned", "renames": [], "trashed": []}"#.utf8).write(to: earlier)
    #expect(try Mender.readJournal(earlier).book == nil)
}

@Test func discFolderGivesTheDisc() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "CD1/01.mp3", frames: 11, track: "1")
    try mp3(dir, "CD1/02.mp3", frames: 12, track: "2")
    try mp3(dir, "CD2/01.mp3", frames: 13, track: "1")
    try mp3(dir, "CD2/02.mp3", frames: 14, track: "2")
    let discs = try #require(Library.books(at: dir).books.first)
    #expect(discs.files.count == 4)
    let found = try Parts.findings(for: discs)
    #expect(!found.contains { $0.fault == .partsOrder }, "\(found)")
    #expect(found.isEmpty, "\(found)")
    // Track order keeps each part on its own disc.
    let planned = try Mender.mendParts(of: discs, order: .tracks, dryRun: true)
    #expect(planned.renames.map(\.to) == ["CD1/1 - 01.mp3", "CD1/2 - 02.mp3", "CD2/3 - 01.mp3", "CD2/4 - 02.mp3"])
}

@Test func reencodeOnlyTheBooksParts() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    for name in ["01.m4a", "02.m4a"] {
        let url = dir.appendingPathComponent(name)
        try Fixtures.makeAAC(at: url, seconds: 2)
        try Fixtures.setMP4Album(url, "Emma")
    }
    let stray = dir.appendingPathComponent("Stray.m4a")
    try Fixtures.makeAAC(at: stray, seconds: 1, sampleRate: 22050, channels: 1)
    try Fixtures.setMP4Album(stray, "Other")
    let before = try contents(dir)

    let parts = try book(in: dir, album: "Emma")
    #expect(parts.files.count == 2)
    let outcome = try Mender.reencodeParts(of: parts)
    #expect(outcome.reencoded.isEmpty && outcome.refused.isEmpty)
    #expect(try contents(dir) == before)
}

// MARK: Journals of interrupted and failed mends

@Test(arguments: [PartsStage.afterPhase1, .beforeFinal(1)])
func interruptedDiscBookMendIsFoundAndPutBack(stage: PartsStage) throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try discBook(in: dir)
    let before = try contents(dir)
    let discs = try #require(Library.books(at: dir).books.first)
    #expect(throws: PartsInterrupted.self) {
        try Mender.mendParts(of: discs, order: .names, dryRun: false, journal: Mender.newPartsJournal(for: discs)) {
            if $0 == stage { throw PartsInterrupted() }
        }
    }
    let relisted = try #require(Library.books(at: dir).books.first)
    #expect(relisted.files.count == 4)
    #expect(Mender.existingPartsJournal(for: relisted) != nil)
    #expect(throws: PartsError.undoFirst) { try Mender.mendParts(of: relisted, order: .names, dryRun: false) }
    #expect(try Parts.findings(for: relisted)
        == [Finding(fault: .notHandled, detail: "a mend of this book did not finish; run unmend", spans: [])])
    try Mender.unmendParts(of: relisted)
    #expect(try contents(dir) == before)
}

@Test func failedDiscBookMendRollsBackAcrossFolders() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try discBook(in: dir)
    let before = try contents(dir)
    let discs = try #require(Library.books(at: dir).books.first)
    #expect(throws: PartsError.self) {
        try Mender.mendParts(of: discs, order: .names, dryRun: false, journal: Mender.newPartsJournal(for: discs)) {
            if $0 == .beforeFinal(2) { throw Injected() }
        }
    }
    #expect(try contents(dir) == before)
    #expect(Mender.partsJournals(in: dir).isEmpty)
}

@Test func journalThatLeavesItsFolderIsRefused() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try discBook(in: dir)
    let before = try contents(dir)
    let outside = PartsUndoFile(tempID: "abc123", phase: .toFinal,
                                renames: [.init(from: "../x.mp3", temp: "../x (bookmend abc123).mp3", to: "CD1/a.mp3")], trashed: [])
    let across = PartsUndoFile(tempID: "abc123", phase: .toFinal,
                               renames: [.init(from: "CD2/a.mp3", temp: "CD2/a (bookmend abc123).mp3", to: "CD1/a.mp3")], trashed: [])
    let refused = PartsError.failed("The undo file names a file outside its folder, so nothing was changed.")
    for record in [outside, across] {
        let journal = dir.appendingPathComponent(".bookmend-parts-undo.0123456789ab.json")
        try JSONEncoder().encode(record).write(to: journal)
        #expect(throws: refused) { try Mender.readJournal(journal) }
        #expect(throws: refused) { try Mender.unmendParts(journal: journal) }
        try FileManager.default.removeItem(at: journal)
        #expect(try contents(dir) == before)
    }
}

@Test func trackOrderAcrossDiscFoldersIsRefused() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    // CD1/a.mp3 says disc 3, so by track it comes after the parts of CD2.
    try mp3(dir, "CD1/a.mp3", frames: 11, track: "1", disc: "3")
    try mp3(dir, "CD1/b.mp3", frames: 12, track: "2")
    try mp3(dir, "CD2/c.mp3", frames: 13, track: "1")
    try mp3(dir, "CD2/d.mp3", frames: 14, track: "2")
    let before = try contents(dir)
    let discs = try #require(Library.books(at: dir).books.first)
    let refused = PartsError.failed("Nothing was changed: \"CD1/a.mp3\" comes after \"CD2/d.mp3\" in this order, "
        + "and a mend does not move parts between folders. Use name order instead.")
    #expect(throws: refused) { try Mender.mendParts(of: discs, order: .tracks, dryRun: true) }
    #expect(throws: refused) { try Mender.mendParts(of: discs, order: .tracks, dryRun: false) }
    #expect(try contents(dir) == before)
    #expect(Mender.partsJournals(in: dir).isEmpty)
}

// MARK: Books that are not as the walk makes them

@Test func bookWithAFileThatIsNotAPartIsRefused() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let a = try mp3(dir, "a.mp3", frames: 11)
    let b = try mp3(dir, "b.mp3", frames: 12)
    let hidden = try mp3(dir, ".hidden.mp3", frames: 13)
    let original = try mp3(dir, "c.before-bookmend.mp3", frames: 14)
    let text = dir.appendingPathComponent("notes.txt")
    try Data("x".utf8).write(to: text)
    let link = dir.appendingPathComponent("link.mp3")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: a)
    let before = try contents(dir)
    for extra in [hidden, original, text, link] {
        let book = Book(root: dir, files: [a, b, extra])
        #expect(throws: PartsError.self) { try Parts.findings(for: book) }
        #expect(throws: PartsError.self) { try Mender.mendParts(of: book, order: .names, dryRun: false) }
        #expect(throws: PartsError.self) { try Mender.reencodeParts(of: book) }
        #expect(try contents(dir) == before)
        #expect(FileManager.default.fileExists(atPath: link.path))
    }
    #expect(Mender.partsJournals(in: dir).isEmpty)
}

@Test func bookListingAFileTwiceIsRefused() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let a = try mp3(dir, "a.mp3", frames: 11)
    let b = try mp3(dir, "b.mp3", frames: 12)
    let before = try contents(dir)
    let again = dir.appendingPathComponent("./a.mp3")
    let book = Book(root: dir, files: [a, b, again])
    let refused = PartsError.failed("Nothing was changed: a.mp3 is listed twice in the book.")
    #expect(throws: refused) { try Parts.findings(for: book) }
    #expect(throws: refused) { try Mender.mendParts(of: book, order: .names, dryRun: false) }
    #expect(throws: refused) { try Mender.reencodeParts(of: book) }
    #expect(try contents(dir) == before)
    #expect(Mender.partsJournals(in: dir).isEmpty)
}

@Test func aMendThatOnlyTrashesACopyCanBePutBackByBook() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "1 - a.mp3", frames: 11, album: "Emma")
    try mp3(dir, "2 - b.mp3", frames: 12, album: "Emma")
    try mp3(dir, "2 - b copy.mp3", frames: 12, album: "Emma")
    let before = try contents(dir)
    let parts = try book(in: dir, album: "Emma")
    #expect(parts.files.count == 3)

    let out = try Mender.mendParts(of: parts, order: .names, dryRun: false)
    #expect(out.renames.isEmpty && out.trashed == ["2 - b copy.mp3"])
    let mended = try book(in: dir, album: "Emma")
    #expect(mended.relativePaths == ["1 - a.mp3", "2 - b.mp3"])
    #expect(Mender.existingPartsJournal(for: mended) == out.undoFile)
    #expect(throws: PartsError.undoFirst) { try Mender.mendParts(of: mended, order: .names, dryRun: false) }
    #expect(try Mender.unmendParts(of: mended).isEmpty)
    #expect(try contents(dir) == before)
}

@Test func partsOutcomeIsSendable() {
    func sendable<T: Sendable>(_ value: T) -> T { value }
    #expect(sendable(PartsOutcome()).renames.isEmpty)
}
