import Foundation

public enum Pace: Sendable {
    case full
    /// Decode for `burst`, then sleep for `pause`, over and over.
    case gentle(burst: Duration, pause: Duration)
}

public struct ListenResult: Sendable, Equatable {
    public var findings: [Finding]
    /// False when the listen was cancelled before the end.
    public var completed: Bool
    /// False whenever the sound was not decoded through: cancelled, or not handled.
    /// "Completed with no findings" means clean only when this is true.
    public var listened: Bool
    /// Packet indices for MP4, frame indices (into `MP3Audio.frames`) for MP3.
    public var damagedPackets: [Int]

    /// For a result the app kept from an earlier listen, so that a mend need not listen again.
    /// The packets are places in the file as it was then: keep its size and date with them, and
    /// listen again when either has changed, or a mend would silence sound that is not damaged.
    public init(findings: [Finding], completed: Bool, listened: Bool, damagedPackets: [Int]) {
        self.findings = findings
        self.completed = completed
        self.listened = listened
        self.damagedPackets = damagedPackets
    }
}

/// Decodes every packet and reports where decoding fails, as spans with times.
public enum ListenThrough {
    /// Bad packets fewer than this far apart join one span.
    private static let joinDistance = 10

    /// Decodes every packet and reports damage as spans with times. Limit: damage before the
    /// decoder's first output (the first few AAC packets, under 0.07 s) cannot be told from
    /// priming, so it is not seen.
    public static func findings(
        for url: URL,
        pace: Pace = .full,
        progress: (Double) -> Void = { _ in },
        isCancelled: () -> Bool = { false }
    ) throws -> ListenResult {
        switch url.pathExtension.lowercased() {
        case "m4b", "m4a":
            return try listenMP4(url, pace, progress, isCancelled)
        case "mp3":
            return try listenMP3(url, pace, progress, isCancelled)
        default:
            throw MP4Error.notMP4
        }
    }

    private static func listenMP4(
        _ url: URL, _ pace: Pace, _ progress: (Double) -> Void, _ isCancelled: () -> Bool
    ) throws -> ListenResult {
        let file = try ByteReader(url)
        let mp4 = try MP4Audio(url, in: file)
        var findings: [Finding] = []
        if mp4.sampleEntryCount > 1 {
            findings.append(Finding(fault: .mixedFormats, detail: "\(mp4.sampleEntryCount) sample descriptions", spans: []))
        }
        guard let config = mp4.config, config.channels <= 2,
              let decoder = try? PacketDecoder(aac: config) else {
            findings.append(Finding(fault: .notHandled, detail: "The sound is not AAC with one or two channels.", spans: []))
            return ListenResult(findings: findings, completed: true, listened: false, damagedPackets: [])
        }
        let table = mp4.packets
        let (bad, completed) = try run(count: table.sizes.count, pace: pace, progress: progress, isCancelled: isCancelled) { i in
            // Packets of other sample descriptions need another decoder; they are left out.
            if table.descriptionIndices[i] != 1 { return false }
            let packet = try file.bytes(table.offsets[i]..<(table.offsets[i] + table.sizes[i]))
            if case .damaged = decoder.decode(packet) { return true }
            return false
        }
        let spans = group(bad).map {
            Span(start: table.times[$0.lowerBound], end: table.times[$0.upperBound - 1] + table.packetDuration, packets: $0)
        }
        if !spans.isEmpty { findings.append(Finding(fault: .soundDamaged, detail: nil, spans: spans)) }
        return ListenResult(findings: findings, completed: completed, listened: completed, damagedPackets: bad)
    }

    private static func listenMP3(
        _ url: URL, _ pace: Pace, _ progress: (Double) -> Void, _ isCancelled: () -> Bool
    ) throws -> ListenResult {
        let file = try ByteReader(url)
        let mp3 = try MP3Audio(file)
        let decoder = try PacketDecoder(mp3SampleRate: mp3.sampleRate, channels: mp3.channels)
        let frames = mp3.frames
        let (bad, completed) = try run(count: frames.count, pace: pace, progress: progress, isCancelled: isCancelled) { i in
            let f = frames[i]
            if case .damaged = decoder.decode(try file.bytes(f.offset..<(f.offset + f.size))) { return true }
            return false
        }
        func duration(_ f: MP3Frame) -> Double {
            Double((f.header >> 19) & 3 == 3 ? 1152 : 576) / Double(mp3.sampleRate)
        }
        let spans = group(bad).map {
            Span(start: frames[$0.lowerBound].time,
                 end: frames[$0.upperBound - 1].time + duration(frames[$0.upperBound - 1]), packets: $0)
        }
        let findings = spans.isEmpty ? [] : [Finding(fault: .soundDamaged, detail: nil, spans: spans)]
        return ListenResult(findings: findings, completed: completed, listened: completed, damagedPackets: bad)
    }

    /// Visits indices in order, honouring cancel, pace and progress. `isBad` returns true for damage.
    private static func run(
        count: Int, pace: Pace, progress: (Double) -> Void, isCancelled: () -> Bool,
        isBad: (Int) throws -> Bool
    ) throws -> (bad: [Int], completed: Bool) {
        var bad: [Int] = []
        let clock = ContinuousClock()
        var burstStart = clock.now
        var lastPercent = -1
        for i in 0..<count {
            if isCancelled() { return (bad, false) }
            if try isBad(i) { bad.append(i) }
            let percent = (i + 1) * 100 / count
            if percent != lastPercent {
                lastPercent = percent
                progress(Double(i + 1) / Double(count))
            }
            if case .gentle(let burst, let pause) = pace, clock.now - burstStart >= burst {
                Thread.sleep(forTimeInterval: Double(pause.components.seconds) + Double(pause.components.attoseconds) / 1e18)
                burstStart = clock.now
            }
        }
        if count == 0 { progress(1) }
        return (bad, true)
    }

    /// Index ranges, from first to last bad index, joining those fewer than `joinDistance` apart.
    private static func group(_ bad: [Int]) -> [Range<Int>] {
        var out: [Range<Int>] = []
        for i in bad {
            if let last = out.last, i - (last.upperBound - 1) < joinDistance {
                out[out.count - 1] = last.lowerBound..<(i + 1)
            } else {
                out.append(i..<(i + 1))
            }
        }
        return out
    }
}
