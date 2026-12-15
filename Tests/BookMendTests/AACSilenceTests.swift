import Foundation
import Testing
@testable import BookMend
import BookMendFixtures

private func tempURL(_ name: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("bookmend-\(UUID().uuidString)-\(name)")
}

private func smallest(channels: Int) -> Int {
    (1...100).first { AACSilence.frame(channels: channels, size: $0) != nil }!
}

@Test func everySizeFromSmallestTo800IsExact() {
    for channels in [1, 2] {
        for size in smallest(channels: channels)...800 {
            let frame = AACSilence.frame(channels: channels, size: size)
            #expect(frame?.count == size, "channels \(channels) size \(size)")
        }
    }
}

@Test func tooSmallIsNil() {
    #expect(AACSilence.frame(channels: 2, size: 3) == nil)
    #expect(AACSilence.frame(channels: 1, size: 0) == nil)
    #expect(AACSilence.frame(channels: 3, size: 100) == nil)
    #expect(AACSilence.frame(channels: 0, size: 100) == nil)
}

@Test func framesDecodeToSilence() throws {
    for channels in [1, 2] {
        let url = tempURL("silence\(channels).m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        try Fixtures.makeAAC(at: url, seconds: 2, sampleRate: 44100, channels: channels)
        let config = try #require(try MP4Audio(url).config)
        #expect(config.channels == channels)
        for size in [33, 100, 360, 546] {
            let decoder = try PacketDecoder(aac: config)
            let frame = try #require(AACSilence.frame(channels: channels, size: size))
            for i in 0..<20 {
                let r = decoder.decode(frame)
                guard case .ok(let peak) = r else {
                    Issue.record("channels \(channels) size \(size) frame \(i) was \(r)")
                    continue
                }
                if i >= 2 { #expect(peak == 0, "channels \(channels) size \(size) frame \(i)") }
            }
        }
    }
}
