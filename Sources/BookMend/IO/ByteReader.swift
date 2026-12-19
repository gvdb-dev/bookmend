import Foundation

/// A file read with ordinary reads, never mapped: when its drive goes away a read throws, where
/// touching a mapped page would end the program. Numbers are big-endian, and every read is
/// checked against the size the file had when it was opened.
///
/// The two kinds of failure stay apart. Asking for bytes outside the file throws
/// `MP4Error.malformed` (a wrong number in the file); bytes that should be there and cannot be
/// read throw `POSIXError`, `.EIO` when the file has become shorter than it was.
///
/// Copies share one open file, which is closed when the last of them goes, and can be used from
/// several threads.
struct ByteReader: Sendable {
    private enum Source: Sendable {
        case file(OpenFile)
        case memory(Data)
    }

    private let source: Source
    /// The size of the file when it was opened.
    let count: Int

    init(_ url: URL) throws {
        let file = try OpenFile(url.path)
        source = .file(file)
        count = file.size
    }

    /// Reads from bytes already in memory (a box being built), with the same checks.
    init(data: Data) {
        source = .memory(data)
        count = data.count
    }

    private func check(_ at: Int, _ n: Int) throws {
        guard holds(at, n) else { throw MP4Error.malformed("read \(n) bytes at \(at) of \(count)") }
    }

    private func holds(_ at: Int, _ n: Int) -> Bool { at >= 0 && n >= 0 && at <= count && n <= count - at }

    private func number<T: FixedWidthInteger>(at: Int, as type: T.Type) throws -> T {
        let n = MemoryLayout<T>.size
        try check(at, n)
        switch source {
        case .file(let file):
            return try file.withBytes(at: at, count: n) { T(bigEndian: $0.loadUnaligned(as: T.self)) }
        case .memory(let data):
            return data.withUnsafeBytes { T(bigEndian: $0.loadUnaligned(fromByteOffset: at, as: T.self)) }
        }
    }

    func u8(at: Int) throws -> UInt8 { try number(at: at, as: UInt8.self) }
    func u16(at: Int) throws -> UInt16 { try number(at: at, as: UInt16.self) }
    func u32(at: Int) throws -> UInt32 { try number(at: at, as: UInt32.self) }
    func u64(at: Int) throws -> UInt64 { try number(at: at, as: UInt64.self) }

    // The same, or nil where the file does not reach that far: for looking for a tag or a frame
    // that may not be there. An error in reading is still thrown.
    func u8(orNilAt at: Int) throws -> UInt8? { holds(at, 1) ? try u8(at: at) : nil }
    func u16(orNilAt at: Int) throws -> UInt16? { holds(at, 2) ? try u16(at: at) : nil }
    func u32(orNilAt at: Int) throws -> UInt32? { holds(at, 4) ? try u32(at: at) : nil }
    func u64(orNilAt at: Int) throws -> UInt64? { holds(at, 8) ? try u64(at: at) : nil }

    /// A copy of the bytes in the range.
    func bytes(_ r: Range<Int>) throws -> Data {
        try check(r.lowerBound, r.count)
        guard !r.isEmpty else { return Data() }
        switch source {
        case .file(let file):
            if r.count <= OpenFile.largestSmallRead {
                return try file.withBytes(at: r.lowerBound, count: r.count) { Data(bytes: $0, count: r.count) }
            }
            var out = Data(count: r.count)
            try out.withUnsafeMutableBytes { try file.read(into: $0, at: r.lowerBound) }
            return out
        case .memory(let data):
            let s = data.startIndex + r.lowerBound
            return Data(data[s..<s + r.count])
        }
    }

    /// Hands the `count` 32-bit numbers from `at` on to `body`, in order: a table of a long book has
    /// millions, too many to ask for one by one.
    func forEachU32(at: Int, count n: Int, _ body: (UInt32) throws -> Void) throws {
        let (length, over) = n.multipliedReportingOverflow(by: 4)
        try check(at, over ? -1 : length)
        try forEachPiece(of: at..<(at + length), size: 1 << 18) { piece in
            for i in stride(from: 0, to: piece.count, by: 4) {
                try body(UInt32(bigEndian: piece.loadUnaligned(fromByteOffset: i, as: UInt32.self)))
            }
        }
    }

    /// Hands the bytes of the range to `body` in pieces of at most `size` bytes, in order,
    /// holding one piece in memory at a time.
    func forEachPiece(of r: Range<Int>, size: Int = 1 << 20, _ body: (UnsafeRawBufferPointer) throws -> Void) throws {
        try check(r.lowerBound, r.count)
        guard !r.isEmpty else { return }
        switch source {
        case .file(let file):
            let piece = UnsafeMutableRawBufferPointer.allocate(byteCount: min(size, r.count), alignment: 16)
            defer { piece.deallocate() }
            var pos = r.lowerBound
            while pos < r.upperBound {
                let part = UnsafeMutableRawBufferPointer(rebasing: piece[0..<min(size, r.upperBound - pos)])
                try file.read(into: part, at: pos)
                try body(UnsafeRawBufferPointer(part))
                pos += part.count
            }
        case .memory(let data):
            try data.withUnsafeBytes { raw in
                var pos = r.lowerBound
                while pos < r.upperBound {
                    let n = min(size, r.upperBound - pos)
                    try body(UnsafeRawBufferPointer(rebasing: raw[pos..<(pos + n)]))
                    pos += n
                }
            }
        }
    }
}

/// The result of `body`, or nil when the bytes it read make no sense. An error in reading them is
/// thrown: that says nothing about what is in the file.
func ifWellFormed<T>(_ body: () throws -> T?) throws -> T? {
    do { return try body() } catch is MP4Error { return nil }
}

/// An open file and the part of it last read. Small reads come from that window, so walking
/// boxes, tables or frames does not make a system call for each number.
private final class OpenFile: @unchecked Sendable {
    /// A read in a new place takes this much, so a walk that jumps reads little of the file.
    private static let firstWindow = 16 << 10
    /// Reads that go on from one window to the next double it, up to this.
    private static let largestWindow = 1 << 20
    /// Kept from before a read that goes on: a walk may step back a little.
    private static let overlap = 4 << 10
    private static let page = 4 << 10
    /// Larger reads do not go through the window.
    static let largestSmallRead = 64 << 10

    let size: Int
    private let path: String
    private let descriptor: Int32
    private let probe = ReadProbe.current

    /// Guards everything below.
    private let lock = NSLock()
    private var window: UnsafeMutableRawBufferPointer?
    private var start = 0
    private var length = 0

    init(_ path: String) throws {
        // Not blocking matters only for a pipe, which is refused below: opening one would wait.
        // It is turned off again for a plain file, whose reads are to wait for the drive.
        var fd: Int32
        repeat { fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK) } while fd < 0 && errno == EINTR
        guard fd >= 0 else { throw Self.failure(errno, path) }
        var info = stat()
        var code: Int32 = 0
        if fstat(fd, &info) != 0 {
            code = errno
        } else if info.st_mode & S_IFMT != S_IFREG {
            code = info.st_mode & S_IFMT == S_IFDIR ? EISDIR : EFTYPE
        } else if fcntl(fd, F_SETFL, 0) != 0 {
            code = errno
        }
        guard code == 0 else {
            close(fd)
            throw Self.failure(code, path)
        }
        self.path = path
        descriptor = fd
        size = Int(info.st_size)
    }

    deinit {
        window?.deallocate()
        close(descriptor)
    }

    private static func failure(_ code: Int32, _ path: String) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO, userInfo: [NSFilePathErrorKey: path])
    }

    /// Fills `out` from `at`. Less than that being there means the file is not what it was when
    /// it was opened: it is being cut, or its drive is going.
    func read(into out: UnsafeMutableRawBufferPointer, at: Int) throws {
        guard !out.isEmpty else { return }
        try probe?.willRead(path, out.count)
        var done = 0
        while done < out.count {
            // One call takes at most 2 GB.
            let n = pread(descriptor, out.baseAddress! + done, min(out.count - done, 1 << 30), off_t(at + done))
            if n < 0 {
                if errno == EINTR { continue }
                throw Self.failure(errno, path)
            }
            if n == 0 { throw Self.failure(EIO, path) }
            done += n
        }
    }

    /// Hands over the first of `count` bytes at `at`. The caller has checked that there is at
    /// least one, no more than `largestSmallRead`, all inside `size`.
    func withBytes<T>(at: Int, count: Int, _ body: (UnsafeRawPointer) throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        if at < start || at + count > start + length { try move(to: at, count: count) }
        return try body(UnsafeRawPointer(window!.baseAddress! + (at - start)))
    }

    private func move(to at: Int, count: Int) throws {
        let end = start + length
        let goesOn = length > 0 && at >= start && at <= end + Self.firstWindow
        let wanted = goesOn ? min(max(length, Self.firstWindow) * 2, Self.largestWindow) : Self.firstWindow
        let from = max(0, goesOn ? at - Self.overlap : at) & ~(Self.page - 1)
        let n = min(max(wanted, at + count - from), size - from)
        length = 0 // nothing is held if the read fails
        if (window?.count ?? 0) < n {
            window?.deallocate()
            window = .allocate(byteCount: n, alignment: 16)
        }
        try read(into: UnsafeMutableRawBufferPointer(rebasing: window![0..<n]), at: from)
        start = from
        length = n
    }
}

/// For tests only: sees each read of the files opened while it is `current`.
final class ReadProbe: @unchecked Sendable {
    @TaskLocal static var current: ReadProbe?

    private let lock = NSLock()
    private var total = 0
    private let before: (String) throws -> Void
    /// Gets each path asked about (whether it is there, or what a folder holds). It can throw too.
    let asking: (String) throws -> Void

    /// `before` gets the path of the file about to be read, and can make the read fail by throwing.
    init(before: @escaping (String) throws -> Void = { _ in }, asking: @escaping (String) throws -> Void = { _ in }) {
        self.before = before
        self.asking = asking
    }

    var bytes: Int { lock.withLock { total } }

    func willRead(_ path: String, _ count: Int) throws {
        try before(path)
        lock.withLock { total += count }
    }
}
