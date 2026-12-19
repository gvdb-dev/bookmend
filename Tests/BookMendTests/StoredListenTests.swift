// Only what an app outside the package can reach: no @testable here.
import BookMend
import BookMendFixtures
import Foundation
import Testing

/// What an app keeps of a listen, written out and read back as after a relaunch.
private struct Stored: Codable {
    var findings: [Finding]
    var damagedPackets: [Int]

    static func afterRelaunch(_ heard: ListenResult) throws -> ListenResult {
        let data = try JSONEncoder().encode(Stored(findings: heard.findings, damagedPackets: heard.damagedPackets))
        let kept = try JSONDecoder().decode(Stored.self, from: data)
        return ListenResult(findings: kept.findings, completed: true, listened: true, damagedPackets: kept.damagedPackets)
    }
}

private func folder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("bookmend-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func damaged(in dir: URL, mp3: Bool) throws -> URL {
    let url = dir.appendingPathComponent(mp3 ? "book.mp3" : "book.m4a")
    if mp3 {
        try Fixtures.makeMP3(frames: 100).write(to: url)
        try Fixtures.corruptMP3(url, frames: 40..<42)
    } else {
        try Fixtures.makeAAC(at: url, seconds: 30)
        try Fixtures.corrupt(url, packets: 200..<210)
    }
    return url
}

@Test(arguments: [false, true]) func aStoredListenMendsAsTheListenItselfDoes(mp3: Bool) throws {
    let dir = try folder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = try damaged(in: dir, mp3: mp3)
    let before = try Data(contentsOf: url)
    let heard = try ListenThrough.findings(for: url)
    #expect(!heard.damagedPackets.isEmpty)
    let stored = try Stored.afterRelaunch(heard)
    #expect(stored == heard)

    #expect(try Mender.mend(url, only: [.silence], dryRun: true, listen: stored).mended == [.soundDamaged])
    let outcome = try Mender.mend(url, only: [.silence], listen: stored)
    #expect(outcome.mended == [.soundDamaged])
    #expect(try ListenThrough.findings(for: url).findings.isEmpty)
    try Undo.revert(url, with: try #require(outcome.undo))
    #expect(try Data(contentsOf: url) == before)
}

@Test(arguments: [false, true]) func aStoredListenWithPacketsTheFileDoesNotHaveChangesNothing(mp3: Bool) throws {
    let dir = try folder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = try damaged(in: dir, mp3: mp3)
    let before = try Data(contentsOf: url)
    for packet in [-1, 10_000_000, Int.max, Int.min] {
        let wrong = ListenResult(findings: [], completed: true, listened: true, damagedPackets: [packet])
        #expect(throws: (any Error).self) { try Mender.mend(url, only: [.silence], listen: wrong) }
    }
    #expect(try Data(contentsOf: url) == before)
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == [url.lastPathComponent])
}
