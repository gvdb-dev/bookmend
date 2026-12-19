import Foundation
import Testing
@testable import BookMend
import BookMendFixtures

// How much of a book a parts check reads, and what it can tell from that.

private func makeFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("bookmend-read-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private let tag = Fixtures.mp3TagSize

/// The sound of `makeMP3` with `marks` in it: one byte of main data each, so every length stays.
private func sound(frames: Int, marks: [Int: UInt8] = [:]) -> Data {
    var data = Data(Fixtures.makeMP3(frames: frames).dropFirst(tag))
    for (frame, value) in marks { data[144 * 128_000 * frame / 44_100 + 200] = value }
    return data
}

private func bytesRead(_ body: () throws -> Void) rethrows -> Int {
    let probe = ReadProbe()
    try ReadProbe.$current.withValue(probe) { try body() }
    return probe.bytes
}

@Test func mp3PartsOfOneSizeAreNotReadThrough() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    // About 2 MB each, all of one size, as a book cut to one length has.
    var total = 0
    for n in 1...12 {
        let url = dir.appendingPathComponent(String(format: "%02d.mp3", n))
        try (Data(Fixtures.makeMP3(frames: 1).prefix(tag)) + sound(frames: 5000, marks: [3: UInt8(n)])).write(to: url)
        try Fixtures.setID3Numbers(url, track: "\(n)/12")
        total += try Data(contentsOf: url).count
    }
    var found: [Finding] = []
    let read = try bytesRead { found = try Parts.findings(in: dir) }
    #expect(found.isEmpty)
    #expect(read < total / 8, "\(read) of \(total)")

    // A copy is still found, and only it and its original are read through.
    let copy = dir.appendingPathComponent("12 copy.mp3")
    try FileManager.default.copyItem(at: dir.appendingPathComponent("12.mp3"), to: copy)
    let size = try Data(contentsOf: copy).count
    let again = try bytesRead { found = try Parts.findings(in: dir) }
    #expect(found.filter { $0.fault == .partDuplicated }.count == 1)
    #expect(again > 2 * size - 100_000 && again < 2 * size + total / 8, "\(again) of \(total + size)")
}

@Test func partsThatDifferOnlyInTheMiddleAreNotCopies() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    for n in 1...2 {
        let url = dir.appendingPathComponent("0\(n).mp3")
        try (Data(Fixtures.makeMP3(frames: 1).prefix(tag)) + sound(frames: 1000, marks: [500: UInt8(n)])).write(to: url)
        try Fixtures.setID3Numbers(url, track: "\(n)/2")
    }
    #expect(try Parts.findings(in: dir).isEmpty)
}

@Test func aTagDoesNotMakeACopyAnotherPart() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let whole = sound(frames: 1000, marks: [500: 1])
    try whole.write(to: dir.appendingPathComponent("01.mp3"))
    // The same sound between a tag in front and an ID3v1 tag at the end.
    try (Data(Fixtures.makeMP3(frames: 1).prefix(tag)) + whole + Data("TAG".utf8) + Data(count: 125))
        .write(to: dir.appendingPathComponent("02.mp3"))
    #expect(try Parts.findings(in: dir).filter { $0.fault == .partDuplicated }.count == 1)
}

@Test func aCoverPictureIsNotReadForATag() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    func frame(_ id: String, _ body: Data) -> Data {
        let n = body.count
        return Data(id.utf8) + [UInt8(n >> 21 & 0x7F), UInt8(n >> 14 & 0x7F), UInt8(n >> 7 & 0x7F), UInt8(n & 0x7F), 0, 0] + body
    }
    let frames = frame("APIC", Data(repeating: 7, count: 3_000_000)) + frame("TRCK", Data([3]) + Data("5/9".utf8))
        + frame("TALB", Data([3]) + Data("Rain".utf8))
    let n = frames.count
    let url = dir.appendingPathComponent("a.mp3")
    try (Data("ID3".utf8) + [4, 0, 0, UInt8(n >> 21 & 0x7F), UInt8(n >> 14 & 0x7F), UInt8(n >> 7 & 0x7F), UInt8(n & 0x7F)]
        + frames + sound(frames: 10)).write(to: url)
    let read = bytesRead {
        #expect(TrackNumbers.read(url) == TrackNumber(track: 5, total: 9))
        #expect(Album.read(url) == "Rain")
    }
    #expect(read < 300_000, "\(read)")
}

// MARK: The outline of an MP3 file

/// Puts an information tag in the first frame: at 21 (Xing, mono MPEG-1) or 36 (VBRI).
private func withInfo(_ data: Data, _ name: String, frames: UInt32?, at pos: Int = 0) -> Data {
    var out = data
    let start = out.startIndex + pos
    func put(_ bytes: [UInt8], _ at: Int) { out.replaceSubrange((start + at)..<(start + at + bytes.count), with: bytes) }
    let count = withUnsafeBytes(of: (frames ?? 0).bigEndian) { Array($0) }
    if name == "VBRI" {
        put(Array(name.utf8), 36)
        put(count, 36 + 14)
    } else {
        put(Array(name.utf8) + [0, 0, 0, frames == nil ? 0 : 1] + count, 21)
    }
    return out
}

@Test func theOutlineAgreesWithAScan() throws {
    let front = Data(Fixtures.makeMP3(frames: 1).prefix(tag))
    let end = Data("TAG".utf8) + Data(count: 125)
    let plain = sound(frames: 200)
    let files: [(String, Data)] = [
        ("bare", plain), ("tags", front + plain + end), ("junk first", front + Data(count: 700) + plain),
        ("Xing", front + withInfo(plain, "Xing", frames: 199) + end),
        ("Info without a count", withInfo(plain, "Info", frames: nil)),
        ("VBRI", withInfo(plain, "VBRI", frames: 199)),
        // Counts that cannot be true are not believed.
        ("too many", withInfo(plain, "Xing", frames: 4_000_000_000)), ("too few", withInfo(plain, "Xing", frames: 1)),
        ("none", withInfo(plain, "Xing", frames: 0)),
    ]
    for (name, data) in files {
        let f = ByteReader(data: data)
        let scan = try MP3Audio(f), outline = try MP3Audio.outline(f)
        #expect(outline.sampleRate == scan.sampleRate && outline.channels == scan.channels, "\(name)")
        #expect(outline.sound == scan.frames[0].offset..<(scan.frames.last!.offset + scan.frames.last!.size), "\(name)")
        let seconds = Double(scan.frames.count) * 1152 / 44100
        #expect(abs(outline.duration - seconds) < 0.05, "\(name): \(outline.duration), \(seconds)")
    }
}

@Test func theOutlineOfAFileOfVaryingBitRateTakesTheStatedLength() throws {
    // The first frames are of 128 kbit/s and the rest of 64: by size alone it would be short.
    var small = Data([0xFF, 0xFB, 0x50, 0xC4])
    small.append(Data(count: 144 * 64_000 / 44_100 - 4))
    var data = withInfo(sound(frames: 2), "Xing", frames: 401)
    for _ in 0..<400 { data.append(small) }
    let f = ByteReader(data: data)
    #expect(try MP3Audio(f).frames.count == 401)
    #expect(abs(try MP3Audio.outline(f).duration - 401.0 * 1152 / 44100) < 0.001)
}

@Test func theOutlineThrowsWhatAScanThrows() throws {
    let layer2 = Data([0xFF, 0xFD, 0x80, 0xC4]) + Data(count: 500)
    for data in [Data(), Data(count: 5000), layer2, Data(Fixtures.makeMP3(frames: 1).prefix(tag)),
                 withInfo(sound(frames: 1), "Xing", frames: 1)] {
        func error(_ body: () throws -> Void) -> String { do { try body(); return "none" } catch { return "\(error)" } }
        let f = ByteReader(data: data)
        let scan = error { _ = try MP3Audio(f) }
        #expect(scan != "none")
        #expect(error { _ = try MP3Audio.outline(f) } == scan)
    }
}

@Test func theCheckAndAMendAgreeOnCopiesExceptForJunkAmongTheFrames() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let urls = (1...2).map { dir.appendingPathComponent("0\($0).mp3") }
    try Fixtures.makeMP3(frames: 100).write(to: urls[0])
    try Fixtures.makeMP3(frames: 100, junkAfter: [50: 300]).write(to: urls[1])
    #expect(try Parts.soundHash(urls[0]) == Parts.soundHash(urls[1]))
    #expect(try Parts.findings(in: dir).isEmpty)
    // The mend still goes by the frames alone.
    #expect(try Mender.mendParts(in: dir, order: .names, dryRun: true).trashed.count == 1)
}

// MARK: The main format

/// About 20 s of sound: a quiet frame of 32 kbit/s, then 320 kbit/s.
private func quietStart() -> Data {
    func frame(_ header: UInt8, _ rate: Int) -> Data { Data([0xFF, 0xFB, header, 0xC4]) + Data(count: 144 * rate / 44_100 - 4) }
    var out = frame(0x10, 32_000)
    let loud = frame(0xE0, 320_000)
    for _ in 1..<766 { out.append(loud) }
    return out
}

@Test func aQuietFirstFrameDoesNotMakeAPartLong() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try Fixtures.makeAAC(at: dir.appendingPathComponent("01.m4a"), seconds: 80)
    let second = dir.appendingPathComponent("02.mp3")
    try quietStart().write(to: second)
    #expect(abs(Double(try MP3Audio(second).frames.count) * 1152 / 44100 - 20) < 0.1)
    let mixed = try #require(try Parts.findings(in: dir).first { $0.fault == .mixedFormats })
    #expect(mixed.detail?.hasPrefix("Most of the book is mp4a") == true, "\(mixed.detail ?? "")")
}

@Test func onlyPartsThatStateNoLengthAreCountedInAMixedBook() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try Fixtures.makeAAC(at: dir.appendingPathComponent("01.m4a"), seconds: 2)
    let second = dir.appendingPathComponent("02.mp3")
    for stated in [true, false] {
        let data = stated ? withInfo(sound(frames: 5000), "Xing", frames: 4999) : sound(frames: 5000)
        try data.write(to: second)
        let read = try bytesRead { _ = try Parts.findings(in: dir) }
        #expect(stated ? read < data.count / 4 : read >= data.count * 9 / 10, "\(stated): \(read) of \(data.count)")
    }
}

@Test func aTagAtTheEndDoesNotMakeACopyAnotherPart() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let whole = sound(frames: 1000, marks: [500: 1])
    // An ID3v2.4 tag after the sound: its header, its body and its footer.
    func tagged(_ magic: String) -> Data { Data(magic.utf8) + [4, 0, 0x10, 0, 0, 2, 0] }
    let tag = tagged("ID3") + Data(count: 256) + tagged("3DI")
    try whole.write(to: dir.appendingPathComponent("01.mp3"))
    for end in [tag, tag + Data("TAG".utf8) + Data(count: 125)] {
        let data = whole + end
        try data.write(to: dir.appendingPathComponent("02.mp3"))
        #expect(try MP3Audio.outline(ByteReader(data: data)).sound == 0..<whole.count)
        #expect(try MP3Audio(ByteReader(data: data)).junk.isEmpty)
        #expect(try Parts.findings(in: dir).filter { $0.fault == .partDuplicated }.count == 1)
    }
}
