import Foundation

public enum Fault: String, Codable, Sendable, CaseIterable {
    case soundDamaged, mixedFormats, indexAtEnd, wrongLength, chaptersDisagree
    case chaptersBroken, partMissing, partDuplicated, partsOrder, notHandled
}

public struct Span: Codable, Equatable, Sendable {
    public var start: Double
    public var end: Double
    public var packets: Range<Int>

    public init(start: Double, end: Double, packets: Range<Int>) {
        self.start = start
        self.end = end
        self.packets = packets
    }

    public var length: Double { end - start }
}

public enum Severity: String, Codable, Sendable {
    case fewWords, sentenceOrMore, worthReplacing

    /// Under 5 s in all is a few words; up to 60 s is a sentence or more;
    /// over 60 s in all, or more than 3 spans, is worth replacing.
    public static func of(_ spans: [Span]) -> Severity {
        let total = spans.reduce(0) { $0 + $1.length }
        if total > 60 || spans.count > 3 { return .worthReplacing }
        if total < 5 { return .fewWords }
        return .sentenceOrMore
    }
}

public struct Finding: Codable, Equatable, Sendable {
    public var fault: Fault
    public var detail: String?
    public var spans: [Span]

    public init(fault: Fault, detail: String?, spans: [Span]) {
        self.fault = fault
        self.detail = detail
        self.spans = spans
    }

    /// How much is lost, for damaged sound; nil for every other fault.
    public var severity: Severity? {
        fault == .soundDamaged && !spans.isEmpty ? Severity.of(spans) : nil
    }

    // The stable shape: `fault`, `detail`, `spans` and `severity`, each always present.
    private enum CodingKeys: String, CodingKey { case fault, detail, spans, severity }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        fault = try c.decode(Fault.self, forKey: .fault)
        detail = try c.decodeIfPresent(String.self, forKey: .detail)
        spans = try c.decode([Span].self, forKey: .spans)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(fault, forKey: .fault)
        try c.encode(detail, forKey: .detail)
        try c.encode(spans, forKey: .spans)
        try c.encode(severity, forKey: .severity)
    }

    /// One plain English line for the command line.
    public var sentence: String {
        switch fault {
        case .soundDamaged:
            return soundSentence
        case .mixedFormats:
            return with("The parts are not all the same format.", " The player may skip or stop between them.")
        case .indexAtEnd:
            return "The index is stored at the end of the file, so players are slow to open it."
        case .wrongLength:
            return with("The length stored in the file does not match the sound.", " Progress and seeking may be off.")
        case .chaptersDisagree:
            return with("The chapter lists in the file disagree.", " Players may show different chapters.")
        case .chaptersBroken:
            return with("The chapters are broken.", " Players may show none or the wrong ones.")
        case .partMissing:
            return with("A part is missing.", " Some of the book is not there.")
        case .partDuplicated:
            return with("A part appears twice.", " Some of the book will play twice.")
        case .partsOrder:
            return with("The parts are in the wrong order.", " The book will play out of sequence.")
        case .notHandled:
            return with("This file is not handled.", " It has not been changed.")
        }
    }

    private func with(_ base: String, _ tail: String) -> String {
        if let detail, !detail.isEmpty { return base + " " + detail + (detail.hasSuffix(".") ? "" : ".") + tail }
        return base + tail
    }

    private var soundSentence: String {
        let total = spans.reduce(0) { $0 + $1.length }
        let length = String(format: "%.1f", total)
        let place: String
        if spans.count > 1 {
            place = "Sound damaged in \(spans.count) places, first at \(Finding.clock(spans[0].start)) (\(length) s in all)."
        } else if let s = spans.first {
            place = "Sound damaged at \(Finding.clock(s.start)) (\(length) s)."
        } else {
            place = "Sound damaged."
        }
        switch Severity.of(spans) {
        case .fewWords:
            return place + " A few words are lost; players may freeze or stop there."
        case .sentenceOrMore:
            return place + " A sentence or more is lost; another copy would be better."
        case .worthReplacing:
            return place + " A sentence or more is lost; another copy would be better. This copy is worth replacing."
        }
    }

    /// Hours, minutes and seconds; "?:??:??" for a time that cannot be counted (a crafted file
    /// can state one).
    static func clock(_ seconds: Double) -> String {
        guard seconds.isFinite, let t = Int(rounding: max(0, seconds), .towardZero) else { return "?:??:??" }
        return String(format: "%d:%02d:%02d", t / 3600, t % 3600 / 60, t % 60)
    }
}
