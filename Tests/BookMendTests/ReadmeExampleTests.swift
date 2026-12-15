import BookMend
import BookMendFixtures
import Foundation
import Testing

// The example in README.md, "Using the library", word for word inside `example`. This file
// imports BookMend without @testable, so the example compiles against the public API only.

/// Keeps the example's output out of the test log.
private func print(_ items: Any...) {}

private func example(_ book: URL) throws {
    // Reading the structure is quick.
    for finding in try QuickCheck.findings(for: book) {
        print(finding.sentence)
    }

    // Listening decodes every packet of sound, so it takes a while on a long book.
    let heard = try ListenThrough.findings(for: book)
    for finding in heard.findings {
        print(finding.sentence)
    }

    // Mend what can be mended. The undo record is written beside the file first.
    let outcome = try Mender.mend(book, listen: heard)
    print("mended:", outcome.mended)
    for (fault, reason) in outcome.refused {
        print("not mended:", fault, reason)
    }
}

@Test func theReadmeExampleRunsAgainstThePublicAPI() throws {
    let book = FileManager.default.temporaryDirectory.appendingPathComponent("bookmend-\(UUID().uuidString)-Book.m4b")
    defer {
        try? FileManager.default.removeItem(at: book)
        try? FileManager.default.removeItem(at: Undo.fileURL(for: book))
    }
    try Fixtures.makeAAC(at: book, seconds: 30)
    try Fixtures.corrupt(book, packets: 200..<210)
    try example(book)
    #expect(try ListenThrough.findings(for: book).findings.isEmpty)
    #expect(FileManager.default.fileExists(atPath: Undo.fileURL(for: book).path))
}
