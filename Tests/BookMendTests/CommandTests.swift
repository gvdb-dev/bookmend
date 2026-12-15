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
    #expect(run(["--version"]).out == "bookmend 0.1.0\n")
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
    #expect(first.lines.count == 1)
    #expect(first.lines[0].hasPrefix("\(url.path): "))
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
    #expect(r.lines.first?.contains("would") == true)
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
    #expect(try exec(["--version"]) == (0, "bookmend 0.1.0\n"))
    #expect(try exec(["listen", url.path]).0 == 1)
    #expect(try exec(["mend", url.path]).0 == 0)
    let undoBytes = try Data(contentsOf: undoURL(url))
    let again = try exec(["mend", url.path])
    #expect(again.0 == 0 && again.1.isEmpty)
    #expect(try Data(contentsOf: undoURL(url)) == undoBytes)
    #expect(try exec(["listen", url.path]).0 == 0)
}
