import Foundation
import Testing
@testable import BookMend
@testable import BookMendCLI
import BookMendFixtures

// MARK: Helpers

/// Finds the test bundle, which is built beside the `bookmend` product.
private final class BundleAnchor {}

private final class Capture {
    var out = ""
    var err = ""
    var console: Console {
        Console(out: { self.out += $0 }, err: { self.err += $0 }, errIsTTY: false)
    }
    var outLines: [String] { out.split(separator: "\n").map(String.init) }
}

private func makeFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("bookmend-cli-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@discardableResult
private func damaged(in folder: URL, _ name: String = "book.m4a") throws -> URL {
    let url = folder.appendingPathComponent(name)
    try Fixtures.makeAAC(at: url, seconds: 30)
    try Fixtures.corrupt(url, packets: 200..<210)
    return url
}

private func run(_ args: [String]) -> (code: Int32, out: String, err: String, lines: [String]) {
    let capture = Capture()
    let code = bookmend(arguments: args, console: capture.console)
    return (code, capture.out, capture.err, capture.outLines)
}

private func undoURL(_ url: URL) -> URL {
    url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + ".bookmend-undo.json")
}

/// What an `unmend` sent to the Trash, so a test can take it out again.
private final class TrashLog {
    var urls: [URL] = []
    func clean() { for u in urls { try? FileManager.default.removeItem(at: u) } }
}

/// `unmend` with `args`, every file it sends to the Trash noted in `log`. `trash`, when given,
/// stands in for the Trash.
private func runUnmend(_ args: [String], _ log: TrashLog, trash: ((URL) throws -> URL?)? = nil)
    -> (code: Int32, out: String, err: String, lines: [String]) {
    guard case .run(let options) = parseArguments(["unmend"] + args) else { return (2, "", "not a run", []) }
    let capture = Capture()
    let runner = Runner(options, capture.console)
    runner.moveToTrash = trash ?? { url in
        let trashed = try Runner.trash(url)
        if let trashed { log.urls.append(trashed) }
        return trashed
    }
    let code = runner.run()
    return (code, capture.out, capture.err, capture.outLines)
}

// MARK: Parsing

@Test func parsesMendWithOnlyAndOrder() throws {
    guard case .run(let o) = parseArguments(["mend", "a.m4b", "dir", "--only", "silence,parts", "--order", "names", "--dry-run", "--json"]) else {
        Issue.record("expected a run"); return
    }
    #expect(o.command == .mend)
    #expect(o.paths == ["a.m4b", "dir"])
    #expect(o.mends == [.silence, .parts])
    #expect(o.order == .names)
    #expect(o.dryRun && o.json && !o.allowReencode)

    guard case .run(let plain) = parseArguments(["mend", "a.m4b"]) else { Issue.record("expected a run"); return }
    #expect(plain.mends == [.silence, .index, .length, .chapters, .parts])
    guard case .run(let more) = parseArguments(["mend", "a.m4b", "--allow-reencode"]) else { Issue.record("expected a run"); return }
    #expect(more.mends == [.silence, .index, .length, .chapters, .parts, .reencode])
    guard case .run(let only) = parseArguments(["mend", "a.m4b", "--only=reencode", "--allow-reencode"]) else { Issue.record("expected a run"); return }
    #expect(only.mends == [.reencode])
}

@Test func unknownOptionIsUsageError() throws {
    for args in [["check", "a.m4b", "--frobnicate"], [], ["check"], ["dance", "a.m4b"],
                 ["mend", "a.m4b", "--only", "nonsense"], ["mend", "a.m4b", "--only", "reencode"],
                 ["mend", "a.m4b", "--order", "random"], ["check", "a.m4b", "--dry-run"], ["mend", "a.m4b", "--only"]] {
        guard case .usage = parseArguments(args) else { Issue.record("not a usage error: \(args)"); continue }
    }
    let r = run(["check", "a.m4b", "--frobnicate"])
    #expect(r.code == 2)
    #expect(r.out.isEmpty)
    #expect(r.err.contains("--frobnicate"))
    #expect(run(["--version"]).out == "bookmend 0.2.0\n")
    #expect(run(["--help"]).code == 0)
}

// MARK: Output

@Test func checkPrintsOneLinePerFinding() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("odd.m4a")
    try Fixtures.makeAAC(at: url, seconds: 30)
    try Fixtures.moveIndexToEnd(url)
    try Fixtures.setMovieDuration(url, seconds: 90)
    let expected = try QuickCheck.findings(for: url)
    #expect(expected.count == 2)
    let r = run(["check", url.path])
    #expect(r.lines == expected.map { "\(url.path): \($0.sentence)" })
    #expect(r.code == 1)
}

@Test func jsonIsValidAndComplete() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = try damaged(in: dir)
    let r = run(["listen", url.path, "--json"])
    #expect(r.code == 1)
    let parsed = try #require(try JSONSerialization.jsonObject(with: Data(r.out.utf8)) as? [[String: Any]])
    #expect(parsed.count == 1)
    #expect(Set(parsed[0].keys) == ["file", "findings", "mended", "refused"])
    #expect(parsed[0]["file"] as? String == url.path)
    let finding = try #require((parsed[0]["findings"] as? [[String: Any]])?.first)
    #expect(Set(finding.keys) == ["fault", "detail", "spans", "severity"])
    #expect(finding["fault"] as? String == "soundDamaged")
    #expect(finding["severity"] as? String == "fewWords")
    #expect((finding["spans"] as? [[String: Any]])?.count == 1)

    let plain = run(["listen", url.path])
    #expect(plain.lines.count == 1)
    #expect(plain.lines[0].hasPrefix("\(url.path): Sound damaged at"))
    #expect(plain.lines[0].contains("A few words are lost"))
    #expect(plain.lines[0].contains("0:00:"))
}

@Test func exitIsOneWhenSomethingIsFound() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let clean = dir.appendingPathComponent("clean.m4a")
    try Fixtures.makeAAC(at: clean, seconds: 5)
    #expect(run(["check", clean.path]).code == 0)
    #expect(run(["listen", clean.path]).code == 0)
    let odd = dir.appendingPathComponent("odd.m4a")
    try Fixtures.makeAAC(at: odd, seconds: 5)
    try Fixtures.moveIndexToEnd(odd)
    #expect(run(["check", odd.path]).code == 1)
    #expect(run(["check", clean.path, odd.path]).code == 1)
    let missing = run(["check", dir.appendingPathComponent("nope.m4a").path, clean.path])
    #expect(missing.code == 2)
    #expect(missing.err.contains("nope.m4a: "))
    let text = dir.appendingPathComponent("notes.txt")
    try Data("hi".utf8).write(to: text)
    #expect(run(["check", text.path]).code == 2)
}

// MARK: Mend and unmend

@Test func mendWritesUndoAndUnmendRestores() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = try damaged(in: dir)
    let original = try Data(contentsOf: url)
    let first = run(["mend", url.path])
    #expect(first.code == 0)
    // The damage that was found, then what was done about it.
    #expect(first.lines.count == 2)
    #expect(first.lines.allSatisfy { $0.hasPrefix("\(url.path): ") })
    #expect(first.lines[0].contains("Sound damaged"))
    #expect(first.lines[1].contains("replaced the damaged sound"))
    #expect(FileManager.default.fileExists(atPath: undoURL(url).path))
    #expect(try Data(contentsOf: url) != original)

    // A second mend finds nothing and writes no new undo file.
    let undoBytes = try Data(contentsOf: undoURL(url))
    let second = run(["mend", url.path])
    #expect(second.code == 0 && second.out.isEmpty)
    #expect(try Data(contentsOf: undoURL(url)) == undoBytes)

    let back = run(["unmend", url.path])
    #expect(back.code == 0)
    #expect(try Data(contentsOf: url) == original)
    #expect(!FileManager.default.fileExists(atPath: undoURL(url).path))
}

@Test func mendRefusesWhileAnUndoFileIsThere() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = try damaged(in: dir)
    #expect(run(["mend", url.path]).code == 0)
    try Fixtures.corrupt(url, packets: 100..<105)
    let damagedAgain = try Data(contentsOf: url)
    let r = run(["mend", url.path])
    #expect(r.code == 1)
    #expect(r.out.contains("an earlier mend can be undone first: bookmend unmend"))
    #expect(try Data(contentsOf: url) == damagedAgain)
}

@Test func unmendRefusesAChangedFile() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = try damaged(in: dir)
    #expect(run(["mend", url.path]).code == 0)
    let handle = try FileHandle(forUpdating: url)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data([0]))
    try handle.close()
    let changed = try Data(contentsOf: url)
    let r = run(["unmend", url.path])
    #expect(r.code == 1)
    #expect(r.out.contains("changed since"))
    #expect(try Data(contentsOf: url) == changed)
    #expect(FileManager.default.fileExists(atPath: undoURL(url).path))
}

@Test func dryRunWritesNothingAndListsChapters() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = try damaged(in: dir)
    let before = try Data(contentsOf: url)
    let r = run(["mend", url.path, "--dry-run"])
    #expect(r.code == 1)
    #expect(r.lines.contains { $0.contains("would replace the damaged sound") })
    #expect(try Data(contentsOf: url) == before)
    #expect(!FileManager.default.fileExists(atPath: undoURL(url).path))
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).count == 1)
}

// MARK: Folders and parts

@Test func foldersAreWalkedAndPartsNeedAnOrder() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let book = dir.appendingPathComponent("Book")
    try FileManager.default.createDirectory(at: book, withIntermediateDirectories: true)
    for (name, track) in [("a.m4a", 2), ("b.m4a", 1)] {
        let url = book.appendingPathComponent(name)
        try Fixtures.makeAAC(at: url, seconds: 2 + Double(track))
        try Fixtures.setMP4TrackNumbers(url, track: track, total: 2)
    }
    try Data("x".utf8).write(to: book.appendingPathComponent(".hidden.m4a"))
    let r = run(["check", dir.path])
    #expect(r.code == 1)
    #expect(r.lines.contains { $0.hasPrefix(book.path + ": ") && $0.contains("wrong order") })

    let mended = run(["mend", dir.path])
    #expect(mended.code == 1)
    #expect(mended.out.contains("add --order tracks or --order names to mend"))
    #expect(!FileManager.default.fileExists(atPath: book.appendingPathComponent("1 - b.m4a").path))

    let dry = run(["mend", dir.path, "--order", "tracks", "--dry-run"])
    #expect(dry.out.contains("would rename"))
    #expect(try FileManager.default.contentsOfDirectory(atPath: book.path).filter { !$0.hasPrefix(".") }.sorted() == ["a.m4a", "b.m4a"])

    let done = run(["mend", dir.path, "--order", "tracks"])
    #expect(done.code == 0)
    #expect(try FileManager.default.contentsOfDirectory(atPath: book.path).filter { !$0.hasPrefix(".") }.sorted() == ["1 - b.m4a", "2 - a.m4a"])
    let undone = run(["unmend", dir.path])
    #expect(undone.code == 0)
    #expect(try FileManager.default.contentsOfDirectory(atPath: book.path).filter { !$0.hasPrefix(".") }.sorted() == ["a.m4a", "b.m4a"])
}

// MARK: The built program

@Test func binaryRunsEndToEnd() throws {
    let binary = Bundle(for: BundleAnchor.self).bundleURL.deletingLastPathComponent().appendingPathComponent("bookmend")
    try #require(FileManager.default.isExecutableFile(atPath: binary.path), "built product not found at \(binary.path)")
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = try damaged(in: dir)

    func exec(_ args: [String]) throws -> (Int32, String) {
        let p = Process()
        p.executableURL = binary
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }
    #expect(try exec(["--version"]) == (0, "bookmend 0.2.0\n"))
    #expect(try exec(["listen", url.path]).0 == 1)
    #expect(try exec(["mend", url.path]).0 == 0)
    let undoBytes = try Data(contentsOf: undoURL(url))
    let again = try exec(["mend", url.path])
    #expect(again.0 == 0 && again.1.isEmpty)
    #expect(try Data(contentsOf: undoURL(url)) == undoBytes)
    #expect(try exec(["listen", url.path]).0 == 0)
}

@Test func listenReportsAFileThatIsNotHandledInsteadOfFailing() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let source = dir.appendingPathComponent("plain.m4a")
    let url = dir.appendingPathComponent("fragmented.m4a")
    try Fixtures.makeAAC(at: source, seconds: 5)
    try MP4Surgery.appendMoof(from: source, to: url)
    try FileManager.default.removeItem(at: source)
    let r = run(["listen", url.path, "--json"])
    #expect(r.code == 1)
    let parsed = try #require(try JSONSerialization.jsonObject(with: Data(r.out.utf8)) as? [[String: Any]])
    #expect(parsed.count == 1)
    let faults = (parsed[0]["findings"] as? [[String: Any]])?.map { $0["fault"] as? String }
    #expect(faults == ["notHandled"])
    #expect(run(["listen", url.path]).lines.count == 1)
    let mended = run(["mend", url.path])
    #expect(mended.code == 1 && mended.out.contains("not mended"))
}

@Test func anUnreadableFileAndAFaultyOneExitTwoAndTheRunGoesOn() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let odd = dir.appendingPathComponent("odd.m4a")
    try Fixtures.makeAAC(at: odd, seconds: 5)
    try Fixtures.moveIndexToEnd(odd)
    let broken = dir.appendingPathComponent("broken.m4a")
    try Data("not an mp4 at all".utf8).write(to: broken)
    let r = run(["check", broken.path, odd.path, "--json"])
    #expect(r.code == 2)
    #expect(r.err.contains("broken.m4a: "))
    let parsed = try #require(try JSONSerialization.jsonObject(with: Data(r.out.utf8)) as? [[String: Any]])
    #expect(parsed.map { $0["file"] as? String } == [odd.path])
}

@Test func dryRunListsThePlannedChapters() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("book.m4b")
    try Fixtures.makeAAC(at: url, seconds: 30)
    try Fixtures.addQuickTimeChapters(url, [(0, "A"), (10, "B"), (10, "C"), (20, "D")])
    try Fixtures.addNeroChapters(url, [(0, "Alpha"), (10, "Beta"), (20, "Gamma")])
    let before = try Data(contentsOf: url)
    let r = run(["mend", url.path, "--dry-run", "--only", "chapters"])
    #expect(r.code == 1)
    #expect(r.out.contains("the chapters would be:"))
    #expect(r.out.contains("0:00:10  Beta"))
    #expect(r.out.contains("0:00:20  Gamma"))
    #expect(try Data(contentsOf: url) == before)
}

@Test func unmendWorksOnAPartAfterTheFolderWasMended() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let a = dir.appendingPathComponent("a.m4a")
    let b = dir.appendingPathComponent("b.m4a")
    for (url, track, seconds) in [(a, 2, 30.0), (b, 1, 20.0)] {
        try Fixtures.makeAAC(at: url, seconds: seconds)
        try Fixtures.setMP4TrackNumbers(url, track: track, total: 2)
    }
    try Fixtures.corrupt(a, packets: 200..<210)
    let damagedBytes = try Data(contentsOf: a)
    #expect(run(["mend", dir.path, "--order", "tracks"]).code == 0)
    let renamed = dir.appendingPathComponent("2 - a.m4a")
    #expect(FileManager.default.fileExists(atPath: renamed.path))
    #expect(FileManager.default.fileExists(atPath: undoURL(renamed).path))
    #expect(!FileManager.default.fileExists(atPath: undoURL(a).path))
    let r = run(["unmend", renamed.path])
    #expect(r.code == 0)
    // The mended sound is back to the damaged bytes the file had before.
    #expect(try SafeUpdate.sha256(of: renamed) == (try { () -> String in
        let t = dir.appendingPathComponent("copy.m4a"); try damagedBytes.write(to: t); defer { try? FileManager.default.removeItem(at: t) }
        return try SafeUpdate.sha256(of: t) }()))
    // And folder unmend puts the names back.
    #expect(run(["unmend", dir.path]).code == 0)
    #expect(FileManager.default.fileExists(atPath: a.path))
}

@Test func aStopRequestAbandonsTheRunWithExit130() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = try damaged(in: dir)
    let before = try Data(contentsOf: url)
    let capture = Capture()
    var console = capture.console
    console.isCancelled = { true }
    #expect(bookmend(arguments: ["mend", url.path], console: console) == 130)
    #expect(try Data(contentsOf: url) == before)
    #expect(!FileManager.default.fileExists(atPath: undoURL(url).path))
}

@Test func optionsCanEndAndFlagsTakeNoValueUnlessTheyShould() throws {
    guard case .run(let o) = parseArguments(["check", "--", "--odd name.m4a"]) else { Issue.record("expected a run"); return }
    #expect(o.paths == ["--odd name.m4a"])
    for args in [["check", "a", "--json=yes"], ["mend", "a", "--dry-run=1"], ["mend", "a", "--allow-reencode=x"]] {
        guard case .usage = parseArguments(args) else { Issue.record("not a usage error: \(args)"); continue }
    }
}

@Test func theSameFileGivenTwiceIsDoneOnce() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("odd.m4a")
    try Fixtures.makeAAC(at: url, seconds: 5)
    try Fixtures.moveIndexToEnd(url)
    let r = run(["check", url.path, dir.path, dir.path + "/../" + dir.lastPathComponent + "/odd.m4a"])
    #expect(r.lines.count == 1)
}

// MARK: Mixed formats across the parts of a book

/// Runs the command on a thread of its own: a re-encode blocks, so it is kept off the cooperative pool.
private func runOffPool(_ args: [String]) async -> (code: Int32, out: String, err: String, lines: [String]) {
    final class Box: @unchecked Sendable { var value: (Int32, String, String, [String])? }
    let box = Box()
    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
        Thread { box.value = run(args); done.resume() }.start()
    }
    let v = box.value!
    return (v.0, v.1, v.2, v.3)
}

@Test func aBookWithAnOddPartIsReencodedOnlyWithTheFlag() async throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let odd = dir.appendingPathComponent("02.m4a")
    try Fixtures.makeAAC(at: dir.appendingPathComponent("01.m4a"), seconds: 6)
    try Fixtures.makeAAC(at: odd, seconds: 3, sampleRate: 22050, channels: 1)
    try Fixtures.makeAAC(at: dir.appendingPathComponent("03.m4a"), seconds: 7)
    let oddBytes = try Data(contentsOf: odd)

    let refused = await runOffPool(["mend", dir.path])
    #expect(refused.code == 1)
    #expect(refused.out.contains("not mended: mixed formats: re-encoding loses quality; run with --allow-reencode"))
    #expect(try Data(contentsOf: odd) == oddBytes)

    let dry = await runOffPool(["mend", dir.path, "--allow-reencode", "--dry-run"])
    #expect(dry.code == 1)
    #expect(dry.out.contains("would re-encode 02.m4a to the format of the rest of the book"))
    #expect(try Data(contentsOf: odd) == oddBytes)

    let done = await runOffPool(["mend", dir.path, "--allow-reencode", "--json"])
    #expect(done.code == 0)
    let reports = try JSONDecoder().decode([FileReport].self, from: Data(done.out.utf8))
    let book = try #require(reports.first { $0.file == dir.path })
    #expect(book.mended == [.mixedFormats] && book.refused.isEmpty)
    let kept = dir.appendingPathComponent("02.before-bookmend.m4a")
    #expect(try Data(contentsOf: kept) == oddBytes)
    #expect(try MP4Audio(odd).config?.sampleRate == 44100)
    #expect(run(["check", dir.path]).code == 0)
}

@Test func aCleanMP3IsNotRefusedTheIndexAndLengthMends() throws {
    let folder = try makeFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let mp3 = folder.appendingPathComponent("clean.mp3")
    try Fixtures.makeMP3(frames: 50).write(to: mp3)
    let before = try Data(contentsOf: mp3)

    let plain = run(["mend", mp3.path])
    #expect(plain.code == 0)
    #expect(plain.out.isEmpty)
    #expect(plain.err.isEmpty)

    let named = run(["mend", mp3.path, "--only", "index,silence"])
    #expect(named.code == 0)
    #expect(named.out.isEmpty)
    #expect(named.err == "\(mp3.path): index and length are not checked in MP3 files\n")

    let json = run(["mend", mp3.path, "--only=length", "--json"])
    #expect(json.code == 0)
    #expect(json.err == "\(mp3.path): index and length are not checked in MP3 files\n")
    let reports = try JSONSerialization.jsonObject(with: Data(json.out.utf8)) as? [[String: Any]]
    #expect((reports?.first?["refused"] as? [Any])?.isEmpty == true)

    #expect(try Data(contentsOf: mp3) == before)
    #expect(!FileManager.default.fileExists(atPath: undoURL(mp3).path))
}

/// A mend that stopped after its undo file was written and before the swap: the original is at
/// its name, with an undo record whose sha256After matches nothing.
private func unfinishedMend(in folder: URL) throws -> (url: URL, original: Data) {
    let url = try damaged(in: folder)
    let original = try Data(contentsOf: url)
    #expect(run(["mend", url.path]).code == 0)
    try original.write(to: url)
    return (url, original)
}

@Test func mendRemovesAnUndoFileFromAMendThatNeverFinished() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (url, original) = try unfinishedMend(in: dir)

    let r = run(["mend", url.path])
    #expect(r.code == 0)
    #expect(r.lines.contains("\(url.path): removed an undo file from a mend that never finished"))
    #expect(r.lines.contains { $0.contains("replaced the damaged sound") })
    #expect(try Data(contentsOf: url) != original)
    #expect(run(["unmend", url.path]).code == 0)
    #expect(try Data(contentsOf: url) == original)
}

@Test func unmendRemovesAnUndoFileFromAMendThatNeverFinished() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (url, original) = try unfinishedMend(in: dir)

    let r = run(["unmend", url.path])
    #expect(r.code == 0)
    #expect(r.lines == ["\(url.path): removed an undo file from a mend that never finished"])
    #expect(!FileManager.default.fileExists(atPath: undoURL(url).path))
    #expect(try Data(contentsOf: url) == original)
}

// MARK: Book by book

@Test func versionIs020() throws {
    let r = run(["--version"])
    #expect(r.code == 0)
    #expect(r.out == "bookmend 0.2.0\n")
}

@Test func checkOfLooseLibraryReportsNoParts() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    // Three books of one file each, each with its own album, one in another format.
    for (name, album, rate, channels) in [("a.m4b", "Emma", 44100.0, 2), ("b.m4b", "Persuasion", 22050.0, 1), ("c.m4b", "Sanditon", 44100.0, 2)] {
        let url = dir.appendingPathComponent(name)
        try Fixtures.makeAAC(at: url, seconds: 3, sampleRate: rate, channels: channels)
        try Fixtures.setMP4Album(url, album)
    }
    let r = run(["check", dir.path, "--json"])
    #expect(r.code == 0)
    let reports = try JSONDecoder().decode([FileReport].self, from: Data(r.out.utf8))
    #expect(reports.map(\.file) == ["a.m4b", "b.m4b", "c.m4b"].map { dir.appendingPathComponent($0).path })
    let faults = reports.flatMap(\.findings).map(\.fault)
    #expect(!faults.contains(.partsOrder) && !faults.contains(.mixedFormats))
}

@Test func checkOfDiscBookIsOneBook() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let dracula = dir.appendingPathComponent("Dracula")
    for disc in ["CD1", "CD2"] {
        let folder = dracula.appendingPathComponent(disc)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in ["01.m4a", "02.m4a"] { try Fixtures.makeAAC(at: folder.appendingPathComponent(name), seconds: 2) }
    }
    let r = run(["check", dir.path, "--json"])
    let reports = try JSONDecoder().decode([FileReport].self, from: Data(r.out.utf8))
    let books = reports.filter { $0.files != nil }
    #expect(books.map(\.file) == [dracula.path])
    #expect(books.first?.files == ["CD1/01.m4a", "CD1/02.m4a", "CD2/01.m4a", "CD2/02.m4a"])
    #expect(!reports.contains { $0.file.hasSuffix("CD1") || $0.file.hasSuffix("CD2") })
    // The files of a single-file check carry no list of parts.
    let parsed = try #require(try JSONSerialization.jsonObject(with: Data(r.out.utf8)) as? [[String: Any]])
    #expect(parsed.filter { $0["files"] != nil }.count == 1)
}

@Test func unmendReadsOldJournal() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let book = dir.appendingPathComponent("Book")
    try FileManager.default.createDirectory(at: book, withIntermediateDirectories: true)
    for (name, track) in [("a.m4a", 2), ("b.m4a", 1)] {
        let url = book.appendingPathComponent(name)
        try Fixtures.makeAAC(at: url, seconds: 2 + Double(track))
        try Fixtures.setMP4TrackNumbers(url, track: track, total: 2)
    }
    // 0.1.0 wrote its journal as .bookmend-parts-undo.json in the folder.
    _ = try Mender.mendParts(in: book, order: .tracks, dryRun: false)
    let journal = book.appendingPathComponent(".bookmend-parts-undo.json")
    #expect(FileManager.default.fileExists(atPath: journal.path))
    let r = run(["unmend", dir.path])
    #expect(r.code == 0)
    #expect(r.lines.contains("\(book.path): the parts are back under their old names"))
    #expect(try FileManager.default.contentsOfDirectory(atPath: book.path).sorted() == ["a.m4a", "b.m4a"])
}

@Test func unmendPutsBackReencode() async throws {
    let dir = try makeFolder()
    let log = TrashLog()
    defer { log.clean(); try? FileManager.default.removeItem(at: dir) }
    let odd = dir.appendingPathComponent("02.m4a")
    try Fixtures.makeAAC(at: dir.appendingPathComponent("01.m4a"), seconds: 6)
    try Fixtures.makeAAC(at: odd, seconds: 3, sampleRate: 22050, channels: 1)
    try Fixtures.makeAAC(at: dir.appendingPathComponent("03.m4a"), seconds: 7)
    let oddBytes = try Data(contentsOf: odd)
    let kept = dir.appendingPathComponent("02.before-bookmend.m4a")

    #expect(await runOffPool(["mend", dir.path, "--allow-reencode"]).code == 0)
    let reencoded = try Data(contentsOf: odd)
    #expect(reencoded != oddBytes)
    let back = runUnmend([dir.path], log)
    #expect(back.code == 0)
    #expect(back.lines.contains("\(odd.path): put back the original from before the re-encode"))
    #expect(back.lines.contains("\(odd.path): the file that was at 02.m4a is in the Trash"))
    #expect(try Data(contentsOf: odd) == oddBytes)
    #expect(!FileManager.default.fileExists(atPath: kept.path))
    // Found by a walk, the file that was there goes to the Trash, not away.
    #expect(log.urls.count == 1)
    #expect(try log.urls.map { try Data(contentsOf: $0) } == [reencoded])

    // Named on its own, the same; with nothing kept, there is nothing to undo.
    #expect(await runOffPool(["mend", dir.path, "--allow-reencode"]).code == 0)
    #expect(run(["unmend", odd.path]).code == 0)
    #expect(try Data(contentsOf: odd) == oddBytes)
    let again = run(["unmend", odd.path, "--json"])
    #expect(again.code == 0)
    let reports = try JSONDecoder().decode([UnmendReport].self, from: Data(again.out.utf8))
    #expect(reports == [UnmendReport(file: odd.path, unmended: false, note: "nothing to undo")])
}

@Test func unmendOfAFolderKeepsAFileThatTookTheReencodedOnesPlace() throws {
    let dir = try makeFolder()
    let log = TrashLog()
    defer { log.clean(); try? FileManager.default.removeItem(at: dir) }
    let current = dir.appendingPathComponent("Book.m4b")
    let kept = dir.appendingPathComponent("Book.before-bookmend.m4b")
    try Fixtures.makeAAC(at: current, seconds: 3)
    try Fixtures.makeAAC(at: kept, seconds: 1)
    let fresh = try Data(contentsOf: current)
    let original = try Data(contentsOf: kept)

    let r = runUnmend([dir.path], log)
    #expect(r.code == 0, "\(r.out)")
    #expect(r.lines == ["\(current.path): put back the original from before the re-encode",
                        "\(current.path): the file that was at Book.m4b is in the Trash"])
    #expect(try Data(contentsOf: current) == original)
    #expect(try log.urls.map { try Data(contentsOf: $0) } == [fresh])
}

@Test func unmendOfAFolderRefusesWhenTheFileCannotGoToTheTrash() throws {
    let dir = try makeFolder()
    let log = TrashLog()
    defer { log.clean(); try? FileManager.default.removeItem(at: dir) }
    let current = dir.appendingPathComponent("Book.m4b")
    let kept = dir.appendingPathComponent("Book.before-bookmend.m4b")
    try Fixtures.makeAAC(at: current, seconds: 3)
    try Fixtures.makeAAC(at: kept, seconds: 1)
    let fresh = try Data(contentsOf: current)
    let original = try Data(contentsOf: kept)

    let r = runUnmend([dir.path, "--json"], log, trash: { _ in throw CocoaError(.fileWriteNoPermission) })
    #expect(r.code == 1)
    // A share with no Trash: the line says how to go on.
    let why = "the file at Book.m4b could not be moved to the Trash, so nothing was changed. "
        + "To replace it with the original, name the file on its own: bookmend unmend \(current.path)"
    let reports = try JSONDecoder().decode([UnmendReport].self, from: Data(r.out.utf8))
    #expect(reports == [UnmendReport(file: current.path, unmended: false, note: why)])
    #expect(try Data(contentsOf: current) == fresh)
    #expect(try Data(contentsOf: kept) == original)

    // Named on its own, the file is the user's choice: put back, as before.
    let named = runUnmend([current.path], log, trash: { _ in throw CocoaError(.fileWriteNoPermission) })
    #expect(named.code == 0, "\(named.out)")
    #expect(named.lines == ["\(current.path): put back the original from before the re-encode"])
    #expect(try Data(contentsOf: current) == original)
}

@Test func unmendThatCannotUndoItsTrashStepSaysWhereTheFileIs() throws {
    let dir = try makeFolder()
    let aside = try makeFolder()
    let log = TrashLog()
    defer { log.clean(); try? FileManager.default.removeItem(at: dir); try? FileManager.default.removeItem(at: aside) }
    let current = dir.appendingPathComponent("Book.m4b")
    let kept = dir.appendingPathComponent("Book.before-bookmend.m4b")
    try Fixtures.makeAAC(at: current, seconds: 3)
    try Fixtures.makeAAC(at: kept, seconds: 1)
    let fresh = try Data(contentsOf: current)
    // The Trash takes the file, the kept original goes before the revert, and the place the
    // Trash names is not there to move the file back from.
    let place = aside.appendingPathComponent("gone").appendingPathComponent("Book.m4b")
    let r = runUnmend([dir.path, "--json"], log, trash: { url in
        try FileManager.default.moveItem(at: url, to: aside.appendingPathComponent("Book.m4b"))
        try FileManager.default.removeItem(at: kept)
        return place
    })
    #expect(r.code == 1)
    let reports = try JSONDecoder().decode([UnmendReport].self, from: Data(r.out.utf8))
    let note = try #require(reports.first?.note)
    #expect(note.hasPrefix("the file that was at Book.m4b is in the Trash at \(place.path)."), "\(note)")
    #expect(!note.contains("nothing was changed"), "\(note)")
    #expect(try Data(contentsOf: aside.appendingPathComponent("Book.m4b")) == fresh)
}

@Test func unmendPutsBackRenamesAndReencodeTogether() async throws {
    let dir = try makeFolder()
    let log = TrashLog()
    defer { log.clean(); try? FileManager.default.removeItem(at: dir) }
    let names = ["a.m4a", "b.m4a", "c.m4a"]
    var before: [String: Data] = [:]
    for (name, track, rate, channels) in [("a.m4a", 2, 44100.0, 2), ("b.m4a", 1, 22050.0, 1), ("c.m4a", 3, 44100.0, 2)] {
        let url = dir.appendingPathComponent(name)
        try Fixtures.makeAAC(at: url, seconds: 3 + Double(track), sampleRate: rate, channels: channels)
        try Fixtures.setMP4TrackNumbers(url, track: track, total: 3)
        before[name] = try Data(contentsOf: url)
    }
    let done = await runOffPool(["mend", dir.path, "--order", "tracks", "--allow-reencode"])
    #expect(done.code == 0)
    #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("1 - b.before-bookmend.m4a").path))
    let back = runUnmend([dir.path], log)
    #expect(back.code == 0)
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() == names)
    for name in names { #expect(try Data(contentsOf: dir.appendingPathComponent(name)) == before[name]) }
}

/// Dracula/CD1 and Dracula/CD2, two parts each, the parts of CD2 out of order by track number.
private func discBook(in dir: URL) throws -> URL {
    let dracula = dir.appendingPathComponent("Dracula")
    for (disc, tracks) in [("CD1", [1, 2]), ("CD2", [2, 1])] {
        let folder = dracula.appendingPathComponent(disc)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (name, track) in zip(["01.m4a", "02.m4a"], tracks) {
            let url = folder.appendingPathComponent(name)
            try Fixtures.makeAAC(at: url, seconds: 2 + Double(track))
            try Fixtures.setMP4TrackNumbers(url, track: track, total: 2, disc: disc == "CD1" ? 1 : 2, discTotal: 2)
        }
    }
    return dracula
}

@Test func aDiscBookAndOneOfItsDiscsNamedTogetherAreOneBook() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let dracula = try discBook(in: dir)
    let cd1 = dracula.appendingPathComponent("CD1")
    for args in [[dracula.path, cd1.path], [cd1.path, dracula.path]] {
        let r = run(["check"] + args + ["--json"])
        let reports = try JSONDecoder().decode([FileReport].self, from: Data(r.out.utf8))
        #expect(reports.filter { $0.files != nil }.map(\.file) == [dracula.path], "\(args)")
    }

    let mended = run(["mend", cd1.path, dracula.path, "--order", "tracks", "--json"])
    let reports = try JSONDecoder().decode([FileReport].self, from: Data(mended.out.utf8))
    let books = reports.filter { $0.files != nil }
    #expect(books.map(\.file) == [dracula.path])
    // The names listed are the names the parts have now.
    for path in books.first?.files ?? [] {
        #expect(FileManager.default.fileExists(atPath: dracula.appendingPathComponent(path).path), "\(path)")
    }
    #expect(Mender.partsJournals(in: dracula).count == 1)
    #expect(Mender.partsJournals(in: cd1).isEmpty)
    #expect(run(["unmend", dir.path]).code == 0)
    for disc in ["CD1", "CD2"] {
        #expect(try FileManager.default.contentsOfDirectory(atPath: dracula.appendingPathComponent(disc).path).sorted()
            == ["01.m4a", "02.m4a"])
    }
}

@Test func mendOfLooseLibraryRenamesAndReencodesNothing() async throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    var before: [String: Data] = [:]
    for (name, album, rate, channels) in [("c.m4b", "Emma", 44100.0, 2), ("b.m4b", "Persuasion", 22050.0, 1), ("a.m4b", "Sanditon", 44100.0, 2)] {
        let url = dir.appendingPathComponent(name)
        try Fixtures.makeAAC(at: url, seconds: 3, sampleRate: rate, channels: channels)
        try Fixtures.setMP4Album(url, album)
        before[name] = try Data(contentsOf: url)
    }
    let r = await runOffPool(["mend", dir.path, "--order", "names", "--allow-reencode"])
    #expect(r.code == 0)
    #expect(r.out.isEmpty)
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() == ["a.m4b", "b.m4b", "c.m4b"])
    for (name, data) in before { #expect(try Data(contentsOf: dir.appendingPathComponent(name)) == data) }
}

@Test func unmendPutsBackAPartMendedAndReencodedInOneRun() async throws {
    let dir = try makeFolder()
    let log = TrashLog()
    defer { log.clean(); try? FileManager.default.removeItem(at: dir) }
    let odd = dir.appendingPathComponent("02.m4a")
    try Fixtures.makeAAC(at: dir.appendingPathComponent("01.m4a"), seconds: 6)
    try Fixtures.makeAAC(at: odd, seconds: 3, sampleRate: 22050, channels: 1)
    try Fixtures.moveIndexToEnd(odd)
    try Fixtures.makeAAC(at: dir.appendingPathComponent("03.m4a"), seconds: 7)
    var before: [String: Data] = [:]
    for name in try FileManager.default.contentsOfDirectory(atPath: dir.path) {
        before[name] = try Data(contentsOf: dir.appendingPathComponent(name))
    }

    let done = await runOffPool(["mend", dir.path, "--order", "names", "--allow-reencode"])
    #expect(done.code == 0, "\(done.out)")
    let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
    #expect(names.contains { $0.hasSuffix(".bookmend-undo.json") }, "\(names)")
    #expect(names.contains { $0.contains(".before-bookmend.") }, "\(names)")
    let back = runUnmend([dir.path], log)
    #expect(back.code == 0, "\(back.out)")
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() == before.keys.sorted())
    for (name, data) in before { #expect(try Data(contentsOf: dir.appendingPathComponent(name)) == data, "\(name)") }
}

@Test func unmendPutsBackAReencodeAndALaterMendInOneGo() async throws {
    let dir = try makeFolder()
    let log = TrashLog()
    defer { log.clean(); try? FileManager.default.removeItem(at: dir) }
    let odd = dir.appendingPathComponent("02.m4a")
    try Fixtures.makeAAC(at: dir.appendingPathComponent("01.m4a"), seconds: 6)
    try Fixtures.makeAAC(at: odd, seconds: 3, sampleRate: 22050, channels: 1)
    try Fixtures.makeAAC(at: dir.appendingPathComponent("03.m4a"), seconds: 7)
    var before: [String: Data] = [:]
    for name in try FileManager.default.contentsOfDirectory(atPath: dir.path) {
        before[name] = try Data(contentsOf: dir.appendingPathComponent(name))
    }

    #expect(await runOffPool(["mend", dir.path, "--only", "reencode", "--allow-reencode"]).code == 0)
    try Fixtures.setMovieDuration(odd, seconds: 30)
    let later = run(["mend", odd.path, "--only", "length"])
    #expect(later.code == 0, "\(later.out)")
    #expect(FileManager.default.fileExists(atPath: undoURL(odd).path))
    let back = runUnmend([dir.path], log)
    #expect(back.code == 0, "\(back.out)")
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() == before.keys.sorted())
    for (name, data) in before { #expect(try Data(contentsOf: dir.appendingPathComponent(name)) == data, "\(name)") }
}

@Test func aTimeThatCannotBeCountedIsShownAsUnknown() {
    #expect(BookMendCLI.clock(3725.9) == "1:02:05")
    for t in [Double.infinity, .nan, 1.8e19] { #expect(BookMendCLI.clock(t) == "?:??:??", "\(t)") }
}
