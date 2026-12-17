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
private func mp3(_ folder: URL, _ path: String, frames: Int, album: String? = nil, track: String? = nil) throws -> URL {
    let url = folder.appendingPathComponent(path)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Fixtures.makeMP3(frames: frames).write(to: url)
    if let album { try Fixtures.setID3Album(url, album) }
    if let track { try Fixtures.setID3Numbers(url, track: track) }
    return url
}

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
