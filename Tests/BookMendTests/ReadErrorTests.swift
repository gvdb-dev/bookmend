import Foundation
import Testing
@testable import BookMend
@testable import BookMendCLI
import BookMendFixtures

// What happens when a file cannot be read now. The errors are real where they can be: a file cut
// while it is read, or one that may not be opened. Where that would destroy the file the test is
// about, the read is made to fail by `ReadProbe`.

private func makeFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("bookmend-error-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func mp3(_ folder: URL, _ name: String, frames: Int, track: String? = nil, album: String? = nil) throws {
    let url = folder.appendingPathComponent(name)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Fixtures.makeMP3(frames: frames).write(to: url)
    if let track { try Fixtures.setID3Numbers(url, track: track) }
    if let album { try Fixtures.setID3Album(url, album) }
}

private func lock(_ url: URL, _ locked: Bool = true) throws {
    try FileManager.default.setAttributes([.posixPermissions: locked ? 0o000 : 0o755], ofItemAtPath: url.path)
}

private func names(_ folder: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
}

private final class Counter { var reads = 0 }

/// Runs `body` again and again: with `fail` done in place of its first read, then its second, until
/// it runs with no read left to fail. `fail` gets the path; a read of a path it returns false for
/// is not counted. `check` sees how each failed run ended. Returns the number of failed runs.
private func failingEachRead<T>(fail: (String) throws -> Bool, _ body: () throws -> T,
                                check: (Int, Result<T, Error>) throws -> Void) throws -> Int {
    for n in 1...2000 {
        let counter = Counter()
        var failed = false
        // The closure is called only while `withValue` runs.
        let result: Result<T, Error> = withoutActuallyEscaping(fail) { fail in
            let probe = ReadProbe(before: { path in
                counter.reads += 1
                if counter.reads >= n, try fail(path) { failed = true } else if counter.reads >= n { counter.reads -= 1 }
            })
            return ReadProbe.$current.withValue(probe) { Result { try body() } }
        }
        if !failed, case .success = result { return n - 1 }
        try check(n, result)
    }
    Issue.record("no end to the reads")
    return 0
}

/// A failed read that did not end as it should. Thrown, so the first one ends the test.
private struct Unexpected: Error { let what: String }

private func isEIO(_ error: Error) -> Bool { (error as? POSIXError)?.code == .EIO }

// MARK: Checks

@Test(arguments: ["m4b", "mp3"])
func aFileCutDuringACheckIsAnErrorWhereverItIsCut(kind: String) throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("a." + kind)
    if kind == "mp3" {
        try Fixtures.makeMP3(frames: 300).write(to: url)
    } else {
        try Fixtures.makeAAC(at: url, seconds: 4)
        try Fixtures.addNeroChapters(url, [(0, "One"), (1, "Two")])
        try Fixtures.addQuickTimeChapters(url, [(0, "One"), (1, "Two")])
    }
    let whole = try Data(contentsOf: url)
    let checks: [(String, () throws -> [Finding])] = [
        ("quick", { try QuickCheck.findings(for: url) }), ("listen", { try ListenThrough.findings(for: url).findings }),
    ]
    for (name, run) in checks where kind == "m4b" || name == "listen" {
        let runs = try failingEachRead(fail: { _ in truncate(url.path, 0) == 0 }, run) { n, result in
            guard case .failure(let error) = result, isEIO(error) else {
                throw Unexpected(what: "\(name), read \(n): \(result)")
            }
            try whole.write(to: url)
        }
        #expect(runs > 2, "\(name): \(runs)")
    }
}

@Test func aPartThatCannotBeReadIsNotAMissingPart() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    for n in 1...4 { try mp3(dir, "0\(n).mp3", frames: 40 + n, track: "\(n)/4") }
    let second = dir.appendingPathComponent("02.mp3")
    let whole = try Data(contentsOf: second)
    // Cut while it is read, at each read of it.
    let runs = try failingEachRead(fail: { $0.hasSuffix("/02.mp3") && truncate($0, 0) == 0 }, { try Parts.findings(in: dir) }) { n, result in
        guard case .failure(let error) = result, isEIO(error) else { throw Unexpected(what: "read \(n): \(result)") }
        try whole.write(to: second)
    }
    #expect(runs > 0)
    // Not to be opened.
    try lock(second)
    #expect { try Parts.findings(in: dir) } throws: { ($0 as? POSIXError)?.code == .EACCES }
    #expect(throws: PartsError.self) { try Mender.mendParts(in: dir, order: .tracks, dryRun: true) }
    let check = Output()
    #expect(check.run(["check", dir.path]) == 2)
    #expect(check.err.contains("02.mp3: "), "\(check.err)")
    #expect(!check.out.contains("missing"), "\(check.out)")
    // Said once, though both the walk and the listen met it.
    let listen = Output()
    #expect(listen.run(["listen", dir.path]) == 2)
    #expect(listen.err.components(separatedBy: "02.mp3: ").count == 2, "\(listen.err)")
    try lock(second, false)
    #expect(try Parts.findings(in: dir).isEmpty)
}

@Test func copiesThatCannotBeComparedAreAnError() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    for n in 1...3 { try mp3(dir, "0\(n).mp3", frames: 40, track: "\(n)/3") }
    let runs = try failingEachRead(fail: { if $0.hasSuffix("/03.mp3") { throw POSIXError(.ENXIO) } else { false } },
                                   { try Parts.findings(in: dir) }) { n, result in
        guard case .failure(let error) = result, (error as? POSIXError)?.code == .ENXIO else {
            throw Unexpected(what: "read \(n): \(result)")
        }
    }
    #expect(runs > 1)
}

private final class Output {
    var out = "", err = ""
    func run(_ args: [String]) -> Int32 {
        bookmend(arguments: args, console: Console(out: { self.out += $0 }, err: { self.err += $0 }, errIsTTY: false))
    }
}

// MARK: Books

@Test func filesThatCannotBeReadAreNotSortedIntoBooks() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    // Three parts by album, whose names say nothing; a whole book with chapters; another folder.
    for (n, name) in ["Opening", "The Road", "Rain"].enumerated() { try mp3(dir, "Book/\(name).mp3", frames: 40 + n, album: "Rain") }
    let whole = dir.appendingPathComponent("Book/Whole.m4b")
    try Fixtures.makeAAC(at: whole, seconds: 2)
    try Fixtures.addNeroChapters(whole, [(0, "One"), (1, "Two")])
    for n in 1...2 { try mp3(dir, "Other/Part \(n).mp3", frames: 40) }
    let before = Library.books(at: dir)
    #expect(before.books.map(\.files.count).sorted() == [1, 2, 3])
    #expect(before.problems.isEmpty)

    let locked = dir.appendingPathComponent("Book/The Road.mp3")
    try lock(locked)
    let walk = Library.books(at: dir)
    // Not a book of two parts and a book of one.
    #expect(walk.books.map { $0.files.map(\.lastPathComponent) } == [["Whole.m4b"], ["Part 1.mp3", "Part 2.mp3"]])
    #expect(walk.problems.map { ($0.path as NSString).lastPathComponent } == ["The Road.mp3"])
    #expect(walk.completed)

    // Alone in its folder it is a book, whatever its tags say.
    try lock(locked, false)
    let alone = dir.appendingPathComponent("Alone/Road.mp3")
    try mp3(dir, "Alone/Road.mp3", frames: 40, album: "Rain")
    try lock(alone)
    let again = Library.books(at: dir)
    #expect(again.books.first { $0.files.map(\.lastPathComponent) == ["Road.mp3"] }?.title == "Road")
    #expect(again.problems.map { ($0.path as NSString).lastPathComponent } == ["Road.mp3"])
}

@Test func aDiscThatCannotBeListedIsNotLeftOutOfItsBook() throws {
    let dir = try makeFolder()
    let second = dir.appendingPathComponent("CD2")
    defer { try? lock(second, false); try? FileManager.default.removeItem(at: dir) }
    for disc in 1...3 { for n in 1...2 { try mp3(dir, "CD\(disc)/0\(n).mp3", frames: 40) } }
    #expect(Library.books(at: dir).books.map(\.files.count) == [6])
    try lock(second)
    let walk = Library.books(at: dir)
    #expect(walk.books.isEmpty, "\(walk.books.map(\.relativePaths))")
    #expect(walk.problems.map { ($0.path as NSString).lastPathComponent } == ["CD2"])
}

// MARK: Plans

@Test func aPartThatCannotBeReadStopsAReencode() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    // Most of the book is 44.1 kHz only while the first part counts.
    for (name, seconds, rate) in [("01.m4a", 5.0, 44100.0), ("02.m4a", 1.0, 44100.0), ("03.m4a", 3.0, 22050.0)] {
        try Fixtures.makeAAC(at: dir.appendingPathComponent(name), seconds: seconds, sampleRate: rate)
    }
    #expect(try Mender.reencodeParts(in: dir, dryRun: true).reencoded.map(\.name) == ["03.m4a"])
    try lock(dir.appendingPathComponent("01.m4a"))
    #expect {
        try Mender.reencodeParts(in: dir, dryRun: true)
    } throws: { if case PartsError.unreadable("01.m4a", _) = $0 { true } else { false } }
}

@Test func anUndoFileThatCannotBeReadIsAnError() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    for n in 1...2 { try mp3(dir, "Part \(n).mp3", frames: 40 + n) }
    let book = Book(root: dir, files: try Parts.files(in: dir))
    let journal = Mender.newPartsJournal(for: book)
    _ = try Mender.mendParts(of: book, order: .names, dryRun: false)
    let mended = Book(root: dir, files: try Parts.files(in: dir))
    try lock(journal)
    let denied = { (error: any Error) in (error as? POSIXError)?.code == .EACCES }
    #expect { try Parts.findings(for: mended) } throws: { denied($0) }
    #expect { try Mender.mendParts(of: mended, order: .names, dryRun: true) } throws: { denied($0) }
    #expect { try Mender.unmendParts(of: mended) } throws: { denied($0) }
    try lock(journal, false)
    #expect(try Mender.unmendParts(of: mended).isEmpty)

    let url = dir.appendingPathComponent("Part 1.mp3")
    let undoFile = Undo.fileURL(for: url)
    try Data("{}".utf8).write(to: undoFile)
    #expect(try Undo.isUnfinished(undoFile, for: url) == false)
    try lock(undoFile)
    #expect { try Undo.isUnfinished(undoFile, for: url) } throws: { denied($0) }
}

// MARK: Mends and undos

/// Fails the reads, one after the other, of a mend of `url` and then of its undo. Each time the
/// file is whole and nothing is left beside it.
private func failEachReadOfAMend(_ url: URL, listen: ListenResult) throws {
    let dir = url.deletingLastPathComponent()
    let original = try Data(contentsOf: url)
    let undoFile = Undo.fileURL(for: url)
    for cutting in [true, false] {
        // The working copy is really cut. A read of the original is made to fail.
        func fail(_ path: String) throws -> Bool {
            let isCopy = (path as NSString).lastPathComponent.hasPrefix(".bookmend-")
            if isCopy != cutting { return false }
            if cutting { return truncate(path, 0) == 0 }
            throw POSIXError(.EIO)
        }
        func unchanged(_ what: String, _ n: Int, _ result: Result<Void, Error>, _ bytes: Data, _ files: [String]) throws {
            guard case .failure = result else { throw Unexpected(what: "\(what), read \(n): no error") }
            #expect(try Data(contentsOf: url) == bytes, "\(what), read \(n)")
            #expect(try names(dir) == files, "\(what), read \(n)")
        }
        let name = url.lastPathComponent
        let mends = try failingEachRead(fail: fail, { _ = try Mender.mend(url, listen: listen) }) {
            try unchanged("mend", $0, $1, original, [name])
        }
        #expect(mends > 5, "\(mends)")
        let record = try JSONDecoder().decode(UndoRecord.self, from: Data(contentsOf: undoFile))
        let mended = try Data(contentsOf: url)
        #expect(mended != original)
        let undos = try failingEachRead(fail: fail, { try Undo.revert(url, with: record) }) {
            try unchanged("undo", $0, $1, mended, [name, undoFile.lastPathComponent])
        }
        #expect(undos > 0, "\(undos)")
        #expect(try Data(contentsOf: url) == original)
        try FileManager.default.removeItem(at: undoFile)
    }
}

@Test func aReadThatFailsDuringAMendOrUndoLeavesTheFileWhole() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("a.m4b")
    try Fixtures.makeAAC(at: url, seconds: 5)
    try Fixtures.corrupt(url, packets: 100..<103)
    try Fixtures.addNeroChapters(url, [(0, "One"), (1, "Two"), (3, "Three")])
    try Fixtures.moveIndexToEnd(url)
    try Fixtures.setMovieDuration(url, seconds: 100)
    try Fixtures.addQuickTimeChapters(url, [(0, "Uno"), (2, "Dos")])
    try failEachReadOfAMend(url, listen: ListenThrough.findings(for: url))
}

@Test func aReadThatFailsDuringAnMP3MendOrUndoLeavesTheFileWhole() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("a.mp3")
    try Fixtures.makeMP3(frames: 300).write(to: url)
    try Fixtures.corruptMP3(url, frames: 100..<103)
    try failEachReadOfAMend(url, listen: ListenThrough.findings(for: url))
}

@Test func aReadThatFailsDuringAPartsMendMovesNothing() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    for n in 1...3 { try mp3(dir, "Part \(n).mp3", frames: n == 3 ? 41 : 40) }
    var other = try Data(contentsOf: dir.appendingPathComponent("Part 2.mp3"))
    other[other.count - 1] = 1 // as long as the first, but not a copy
    try other.write(to: dir.appendingPathComponent("Part 2.mp3"))
    let files = try names(dir)
    let runs = try failingEachRead(fail: { _ in throw POSIXError(.EIO) },
                                   { _ = try Mender.mendParts(in: dir, order: .names, dryRun: false) }) { n, result in
        guard case .failure(let error) = result, case PartsError.unreadable = error else { throw Unexpected(what: "read \(n): \(result)") }
        let now = try names(dir)
        #expect(now == files, "read \(n)")
    }
    #expect(runs > 3)
    #expect(try names(dir).contains("1 - Part 1.mp3"))
}
