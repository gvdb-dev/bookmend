import Foundation
import Testing
@testable import BookMend
import BookMendFixtures

@Test func severityFollowsTheSpecsTable() {
    let s = { (a: Double, b: Double) in Span(start: a, end: b, packets: 0..<1) }
    #expect(Severity.of([s(10, 10.19)]) == .fewWords)
    #expect(Severity.of([s(10, 40)]) == .sentenceOrMore)
    #expect(Severity.of([s(10, 71)]) == .worthReplacing)
    #expect(Severity.of([s(1, 1.1), s(2, 2.1), s(3, 3.1), s(4, 4.1)]) == .worthReplacing)
}

@Test func damagedSentenceSaysTimeAndLength() {
    let f = Finding(fault: .soundDamaged, detail: nil, spans: [Span(start: 25597.86, end: 25598.05, packets: 1102442..<1102450)])
    #expect(f.sentence == "Sound damaged at 7:06:37 (0.2 s). A few words are lost; players may freeze or stop there.")
}

@Test func everyFaultHasAPlainSentenceWithoutEmDashes() {
    for fault in Fault.allCases {
        let f = Finding(fault: fault, detail: "detail", spans: [Span(start: 0, end: 30, packets: 0..<3)])
        #expect(!f.sentence.isEmpty)
        #expect(!f.sentence.contains("\u{2014}"))
    }
}

@Test func fixtureIsAACWithTheIndexFirst() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
    defer { try? FileManager.default.removeItem(at: url) }
    try Fixtures.makeAAC(at: url, seconds: 5)
    let data = try Data(contentsOf: url)
    var types: [String] = []
    var offset = 0
    while offset + 8 <= data.count, types.count < 3 {
        let size = data[offset..<offset + 4].reduce(0) { $0 << 8 | Int($1) }
        types.append(String(decoding: data[offset + 4..<offset + 8], as: UTF8.self))
        guard size >= 8 else { break }
        offset += size
    }
    #expect(types == ["ftyp", "moov", "free"])
}

@Test func findingEncodesAStableShapeAndRoundTrips() throws {
    let span = Span(start: 1, end: 2.5, packets: 3..<9)
    let damaged = Finding(fault: .soundDamaged, detail: nil, spans: [span])
    let plain = Finding(fault: .indexAtEnd, detail: "x", spans: [])
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    for f in [damaged, plain] {
        let data = try encoder.encode(f)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(object.keys) == ["fault", "detail", "spans", "severity"])
        #expect(try JSONDecoder().decode(Finding.self, from: data) == f)
    }
    let object = try #require(try JSONSerialization.jsonObject(with: encoder.encode(damaged)) as? [String: Any])
    #expect(object["severity"] as? String == "fewWords")
    #expect(object["detail"] is NSNull)
    let other = try #require(try JSONSerialization.jsonObject(with: encoder.encode(plain)) as? [String: Any])
    #expect(other["severity"] is NSNull)
}
