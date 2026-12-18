import Foundation
import Testing
@testable import BookMend
import BookMendFixtures

/// A generated library of 525 books: 400 single-file books (hard links to one 4 h file, so a full
/// parse of each would show; a 60 s file when `long` is false), 50 books in MP3 parts, 25 books
/// in disc folders and 25 folders of two loose books each.
struct ScaleLibrary {
    let root: URL
    static let singles = 400, parts = 50, discs = 25, pairs = 25
    static var bookCount: Int { singles + parts + discs + 2 * pairs }

    static func make(long isLong: Bool = true) throws -> ScaleLibrary {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("bookmend-scale-\(UUID().uuidString)")
        let root = base.appendingPathComponent("Library")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        let seed = base.appendingPathComponent("seed.m4b")
        try Fixtures.makeAAC(at: seed, seconds: 60, channels: 1)
        let long = base.appendingPathComponent("long.m4b")
        try Fixtures.repeatSound(seed, times: isLong ? 240 : 1, to: long)
        for i in 0..<singles {
            let folder = root.appendingPathComponent(String(format: "Author %02d/Title %03d", i % 40, i))
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            guard link(long.path, folder.appendingPathComponent("book.m4b").path) == 0 else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        let mp3 = Fixtures.makeMP3(frames: 40)
        for i in 0..<parts {
            let folder = root.appendingPathComponent(String(format: "Parts/Book %02d", i))
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            if i.isMultiple(of: 2) {
                for n in 1...8 { try mp3.write(to: folder.appendingPathComponent(String(format: "Part %02d.mp3", n))) }
            } else {
                for (n, name) in ["Opening", "The Road", "Rain", "Harbour", "Closing"].enumerated() {
                    let url = folder.appendingPathComponent(name + ".mp3")
                    try mp3.write(to: url)
                    try Fixtures.setID3Numbers(url, track: "\(n + 1)/5")
                }
            }
        }
        for i in 0..<discs {
            for disc in 1...2 {
                let folder = root.appendingPathComponent(String(format: "Discs/Book %02d/CD%d", i, disc))
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                for n in 1...3 { try mp3.write(to: folder.appendingPathComponent(String(format: "%02d.mp3", n))) }
            }
        }
        let small = base.appendingPathComponent("small.m4b")
        try Fixtures.makeAAC(at: small, seconds: 2, channels: 1)
        for i in 0..<pairs {
            let folder = root.appendingPathComponent(String(format: "Loose/Shelf %02d", i))
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            for name in ["Emma", "Walden"] {
                let url = folder.appendingPathComponent(name + ".m4b")
                try fm.copyItem(at: small, to: url)
                try Fixtures.setMP4Album(url, "\(name) \(i)")
            }
        }
        return ScaleLibrary(root: root)
    }

    func remove() { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
}

private func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

/// A walk of 525 books must not read the sound tables of the single-file books: each of the 400
/// is a 4 h file (620,000 packets), so one full parse of each adds seconds (about 6 s in a
/// release build, far more in a debug build). The walk itself takes a fraction of a second.
@Test func aLibraryOf500BooksIsWalkedQuickly() throws {
    let lib = try ScaleLibrary.make()
    defer { lib.remove() }
    var last: LibraryProgress?
    let start = now()
    let walk = Library.books(at: lib.root, progress: { last = $0 })
    let seconds = now() - start
    #expect(walk.completed)
    #expect(walk.books.count == ScaleLibrary.bookCount)
    #expect(walk.problems.isEmpty)
    #expect(last?.books == ScaleLibrary.bookCount)
    #expect(seconds < 3, "the walk took \(seconds) s")
}

@Test func aLargeLibraryStopsWhenAsked() throws {
    let lib = try ScaleLibrary.make(long: false)
    defer { lib.remove() }
    var stopAt: Int?
    let walk = Library.books(at: lib.root, progress: { p in if p.books >= 100, stopAt == nil { stopAt = p.folders } },
                             isCancelled: { stopAt != nil })
    #expect(!walk.completed)
    #expect(walk.books.count >= 100 && walk.books.count < ScaleLibrary.bookCount)
}
