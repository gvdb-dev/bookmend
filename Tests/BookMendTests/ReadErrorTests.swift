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

private func isDenied(_ error: Error) -> Bool { (error as? POSIXError)?.code == .EACCES }

private func shown(_ walk: LibraryWalk) -> [[String]] { walk.books.map { $0.files.map(\.lastPathComponent) } }

private func problems(_ walk: LibraryWalk) -> [String] { walk.problems.map { ($0.path as NSString).lastPathComponent } }

@Test func aFileThatCannotBeReadHidesNoOtherBook() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    // Four separate books in each folder: by name, by an album of their own, and by chapters.
    for name in ["Ash", "Birch", "Cedar", "Dogwood"] { try mp3(dir, "Names/\(name).mp3", frames: 40) }
    for n in 1...4 { try mp3(dir, "Albums/Tree \(n).mp3", frames: 40, album: "Tree \(n)") }
    for n in 1...4 {
        let url = dir.appendingPathComponent("Chapters/Tree \(n).m4b")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Fixtures.makeAAC(at: url, seconds: 2)
        try Fixtures.addNeroChapters(url, [(0, "One"), (1, "Two")])
    }
    for (folder, name) in [("Names", "Cedar.mp3"), ("Albums", "Tree 3.mp3"), ("Chapters", "Tree 3.m4b")] {
        let at = dir.appendingPathComponent(folder)
        let before = Library.books(at: at)
        #expect(before.books.count == 4 && before.problems.isEmpty, "\(folder)")
        try lock(at.appendingPathComponent(name))
        let walk = Library.books(at: at)
        #expect(shown(walk) == shown(before), "\(folder): \(shown(walk))")
        #expect(problems(walk) == [name], "\(folder): \(walk.problems)")
        #expect(walk.completed)
    }
}

@Test func aPartThatCannotBeReadStaysInTheBookItsNameFits() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    // Two books in one folder whose names have one pattern, told apart by their albums.
    for n in 1...8 { try mp3(dir, String(format: "%02d.mp3", n), frames: 40 + n, album: n < 5 ? "Rain" : "Snow") }
    let whole = Library.books(at: dir)
    #expect(whole.books.map(\.files.count) == [4, 4])
    for n in [1, 3, 6] {
        let part = dir.appendingPathComponent(String(format: "%02d.mp3", n))
        try lock(part)
        let walk = Library.books(at: dir)
        #expect(walk.books == whole.books, "\(n): \(shown(walk))")
        #expect(walk.books.map(\.title) == ["Rain", "Snow"], "\(n)")
        #expect(problems(walk) == [part.lastPathComponent])
        let its = try #require(n < 5 ? walk.books.first : walk.books.last)
        #expect(throws: POSIXError.self) { try Parts.findings(for: its) }
        try lock(part, false)
    }
    // No part can be read: still one book, by its names.
    for n in 1...8 { try lock(dir.appendingPathComponent(String(format: "%02d.mp3", n))) }
    #expect(Library.books(at: dir).books.map(\.files.count) == [8])
}

@Test func aPartWhoseNameFitsNoBookIsABookOfItsOwn() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    // Joined by their track numbers: their names say nothing.
    for (n, name) in ["Ash", "Birch", "Cedar"].enumerated() { try mp3(dir, "\(name).mp3", frames: 40 + n, track: "\(n + 1)/3") }
    #expect(Library.books(at: dir).books.map(\.files.count) == [3])
    try lock(dir.appendingPathComponent("Birch.mp3"))
    let walk = Library.books(at: dir)
    #expect(shown(walk) == [["Ash.mp3", "Cedar.mp3"], ["Birch.mp3"]])
    #expect(problems(walk) == ["Birch.mp3"])
}

@Test func aLockedFileBesideABookHidesNothingOfIt() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    /// A part with an album and a track number.
    func part(_ name: String, frames: Int, track: String) throws {
        func text(_ id: String, _ text: String) -> Data { Data(id.utf8) + [0, 0, 0, UInt8(text.utf8.count + 1), 0, 0, 3] + Data(text.utf8) }
        let tags = text("TALB", "Trees") + text("TRCK", track)
        let sound = Fixtures.makeMP3(frames: frames).dropFirst(Fixtures.mp3TagSize)
        try (Data("ID3".utf8) + [4, 0, 0, 0, 0, 0, UInt8(tags.count)] + tags + sound).write(to: dir.appendingPathComponent(name))
    }
    // The third part is not there, and the second is there twice.
    try part("Ash.mp3", frames: 40, track: "1/4")
    try part("Birch.mp3", frames: 41, track: "2/4")
    try part("Birch copy.mp3", frames: 41, track: "2/4")
    try part("Dogwood.mp3", frames: 42, track: "4/4")
    try mp3(dir, "Unrelated.mp3", frames: 50, album: "Rain")
    try lock(dir.appendingPathComponent("Unrelated.mp3"))
    let walk = Library.books(at: dir)
    #expect(problems(walk) == ["Unrelated.mp3"])
    let book = try #require(walk.books.first { $0.isParts })
    #expect(book.files.count == 4)
    let faults = try Parts.findings(for: book).map(\.fault)
    #expect(faults.contains(.partMissing) && faults.contains(.partDuplicated), "\(faults)")
    #expect(try Mender.mendParts(of: book, order: .tracks, dryRun: true).trashed == ["Birch copy.mp3"])
    let mend = Output()
    #expect(mend.run(["mend", "--only", "parts", "--order", "tracks", "--dry-run", dir.path]) == 2)
    #expect(mend.out.contains("would move Birch copy.mp3 to the Trash"), "\(mend.out)")
    #expect(mend.err.contains("Unrelated.mp3: "), "\(mend.err)")
}

@Test func aFileAloneInItsFolderIsABookWhateverItsTags() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "Road.mp3", frames: 40, album: "Rain")
    try lock(dir.appendingPathComponent("Road.mp3"))
    let walk = Library.books(at: dir)
    #expect(walk.books.map(\.title) == ["Road"])
    #expect(problems(walk) == ["Road.mp3"])
}

@Test func aDiscThatCannotBeListedIsNotLeftOutOfItsBook() throws {
    let dir = try makeFolder()
    let book = dir.appendingPathComponent("Rain")
    let second = book.appendingPathComponent("CD2")
    defer { try? lock(second, false); try? FileManager.default.removeItem(at: dir) }
    for disc in 1...3 { for n in 1...2 { try mp3(book, "CD\(disc)/0\(n).mp3", frames: 40) } }
    try mp3(book, "Interview.mp3", frames: 40)
    try mp3(dir, "Snow/Snow.mp3", frames: 40)
    #expect(Library.books(at: dir).books.map(\.files.count) == [6, 1, 1])
    try lock(second)
    let walk = Library.books(at: dir)
    // Only the disc book is held back, and it is named, so what is known of it can be kept.
    #expect(shown(walk) == [["Interview.mp3"], ["Snow.mp3"]])
    #expect(problems(walk) == ["CD2", "Rain"])
    let check = Output()
    #expect(check.run(["check", dir.path]) == 2)
    #expect(check.err.contains("\(book.path): ") && check.err.contains("\(second.path): "), "\(check.err)")
    try lock(second, false)

    // A part that cannot be read in a disc folder is known by its name: the book is whole.
    let part = second.appendingPathComponent("01.mp3")
    try lock(part)
    let again = Library.books(at: dir)
    #expect(again.books.map(\.files.count) == [6, 1, 1])
    let discs = try #require(again.books.first)
    #expect { try Parts.findings(for: discs) } throws: { isDenied($0) }
    // The command line names the part, not only the book.
    let named = Output()
    #expect(named.run(["check", dir.path]) == 2)
    #expect(named.err.contains("\(book.path): CD2/01.mp3 cannot be read ("), "\(named.err)")
}

@Test func aDiscWhoseKindIsNotKnownIsNotLeftOutOfItsBook() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    for disc in 1...3 { for n in 1...2 { try mp3(dir, "Rain/CD\(disc)/0\(n).mp3", frames: 40) } }
    // Files with a disc's name are no discs.
    for n in 1...2 { try mp3(dir, "Snow/Part \(n).mp3", frames: 40) }
    let denied = ReadProbe(asking: {
        if $0.hasSuffix("/CD2") || $0.hasSuffix("/Part 1.mp3") { throw POSIXError(.EACCES) }
    })
    ReadProbe.$current.withValue(denied) {
        let walk = Library.books(at: dir)
        #expect(shown(walk) == [["Part 1.mp3", "Part 2.mp3"]])
        #expect(problems(walk) == ["CD2", "Rain", "Part 1.mp3"])
    }
}

@Test func anEntryWhoseKindIsNotKnownIsAProblem() throws {
    let dir = try makeFolder()
    defer { try? lock(dir, false); try? FileManager.default.removeItem(at: dir) }
    for n in 1...2 { try mp3(dir, "0\(n).mp3", frames: 40) }
    try mp3(dir, "More/a.mp3", frames: 40)
    // The names can be listed, and nothing more can be asked.
    let denied = ReadProbe(asking: { if $0.hasSuffix("/01.mp3") || $0.hasSuffix("/More") { throw POSIXError(.EACCES) } })
    ReadProbe.$current.withValue(denied) {
        let walk = Library.books(at: dir)
        #expect(shown(walk) == [["01.mp3", "02.mp3"]])
        #expect(problems(walk) == ["01.mp3", "More"])
        let check = Output()
        #expect(check.run(["check", dir.path]) == 2)
        #expect(check.err.contains("01.mp3: ") && check.err.contains("More: "), "\(check.err)")
    }
}

@Test func aPathThatCannotBeAskedAboutIsNotCalledAbsent() throws {
    let dir = try makeFolder()
    let inner = dir.appendingPathComponent("Locked")
    defer { try? lock(inner, false); try? FileManager.default.removeItem(at: dir) }
    try mp3(inner, "a.mp3", frames: 40)
    try lock(inner)
    let file = inner.appendingPathComponent("a.mp3")
    #expect(Library.books(at: file).problems.map(\.reason).allSatisfy { !$0.contains("no such") })
    let check = Output()
    #expect(check.run(["check", file.path]) == 2)
    #expect(!check.err.contains("no such"), "\(check.err)")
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

@Test func aPartAnUndoCannotAskAboutIsNotCalledLost() throws {
    let dir = try makeFolder()
    let second = dir.appendingPathComponent("CD2")
    defer { try? lock(second, false); try? FileManager.default.removeItem(at: dir) }
    for disc in 1...2 { for n in [1, 10] { try mp3(dir, "CD\(disc)/Part \(n).mp3", frames: 40 + n + disc) } }
    let book = try #require(Library.books(at: dir).books.first)
    let before = try names(second)
    _ = try Mender.mendParts(of: book, order: .names, dryRun: false)
    #expect(try names(second) != before)
    let mended = try #require(Library.books(at: dir).books.first)
    let journal = try #require(Mender.existingPartsJournal(for: mended))
    try lock(second)
    #expect { try Mender.unmendParts(journal: journal) } throws: {
        guard case PartsError.stranded(let lines) = $0 else { return false }
        return !lines.isEmpty && lines.allSatisfy { !$0.contains("cannot be found") && $0.contains("CD2/") && $0.contains("ermission") }
    }
    // The undo file still knows them.
    try lock(second, false)
    #expect(try Mender.unmendParts(journal: journal).isEmpty)
    #expect(try names(second) == before)
}

@Test(arguments: ["kept", "undo", "folder"])
func anUnmendSaysWhatItCouldNotAskAbout(what: String) throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "a.mp3", frames: 40)
    let url = dir.appendingPathComponent("a.mp3")
    let name = what == "kept" ? Reencode.keptURL(for: url).lastPathComponent
        : what == "undo" ? Undo.fileURL(for: url).lastPathComponent : dir.lastPathComponent
    let probe = ReadProbe(asking: { if $0.hasSuffix("/" + name) { throw POSIXError(.EIO) } })
    for path in what == "folder" ? [dir.path] : [dir.path, url.path] {
        let run = Output()
        let code = ReadProbe.$current.withValue(probe) { run.run(["unmend", path]) }
        #expect(code == 2, "\(path)")
        #expect(run.err.contains(name + ": "), "\(run.err)")
        #expect(!run.out.contains("nothing to undo"), "\(run.out)")
    }
}

@Test func anUnmendOfAReencodeSaysWhatItCouldNotRead() throws {
    let dir = try makeFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try mp3(dir, "a.mp3", frames: 40)
    let url = dir.appendingPathComponent("a.mp3")
    try FileManager.default.copyItem(at: url, to: Reencode.keptURL(for: url))
    let undoFile = Undo.fileURL(for: url)
    try Data("{}".utf8).write(to: undoFile)
    try lock(undoFile)
    let run = Output()
    #expect(run.run(["unmend", dir.path]) == 2)
    #expect(run.err.contains(undoFile.lastPathComponent + ": "), "\(run.err)")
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
