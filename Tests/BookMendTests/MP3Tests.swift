import Foundation
import Testing
@testable import BookMend
import BookMendFixtures

private func write(_ data: Data) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("bookmend-\(UUID().uuidString).mp3")
    try data.write(to: url)
    return url
}

@Test func scansFramesAfterTheTag() throws {
    let url = try write(Fixtures.makeMP3(frames: 100))
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    let mp3 = try MP3Audio(url)
    #expect(mp3.frames.count == 100)
    #expect(mp3.frames[0].offset == Fixtures.mp3TagSize)
    #expect(mp3.frames.allSatisfy { $0.size == 417 || $0.size == 418 })
    #expect(mp3.junk.isEmpty)
    #expect(mp3.sampleRate == 44100)
    #expect(mp3.channels == 1)
    #expect(mp3.frames[0].sideInfoSize == 17)
    #expect(!mp3.frames[0].hasCRC)
    #expect(mp3.frames[1].offset == mp3.frames[0].offset + mp3.frames[0].size)
    #expect(abs(mp3.frames[50].time - 50 * 1152.0 / 44100) < 1e-9)
}

@Test func skipsTheXingFrame() throws {
    var data = Fixtures.makeMP3(frames: 20)
    let at = Fixtures.mp3TagSize + 4 + 17
    data.replaceSubrange(at..<at + 4, with: Data("Xing".utf8))
    let url = try write(data)
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    let mp3 = try MP3Audio(url)
    #expect(mp3.frames.count == 19)
    #expect(mp3.frames[0].offset == Fixtures.mp3TagSize + 418 || mp3.frames[0].offset == Fixtures.mp3TagSize + 417)
    #expect(mp3.frames[0].time == 0)
    #expect(mp3.junk.isEmpty)
}

@Test func findsJunk() throws {
    let url = try write(Fixtures.makeMP3(frames: 30, junkAfter: [10: 37]))
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    let mp3 = try MP3Audio(url)
    #expect(mp3.frames.count == 30)
    #expect(mp3.junk.count == 1)
    #expect(mp3.junk[0].count == 37)
    #expect(mp3.junk[0].lowerBound == mp3.frames[10].offset + mp3.frames[10].size)
    #expect(mp3.frames[11].offset == mp3.junk[0].upperBound)
}

@Test func falseSyncInsideJunkIsNotAFrame() throws {
    // Junk after frame 4 that holds a valid-looking header, not followed by another.
    let clean = Fixtures.makeMP3(frames: 10)
    let cleanURL = try write(clean)
    defer { try? FileManager.default.removeItem(at: cleanURL) }
    let frame4 = try MP3Audio(cleanURL).frames[4]
    let at = frame4.offset + frame4.size
    var junk = Data(count: 40)
    junk.replaceSubrange(5..<9, with: Data([0xFF, 0xFB, 0x90, 0xC4]))
    var data = clean
    data.insert(contentsOf: junk, at: at)
    let url = try write(data)
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    let mp3 = try MP3Audio(url)
    #expect(mp3.frames.count == 10)
    #expect(mp3.junk == [at..<at + 40])
}

@Test func readsMainDataBegin() throws {
    let url = try write(Fixtures.makeMP3(frames: 20, mainDataBegin: [3: 300, 7: 1, 8: 511]))
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    let mp3 = try MP3Audio(url)
    #expect(mp3.frames[3].mainDataBegin == 300)
    #expect(mp3.frames[7].mainDataBegin == 1)
    #expect(mp3.frames[8].mainDataBegin == 511)
    #expect(mp3.frames[0].mainDataBegin == 0)
    #expect(mp3.frames[4].mainDataBegin == 0)
}

@Test func otherLayersThrow() throws {
    var data = Data()
    for _ in 0..<10 {
        // MPEG-1 Layer II, 128 kbit/s, 44.1 kHz: 144 * 128000 / 44100 = 417 bytes
        data.append(Data([0xFF, 0xFD, 0x80, 0xC4]))
        data.append(Data(count: 413))
    }
    let url = try write(data)
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    #expect(throws: MP3Error.self) { try MP3Audio(url) }
}

@Test func silentFrameIsSameSizeAndDecodes() throws {
    // A frame with a CRC: header FF FA 90 C4, 2 CRC bytes, side info, main data.
    var crcFrame = Data([0xFF, 0xFA, 0x90, 0xC4])
    crcFrame.append(Data(count: 417 - 4))
    var data = Fixtures.makeMP3(frames: 5)
    let crcAt = data.count
    data.append(crcFrame)
    data.append(Fixtures.makeMP3(frames: 2).dropFirst(Fixtures.mp3TagSize))
    let url = try write(data)
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    let mp3 = try MP3Audio(url)
    let file = try MappedFile(url)
    let crc = try #require(mp3.frames.first { $0.offset == crcAt })
    #expect(crc.hasCRC)
    let plain = mp3.frames[2]
    let decoder = try PacketDecoder(mp3SampleRate: mp3.sampleRate, channels: mp3.channels)
    for like in [crc, plain] {
        let silent = MP3Silence.frame(like: like, in: file)
        #expect(silent.count == like.size)
        #expect(silent[1] & 1 == 1)
        #expect(silent[0] == 0xFF)
        #expect(silent.dropFirst(4).allSatisfy { $0 == 0 })
        #expect(decoder.decode(silent) == .ok(peak: 0))
    }
}

@Test func cleanMP3DecodesFromTheFirstFrameAndAfterAReset() throws {
    let url = try write(Fixtures.makeMP3(frames: 100))
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    let mp3 = try MP3Audio(url)
    let file = try MappedFile(url)
    let decoder = try PacketDecoder(mp3SampleRate: 44100, channels: 2)
    var statuses: [DecodeResult] = []
    for f in mp3.frames { statuses.append(decoder.decode(try file.bytes(f.offset..<f.offset + f.size))) }
    #expect(statuses.allSatisfy { if case .ok = $0 { true } else { false } }, "\(statuses.prefix(5))")
    decoder.reset()
    var again: [DecodeResult] = []
    for f in mp3.frames[50..<60] { again.append(decoder.decode(try file.bytes(f.offset..<f.offset + f.size))) }
    #expect(again.allSatisfy { if case .ok = $0 { true } else { false } }, "\(again)")
}

private func isOK(_ r: DecodeResult) -> Bool { if case .ok = r { true } else { false } }

private func decodeLoop(stereo: Bool, mainDataBegin: [Int: Int] = [:]) throws -> (first: [DecodeResult], again: [DecodeResult]) {
    let url = try write(Fixtures.makeMP3(frames: 100, mainDataBegin: mainDataBegin, stereo: stereo))
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    let mp3 = try MP3Audio(url)
    #expect(mp3.channels == (stereo ? 2 : 1))
    #expect(mp3.frames[0].sideInfoSize == (stereo ? 32 : 17))
    let file = try MappedFile(url)
    let decoder = try PacketDecoder(mp3SampleRate: mp3.sampleRate, channels: mp3.channels)
    func run(_ range: Range<Int>) throws -> [DecodeResult] {
        try mp3.frames[range].map { decoder.decode(try file.bytes($0.offset..<$0.offset + $0.size)) }
    }
    let first = try run(0..<100)
    decoder.reset()
    return (first, try run(50..<60))
}

@Test func cleanMP3DecodesWithMatchedChannels() throws {
    for stereo in [false, true] {
        let r = try decodeLoop(stereo: stereo)
        #expect(r.first.allSatisfy(isOK), "stereo \(stereo): \(r.first.prefix(5))")
        #expect(r.again.allSatisfy(isOK), "stereo \(stereo): \(r.again)")
    }
}

@Test func nonZeroMainDataBeginAfterTheResetPoint() throws {
    for stereo in [false, true] {
        let r = try decodeLoop(stereo: stereo, mainDataBegin: [55: 100])
        #expect(r.first.allSatisfy(isOK), "stereo \(stereo): \(r.first[50..<60])")
        #expect(r.again.allSatisfy(isOK), "stereo \(stereo): \(r.again)")
    }
}

@Test func fakeHeaderRightAfterAFrameIsStillJunk() throws {
    // Each fake differs from the stream in protection bit or mono/stereo.
    for fake: [UInt8] in [[0xFF, 0xFA, 0x90, 0xC4], [0xFF, 0xFB, 0x90, 0x04]] {
        let clean = Fixtures.makeMP3(frames: 12)
        let cleanURL = try write(clean)
        defer { try? FileManager.default.removeItem(at: cleanURL) }
        let f = try MP3Audio(cleanURL).frames[5]
        let at = f.offset + f.size
        var data = clean
        data.insert(contentsOf: Data(fake) + Data(count: 40), at: at)
        let url = try write(data)
        defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
        let mp3 = try MP3Audio(url)
        #expect(mp3.frames.count == 12, "\(fake)")
        #expect(mp3.junk == [at..<at + 44], "\(fake)")
    }
}

@Test func tagsAreNotJunk() throws {
    let clean = Fixtures.makeMP3(frames: 20)
    let cleanURL = try write(clean)
    defer { try? FileManager.default.removeItem(at: cleanURL) }
    let frames = try MP3Audio(cleanURL).frames
    let after4 = frames[4].offset + frames[4].size

    // ID3v2.4 with a footer, after frame 4.
    var id3 = Data("ID3".utf8) + Data([0x04, 0x00, 0x10, 0, 0, 0, 100])
    id3.append(Data(repeating: 0x41, count: 100))
    id3.append(Data("3DI".utf8) + Data([0x04, 0x00, 0x10, 0, 0, 0, 100]))
    // APEv2 with header and footer, then TAG+ and ID3v1, at the end.
    func ape(items: Int, header: Bool) -> Data {
        func block(_ flags: UInt32) -> Data {
            var d = Data("APETAGEX".utf8)
            for v in [2000, UInt32(items + 32), 1, flags] as [UInt32] { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
            return d + Data(count: 8)
        }
        return (header ? block(0xA000_0000) : Data()) + Data(repeating: 0x42, count: items) + block(header ? 0x8000_0000 : 0)
    }
    var tail = ape(items: 60, header: true)
    tail.append(Data("TAG+".utf8) + Data(count: 223))
    tail.append(Data("TAG".utf8) + Data(count: 125))

    var data = clean
    data.append(tail)
    data.insert(contentsOf: id3, at: after4)
    let url = try write(data)
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    let mp3 = try MP3Audio(url)
    #expect(mp3.frames.count == 20)
    #expect(mp3.junk.isEmpty, "\(mp3.junk)")

    // A footer-only APEv2 tag at the very end.
    var footerOnly = clean
    footerOnly.append(ape(items: 50, header: false))
    let url2 = try write(footerOnly)
    defer { try? FileManager.default.removeItem(at: url2) }
    let mp3b = try MP3Audio(url2)
    #expect(mp3b.frames.count == 20)
    #expect(mp3b.junk.isEmpty, "\(mp3b.junk)")
}
