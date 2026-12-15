import Foundation
import Testing
@testable import BookMend
import BookMendFixtures

private func tempURL(_ name: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("bookmend-\(UUID().uuidString)-\(name)")
}

private func fixture(seconds: Double, corrupting ranges: [Range<Int>] = []) throws -> URL {
    let url = tempURL("listen.m4a")
    try Fixtures.makeAAC(at: url, seconds: seconds)
    for r in ranges { try Fixtures.corrupt(url, packets: r) }
    return url
}

@Test func findsOneSpanWithItsTimes() throws {
    let url = try fixture(seconds: 30, corrupting: [200..<210])
    defer { try? FileManager.default.removeItem(at: url) }
    let t = try MP4Audio(url).packets
    let result = try ListenThrough.findings(for: url)
    #expect(result.completed)
    #expect(result.findings.count == 1)
    let finding = try #require(result.findings.first)
    #expect(finding.fault == .soundDamaged)
    #expect(finding.spans.count == 1)
    let span = try #require(finding.spans.first)
    #expect(abs(span.start - t.times[200]) < 0.001)
    #expect(abs(span.end - (t.times[209] + t.packetDuration)) < 0.001)
    #expect(span.packets.contains(200) && span.packets.contains(209))
    #expect(Set(200..<210).isSubset(of: Set(result.damagedPackets)))
}

@Test func nearbyDamageIsOneSpan() throws {
    let url = try fixture(seconds: 30, corrupting: [100..<103, 108..<110])
    defer { try? FileManager.default.removeItem(at: url) }
    let result = try ListenThrough.findings(for: url)
    #expect(result.findings.count == 1)
    #expect(result.findings[0].spans.count == 1)
}

@Test func farDamageIsTwoSpans() throws {
    let url = try fixture(seconds: 30, corrupting: [100..<103, 500..<502])
    defer { try? FileManager.default.removeItem(at: url) }
    let result = try ListenThrough.findings(for: url)
    #expect(result.findings.count == 1)
    #expect(result.findings[0].spans.count == 2)
}

@Test func lastPacketsDamage() throws {
    let url = tempURL("ends.m4a")
    defer { try? FileManager.default.removeItem(at: url) }
    try Fixtures.makeAAC(at: url, seconds: 10)
    let mp4 = try MP4Audio(url)
    let n = mp4.packets.sizes.count
    try Fixtures.corrupt(url, packets: (n - 2)..<n)
    let spans = try #require(try ListenThrough.findings(for: url).findings.first).spans
    #expect(spans.count == 1)
    #expect(abs(spans[0].end - mp4.soundDuration) < 0.001)
}

@Test func earlyDamageAfterPrimingIsFound() throws {
    let url = try fixture(seconds: 10, corrupting: [3..<6])
    defer { try? FileManager.default.removeItem(at: url) }
    let t = try MP4Audio(url).packets
    let finding = try #require(try ListenThrough.findings(for: url).findings.first)
    #expect(finding.spans.count == 1)
    let span = finding.spans[0]
    #expect(span.packets.lowerBound == 3)
    #expect(span.packets.contains(5))
    #expect(abs(span.start - t.times[3]) <= t.packetDuration)
}

private func writeMP3(_ data: Data) throws -> URL {
    let url = tempURL("listen.mp3")
    try data.write(to: url)
    return url
}

@Test func mp3JunkIsNotDamage() throws {
    let url = try writeMP3(Fixtures.makeMP3(frames: 100, junkAfter: [40: 300]))
    defer { try? FileManager.default.removeItem(at: url) }
    #expect(try !MP3Audio(url).junk.isEmpty)
    let result = try ListenThrough.findings(for: url)
    #expect(result.findings.isEmpty)
    #expect(result.completed)
}

@Test func mp3BadFrameIsDamage() throws {
    var data = Fixtures.makeMP3(frames: 100)
    let probe = try writeMP3(data)
    let frame = try MP3Audio(probe).frames[50]
    try? FileManager.default.removeItem(at: probe)
    data.replaceSubrange((frame.offset + 4)..<(frame.offset + frame.size), with: Data(repeating: 0xFF, count: frame.size - 4))
    let url = try writeMP3(data)
    defer { try? FileManager.default.removeItem(at: url) }
    let mp3 = try MP3Audio(url)
    #expect(mp3.frames.count == 100)
    let result = try ListenThrough.findings(for: url)
    #expect(result.damagedPackets.contains(50))
    let span = try #require(result.findings.first?.spans.first)
    #expect(abs(span.start - mp3.frames[50].time) < 0.001)
    #expect(span.end > span.start)
}

@Test func mixedSampleEntriesAreFound() throws {
    let url = try fixture(seconds: 5)
    defer { try? FileManager.default.removeItem(at: url) }
    try Fixtures.addSecondSampleEntry(url)
    #expect(try MP4Audio(url).sampleEntryCount == 2)
    let result = try ListenThrough.findings(for: url)
    #expect(result.findings.map(\.fault) == [.mixedFormats])
    #expect(result.findings[0].detail == "2 sample descriptions")
    #expect(result.completed)
}

@Test func switchedDescriptionPacketsAreNotDamage() throws {
    let url = try fixture(seconds: 30)
    defer { try? FileManager.default.removeItem(at: url) }
    try Fixtures.addSecondSampleEntry(url)
    let chunks = try MP4Audio(url).packets.descriptionIndices.count
    #expect(chunks > 0)
    // Switch the later chunks (from chunk 3) to description 2.
    try Fixtures.useSecondDescription(from: 3, url)
    let indices = try MP4Audio(url).packets.descriptionIndices
    #expect(indices.first == 1 && indices.last == 2)
    let result = try ListenThrough.findings(for: url)
    #expect(result.findings.map(\.fault) == [.mixedFormats])
    #expect(result.damagedPackets.isEmpty)
    #expect(result.listened)
}

@Test func unhandledSoundIsNotListenedTo() throws {
    let url = tempURL("three.m4a")
    defer { try? FileManager.default.removeItem(at: url) }
    try Fixtures.makeAAC(at: url, seconds: 2)
    // Make the AudioSpecificConfig (12 10: AAC-LC, 44.1 kHz, 2 channels) say 3 channels.
    var data = try Data(contentsOf: url)
    let asc = try #require(data.range(of: Data([0x12, 0x10])))
    data[asc.lowerBound + 1] = 0x18
    try data.write(to: url)
    #expect(try MP4Audio(url).config?.channels == 3)
    let result = try ListenThrough.findings(for: url)
    #expect(result.completed)
    #expect(!result.listened)
    #expect(result.findings.map(\.fault) == [.notHandled])
}

@Test func cancelStopsAndSaysSo() throws {
    let url = try fixture(seconds: 10)
    defer { try? FileManager.default.removeItem(at: url) }
    var checks = 0
    let result = try ListenThrough.findings(for: url, isCancelled: { checks += 1; return checks > 20 })
    #expect(!result.completed)
    #expect(!result.listened)
}

@Test func progressIsBoundedAndEndsAtOne() throws {
    let url = try fixture(seconds: 10)
    defer { try? FileManager.default.removeItem(at: url) }
    var seen: [Double] = []
    _ = try ListenThrough.findings(for: url, progress: { seen.append($0) })
    #expect(seen.count <= 101)
    #expect(seen.last == 1)
    #expect(seen == seen.sorted())
}

@Test func otherExtensionsThrow() throws {
    let url = tempURL("x.wav")
    try Data(count: 100).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    #expect(throws: (any Error).self) { try ListenThrough.findings(for: url) }
}

@Test func gentlePacePauses() throws {
    let url = try fixture(seconds: 10)
    defer { try? FileManager.default.removeItem(at: url) }
    let clock = ContinuousClock()
    // Fastest of three, so a busy machine does not make the plain run look slow.
    var full = Duration.seconds(1000)
    for _ in 0..<3 { full = min(full, try clock.measure { _ = try ListenThrough.findings(for: url) }) }
    let gentle = try clock.measure {
        _ = try ListenThrough.findings(for: url, pace: .gentle(burst: .milliseconds(5), pause: .milliseconds(20)))
    }
    #expect(gentle >= full * 3)
}
