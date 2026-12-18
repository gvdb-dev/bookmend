import Foundation
import Testing
@testable import BookMend
import BookMendFixtures

private func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

/// A 4 h book (620,000 packets) with the index at the end, a wrong stated length and 200 Nero
/// chapters that disagree with 150 QuickTime ones: every mend but silence has work to plan.
private func longBook() throws -> URL {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("bookmend-plan-\(UUID().uuidString)")
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    let seed = dir.appendingPathComponent("seed.m4b")
    try Fixtures.makeAAC(at: seed, seconds: 60, channels: 1)
    let url = dir.appendingPathComponent("long.m4b")
    try Fixtures.repeatSound(seed, times: 240, to: url)
    try Fixtures.addNeroChapters(url, (0..<200).map { (Double($0) * 72, "Chapter \($0)") })
    try Fixtures.moveIndexToEnd(url)
    try Fixtures.setMovieDuration(url, seconds: 100)
    try Fixtures.addQuickTimeChapters(url, (0..<150).map { (Double($0) * 96, "Part \($0)") })
    return url
}

/// Planning reads the index (a few parses of the sample tables), never the sound: decoding the
/// 620,000 packets takes 6 to 13 s in a release build and about 2 minutes in a debug build. The
/// limit is counted in parses of this file, so it holds in both builds: about 3 parses' time in
/// a release build, 10 in a debug build, and over 300 with a decode.
@Test func planningTheMendsOfALongBookDecodesNothing() throws {
    let url = try longBook()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let seedPackets = try MP4Audio(url.deletingLastPathComponent().appendingPathComponent("seed.m4b")).packets.sizes.count
    var t = now()
    let audio = try MP4Audio(url)
    for _ in 0..<2 { _ = try MP4Audio(url) }
    let parse = (now() - t) / 3
    #expect(audio.packets.sizes.count == 240 * seedPackets)
    #expect(abs(audio.soundDuration - 14_400) < 30)

    t = now()
    let plan = try Mender.mend(url, only: [.index, .length, .chapters], dryRun: true)
    let chapters = try Mender.plannedChapters(for: url)
    // With silence too, given the listen-through the caller already has, as the app and the CLI do.
    let heard = ListenResult(findings: [], completed: true, listened: true, damagedPackets: [])
    let all = try Mender.mend(url, dryRun: true, listen: heard)
    let seconds = now() - t
    #expect(seconds < max(1, 25 * parse), "planning took \(seconds) s, one parse \(parse) s")

    #expect(plan.mended.contains(.indexAtEnd) && plan.mended.contains(.wrongLength))
    #expect(plan.mended.contains(.chaptersDisagree))
    #expect(chapters?.isEmpty == false)
    #expect(all.mended == plan.mended)
}
