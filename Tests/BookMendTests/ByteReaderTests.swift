import Foundation
import Testing
@testable import BookMend
import BookMendFixtures

private func tempFile(_ data: Data, _ name: String = "a.bin") throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bookmend-read-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent(name)
    try data.write(to: url)
    return url
}

private func remove(_ url: URL) { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

private func cut(_ url: URL, to size: Int) { #expect(truncate(url.path, off_t(size)) == 0) }

// MARK: A file cut after it was opened

@Test func aReadPastWhatIsLeftOfACutFileThrows() throws {
    let url = try tempFile(Data(repeating: 7, count: 4 << 20))
    defer { remove(url) }
    let f = try ByteReader(url)
    #expect(try f.u32(at: 0) == 0x0707_0707)
    cut(url, to: 1 << 20)
    let eio = { (error: any Error) in (error as? POSIXError)?.code == .EIO }
    #expect { try f.u32(at: 3 << 20) } throws: { eio($0) }
    #expect { try f.bytes((3 << 20)..<(3 << 20) + 100) } throws: { eio($0) }
    #expect { try f.bytes(0..<(4 << 20)) } throws: { eio($0) }
    #expect { try f.forEachPiece(of: 0..<(4 << 20)) { _ in } } throws: { eio($0) }
    // Outside the size the file had when opened is a bad number in the file, as before.
    #expect(throws: MP4Error.self) { try f.u32(at: 4 << 20) }
    // What is still there can still be read.
    #expect(try f.u32(at: 1 << 19) == 0x0707_0707)
}

@Test func aFileCutDuringAListenGivesAnError() throws {
    let url = try tempFile(Data(), "a.m4b")
    defer { remove(url) }
    try Fixtures.makeAAC(at: url, seconds: 120)
    var done = false
    #expect { try ListenThrough.findings(for: url, progress: { p in
        if p > 0.1, !done { done = true; cut(url, to: 100_000) }
    }) } throws: { ($0 as? POSIXError)?.code == .EIO }
}

// MARK: The window

@Test func smallReadsGiveTheBytesOfTheFileWhereverTheyAre() throws {
    var random = SystemRandomNumberGenerator()
    let data = Data((0..<(3 << 20) + 5).map { _ in UInt8.random(in: 0...255, using: &random) })
    let url = try tempFile(data)
    defer { remove(url) }
    let file = try ByteReader(url), memory = ByteReader(data: data)
    #expect(file.count == data.count)
    // Walks of several steps, forwards with steps back, and jumps.
    for step in [1, 7, 417, 5000, 70_000] {
        var at = 0
        while at + 8 <= data.count {
            guard try file.u64(at: at) == memory.u64(at: at), try file.u16(at: max(0, at - 3)) == memory.u16(at: max(0, at - 3)) else {
                Issue.record("step \(step), at \(at)")
                return
            }
            at += step == 1 ? 11 : step
        }
    }
    for _ in 0..<2000 {
        let at = Int.random(in: 0..<data.count), n = Int.random(in: 0...min(100_000, data.count - at))
        guard try file.bytes(at..<(at + n)) == memory.bytes(at..<(at + n)) else {
            Issue.record("\(n) bytes at \(at)")
            return
        }
    }
    #expect(try file.u8(at: data.count - 1) == data.last)
    #expect(throws: MP4Error.self) { try file.u16(at: data.count - 1) }
    #expect(throws: MP4Error.self) { try file.u8(at: -1) }
    var pieces = Data()
    try file.forEachPiece(of: 5..<data.count, size: 1_000_003) { pieces.append(contentsOf: $0) }
    #expect(pieces == data[5...])
}

@Test func walkingAFileReadsItAboutOnceAndAJumpReadsLittle() throws {
    let size = 8 << 20
    let url = try tempFile(Data(count: size))
    defer { remove(url) }
    let walk = ReadProbe(), jumps = ReadProbe()
    try ReadProbe.$current.withValue(walk) {
        let f = try ByteReader(url)
        for at in stride(from: 0, to: size - 4, by: 417) { _ = try f.u32(at: at) }
    }
    #expect(walk.bytes >= size && walk.bytes < size * 11 / 10, "\(walk.bytes)")
    try ReadProbe.$current.withValue(jumps) {
        let f = try ByteReader(url)
        for at in [0, 6 << 20, 2 << 20, size - 4] { _ = try f.u32(at: at) }
    }
    #expect(jumps.bytes <= 4 * 16 << 10, "\(jumps.bytes)")
}

@Test func oneReaderCanBeUsedFromSeveralThreads() throws {
    let words = 1 << 18
    var data = Data(capacity: 4 * words)
    for i in 0..<words { withUnsafeBytes(of: UInt32(i).bigEndian) { data.append(contentsOf: $0) } }
    let url = try tempFile(data)
    defer { remove(url) }
    let f = try ByteReader(url)
    let wrong = ReadProbe() // its count stands for the wrong numbers seen
    DispatchQueue.concurrentPerform(iterations: 8) { thread in
        for k in 0..<20_000 {
            let i = (k * 7 + thread * 30_011) % words
            if (try? f.u32(at: 4 * i)) != UInt32(i) { try? wrong.willRead("", 1) }
        }
    }
    #expect(wrong.bytes == 0)
}

@Test func theFileIsClosedWithTheLastCopy() throws {
    let url = try tempFile(Data(count: 100))
    defer { remove(url) }
    var first: ByteReader? = try ByteReader(url)
    var second = first
    first = nil
    #expect(isOpen(url))
    #expect(try second?.u8(at: 0) == 0)
    second = nil
    #expect(!isOpen(url))
}

/// True when this process has the file open.
private func isOpen(_ url: URL) -> Bool {
    var info = stat()
    guard stat(url.path, &info) == 0 else { return false }
    return (0..<getdtablesize()).contains { fd in
        var other = stat()
        return fstat(fd, &other) == 0 && other.st_ino == info.st_ino && other.st_dev == info.st_dev
    }
}

@Test func onlyAPlainFileIsOpened() throws {
    let url = try tempFile(Data())
    defer { remove(url) }
    #expect(try ByteReader(url).count == 0)
    #expect(try ByteReader(url).bytes(0..<0).isEmpty)
    let folder = url.deletingLastPathComponent()
    #expect { try ByteReader(folder) } throws: { ($0 as? POSIXError)?.code == .EISDIR }
    #expect { try ByteReader(folder.appendingPathComponent("none")) } throws: { ($0 as? POSIXError)?.code == .ENOENT }
    // A pipe would keep the call waiting for a writer.
    let pipe = folder.appendingPathComponent("pipe.m4b")
    #expect(mkfifo(pipe.path, 0o600) == 0)
    #expect { try ByteReader(pipe) } throws: { ($0 as? POSIXError)?.code == .EFTYPE }
}

@Test func anOpenFileWaitsForItsReads() throws {
    let url = try tempFile(Data(count: 100), "a.bin")
    defer { remove(url) }
    let f = try ByteReader(url)
    var flags: [Int32] = []
    for fd in Int32(0)..<Int32(1024) {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &path) == 0 else { continue }
        let name = String(decoding: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        if name.hasSuffix(url.path) { flags.append(fcntl(fd, F_GETFL)) }
    }
    #expect(flags.count == 1 && flags.allSatisfy { $0 & O_NONBLOCK == 0 }, "\(flags)")
    #expect(f.count == 100)
}
