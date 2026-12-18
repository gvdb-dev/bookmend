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

/// Removes what a mend in the folder put in the Trash, by the URLs its undo file holds, and
/// nothing else. Register it first, so it runs even when a test stops early.
private func cleanTrash(of folder: URL) {
    let file = folder.appendingPathComponent(".bookmend-parts-undo.json")
    guard let data = try? Data(contentsOf: file), let record = try? JSONDecoder().decode(PartsUndoFile.self, from: data) else { return }
    removeFromTrash(record.trashed.compactMap { $0.trashURL.flatMap { URL(string: $0) } })
    removeFromTrash(record.trashed.compactMap { $0.sidecarTrashURL.flatMap { URL(string: $0) } })
}

private struct Injected: Error {}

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
    #expect(found[0].detail == "Most of the book is mp4a.40.2, 44100 Hz, stereo; 04.m4a (mp4a.40.2, 22050 Hz, mono) differ.")
}

@Test func gapIsMissing() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try m4a(dir, "01.m4a", seconds: 0.5, track: 1)
    try m4a(dir, "02.m4a", seconds: 0.6, track: 2)
    try m4a(dir, "04.m4a", seconds: 0.7, track: 4)
    let found = try Parts.findings(in: dir)
    #expect(found.map(\.fault) == [.partMissing])
    #expect(found[0].detail == "Track number 3 missing.")
}

@Test func totalAboveFileCountIsMissing() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "a.mp3", frames: 20, track: "1/3")
    try mp3(dir, "b.mp3", frames: 21, track: "2/3")
    let found = try Parts.findings(in: dir)
    #expect(found.map(\.fault) == [.partMissing])
    #expect(found[0].detail == "Track number 3 missing.")
}

@Test func sameSoundIsDuplicated() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "01 a.mp3", frames: 30, track: "1/2")
    try mp3(dir, "02 b.mp3", frames: 40, track: "2/2")
    try mp3(dir, "03 b again.mp3", frames: 40, track: "2/2", version: 3)
    let found = try Parts.findings(in: dir)
    #expect(found.map(\.fault) == [.partDuplicated])
    #expect(found[0].detail == "03 b again.mp3 has the same sound as 02 b.mp3.")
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
    #expect(found[0].detail == "Sorted plainly, \"Track 10.mp3\" comes where \"Track 2.mp3\" should.")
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
    #expect(throws: PartsError.nameTaken("2 - C.mp3")) { try Mender.mendParts(in: dir, order: .names, dryRun: false) }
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
    defer { cleanTrash(of: dir); try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "01 a.mp3", frames: 30, track: "1")
    try mp3(dir, "02 b.mp3", frames: 40, track: "2")
    try mp3(dir, "03 b again.mp3", frames: 40, track: "2")
    let planned = try Mender.mendParts(in: dir, order: .tracks, dryRun: true)
    #expect(planned.trashed == ["03 b again.mp3"])
    #expect(try names(dir).count == 3)

    let out = try Mender.mendParts(in: dir, order: .tracks, dryRun: false)
    #expect(out.trashed == ["03 b again.mp3"])
    let undo = try JSONDecoder().decode(PartsUndoFile.self, from: Data(contentsOf: out.undoFile!))
    let trashURLs = undo.trashed.compactMap { $0.trashURL.flatMap { URL(string: $0) } }
    #expect(trashURLs.count == 1)
    #expect(FileManager.default.fileExists(atPath: trashURLs[0].path))
    // The copy with no suffix is kept; the rest is renamed in order.
    #expect(try names(dir) == ["1 - a.mp3", "2 - b.mp3"])
    #expect(try Parts.findings(in: dir).isEmpty)

    let notes = try Mender.unmendParts(in: dir)
    #expect(notes.isEmpty)
    #expect(try names(dir) == ["01 a.mp3", "02 b.mp3", "03 b again.mp3"])
    #expect(!FileManager.default.fileExists(atPath: trashURLs[0].path))
}

@Test func undoReportsATrashedFileThatIsGone() throws {
    let dir = try makeFolder()
    defer { cleanTrash(of: dir); try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "a.mp3", frames: 30)
    try mp3(dir, "b.mp3", frames: 30)
    let out = try Mender.mendParts(in: dir, order: .names, dryRun: false)
    let undo = try JSONDecoder().decode(PartsUndoFile.self, from: Data(contentsOf: out.undoFile!))
    for t in undo.trashed { removeFromTrash([URL(string: t.trashURL!)!]) }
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
    #expect(throws: PartsError.noTrackNumber("b.mp3")) { try Mender.mendParts(in: dir, order: .tracks, dryRun: false) }
    #expect(try names(dir) == ["a.mp3", "b.mp3"])
}

@Test func copyWithASuffixIsTheOneTrashed() throws {
    let dir = try makeFolder()
    defer { cleanTrash(of: dir); try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "02 b (1).mp3", frames: 40, track: "2")
    try mp3(dir, "02 b.mp3", frames: 40, track: "2")
    try mp3(dir, "01 a.mp3", frames: 30, track: "1")
    #expect(try Parts.findings(in: dir).map(\.detail) == ["02 b (1).mp3 has the same sound as 02 b.mp3."])
    let out = try Mender.mendParts(in: dir, order: .tracks, dryRun: false)
    #expect(out.trashed == ["02 b (1).mp3"])
    #expect(try names(dir) == ["1 - a.mp3", "2 - b.mp3"])
}

@Test func allCopiesWithSuffixesKeepTheFirst() throws {
    let dir = try makeFolder()
    defer { cleanTrash(of: dir); try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "a (1).mp3", frames: 40)
    try mp3(dir, "a (2).mp3", frames: 40)
    #expect(try Mender.mendParts(in: dir, order: .names, dryRun: true).trashed == ["a (2).mp3"])
}

@Test func suffixDetection() {
    for n in ["a (1).mp3", "a copy.mp3", "a Copy 12.m4a", "a (12)"] { #expect(Parts.hasCopySuffix(n), "\(n)") }
    for n in ["a.mp3", "a (x).mp3", "copy.mp3", "a copyright.mp3"] { #expect(!Parts.hasCopySuffix(n), "\(n)") }
}

// MARK: Journal

@Test func failureInPhaseTwoRollsBackCleanly() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "1 - B.mp3", frames: 11, track: "2")
    try mp3(dir, "2 - A.mp3", frames: 12, track: "1")
    try mp3(dir, "C.mp3", frames: 13, track: "3")
    let originals = try names(dir)
    #expect(throws: PartsError.failed("The mend failed (\(Injected().localizedDescription)). Everything was put back.")) {
        try Mender.mendParts(in: dir, order: .tracks, dryRun: false) { stage in
            if stage == .beforeFinal(1) { throw Injected() }
        }
    }
    #expect(try names(dir) == originals)
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() == originals)
}

@Test func rollbackThatLeavesAnUndoFileInTheTrashSaysSoAndKeepsIt() throws {
    let dir = try makeFolder()
    var trashed: [URL] = []
    defer { removeFromTrash(trashed); try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "01 a.mp3", frames: 30, track: "1")
    try mp3(dir, "02 b.mp3", frames: 40, track: "2")
    try mp3(dir, "03 b again.mp3", frames: 40, track: "2")
    try sidecar(dir, "03 b again.mp3", "copy")
    let journal = dir.appendingPathComponent(".bookmend-parts-undo.json")
    var message = ""
    do {
        _ = try Mender.mendParts(in: dir, order: .tracks, dryRun: false) { stage in
            if stage == .afterTrash {
                let record = try JSONDecoder().decode(PartsUndoFile.self, from: Data(contentsOf: journal))
                trashed += record.trashed.compactMap { $0.trashURL.flatMap { URL(string: $0) } }
                trashed += record.trashed.compactMap { $0.sidecarTrashURL.flatMap { URL(string: $0) } }
                // Something else takes the undo file's name before the rollback.
                try sidecar(dir, "03 b again.mp3", "other")
            }
            if stage == .beforeFinal(1) { throw Injected() }
        }
        Issue.record("the mend did not fail")
    } catch { message = (error as? PartsError)?.errorDescription ?? "\(error)" }
    #expect(trashed.count == 2)
    #expect(!message.contains("Everything was put back"), "\(message)")
    #expect(message.contains("The undo file of 03 b again.mp3 was not put back"), "\(message)")
    #expect(message.contains("Move or remove the file at 03 b again.mp3.bookmend-undo.json, then unmend again."), "\(message)")
    #expect(message.contains("The undo file is kept"), "\(message)")
    // The parts are back; the undo file of the copy is still in the Trash, and the journal says where.
    #expect(try names(dir) == ["01 a.mp3", "02 b.mp3", "03 b again.mp3", "03 b again.mp3.bookmend-undo.json"])
    let record = try JSONDecoder().decode(PartsUndoFile.self, from: Data(contentsOf: journal))
    #expect(record.renames.isEmpty)
    #expect(record.trashed.map(\.name) == ["03 b again.mp3.bookmend-undo.json"])
    #expect(record.trashed.first?.trashURL.flatMap { URL(string: $0) } == trashed.last)

    // Once its name is free, the undo puts it back.
    try FileManager.default.removeItem(at: dir.appendingPathComponent("03 b again.mp3.bookmend-undo.json"))
    #expect(try Mender.unmendParts(in: dir).isEmpty)
    #expect(text(dir, "03 b again.mp3.bookmend-undo.json") == "copy")
    #expect(!FileManager.default.fileExists(atPath: journal.path))
}

@Test func interruptionAfterPhaseOneCanBeUndone() throws {
    let dir = try makeFolder()
    defer { cleanTrash(of: dir); try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "1 - B.mp3", frames: 11, track: "2")
    try mp3(dir, "2 - A.mp3", frames: 12, track: "1")
    try mp3(dir, "C.mp3", frames: 13, track: "3")
    try mp3(dir, "C copy.mp3", frames: 13, track: "3")
    let originals = try names(dir)
    #expect(throws: PartsInterrupted.self) {
        try Mender.mendParts(in: dir, order: .tracks, dryRun: false) { if $0 == .afterPhase1 { throw PartsInterrupted() } }
    }
    // The three parts are under visible temporary names; the copy is in the Trash.
    #expect(try names(dir).count == 3)
    #expect(try names(dir).allSatisfy { $0.contains(" (bookmend ") && $0.hasSuffix(".mp3") })
    try Mender.unmendParts(in: dir)
    #expect(try names(dir) == originals)
    #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent(".bookmend-parts-undo.json").path))
}

@Test func interruptionInPhaseTwoCanBeUndone() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "1 - B.mp3", frames: 11, track: "2")
    try mp3(dir, "2 - A.mp3", frames: 12, track: "1")
    let originals = try names(dir)
    #expect(throws: PartsInterrupted.self) {
        try Mender.mendParts(in: dir, order: .tracks, dryRun: false) { if $0 == .beforeFinal(1) { throw PartsInterrupted() } }
    }
    try Mender.unmendParts(in: dir)
    #expect(try names(dir) == originals)
}

@Test func undoThatCannotFindAFileSaysSoAndKeepsTheJournal() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "B.mp3", frames: 11)
    try mp3(dir, "A.mp3", frames: 12)
    let out = try Mender.mendParts(in: dir, order: .names, dryRun: false)
    try FileManager.default.removeItem(at: dir.appendingPathComponent("2 - B.mp3"))
    let journal = try JSONDecoder().decode(PartsUndoFile.self, from: Data(contentsOf: out.undoFile!))
    let temp = journal.renames.first { $0.from == "B.mp3" }!.temp
    #expect(throws: PartsError.stranded(["B.mp3 cannot be found, neither as \(temp) nor as 2 - B.mp3"])) {
        try Mender.unmendParts(in: dir)
    }
    #expect(try names(dir) == ["A.mp3"])
    #expect(FileManager.default.fileExists(atPath: out.undoFile!.path))
}

@Test func unreadablePartIsNamedInTheError() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "a.mp3", frames: 11)
    try Data("not sound".utf8).write(to: dir.appendingPathComponent("b.mp3"))
    do {
        _ = try Mender.mendParts(in: dir, order: .names, dryRun: false)
        Issue.record("should have thrown")
    } catch let e as PartsError {
        guard case .unreadable(let name, _) = e else { Issue.record("\(e)"); return }
        #expect(name == "b.mp3")
        #expect(e.errorDescription?.hasPrefix("\"b.mp3\" cannot be read") == true)
    }
    #expect(try names(dir) == ["a.mp3", "b.mp3"])
}

// MARK: Plain sorting, numbers

@Test func accentedAndCyrillicNamesPaddedAreInOrder() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let nfc = "Caf\u{e9}"
    let nfd = "Cafe\u{301}"
    try mp3(dir, "01 \(nfc).mp3", frames: 11)
    try mp3(dir, "02 \(nfd).mp3", frames: 12)
    try mp3(dir, "03 Глава.mp3", frames: 13)
    try mp3(dir, "04 Эпилог.mp3", frames: 14)
    try mp3(dir, "05 \u{c9}t\u{e9}.mp3", frames: 15)
    #expect(try Parts.findings(in: dir).isEmpty)
}

@Test func hugeNumbersAreUnreadableAndGapsAreCapped() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let a = try mp3(dir, "a.mp3", frames: 11, track: "1/4000000000")
    #expect(TrackNumbers.read(a) == TrackNumber(track: 1, total: nil, disc: nil))
    let b = try mp3(dir, "b.mp3", frames: 12, track: "70000")
    #expect(TrackNumbers.read(b).track == nil)
    try mp3(dir, "c.mp3", frames: 13, track: "9999")
    let found = try Parts.findings(in: dir)
    #expect(found.first?.fault == .partMissing)
    #expect(found.first?.detail == "Track numbers 2, 3, 4, 5, 6, 7, 8, 9, 10, 11 and 9987 more missing.")
}

@Test func leadingNumbersGoWithDashes() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "1 \u{2013} One.mp3", frames: 11)
    try mp3(dir, "2\u{2014}Two.mp3", frames: 12)
    _ = try Mender.mendParts(in: dir, order: .names, dryRun: false)
    #expect(try names(dir) == ["1 - One.mp3", "2 - Two.mp3"])
}

@Test func nonASCIITextBeforePaddedNumbersIsInOrder() throws {
    // A literal sort puts "\u{d8}st" after "Zed" and the Ukrainian "\u{491}" after "\u{42f}". (The file system
    // may hand names back decomposed, so accents are also tested on strings below.)
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "\u{c9}t\u{e9} 01.mp3", frames: 11)
    try mp3(dir, "Fin 02.mp3", frames: 12)
    try mp3(dir, "\u{d8}st 03.mp3", frames: 13)
    try mp3(dir, "Zed 04.mp3", frames: 14)
    try mp3(dir, "\u{491}\u{430}\u{43d}\u{43e}\u{43a} 05.mp3", frames: 15)
    try mp3(dir, "\u{42f}\u{431}\u{43b}\u{443}\u{43a}\u{43e} 06.mp3", frames: 16)
    #expect(try Parts.findings(in: dir).isEmpty)
}

@Test func sameWordInNFCAndNFDDifferingOnlyInDigitsIsInOrder() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "Caf\u{e9} 01.mp3", frames: 11)
    try mp3(dir, "Cafe\u{301} 02.mp3", frames: 12)
    try mp3(dir, "Caf\u{e9} 10.mp3", frames: 13)
    #expect(try Parts.findings(in: dir).isEmpty)
}

@Test func unpaddedNonASCIINamesAreStillFlagged() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    for i in [1, 2, 10] { try mp3(dir, "\u{413}\u{43b}\u{430}\u{432}\u{430} \(i).mp3", frames: 10 + i) }
    #expect(try Parts.findings(in: dir).map(\.fault) == [.partsOrder])
}

@Test func namesStartingWithOtherDigitsKeepTheirText() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "\u{56db}\u{5b63}.mp3", frames: 11)
    _ = try Mender.mendParts(in: dir, order: .names, dryRun: false)
    #expect(try names(dir) == ["1 - \u{56db}\u{5b63}.mp3"])
}

// MARK: Undo when a name has been taken

@Test func undoLeavesAPartInViewWhenItsOldNameIsTaken() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "A.mp3", frames: 11)
    try mp3(dir, "B.mp3", frames: 12)
    try mp3(dir, "C.mp3", frames: 13)
    let out = try Mender.mendParts(in: dir, order: .names, dryRun: false)
    let theirs = Data("the user's own file".utf8)
    try theirs.write(to: dir.appendingPathComponent("B.mp3"))
    do {
        try Mender.unmendParts(in: dir)
        Issue.record("should have thrown")
    } catch let e as PartsError {
        #expect(e == .stranded(["B.mp3 was not put back and stays as 2 - B.mp3, because the name B.mp3 is now used by another file"]))
    }
    #expect(try names(dir) == ["2 - B.mp3", "A.mp3", "B.mp3", "C.mp3"])
    #expect(try Data(contentsOf: dir.appendingPathComponent("B.mp3")) == theirs)
    let journal = try JSONDecoder().decode(PartsUndoFile.self, from: Data(contentsOf: out.undoFile!))
    #expect(journal.renames.map(\.from) == ["B.mp3"])
}

@Test func undoOfACycleStillWorks() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "1 - B.mp3", frames: 11, track: "2")
    try mp3(dir, "2 - A.mp3", frames: 12, track: "1")
    _ = try Mender.mendParts(in: dir, order: .tracks, dryRun: false)
    try Mender.unmendParts(in: dir)
    #expect(try names(dir) == ["1 - B.mp3", "2 - A.mp3"])
}

@Test func undoFileFromAnotherVersionIsRefused() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try Data(#"{"version": 1, "renames": []}"#.utf8).write(to: dir.appendingPathComponent(".bookmend-parts-undo.json"))
    #expect(throws: PartsError.failed("This undo file is from another version of BookMend.")) { try Mender.unmendParts(in: dir) }
    try Data("nonsense".utf8).write(to: dir.appendingPathComponent(".bookmend-parts-undo.json"))
    #expect(throws: PartsError.failed("There is no readable undo file in this folder.")) { try Mender.unmendParts(in: dir) }
}

@Test func plantedJournalCannotBringInAFileFromOutsideTheTrash() throws {
    let dir = try makeFolder()
    let outsideDir = try makeFolder()
    var inTrash: [URL] = []
    defer {
        removeFromTrash(inTrash)
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.removeItem(at: outsideDir)
    }
    try mp3(dir, "01 a.mp3", frames: 30, track: "1")
    let outside = outsideDir.appendingPathComponent("outside-secret.mp3")
    try Data("scratch".utf8).write(to: outside)
    // A real Trash item that is not audio, and a real one that is.
    let note = outsideDir.appendingPathComponent("note.txt")
    try Data("note".utf8).write(to: note)
    var moved: NSURL?
    try FileManager.default.trashItem(at: note, resultingItemURL: &moved)
    let noteInTrash = try #require(moved as URL?)
    inTrash.append(noteInTrash)
    let part = try mp3(outsideDir, "02 b.mp3", frames: 40, track: "2")
    try FileManager.default.trashItem(at: part, resultingItemURL: &moved)
    let partInTrash = try #require(moved as URL?)
    inTrash.append(partInTrash)

    let journal = dir.appendingPathComponent(".bookmend-parts-undo.json")
    func notice(_ name: String, _ place: String) -> String {
        "\(name) was not brought back from \(place), because that is not the Trash for this folder. It stays in the undo file."
    }
    // Each place that is not a Trash is left alone, with a note, and stays in the journal.
    let planted: [(PartsUndoFile.Trashed, String)] = [
        (.init(name: "stolen.mp3", trashURL: outside.absoluteString), outside.path),
        // Inside the Trash, but not the part's kind of file.
        (.init(name: "stolen.mp3", trashURL: noteInTrash.absoluteString), noteInTrash.path),
        (.init(name: "stolen.txt", trashURL: noteInTrash.absoluteString), noteInTrash.path),
        // A way out of the Trash, and a URL that is not a file.
        (.init(name: "stolen.mp3", trashURL: partInTrash.deletingLastPathComponent().absoluteString + "../x.mp3"),
         partInTrash.deletingLastPathComponent().path + "/../x.mp3"),
        (.init(name: "stolen.mp3", trashURL: "https://example.com/.Trash/x.mp3"), "https://example.com/.Trash/x.mp3"),
    ]
    for (entry, place) in planted {
        let record = PartsUndoFile(tempID: "abc123", phase: .planned, renames: [], trashed: [entry])
        try JSONEncoder().encode(record).write(to: journal)
        #expect(try Mender.unmendParts(in: dir) == [notice(entry.name, place)], "\(entry)")
        #expect(try names(dir) == ["01 a.mp3"])
        #expect(FileManager.default.fileExists(atPath: outside.path))
        #expect(FileManager.default.fileExists(atPath: noteInTrash.path))
        #expect(FileManager.default.fileExists(atPath: partInTrash.path))
        #expect(try Mender.readJournal(journal).trashed == [entry])
    }

    // A genuine entry beside a planted one still comes back; the planted one does not.
    let genuine = PartsUndoFile.Trashed(name: "02 b.mp3", trashURL: partInTrash.absoluteString)
    let stolen = PartsUndoFile.Trashed(name: "stolen.mp3", trashURL: outside.absoluteString)
    try JSONEncoder().encode(PartsUndoFile(tempID: "abc123", phase: .planned, renames: [], trashed: [genuine, stolen]))
        .write(to: journal)
    #expect(try Mender.unmendParts(in: dir) == [notice("stolen.mp3", outside.path)])
    #expect(try names(dir) == ["01 a.mp3", "02 b.mp3"])
    #expect(FileManager.default.fileExists(atPath: outside.path))
    #expect(try Mender.readJournal(journal).trashed == [stolen])

    // An undo file that is not one: the part comes back, the outside file stays where it is.
    let third = try mp3(outsideDir, "03 c.mp3", frames: 50, track: "3")
    try FileManager.default.trashItem(at: third, resultingItemURL: &moved)
    let thirdInTrash = try #require(moved as URL?)
    inTrash.append(thirdInTrash)
    let side = PartsUndoFile.Trashed(name: "03 c.mp3", trashURL: thirdInTrash.absoluteString, sidecar: true,
                                     sidecarTrashURL: outside.absoluteString)
    try JSONEncoder().encode(PartsUndoFile(tempID: "abc123", phase: .planned, renames: [], trashed: [side])).write(to: journal)
    #expect(try Mender.unmendParts(in: dir) == [notice("03 c.mp3.bookmend-undo.json", outside.path)])
    #expect(try names(dir) == ["01 a.mp3", "02 b.mp3", "03 c.mp3"])
    #expect(FileManager.default.fileExists(atPath: outside.path))
    #expect(try Mender.readJournal(journal).trashed
        == [.init(name: "03 c.mp3.bookmend-undo.json", trashURL: outside.absoluteString)])
}

@Test func aJournalWhoseVolumeTrashIsGoneStillPutsTheNamesBack() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "1 - B.mp3", frames: 11, track: "2")
    try mp3(dir, "2 - A.mp3", frames: 12, track: "1")
    let out = try Mender.mendParts(in: dir, order: .tracks, dryRun: false)
    #expect(!out.renames.isEmpty)
    // The drive the copy went to has come back under another name, or the book has moved.
    let gone = "/Volumes/Books-\(UUID().uuidString)/.Trashes/\(getuid())/3 - C.mp3"
    let journal = try #require(out.undoFile)
    var record = try Mender.readJournal(journal)
    let entry = PartsUndoFile.Trashed(name: "3 - C.mp3", trashURL: URL(fileURLWithPath: gone).absoluteString)
    record.trashed = [entry]
    try JSONEncoder().encode(record).write(to: journal)

    let notes = try Mender.unmendParts(in: dir)
    #expect(notes == ["3 - C.mp3 was not brought back from \(gone), because that is not the Trash for this folder. "
        + "It stays in the undo file."])
    #expect(try names(dir) == ["1 - B.mp3", "2 - A.mp3"])
    let left = try Mender.readJournal(journal)
    #expect(left.renames.isEmpty)
    #expect(left.trashed == [entry])
}

/// The user's home folder, as the system's user records give it.
private func userHome() -> String {
    getpwuid(getuid()).flatMap { $0.pointee.pw_dir.map { String(cString: $0) } } ?? NSHomeDirectory()
}

@Test func journalTrashPlacesAreTheTrashesTheSystemNames() {
    let home = userHome()
    let homeTrash = "\(home)/.Trash", iCloudTrash = "\(home)/Library/Mobile Documents/.Trash"
    let trashes = [iCloudTrash, homeTrash]
    func inTrash(_ path: String, _ name: String = "02 b.mp3") -> Bool {
        PartsUndoFile.inTrash(URL(fileURLWithPath: path).absoluteString, like: name, trashes: trashes)
    }
    // The Trash may rename a file, keeping its extension.
    for path in ["\(homeTrash)/02 b.mp3", "\(homeTrash)/02 b 2.mp3", "\(homeTrash)/02 b 15-21-53-781.mp3",
                 "\(iCloudTrash)/02 b.mp3"] {
        #expect(inTrash(path), "\(path)")
    }
    #expect(inTrash("\(iCloudTrash)/a.mp3.bookmend-undo 2.json", "a.mp3.bookmend-undo.json"))
    for path in ["\(home)/02 b.mp3", "\(homeTrash)/sub/02 b.mp3", "\(homeTrash)/02 b.m4a", "/tmp/.Trash/02 b.mp3",
                 "\(home)/Library/.Trash/02 b.mp3", "\(home)/Music/.Trash/02 b.mp3"] {
        #expect(!inTrash(path), "\(path)")
    }
}

@Test func aVolumeTrashCountsOnlyWhenTheSystemNamesIt() {
    let volumeTrash = "/Volumes/Books/.Trashes/\(getuid())"
    let url = URL(fileURLWithPath: "\(volumeTrash)/02 b.mp3").absoluteString
    #expect(PartsUndoFile.inTrash(url, like: "02 b.mp3", trashes: [volumeTrash]))
    // A folder someone made and called .Trashes/<uid> is not a Trash.
    #expect(!PartsUndoFile.inTrash(url, like: "02 b.mp3", trashes: ["\(userHome())/.Trash"]))
    let planted = URL(fileURLWithPath: "\(userHome())/Music/.Trashes/\(getuid())/02 b.mp3").absoluteString
    #expect(!PartsUndoFile.inTrash(planted, like: "02 b.mp3", trashes: [volumeTrash]))
}

@Test func theTrashOfAFolderIsTheOneTheSystemNames() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    func resolved(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().path }
    let home = userHome()
    #expect(PartsUndoFile.trashFolders(for: dir).contains(resolved("\(home)/.Trash")))
    // A book in iCloud Drive has the iCloud Drive Trash, where the system puts its files.
    let iCloud = URL(fileURLWithPath: "\(home)/Library/Mobile Documents/com~apple~CloudDocs")
    if FileManager.default.fileExists(atPath: iCloud.path) {
        #expect(PartsUndoFile.trashFolders(for: iCloud).contains(resolved("\(home)/Library/Mobile Documents/.Trash")))
    }
}

@Test func trashedFileWithUnknownLocationIsReportedAndKept() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let record = PartsUndoFile(tempID: "abc123", phase: .toFinal, renames: [],
                               trashed: [.init(name: "x.mp3", trashURL: nil, note: "moved to the Trash, location unknown")])
    try JSONEncoder().encode(record).write(to: dir.appendingPathComponent(".bookmend-parts-undo.json"))
    let notes = try Mender.unmendParts(in: dir)
    #expect(notes == ["x.mp3 was moved to the Trash, location unknown, so it was not put back."])
    #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent(".bookmend-parts-undo.json").path))
}

@Test func plainAndNaturalSortingAgreeWhenOnlyDigitRunsDiffer() {
    let nfc = "Caf\u{e9}", nfd = "Cafe\u{301}"
    let lists: [[String]] = [
        ["\u{c9}t\u{e9} 01.mp3", "Fin 02.mp3"],
        ["\u{d8}st 01.mp3", "Zed 02.mp3"],
        ["\u{401}\u{436} 01.mp3", "\u{416}\u{443}\u{43a} 02.mp3"],
        ["\u{491}\u{430}\u{43d}\u{43e}\u{43a} 01.mp3", "\u{42f}\u{431}\u{43b}\u{443}\u{43a}\u{43e} 02.mp3"],
        ["\(nfc) 01.mp3", "\(nfd) 02.mp3", "\(nfc) 10.mp3"],
        ["\(nfd) 01.mp3", "\(nfc) 02.mp3", "\(nfd) 10.mp3"],
    ]
    for list in lists {
        #expect(list.sorted(by: Parts.plainLess) == list, "\(list)")
        #expect(list.sorted(by: Parts.naturalLess) == list, "\(list)")
    }
    // Only digit runs separate the two orders.
    let digits = ["Track 10.mp3", "Track 2.mp3"]
    #expect(digits.sorted(by: Parts.plainLess) == digits)
    #expect(digits.sorted(by: Parts.naturalLess) == digits.reversed())
}

// MARK: Visible temporary names

@Test func temporaryNamesAreVisibleAndKeepTheExtension() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "B.mp3", frames: 11)
    try mp3(dir, "A.mp3", frames: 12)
    #expect(throws: PartsInterrupted.self) {
        try Mender.mendParts(in: dir, order: .names, dryRun: false) { if $0 == .afterPhase1 { throw PartsInterrupted() } }
    }
    let journal = try JSONDecoder().decode(PartsUndoFile.self, from: Data(contentsOf: dir.appendingPathComponent(".bookmend-parts-undo.json")))
    #expect(journal.tempID.count == 6)
    #expect(try names(dir) == ["A (bookmend \(journal.tempID)).mp3", "B (bookmend \(journal.tempID)).mp3"])
}

@Test func findingsOnAnUnfinishedMendIsOneNotHandled() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "Track 10.mp3", frames: 11)
    try mp3(dir, "Track 2.mp3", frames: 12)
    #expect(throws: PartsInterrupted.self) {
        try Mender.mendParts(in: dir, order: .names, dryRun: false) { if $0 == .afterPhase1 { throw PartsInterrupted() } }
    }
    let found = try Parts.findings(in: dir)
    #expect(found == [Finding(fault: .notHandled, detail: "a mend of this folder did not finish; run unmend", spans: [])])
    try Mender.unmendParts(in: dir)
    #expect(try Parts.findings(in: dir).map(\.fault) == [.partsOrder])
}

@Test func partBlockedInTheTempPhaseStaysVisibleAtItsTempName() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "A.mp3", frames: 11)
    try mp3(dir, "B.mp3", frames: 12)
    #expect(throws: PartsInterrupted.self) {
        try Mender.mendParts(in: dir, order: .names, dryRun: false) { if $0 == .afterPhase1 { throw PartsInterrupted() } }
    }
    let journal = try JSONDecoder().decode(PartsUndoFile.self, from: Data(contentsOf: dir.appendingPathComponent(".bookmend-parts-undo.json")))
    #expect(journal.phase == .toTemp)
    let blocked = Data("theirs".utf8)
    try blocked.write(to: dir.appendingPathComponent("B.mp3"))
    let tempB = "B (bookmend \(journal.tempID)).mp3"
    #expect(throws: PartsError.stranded(["B.mp3 was not put back and stays as \(tempB), because the name B.mp3 is now used by another file"])) {
        try Mender.unmendParts(in: dir)
    }
    #expect(try names(dir) == ["A.mp3", "B.mp3", tempB].sorted())
    #expect(try Data(contentsOf: dir.appendingPathComponent("B.mp3")) == blocked)
    let after = try JSONDecoder().decode(PartsUndoFile.self, from: Data(contentsOf: dir.appendingPathComponent(".bookmend-parts-undo.json")))
    #expect(after.renames.map(\.from) == ["B.mp3"])
}

@Test func partWhoseOldAndFinalNamesAreBothTakenStaysVisible() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "A.mp3", frames: 11)
    try mp3(dir, "B.mp3", frames: 12)
    #expect(throws: PartsInterrupted.self) {
        try Mender.mendParts(in: dir, order: .names, dryRun: false) { if $0 == .beforeFinal(1) { throw PartsInterrupted() } }
    }
    // A is final; B waits under its temporary name. Take B's old name and its final name.
    try Data("old".utf8).write(to: dir.appendingPathComponent("B.mp3"))
    try Data("final".utf8).write(to: dir.appendingPathComponent("2 - B.mp3"))
    #expect(throws: PartsError.self) { try Mender.unmendParts(in: dir) }
    let all = try names(dir)
    #expect(all.contains("A.mp3"))
    #expect(all.filter { $0.contains(" (bookmend ") }.count == 1)  // B is still there, visible
    #expect(try Data(contentsOf: dir.appendingPathComponent("B.mp3")) == Data("old".utf8))
    #expect(try Data(contentsOf: dir.appendingPathComponent("2 - B.mp3")) == Data("final".utf8))
    #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent(".bookmend-parts-undo.json").path))
}

@Test func nameTakenAfterTheCheckLeavesThePartVisibleAndNothingOverwritten() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "A.mp3", frames: 11)
    try mp3(dir, "B.mp3", frames: 12)
    try mp3(dir, "C.mp3", frames: 13)
    let out = try Mender.mendParts(in: dir, order: .names, dryRun: false)
    let theirs = Data("theirs".utf8)
    #expect(throws: PartsError.self) {
        try Mender.unmendParts(in: dir) { try? theirs.write(to: dir.appendingPathComponent("B.mp3")) }
    }
    let all = try names(dir)
    #expect(all.contains("A.mp3") && all.contains("C.mp3") && all.contains("B.mp3"))
    #expect(all.count == 4)
    #expect(all.filter { $0.contains(" (bookmend ") }.count == 1)  // B is visible under its temporary name
    #expect(try Data(contentsOf: dir.appendingPathComponent("B.mp3")) == theirs)
    let after = try JSONDecoder().decode(PartsUndoFile.self, from: Data(contentsOf: out.undoFile!))
    #expect(after.renames.map(\.from) == ["B.mp3"])
}

// MARK: Undo files that belong to single files

private func sidecar(_ dir: URL, _ name: String, _ text: String) throws {
    try Data(text.utf8).write(to: dir.appendingPathComponent(name + ".bookmend-undo.json"))
}

private func text(_ dir: URL, _ name: String) -> String? {
    (try? Data(contentsOf: dir.appendingPathComponent(name))).map { String(decoding: $0, as: UTF8.self) }
}

@Test func aKeptOriginalIsNotAPart() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "B.mp3", frames: 11, track: "1")
    try mp3(dir, "A.mp3", frames: 12, track: "2")
    // The original a re-encode of B left beside it, and an undo file: neither is a part.
    try mp3(dir, "B.before-bookmend.mp3", frames: 11, track: "1")
    try sidecar(dir, "A.mp3", "a")
    #expect(try Parts.files(in: dir).map(\.lastPathComponent) == ["A.mp3", "B.mp3"])
    #expect(try Parts.findings(in: dir).isEmpty == false)  // wrong order only: no repeated part
    #expect(try Parts.findings(in: dir).map(\.fault) == [.partsOrder])
    let out = try Mender.mendParts(in: dir, order: .tracks, dryRun: false)
    #expect(out.trashed.isEmpty)
    #expect(try names(dir).contains("B.before-bookmend.mp3"))
    #expect(!out.renames.contains { $0.from.contains("before-bookmend") })
}

@Test func undoFilesFollowTheirPartsAndComeBack() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "Chapter B.mp3", frames: 11, track: "1")
    try mp3(dir, "Chapter A.mp3", frames: 12, track: "2")
    try sidecar(dir, "Chapter A.mp3", "undo of A")
    try mend(dir)
    #expect(try names(dir) == ["1 - Chapter B.mp3", "2 - Chapter A.mp3", "2 - Chapter A.mp3.bookmend-undo.json"])
    #expect(text(dir, "2 - Chapter A.mp3.bookmend-undo.json") == "undo of A")
    try Mender.unmendParts(in: dir)
    #expect(try names(dir) == ["Chapter A.mp3", "Chapter A.mp3.bookmend-undo.json", "Chapter B.mp3"])
    #expect(text(dir, "Chapter A.mp3.bookmend-undo.json") == "undo of A")
}

private func mend(_ dir: URL) throws { _ = try Mender.mendParts(in: dir, order: .tracks, dryRun: false) }

@Test func undoFilesFollowTheirPartsThroughACycleAndAnInterruption() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "1 - B.mp3", frames: 11, track: "2")
    try mp3(dir, "2 - A.mp3", frames: 12, track: "1")
    try sidecar(dir, "1 - B.mp3", "b")
    try sidecar(dir, "2 - A.mp3", "a")
    try mend(dir)
    #expect(text(dir, "2 - B.mp3.bookmend-undo.json") == "b")
    #expect(text(dir, "1 - A.mp3.bookmend-undo.json") == "a")
    try Mender.unmendParts(in: dir)
    #expect(text(dir, "1 - B.mp3.bookmend-undo.json") == "b")
    #expect(text(dir, "2 - A.mp3.bookmend-undo.json") == "a")

    #expect(throws: PartsInterrupted.self) {
        try Mender.mendParts(in: dir, order: .tracks, dryRun: false) { if $0 == .beforeFinal(1) { throw PartsInterrupted() } }
    }
    try Mender.unmendParts(in: dir)
    #expect(try names(dir) == ["1 - B.mp3", "1 - B.mp3.bookmend-undo.json", "2 - A.mp3", "2 - A.mp3.bookmend-undo.json"])
    #expect(text(dir, "1 - B.mp3.bookmend-undo.json") == "b")
    #expect(text(dir, "2 - A.mp3.bookmend-undo.json") == "a")
}

@Test func aTakenUndoFileNameRefusesBeforeAnythingMoves() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "B.mp3", frames: 11)
    try mp3(dir, "C.mp3", frames: 12)
    try sidecar(dir, "C.mp3", "c")
    try Data("x".utf8).write(to: dir.appendingPathComponent("2 - C.mp3.bookmend-undo.json"))
    let before = try names(dir)
    #expect(throws: PartsError.nameTaken("2 - C.mp3.bookmend-undo.json")) { try Mender.mendParts(in: dir, order: .names, dryRun: false) }
    #expect(try names(dir) == before)
}

@Test func aTrashedCopyTakesItsUndoFileAndGetsItBack() throws {
    let dir = try makeFolder()
    defer { cleanTrash(of: dir); try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "01 a.mp3", frames: 30, track: "1")
    try mp3(dir, "02 b.mp3", frames: 40, track: "2")
    try mp3(dir, "03 b again.mp3", frames: 40, track: "2")
    try sidecar(dir, "03 b again.mp3", "copy")
    let out = try Mender.mendParts(in: dir, order: .tracks, dryRun: false)
    #expect(!(try names(dir).contains("03 b again.mp3.bookmend-undo.json")))
    let undo = try JSONDecoder().decode(PartsUndoFile.self, from: Data(contentsOf: out.undoFile!))
    #expect(undo.trashed.first?.sidecarTrashURL != nil)
    let notes = try Mender.unmendParts(in: dir)
    #expect(notes.isEmpty)
    #expect(text(dir, "03 b again.mp3.bookmend-undo.json") == "copy")
}
