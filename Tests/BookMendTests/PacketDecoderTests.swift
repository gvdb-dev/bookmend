import Foundation
import Testing
@testable import BookMend
import BookMendFixtures

private func tempURL(_ name: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("bookmend-\(UUID().uuidString)-\(name)")
}

private func packet(_ i: Int, of mp4: MP4Audio, in data: Data) -> Data {
    let o = mp4.packets.offsets[i]
    return Data(data[(data.startIndex + o)..<(data.startIndex + o + mp4.packets.sizes[i])])
}

@Test func cleanFixtureHasNoDamage() throws {
    let url = tempURL("clean.m4a")
    defer { try? FileManager.default.removeItem(at: url) }
    try Fixtures.makeAAC(at: url, seconds: 5)
    let mp4 = try MP4Audio(url)
    let data = try Data(contentsOf: url)
    let decoder = try PacketDecoder(aac: try #require(mp4.config))
    var loud = false
    for i in 0..<mp4.packets.sizes.count {
        let r = decoder.decode(packet(i, of: mp4, in: data))
        guard case .ok(let peak) = r else { Issue.record("packet \(i) was \(r)"); continue }
        if peak > 1000 { loud = true }
    }
    #expect(loud)
}

@Test func corruptedPacketsAreFoundExactly() throws {
    let url = tempURL("bad.m4a")
    defer { try? FileManager.default.removeItem(at: url) }
    try Fixtures.makeAAC(at: url, seconds: 5)
    try Fixtures.corrupt(url, packets: 200..<210)
    let mp4 = try MP4Audio(url)
    let data = try Data(contentsOf: url)
    let decoder = try PacketDecoder(aac: try #require(mp4.config))
    var damaged: [Int] = []
    for i in 0..<mp4.packets.sizes.count {
        if case .damaged = decoder.decode(packet(i, of: mp4, in: data)) {
            damaged.append(i)
            decoder.reset()
        }
    }
    let set = Set(damaged)
    #expect(Set(200..<210).isSubset(of: set))
    #expect(set.isSubset(of: Set(200..<212)))
    #expect(!set.contains(where: { $0 < 200 || $0 >= 212 }))
}

@Test func cleanHEAACFixtureHasNoDamage() throws {
    let url = tempURL("he.m4a")
    defer { try? FileManager.default.removeItem(at: url) }
    try Fixtures.makeAAC(at: url, seconds: 5, sampleRate: 44100, channels: 2, heAAC: true)
    let mp4 = try MP4Audio(url)
    let data = try Data(contentsOf: url)
    let decoder = try PacketDecoder(aac: try #require(mp4.config))
    var loud = false
    for i in 0..<mp4.packets.sizes.count {
        let r = decoder.decode(packet(i, of: mp4, in: data))
        guard case .ok(let peak) = r else { Issue.record("packet \(i) was \(r)"); continue }
        if peak > 1000 { loud = true }
    }
    #expect(loud)
}

@Test func zeroChannelsAreRefused() {
    #expect(throws: DecodeError.invalidChannels(0)) { try PacketDecoder(mp3SampleRate: 44100, channels: 0) }
}
