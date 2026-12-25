import AVFoundation
import Foundation
import Testing
import BookMendFixtures
@testable import BookMend

/// The tag's place in a mono MPEG-1 frame, after the header and the side info.
private let tagAt = 21
private let front = Data(Fixtures.makeMP3(frames: 1).prefix(Fixtures.mp3TagSize))

private func be(_ v: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: v >> (24 - 8 * $0)) } }
private func number(_ d: Data, _ at: Int) -> Int { d[at..<at + 4].reduce(0) { $0 << 8 | Int($1) } }

/// Frames of 128 kbit/s, or of 64, with no tag of any kind.
private func sound(_ frames: Int, slow: Bool = false) -> Data {
    if !slow { return Data(Fixtures.makeMP3(frames: frames).dropFirst(Fixtures.mp3TagSize)) }
    var one = Data([0xFF, 0xFB, 0x50, 0xC4])
    one.append(Data(count: 144 * 64_000 / 44_100 - 4))
    return (0..<frames).reduce(into: Data()) { out, _ in out.append(one) }
}

/// A piece as an encoder writes it: a frame with a tag that states the piece, then the piece.
private func piece(_ frames: Int, name: String = "Xing", flags: Int = 15, slow: Bool = false,
                   states: Int? = nil, encoder: Bool = true) -> Data {
    let body = sound(frames, slow: slow)
    var tag = sound(1)
    var fields = Array(name.utf8) + be(flags)
    if flags & 1 != 0 { fields += be(states ?? frames) }
    if flags & 2 != 0 { fields += be(tag.count + body.count) }
    if flags & 4 != 0 { fields += (0..<100).map { UInt8($0 * 256 / 100) } }
    if flags & 8 != 0 { fields += be(78) }
    if encoder {
        fields += Array("LAME3.100".utf8) + [UInt8](repeating: 0, count: 19) + be(tag.count + body.count) + [0xAB, 0xCD]
    }
    tag.replaceSubrange(tagAt..<tagAt + fields.count, with: fields)
    if encoder {
        let sum = MP3LengthMend.checksum(tag[..<(tagAt + fields.count)])
        tag[tagAt + fields.count] = UInt8(sum >> 8)
        tag[tagAt + fields.count + 1] = UInt8(sum & 0xFF)
    }
    return tag + body
}

private func file(_ data: Data) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("bookmend-\(UUID().uuidString).mp3")
    try data.write(to: url)
    return url
}

private func remove(_ url: URL) {
    try? FileManager.default.removeItem(at: url)
    try? FileManager.default.removeItem(at: Undo.fileURL(for: url))
}

/// Two seconds and a half, then about ten and five: 100 + 1 + 400 + 1 + 200 frames.
private let joined = front + piece(100) + piece(400) + piece(200)

@Test func aFileMadeOfSeveralStatesOnlyItsFirst() throws {
    let url = try file(joined)
    defer { remove(url) }
    let found = try QuickCheck.findings(for: url)
    #expect(found == [Finding(fault: .wrongLength, detail: "says 0:00:02, sound is 0:00:18", spans: [])])
}

@Test func theMendCorrectsTheTagAndNothingElse() throws {
    let url = try file(joined)
    defer { remove(url) }
    let frames = try MP3Audio(url).frames
    #expect(try Mender.mend(url, only: [.length], dryRun: true).mended == [.wrongLength])
    #expect(try Data(contentsOf: url) == joined)

    let outcome = try Mender.mend(url)
    #expect(outcome.mended == [.wrongLength] && outcome.refused.isEmpty)
    let after = try Data(contentsOf: url)
    let tag = Fixtures.mp3TagSize + tagAt
    #expect(after.count == joined.count)
    #expect(after[..<tag] == joined[..<tag])
    let end = tag + 120 + 36
    #expect(after[end...] == joined[end...])
    #expect(number(after, tag + 8) == 702)
    #expect(number(after, tag + 12) == joined.count - front.count)
    // The place for each hundredth is within one 256th of where that frame is.
    for i in 0..<100 {
        let true256 = Double(frames[i * frames.count / 100].offset - front.count) * 256 / Double(joined.count - front.count)
        #expect(abs(Double(after[tag + 16 + i]) - true256) <= 1)
    }
    // The encoder's part: its name and its checksum of the sound as they were, its own checksum right.
    #expect(after[(tag + 120)..<(tag + 148)] == joined[(tag + 120)..<(tag + 148)])
    #expect(number(after, tag + 148) == joined.count - front.count)
    #expect(after[(tag + 152)..<(tag + 154)] == Data([0xAB, 0xCD]))
    let sum = MP3LengthMend.checksum(after[front.count..<(tag + 154)])
    #expect(after[(tag + 154)..<(tag + 156)] == Data([UInt8(sum >> 8), UInt8(sum & 0xFF)]))

    #expect(try QuickCheck.findings(for: url).isEmpty)
    #expect(try MP3Audio(url).frames.map(\.offset) == frames.map(\.offset))
    try Undo.revert(url, with: try #require(outcome.undo))
    #expect(try Data(contentsOf: url) == joined)
}

@Test func theChecksumIsTheOneLAMEWrites() {
    // The check value of CRC-16/ARC.
    #expect(MP3LengthMend.checksum(Data("123456789".utf8)) == 0xBB3D)
}

@Test func anEncoderPartWithAWrongChecksumIsLeftAlone() throws {
    var data = joined
    let sum = Fixtures.mp3TagSize + tagAt + 154
    data[sum] ^= 0xFF
    let url = try file(data)
    defer { remove(url) }
    #expect(try Mender.mend(url).mended == [.wrongLength])
    let after = try Data(contentsOf: url)
    #expect(after[(sum - 34)...] == data[(sum - 34)...])
}

@Test func lengthsThatAreRightHaveNoFinding() throws {
    let lyrics = Data("LYRICSBEGIN".utf8) + Data(count: 60_000) + Data("LYRICS200".utf8)
    let good: [(String, Data)] = [
        ("one piece", front + piece(400)),
        ("Info", front + piece(400, name: "Info")),
        ("Info, only a count", front + piece(400, name: "Info", flags: 1, encoder: false)),
        ("Xing, only a count, slower than its first frame", front + piece(400, flags: 1, slow: true, encoder: false)),
        ("no tag", front + sound(400)),
        ("no tag, varying", front + sound(50) + sound(400, slow: true)),
        ("a tag with no count", front + piece(400, flags: 0, encoder: false)),
        ("a count of none", front + piece(400, states: 0)),
        ("under a second out", front + piece(400, states: 380)),
        // Seconds of bytes that are no sound: read through, and found right.
        ("lyrics at the end", front + piece(400) + lyrics),
        ("no sound at all", Data(count: 5000)),
    ]
    for (name, data) in good {
        let url = try file(data)
        defer { remove(url) }
        #expect(try QuickCheck.findings(for: url).isEmpty, "\(name)")
        let outcome = try Mender.mend(url, only: [.length])
        #expect(outcome.mended.isEmpty && outcome.refused.isEmpty, "\(name)")
        #expect(try Data(contentsOf: url) == data, "\(name)")
    }
}

@Test func onlyAFileThatLooksWrongIsReadThrough() throws {
    func read(_ data: Data) throws -> Int {
        let url = try file(data)
        defer { remove(url) }
        let probe = ReadProbe()
        try ReadProbe.$current.withValue(probe) { _ = try QuickCheck.findings(for: url) }
        return probe.bytes
    }
    let long = front + piece(20_000)
    #expect(try read(long) < 200_000)
    #expect(try read(front + sound(20_000)) < 200_000)
    #expect(try read(front + piece(100) + piece(20_000)) >= long.count)
}

@Test func anInfoCountWithNoBytesIsCheckedAgainstTheSize() throws {
    let url = try file(front + piece(400, name: "Info", flags: 1, states: 100, encoder: false))
    defer { remove(url) }
    #expect(try QuickCheck.findings(for: url).map(\.fault) == [.wrongLength])
    #expect(try Mender.mend(url).mended == [.wrongLength])
    #expect(try MP3Audio.outline(ByteReader(url)).info?.frames == 400)
}

@Test func aFileCutShortSaysSoAndIsLeft() throws {
    let whole = front + piece(400)
    let data = whole.prefix(whole.count * 6 / 10)
    let url = try file(data)
    defer { remove(url) }
    let found = try QuickCheck.findings(for: url)
    #expect(found.map(\.fault) == [.wrongLength])
    #expect(found[0].detail == "says 0:00:10, sound is 0:00:06; the end of the file may be missing")
    // The one sign that some of the book is not there is kept.
    let outcome = try Mender.mend(url)
    #expect(outcome.mended.isEmpty && outcome.refused.map(\.0) == [.wrongLength])
    #expect(try Data(contentsOf: url) == data)
    #expect(try QuickCheck.findings(for: url) == found)
}

@Test func anInfoTagBecomesXingWhenTheBitRateVaries() throws {
    for slow in [false, true] {
        let url = try file(front + piece(100, name: "Info") + sound(500, slow: slow))
        defer { remove(url) }
        #expect(try Mender.mend(url).mended == [.wrongLength])
        let after = try Data(contentsOf: url)
        let at = Fixtures.mp3TagSize + tagAt
        #expect(after[at..<at + 4] == Data((slow ? "Xing" : "Info").utf8))
        #expect(try QuickCheck.findings(for: url).isEmpty)
    }
}

@Test func whatCannotBeWrittenIsRefusedAndLeft() throws {
    // VBRI: its place is fixed, 36 bytes in.
    var vbri = sound(701)
    vbri.replaceSubrange(36..<54, with: Array("VBRI".utf8) + [0, 1, 0, 0, 0, 0] + be(41_795) + be(100))
    // The second piece is at 48 kHz.
    var other = Data([0xFF, 0xFB, 0x94, 0xC4])
    other.append(Data(count: 380))
    let mixed = piece(100) + (0..<400).reduce(into: Data()) { out, _ in out.append(other) }
    for (data, why, clock) in [(vbri, "VBRI", "0:00:18"), (mixed, "sample rate", "0:00:12")] {
        let url = try file(front + data)
        defer { remove(url) }
        let found = try QuickCheck.findings(for: url)
        #expect(found.map(\.fault) == [.wrongLength])
        #expect(found.first?.detail == "says 0:00:02, sound is \(clock)")
        let outcome = try Mender.mend(url, only: [.length])
        #expect(outcome.mended.isEmpty && outcome.refused.map(\.0) == [.wrongLength])
        #expect(outcome.refused.first?.1.contains(why) == true)
        #expect(try Data(contentsOf: url) == front + data)
        #expect(!FileManager.default.fileExists(atPath: Undo.fileURL(for: url).path))
    }
}

@Test func theLengthAndDamagedSoundAreMendedTogetherAndUndoneTogether() throws {
    let url = try file(joined)
    defer { remove(url) }
    try Fixtures.corruptMP3(url, frames: 300..<306)
    let damaged = try Data(contentsOf: url)
    let outcome = try Mender.mend(url)
    #expect(outcome.mended == [.soundDamaged, .wrongLength])
    #expect(try QuickCheck.findings(for: url).isEmpty)
    #expect(try ListenThrough.findings(for: url).findings.isEmpty)
    try Undo.revert(url, with: try #require(outcome.undo))
    #expect(try Data(contentsOf: url) == damaged)
}

@Test func aSecondMendWaitsForTheFirstToBeUndone() throws {
    let url = try file(joined)
    defer { remove(url) }
    try Data("{}".utf8).write(to: Undo.fileURL(for: url))
    let outcome = try Mender.mend(url)
    #expect(outcome.mended.isEmpty && outcome.refused.map(\.0) == [.wrongLength])
    #expect(try Data(contentsOf: url) == joined)
}

/// A tag cut by the end of its frame, or of the file, is not read or written past it.
@Test func aTagThatDoesNotFitItsFrameIsHarmless() throws {
    // 32 kbit/s: a frame of 104 bytes, too small for the places to seek to.
    var small = Data([0xFF, 0xFB, 0x10, 0xC4])
    small.append(Data(count: 100))
    var tag = small
    tag.replaceSubrange(tagAt..<tagAt + 16, with: Array("Xing".utf8) + be(15) + be(50) + be(104 * 51))
    let data = tag + (0..<400).reduce(into: Data()) { out, _ in out.append(small) }
    let url = try file(data)
    defer { remove(url) }
    #expect(try Mender.mend(url).mended == [.wrongLength])
    let after = try Data(contentsOf: url)
    #expect(after[(tagAt + 16)...] == data[(tagAt + 16)...])
    #expect(number(after, tagAt + 8) == 400)
    for n in stride(from: 0, to: 700, by: 7) {
        let cut = try file(joined.dropFirst(front.count).prefix(n))
        defer { remove(cut) }
        #expect(try QuickCheck.findings(for: cut).isEmpty)
    }
}

@Test func anInfoCountIsCheckedAgainstTheSizeThoughItsBytesAreRight() throws {
    let url = try file(front + piece(1000, name: "Info", states: 500))
    defer { remove(url) }
    #expect(try QuickCheck.findings(for: url).map(\.fault) == [.wrongLength])
    #expect(try Mender.mend(url).mended == [.wrongLength])
}

@Test func aCountNoBitRateCouldGiveIsReadThrough() throws {
    let url = try file(front + piece(1000, states: 100))
    defer { remove(url) }
    #expect(try QuickCheck.findings(for: url).map(\.fault) == [.wrongLength])
}

@Test func tagsAtTheJoinsDoNotMakeTheBitRateVary() throws {
    // Sound of 64 kbit/s, each piece after a tag in a frame of 128.
    let url = try file(front + piece(100, name: "Info", slow: true) + piece(500, name: "Info", slow: true))
    defer { remove(url) }
    #expect(try Mender.mend(url).mended == [.wrongLength])
    let at = Fixtures.mp3TagSize + tagAt
    #expect(try Data(contentsOf: url)[at..<at + 4] == Data("Info".utf8))
}

/// The tag sits after side info whose size depends on the version, mono or stereo, and a checksum.
@Test(arguments: [
    // Second to fourth byte of the header, the frame's size, the tag's place, seconds a frame.
    ([0xFB, 0x90, 0x04], 417, 36, 1152.0 / 44100),  // MPEG-1, stereo
    ([0xFA, 0x90, 0x04], 417, 36, 1152.0 / 44100),  // with a checksum, the tag where LAME puts it
    ([0xFA, 0x90, 0x04], 417, 38, 1152.0 / 44100),  // with a checksum, the tag after it
    ([0xF3, 0x80, 0xC4], 208, 13, 576.0 / 22050),   // MPEG-2, mono
    ([0xF3, 0x80, 0x04], 208, 21, 576.0 / 22050),   // MPEG-2, stereo
    ([0xE3, 0x80, 0xC4], 417, 13, 576.0 / 11025),   // MPEG-2.5, mono
] as [([UInt8], Int, Int, Double)])
func everyKindOfFrameIsMended(_ header: [UInt8], _ size: Int, _ at: Int, _ seconds: Double) throws {
    let frame = Data([0xFF] + header) + Data(count: size - 4)
    var tag = frame
    let fields = Array("Info".utf8) + be(7) + be(100) + be(101 * size) + [UInt8](repeating: 0, count: 100)
    tag.replaceSubrange(at..<at + fields.count, with: fields)
    // A cover makes the tag before the sound larger than the sound.
    let cover = 900_000
    let id3 = Data("ID3".utf8) + Data([4, 0, 0] + [21, 14, 7, 0].map { UInt8(cover >> $0 & 0x7F) }) + Data(count: cover)
    let url = try file(id3 + tag + (0..<1000).reduce(into: Data()) { out, _ in out.append(frame) })
    defer { remove(url) }
    let clock = Finding.clock(1000 * seconds)
    #expect(try QuickCheck.findings(for: url).first?.detail == "says \(Finding.clock(100 * seconds)), sound is \(clock)")
    #expect(try Mender.mend(url, only: [.length]).mended == [.wrongLength])
    let after = try Data(contentsOf: url)
    #expect(number(after, id3.count + at + 8) == 1000)
    #expect(number(after, id3.count + at + 12) == 1001 * size)
    let places = after[(id3.count + at + 16)..<(id3.count + at + 116)]
    #expect(places.enumerated().allSatisfy { abs(Int($1) - $0 * 256 / 100) <= 1 })
    #expect(try QuickCheck.findings(for: url).isEmpty)
}

/// Apple's reader goes by the size of a file whose tag is called Info.
@Test func aFileJoinedWithItsCoversStatesALengthAppleReadsRight() throws {
    let cover = Data("ID3".utf8) + Data([4, 0, 0] + [21, 14, 7, 0].map { UInt8(200_000 >> $0 & 0x7F) }) + Data(count: 200_000)
    let one = cover + piece(400, name: "Info")
    let url = try file((0..<10).reduce(into: Data()) { out, _ in out.append(one) })
    defer { remove(url) }
    #expect(try Mender.mend(url).mended == [.wrongLength])
    let sound = 4009.0 * 1152 / 44100
    let read = try AVAudioFile(forReading: url)
    #expect(abs(Double(read.length) / read.fileFormat.sampleRate - sound) < 0.2)
    // The size of the file and what the tag says fit now, so it is not read through again.
    let probe = ReadProbe()
    #expect(try ReadProbe.$current.withValue(probe) { try QuickCheck.findings(for: url) }.isEmpty)
    #expect(probe.bytes < 500_000)
}

@Test func theCountedLengthIsTheScansOwn() throws {
    for data in [joined, front + sound(300), front + piece(50) + Data(count: 700) + sound(40, slow: true)] {
        let f = ByteReader(data: data)
        #expect(abs(try MP3Audio.soundDuration(f) - Double(try MP3Audio(f).frames.count) * 1152 / 44100) < 1e-6)
    }
}
