import Foundation
import Testing
@testable import BookMend
import BookMendFixtures

private func makeFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("bookmend-parts-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// An M4A of `seconds` of tone named `name`, with track and disc numbers when given.
@discardableResult
private func m4a(_ folder: URL, _ name: String, seconds: Double, track: Int? = nil, total: Int = 0, disc: Int? = nil,
                 sampleRate: Double = 44100, channels: Int = 2) throws -> URL {
    let url = folder.appendingPathComponent(name)
    try Fixtures.makeAAC(at: url, seconds: seconds, sampleRate: sampleRate, channels: channels)
    if let track { try Fixtures.setMP4TrackNumbers(url, track: track, total: total, disc: disc) }
    return url
}

@discardableResult
private func mp3(_ folder: URL, _ name: String, frames: Int, track: String? = nil, disc: String? = nil, version: Int = 4) throws -> URL {
    let url = folder.appendingPathComponent(name)
    try Fixtures.makeMP3(frames: frames).write(to: url)
    if track != nil || disc != nil { try Fixtures.setID3Numbers(url, track: track, disc: disc, version: version) }
    return url
}

private func names(_ folder: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { !$0.hasPrefix(".") }.sorted()
}

private func removeFromTrash(_ urls: [URL]) {
    for u in urls { try? FileManager.default.removeItem(at: u) }
}

// MARK: Track numbers

@Test func readsMP4TrackAndDisc() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = try m4a(dir, "a.m4a", seconds: 0.5, track: 3, total: 12, disc: 2)
    #expect(TrackNumbers.read(url) == TrackNumber(track: 3, total: 12, disc: 2))
    let plain = try m4a(dir, "b.m4a", seconds: 0.6)
    #expect(TrackNumbers.read(plain) == TrackNumber(track: nil, total: nil, disc: nil))
}

@Test func readsID3TrackAndDiscInBothVersions() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    for version in [3, 4] {
        let url = try mp3(dir, "v\(version).mp3", frames: 20, track: "3/12", disc: "1/2", version: version)
        #expect(TrackNumbers.read(url) == TrackNumber(track: 3, total: 12, disc: 1))
    }
    let bare = try mp3(dir, "bare.mp3", frames: 20, track: "7")
    #expect(TrackNumbers.read(bare) == TrackNumber(track: 7, total: nil, disc: nil))
    let none = try mp3(dir, "none.mp3", frames: 20)
    #expect(TrackNumbers.read(none) == TrackNumber(track: nil, total: nil, disc: nil))
    #expect(TrackNumbers.read(dir.appendingPathComponent("missing.mp3")) == TrackNumber(track: nil, total: nil, disc: nil))
}

// MARK: Findings

@Test func partAt22kIsMixed() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try m4a(dir, "01.m4a", seconds: 1.0, track: 1)
    try m4a(dir, "02.m4a", seconds: 1.1, track: 2)
    try m4a(dir, "03.m4a", seconds: 1.2, track: 3)
    try m4a(dir, "04.m4a", seconds: 0.8, track: 4, sampleRate: 22050, channels: 1)
    let found = try Parts.findings(in: dir)
    #expect(found.count == 1)
    #expect(found[0].fault == .mixedFormats)
    #expect(found[0].detail?.contains("04.m4a") == true)
    #expect(found[0].detail?.contains("01.m4a") == false)
}

@Test func gapIsMissing() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try m4a(dir, "01.m4a", seconds: 0.5, track: 1)
    try m4a(dir, "02.m4a", seconds: 0.6, track: 2)
    try m4a(dir, "04.m4a", seconds: 0.7, track: 4)
    let found = try Parts.findings(in: dir)
    #expect(found.map(\.fault) == [.partMissing])
    #expect(found[0].detail?.contains("3") == true)
}

@Test func totalAboveFileCountIsMissing() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "a.mp3", frames: 20, track: "1/3")
    try mp3(dir, "b.mp3", frames: 21, track: "2/3")
    let found = try Parts.findings(in: dir)
    #expect(found.map(\.fault) == [.partMissing])
    #expect(found[0].detail?.contains("3") == true)
}

@Test func sameSoundIsDuplicated() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "01 a.mp3", frames: 30, track: "1/2")
    try mp3(dir, "02 b.mp3", frames: 40, track: "2/2")
    try mp3(dir, "03 b again.mp3", frames: 40, track: "2/2", version: 3)
    let found = try Parts.findings(in: dir)
    #expect(found.map(\.fault) == [.partDuplicated])
    #expect(found[0].detail?.contains("03 b again.mp3") == true)
    #expect(found[0].detail?.contains("02 b.mp3") == true)
    let one = try Parts.soundHash(dir.appendingPathComponent("02 b.mp3"))
    let two = try Parts.soundHash(dir.appendingPathComponent("03 b again.mp3"))
    #expect(one == two)
    #expect(one != (try Parts.soundHash(dir.appendingPathComponent("01 a.mp3"))))
}

@Test func unpaddedNamesAreOrder() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    for i in 1...12 { try mp3(dir, "Track \(i).mp3", frames: 10 + i) }
    let found = try Parts.findings(in: dir)
    #expect(found.map(\.fault) == [.partsOrder])
    #expect(found[0].detail?.contains("Track 10") == true)
}

@Test func paddedNamesAreFine() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    for i in 1...12 { try mp3(dir, String(format: "Track %02d.mp3", i), frames: 10 + i, track: "\(i)/12") }
    #expect(try Parts.findings(in: dir).isEmpty)
}

@Test func restartingNumbersAreOrder() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "a 1.mp3", frames: 11, track: "1")
    try mp3(dir, "a 2.mp3", frames: 12, track: "2")
    try mp3(dir, "b 1.mp3", frames: 13, track: "1")
    try mp3(dir, "b 2.mp3", frames: 14, track: "2")
    let found = try Parts.findings(in: dir)
    #expect(found.map(\.fault) == [.partsOrder])
    // With disc numbers the same files are in order.
    try Fixtures.setID3Numbers(dir.appendingPathComponent("b 1.mp3"), track: "1", disc: "2")
    try Fixtures.setID3Numbers(dir.appendingPathComponent("b 2.mp3"), track: "2", disc: "2")
    try Fixtures.setID3Numbers(dir.appendingPathComponent("a 1.mp3"), track: "1", disc: "1")
    try Fixtures.setID3Numbers(dir.appendingPathComponent("a 2.mp3"), track: "2", disc: "1")
    #expect(try Parts.findings(in: dir).isEmpty)
}

@Test func tracksDisagreeingWithNamesAreOrder() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "Alpha.mp3", frames: 11, track: "2")
    try mp3(dir, "Beta.mp3", frames: 12, track: "1")
    let found = try Parts.findings(in: dir)
    #expect(found.map(\.fault) == [.partsOrder])
}

@Test func onlyAudioFilesInTheFolderCount() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "01.mp3", frames: 11, track: "1")
    try mp3(dir, "02.mp3", frames: 12, track: "2")
    try Data("x".utf8).write(to: dir.appendingPathComponent("notes.txt"))
    try Data("x".utf8).write(to: dir.appendingPathComponent(".hidden.mp3"))
    let sub = dir.appendingPathComponent("extra")
    try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
    try mp3(sub, "03.mp3", frames: 13, track: "3")
    #expect(try Parts.findings(in: dir).isEmpty)
}

// MARK: Mending

@Test func renameByTracks() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "Chapter B.mp3", frames: 11, track: "1/3")
    try mp3(dir, "3 - Chapter C.mp3", frames: 12, track: "2/3")
    try mp3(dir, "01. Chapter A.mp3", frames: 13, track: "3/3")
    let planned = try Mender.mendParts(in: dir, order: .tracks, dryRun: true)
    #expect(try names(dir) == ["01. Chapter A.mp3", "3 - Chapter C.mp3", "Chapter B.mp3"])
    #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent(".bookmend-parts-undo.json").path))
    #expect(planned.undoFile == nil)

    let out = try Mender.mendParts(in: dir, order: .tracks, dryRun: false)
    #expect(try names(dir) == ["1 - Chapter B.mp3", "2 - Chapter C.mp3", "3 - Chapter A.mp3"])
    #expect(out.renames.map(\.to).sorted() == ["1 - Chapter B.mp3", "2 - Chapter C.mp3", "3 - Chapter A.mp3"])
    #expect(out.trashed.isEmpty)
    #expect(out.undoFile?.lastPathComponent == ".bookmend-parts-undo.json")
    #expect(try Parts.findings(in: dir).isEmpty)
}

@Test func renameByNamesPadsToTheCount() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    for i in 1...12 { try mp3(dir, "Track \(i).mp3", frames: 10 + i) }
    try Data("x".utf8).write(to: dir.appendingPathComponent("notes.txt"))
    _ = try Mender.mendParts(in: dir, order: .names, dryRun: false)
    let got = try names(dir)
    #expect(got.contains("01 - Track 1.mp3"))
    #expect(got.contains("02 - Track 2.mp3"))
    #expect(got.contains("12 - Track 12.mp3"))
    #expect(got.contains("notes.txt"))
    #expect(got.count == 13)
}

@Test func namesThatAreOnlyANumberKeepTheirText() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "7.mp3", frames: 11)
    try mp3(dir, "8_Second.MP3", frames: 12)
    _ = try Mender.mendParts(in: dir, order: .names, dryRun: false)
    #expect(try names(dir) == ["1 - 7.mp3", "2 - Second.MP3"])
}

@Test func swappingNamesIsSafe() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    // "1 - B" must become "2 - B" and "2 - A" must become "1 - A" by tracks: a cycle of names.
    try mp3(dir, "1 - B.mp3", frames: 11, track: "2")
    try mp3(dir, "2 - A.mp3", frames: 12, track: "1")
    let before = try Parts.soundHash(dir.appendingPathComponent("1 - B.mp3"))
    _ = try Mender.mendParts(in: dir, order: .tracks, dryRun: false)
    #expect(try names(dir) == ["1 - A.mp3", "2 - B.mp3"])
    #expect(try Parts.soundHash(dir.appendingPathComponent("2 - B.mp3")) == before)
}

@Test func refusesWhenAFinalNameIsTaken() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "B.mp3", frames: 11)
    try mp3(dir, "C.mp3", frames: 12)
    try Data("x".utf8).write(to: dir.appendingPathComponent("1 - B.mp3.bak"))
    try Data("x".utf8).write(to: dir.appendingPathComponent("1 - B"))
    // The taken name has the part's extension only when it is a different file: use a folder.
    try FileManager.default.createDirectory(at: dir.appendingPathComponent("2 - C.mp3"), withIntermediateDirectories: true)
    #expect(throws: PartsError.self) { try Mender.mendParts(in: dir, order: .names, dryRun: false) }
    #expect(try names(dir) == ["1 - B", "1 - B.mp3.bak", "2 - C.mp3", "B.mp3", "C.mp3"])
}

@Test func renameUndone() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "Chapter B.mp3", frames: 11, track: "1")
    try mp3(dir, "Chapter A.mp3", frames: 12, track: "2")
    let originals = try names(dir)
    let out = try Mender.mendParts(in: dir, order: .tracks, dryRun: false)
    #expect(try names(dir) == ["1 - Chapter B.mp3", "2 - Chapter A.mp3"])
    // Mending again is refused until the first is undone.
    #expect(throws: PartsError.undoFirst) { try Mender.mendParts(in: dir, order: .tracks, dryRun: false) }
    #expect(throws: PartsError.undoFirst) { try Mender.mendParts(in: dir, order: .tracks, dryRun: true) }
    let notes = try Mender.unmendParts(in: dir)
    #expect(notes.isEmpty)
    #expect(try names(dir) == originals)
    #expect(!FileManager.default.fileExists(atPath: out.undoFile!.path))
}

@Test func duplicateGoesToTrash() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "01 a.mp3", frames: 30, track: "1")
    try mp3(dir, "02 b.mp3", frames: 40, track: "2")
    try mp3(dir, "03 b again.mp3", frames: 40, track: "2")
    let planned = try Mender.mendParts(in: dir, order: .tracks, dryRun: true)
    #expect(planned.trashed == ["03 b again.mp3"])
    #expect(try names(dir).count == 3)

    let out = try Mender.mendParts(in: dir, order: .tracks, dryRun: false)
    #expect(out.trashed == ["03 b again.mp3"])
    let undo = try JSONDecoder().decode(PartsUndoFile.self, from: Data(contentsOf: out.undoFile!))
    let trashURLs = undo.trashed.compactMap { URL(string: $0.trashURL) }
    defer { removeFromTrash(trashURLs) }
    #expect(trashURLs.count == 1)
    #expect(FileManager.default.fileExists(atPath: trashURLs[0].path))
    // The kept file is the one whose name sorts first; the rest is renamed in order.
    #expect(try names(dir) == ["1 - a.mp3", "2 - b.mp3"])
    #expect(try Parts.findings(in: dir).isEmpty)

    let notes = try Mender.unmendParts(in: dir)
    #expect(notes.isEmpty)
    #expect(try names(dir) == ["01 a.mp3", "02 b.mp3", "03 b again.mp3"])
    #expect(!FileManager.default.fileExists(atPath: trashURLs[0].path))
}

@Test func undoReportsATrashedFileThatIsGone() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "a.mp3", frames: 30)
    try mp3(dir, "b.mp3", frames: 30)
    let out = try Mender.mendParts(in: dir, order: .names, dryRun: false)
    let undo = try JSONDecoder().decode(PartsUndoFile.self, from: Data(contentsOf: out.undoFile!))
    for t in undo.trashed { removeFromTrash([URL(string: t.trashURL)!]) }
    let notes = try Mender.unmendParts(in: dir)
    #expect(notes.count == 1)
    #expect(notes[0].contains("b.mp3"))
    #expect(try names(dir) == ["a.mp3"])
    #expect(!FileManager.default.fileExists(atPath: out.undoFile!.path))
}

@Test func tracksOrderNeedsTrackNumbers() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "a.mp3", frames: 11, track: "1")
    try mp3(dir, "b.mp3", frames: 12)
    #expect(throws: PartsError.self) { try Mender.mendParts(in: dir, order: .tracks, dryRun: false) }
    #expect(try names(dir) == ["a.mp3", "b.mp3"])
}
