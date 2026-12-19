import Foundation
import Testing
@testable import BookMend
import BookMendFixtures

private func tempURL(_ name: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("bookmend-\(UUID().uuidString)-\(name)")
}

@Test func readsPacketsOfAFixture() throws {
    let url = tempURL("a.m4a")
    defer { try? FileManager.default.removeItem(at: url) }
    try Fixtures.makeAAC(at: url, seconds: 5)
    let mp4 = try MP4Audio(url)
    let p = mp4.packets
    #expect((215...218).contains(p.sizes.count))
    #expect(p.offsets.count == p.sizes.count && p.times.count == p.sizes.count)
    let mdats = mp4.topLevel.filter { $0.type == "mdat" }.map(\.body)
    for i in 0..<p.offsets.count {
        #expect(mdats.contains { $0.contains(p.offsets[i]) && $0.contains(p.offsets[i] + p.sizes[i] - 1) })
    }
    #expect(abs(p.packetDuration - 1024.0 / 44100) < 1e-9)
    for i in 1..<p.times.count {
        #expect(abs(p.times[i] - p.times[i - 1] - 1024.0 / 44100) < 1e-9)
    }
    #expect(mp4.codec == "mp4a")
    #expect(mp4.sampleEntryCount == 1)
    #expect(abs(mp4.soundDuration - 5) < 0.1)
    #expect(abs(mp4.trackDuration - 5) < 0.1)
    #expect(abs(mp4.movieDuration - 5) < 0.1)
}

@Test func readsAACConfig() throws {
    let url = tempURL("a.m4a")
    defer { try? FileManager.default.removeItem(at: url) }
    try Fixtures.makeAAC(at: url, seconds: 1)
    let c = try #require(try MP4Audio(url).config)
    #expect(c.objectType == 2)
    #expect(c.sampleRate == 44100)
    #expect(c.channels == 2)
    #expect(!c.cookie.isEmpty)
}

@Test func heAACIsSeen() throws {
    let url = tempURL("he.m4a")
    defer { try? FileManager.default.removeItem(at: url) }
    try Fixtures.makeAAC(at: url, seconds: 2, sampleRate: 44100, channels: 2, heAAC: true)
    let c = try #require(try MP4Audio(url).config)
    #expect(c.objectType == 5 || c.objectType == 29)
}

@Test func readsCo64() throws {
    let a = tempURL("a.m4a"), b = tempURL("b.m4a")
    defer { try? FileManager.default.removeItem(at: a); try? FileManager.default.removeItem(at: b) }
    try Fixtures.makeAAC(at: a, seconds: 5)
    try MP4Surgery.convertStcoToCo64(from: a, to: b)
    let f = try ByteReader(b)
    #expect(try Boxes.find(["moov", "trak", "mdia", "minf", "stbl", "co64"], in: f) != nil)
    #expect(try Boxes.find(["moov", "trak", "mdia", "minf", "stbl", "stco"], in: f) == nil)
    let x = try MP4Audio(a), y = try MP4Audio(b)
    #expect(x.packets.offsets == y.packets.offsets)
    #expect(x.packets.sizes == y.packets.sizes)
    #expect(x.packets.times == y.packets.times)
}

@Test func refusesFragmented() throws {
    let a = tempURL("a.m4a"), b = tempURL("b.m4a")
    defer { try? FileManager.default.removeItem(at: a); try? FileManager.default.removeItem(at: b) }
    try Fixtures.makeAAC(at: a, seconds: 1)
    try MP4Surgery.appendMoof(from: a, to: b)
    #expect(throws: MP4Error.fragmented) { try MP4Audio(b) }
}

@Test func refusesNonMP4() throws {
    let a = tempURL("a.m4a")
    defer { try? FileManager.default.removeItem(at: a) }
    try Data("not an mp4 file at all".utf8).write(to: a)
    #expect(throws: MP4Error.notMP4) { try MP4Audio(a) }
}

@Test func truncatedInsideMdatIsMalformedWithBoxName() throws {
    let a = tempURL("a.m4a"), b = tempURL("b.m4a")
    defer { try? FileManager.default.removeItem(at: a); try? FileManager.default.removeItem(at: b) }
    try Fixtures.makeAAC(at: a, seconds: 2)
    let f = try ByteReader(a)
    let mdat = try #require(try Boxes.children(of: 0..<f.count, in: f).first { $0.type == "mdat" })
    try Data(contentsOf: a).prefix(mdat.start + 100).write(to: b)
    #expect(throws: MP4Error.malformed("mdat")) { try MP4Audio(b) }
}

/// Copies a fixture, then patches bytes found by walking to the box.
private func patched(_ path: [String], _ edit: (inout Data, Box, ByteReader) throws -> Void) throws -> URL {
    let a = tempURL("src.m4a"), b = tempURL("hostile.m4a")
    defer { try? FileManager.default.removeItem(at: a) }
    try Fixtures.makeAAC(at: a, seconds: 2)
    var d = try Data(contentsOf: a)
    let f = try ByteReader(a)
    let box = try #require(try Boxes.find(path, in: f))
    try edit(&d, box, f)
    try d.write(to: b)
    return b
}

@Test func hostileCo64OffsetIsMalformedNotATrap() throws {
    let a = tempURL("a.m4a"), c = tempURL("c.m4a")
    defer { try? FileManager.default.removeItem(at: a); try? FileManager.default.removeItem(at: c) }
    try Fixtures.makeAAC(at: a, seconds: 2)
    try MP4Surgery.convertStcoToCo64(from: a, to: c)
    let f = try ByteReader(c)
    let co64 = try #require(try Boxes.find(["moov", "trak", "mdia", "minf", "stbl", "co64"], in: f))
    var d = try Data(contentsOf: c)
    let at = co64.body.lowerBound + 8
    for i in 0..<8 { d[at + i] = i == 0 ? 0x7f : 0xff }  // Int.max
    try d.write(to: c)
    #expect(throws: MP4Error.self) { try MP4Audio(c) }
    do { _ = try MP4Audio(c) } catch let e as MP4Error {
        if case .malformed = e {} else { Issue.record("expected malformed, got \(e)") }
    }
}

@Test func hugeSttsDeltaIsMalformedNotATrap() throws {
    let u = try patched(["moov", "trak", "mdia", "minf", "stbl", "stts"]) { d, box, _ in
        let p = box.body.lowerBound + 8
        for i in 0..<8 { d[p + i] = 0xff }  // count and delta both 0xffffffff
    }
    defer { try? FileManager.default.removeItem(at: u) }
    do { _ = try MP4Audio(u); Issue.record("expected a throw") } catch let e as MP4Error {
        if case .malformed = e {} else { Issue.record("expected malformed, got \(e)") }
    }
}

@Test func sttsAndStszCountMismatchIsMalformed() throws {
    let u = try patched(["moov", "trak", "mdia", "minf", "stbl", "stts"]) { d, box, f in
        let p = box.body.lowerBound + 8
        let count = try f.u32(at: p)
        let v = count &- 1
        for i in 0..<4 { d[p + i] = UInt8((v >> (8 * UInt32(3 - i))) & 0xff) }
    }
    defer { try? FileManager.default.removeItem(at: u) }
    #expect(throws: MP4Error.malformed("moov/trak/mdia/minf/stbl/stts")) { try MP4Audio(u) }
}

@Test func handlesBoxSizeZeroAndOne() throws {
    let a = tempURL("a.m4a")
    defer { try? FileManager.default.removeItem(at: a) }
    try Data([0, 0, 0, 8] + Array("free".utf8) + [0, 0, 0, 0] + Array("mdat".utf8) + [1, 2, 3, 4]).write(to: a)
    let f = try ByteReader(a)
    let boxes = try Boxes.children(of: 0..<f.count, in: f)
    #expect(boxes.count == 2)
    #expect(boxes[1].size == 12 && boxes[1].body == 16..<20)
    try Data([0, 0, 0, 1] + Array("free".utf8) + [0, 0, 0, 0, 0, 0, 0, 20, 9, 9, 9, 9]).write(to: a)
    let f2 = try ByteReader(a)
    let b2 = try Boxes.children(of: 0..<f2.count, in: f2)
    #expect(b2[0].headerSize == 16 && b2[0].size == 20 && b2[0].body == 16..<20)
    try Data([0, 0, 0, 1] + Array("free".utf8) + [0, 0, 0, 0, 0, 0, 0, 99, 9, 9, 9, 9]).write(to: a)
    let f3 = try ByteReader(a)
    #expect(throws: MP4Error.self) { try Boxes.children(of: 0..<f3.count, in: f3) }
}

@Test func indexAtEndFollowsBoxOrder() throws {
    let a = tempURL("a.m4a")
    defer { try? FileManager.default.removeItem(at: a) }
    try Fixtures.makeAAC(at: a, seconds: 1)
    let mp4 = try MP4Audio(a)
    #expect(mp4.indexAtEnd == false)

    // Rebuild the file with moov after mdat, shifting chunk offsets accordingly.
    let f = try ByteReader(a)
    let top = try Boxes.children(of: 0..<f.count, in: f)
    let ftyp = try #require(top.first { $0.type == "ftyp" })
    let moov = try #require(top.first { $0.type == "moov" })
    let mdat = try #require(top.first { $0.type == "mdat" })
    let shift = ftyp.size - mdat.start  // mdat moves up to just after ftyp
    var moovData = try f.bytes(moov.start..<(moov.start + moov.size))
    let stco = try #require(try Boxes.find(["moov", "trak", "mdia", "minf", "stbl", "stco"], in: f))
    let n = Int(try f.u32(at: stco.start + 12))
    for i in 0..<n {
        let at = stco.start + 16 + 4 * i - moov.start
        let old = Int(try f.u32(at: stco.start + 16 + 4 * i))
        let new = old + shift
        for k in 0..<4 { moovData[moovData.startIndex + at + k] = UInt8((new >> (8 * (3 - k))) & 0xff) }
    }
    var out = try f.bytes(0..<ftyp.size)
    out.append(try f.bytes(mdat.start..<(mdat.start + mdat.size)))
    out.append(moovData)
    let b = tempURL("end.m4a")
    defer { try? FileManager.default.removeItem(at: b) }
    try out.write(to: b)
    let moved = try MP4Audio(b)
    #expect(moved.indexAtEnd)
    #expect(moved.packets.sizes == mp4.packets.sizes)
}

@Test func readsTheSampleDescriptionIndexColumn() throws {
    let url = tempURL("desc.m4a")
    defer { try? FileManager.default.removeItem(at: url) }
    try Fixtures.makeAAC(at: url, seconds: 30)
    let before = try MP4Audio(url).packets
    #expect(before.descriptionIndices.count == before.sizes.count)
    #expect(Set(before.descriptionIndices) == [1])
    try Fixtures.addSecondSampleEntry(url)
    try Fixtures.useSecondDescription(from: 3, url)
    let after = try MP4Audio(url).packets
    #expect(after.sizes == before.sizes && after.offsets == before.offsets)
    #expect(after.descriptionIndices.first == 1)
    #expect(after.descriptionIndices.last == 2)
    #expect(Set(after.descriptionIndices) == [1, 2])
}
