import AVFoundation
import CryptoKit
import Darwin
import Foundation
import Testing
@testable import BookMend

/// Tests on real audiobooks. They run only when BOOKMEND_REAL_FILES names a folder holding
/// "The Housemaid.m4b" and "Never Split the Difference/" (12 MP3 parts). A plain `swift test`
/// skips them. The files in that folder are never changed: each mend works on a clone.
///
/// Run them in a release build (a debug build takes about 30 minutes):
///
///     BOOKMEND_REAL_FILES=/private/tmp/bookmend-real swift test -c release -Xswiftc -enable-testing --filter RealFileTests

private enum Real {
    static let folder: URL? = ProcessInfo.processInfo.environment["BOOKMEND_REAL_FILES"]
        .flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
    static var enabled: Bool { folder != nil }

    static var housemaid: URL { folder!.appendingPathComponent("The Housemaid.m4b") }
    static var mp3Book: URL { folder!.appendingPathComponent("Never Split the Difference", isDirectory: true) }

    struct Stamp: Equatable { let size: Int; let modified: Date; let sha256: String }

    /// The SHA-256 of The Housemaid in the library, which the clone must match.
    static let housemaidSHA256 = "a3d35ca741ee5a730a6c79988838b75d4a180c7b0bb1f90f22e787716b9c43fd"

    /// SHA-256 in 4 MB pieces, each in its own autorelease pool so the pieces are freed as it goes
    /// (the footprint measure of the listen must not see the hashing).
    static func hash(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var more = true
        while more {
            try autoreleasepool {
                let chunk = try handle.read(upToCount: 4 * 1024 * 1024) ?? Data()
                more = !chunk.isEmpty
                hasher.update(data: chunk)
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func stamp(_ url: URL) throws -> Stamp {
        let a = try FileManager.default.attributesOfItem(atPath: url.path)
        return Stamp(size: (a[.size] as! NSNumber).intValue, modified: a[.modificationDate] as! Date,
                     sha256: try hash(url))
    }

    /// Size, modification date and SHA-256 of every file under the folder, taken once, when the
    /// first test's `init` asks for it (before any test does work). A failure is kept and thrown.
    static let before: Result<[String: Stamp], Error> = Result { try snapshot() }

    static func baseline() throws -> [String: Stamp] { try before.get() }

    static func snapshot() throws -> [String: Stamp] {
        var out: [String: Stamp] = [:]
        guard let folder, let walk = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        for case let url as URL in walk {
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
            if !isDir.boolValue { out[url.path] = try stamp(url) }
        }
        return out
    }

    static func sourceIsUnchanged() throws -> Bool {
        try snapshot() == baseline()
    }

    static func clock(_ seconds: Double) -> String { Finding.clock(seconds) }

    /// The process's physical footprint (`task_vm_info`). Not `resident_size`: that counts the
    /// clean pages of a memory-mapped file the listen has read, which the system can drop at
    /// any time and which are not memory the listen holds (about 570 MB for The Housemaid).
    static func residentBytes() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint) : 0
    }

    /// Samples the resident size from a background timer until stopped.
    final class MemorySampler: @unchecked Sendable {
        private let lock = NSLock()
        private var peak = 0
        private var samples = 0
        private let timer: DispatchSourceTimer

        init(every interval: Double = 0.25) {
            timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "bookmend.memory-sampler"))
            timer.schedule(deadline: .now(), repeating: interval)
            timer.setEventHandler { [unowned self] in self.sample() }
            timer.resume()
        }

        private func sample() {
            let now = Real.residentBytes()
            lock.lock(); peak = max(peak, now); samples += 1; lock.unlock()
        }

        func stop() -> (peak: Int, samples: Int) {
            timer.cancel()
            sample()
            lock.lock(); defer { lock.unlock() }
            return (peak, samples)
        }
    }

    static func megabytes(_ bytes: Int) -> String { String(format: "%.1f MB", Double(bytes) / 1_048_576) }

    /// A clone of `source` in a fresh temporary folder. Remove `folder` when done.
    static func clone(_ source: URL) throws -> (folder: URL, file: URL) {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("bookmend-real-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(source.lastPathComponent)
        try FileManager.default.copyItem(at: source, to: file)
        return (folder, file)
    }

    /// The chapter list a player would use, read with BookMend's own readers.
    static func chapters(of url: URL) throws -> (chosen: [Chapter], quickTime: [Chapter]?, nero: [Chapter]?) {
        let f = try MappedFile(url)
        let audio = try MP4Audio(url)
        let q = try ChapterList.quickTime(f, audio)
        let n = try ChapterList.nero(f, audio)
        return (ChapterList.chosen(quickTime: q, nero: n, soundDuration: audio.soundDuration), q, n)
    }

    static func avfoundationChapterCount(of url: URL) async throws -> Int {
        let asset = AVURLAsset(url: url)
        let locales = try await asset.load(.availableChapterLocales)
        let languages = locales.isEmpty ? ["en"] : locales.map(\.identifier)
        let groups = try await asset.loadChapterMetadataGroups(bestMatchingPreferredLanguages: languages)
        return groups.count
    }
}

@Suite("Real files", .enabled(if: Real.enabled), .serialized)
struct RealFileTests {
    /// Runs before each test body: takes the snapshot of the source files before any work.
    init() throws {
        let files = try Real.baseline()
        #expect(files[Real.housemaid.path]?.sha256 == Real.housemaidSHA256)
    }

    @Test func housemaidQuickCheck() throws {
        let url = Real.housemaid
        let faults = try QuickCheck.findings(for: url).map(\.fault)
        print("housemaidQuickCheck: \(faults.map(\.rawValue))")
        #expect(faults.contains(.indexAtEnd))
        #expect(!faults.contains(.chaptersBroken))
        #expect(!faults.contains(.chaptersDisagree))
        let lists = try Real.chapters(of: url)
        #expect(lists.chosen.count == 65)
        #expect(try Real.sourceIsUnchanged())
    }

    @Test func housemaidListen() throws {
        let url = Real.housemaid
        let baseline = Real.residentBytes()
        let sampler = Real.MemorySampler(every: 0.25)
        defer { _ = sampler.stop() }
        let clock = ContinuousClock()
        let start = clock.now
        let result = try ListenThrough.findings(for: url)
        let elapsed = clock.now - start
        let memory = sampler.stop()
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18

        print("housemaidListen: time \(String(format: "%.1f", seconds)) s (full pace)")
        print("housemaidListen: peak footprint \(Real.megabytes(memory.peak)) over \(memory.samples) samples (before: \(Real.megabytes(baseline)))")
        print("housemaidListen: \(result.findings.map(\.sentence))")

        // An earlier exploration, with a different decoding loop, flagged 1102442..<1102450 (8
        // packets). The listen-through here also flags the three before them, 1102439..<1102442.
        #expect(result.completed && result.listened)
        #expect(result.damagedPackets == Array(1102439..<1102450))
        #expect(result.findings.count == 1)
        let finding = try #require(result.findings.first)
        #expect(finding.fault == .soundDamaged)
        #expect(finding.spans.count == 1)
        let span = try #require(finding.spans.first)
        #expect(span.packets == 1102439..<1102450)
        #expect(abs(span.start - (7 * 3600 + 6 * 60 + 38)) <= 1)
        #expect(finding.severity == .fewWords)
        #expect(memory.samples >= Int(seconds / 0.5))
        #expect(memory.peak < 200 * 1_048_576)
        #expect(try Real.sourceIsUnchanged())
    }

    @Test func housemaidMend() async throws {
        let (folder, clone) = try Real.clone(Real.housemaid)
        defer { try? FileManager.default.removeItem(at: folder) }
        let originalSize = try Real.stamp(Real.housemaid).size
        let shaBefore = try SafeUpdate.sha256(of: clone)
        let tableBefore = try MP4Audio(clone).packets
        let chaptersBefore = try Real.chapters(of: clone).chosen
        #expect(chaptersBefore.count == 65)

        let outcome = try Mender.mend(clone, only: [.silence, .index])
        print("housemaidMend: mended \(outcome.mended.map(\.rawValue)), refused \(outcome.refused)")
        #expect(Set(outcome.mended) == [.soundDamaged, .indexAtEnd])
        #expect(outcome.refused.isEmpty)
        let undo = try #require(outcome.undo)

        // A second listen-through finds nothing.
        let again = try ListenThrough.findings(for: clone)
        #expect(again.listened && again.findings.isEmpty && again.damagedPackets.isEmpty)

        // The movie box comes before the sound.
        let audio = try MP4Audio(clone)
        #expect(!audio.indexAtEnd)
        let top = try Boxes.children(of: 0..<(try MappedFile(clone).count), in: MappedFile(clone)).map(\.type)
        #expect(top.firstIndex(of: "moov")! < top.firstIndex(of: "mdat")!)
        let faults = try QuickCheck.findings(for: clone).map(\.fault)
        #expect(!faults.contains(.indexAtEnd))

        // Chapters are unchanged, in BookMend's readers and in AVFoundation.
        let chaptersAfter = try Real.chapters(of: clone).chosen
        #expect(chaptersAfter.count == 65)
        #expect(zip(chaptersBefore, chaptersAfter).allSatisfy { abs($0.start - $1.start) < 0.001 && $0.title == $1.title })
        let avCount = try await Real.avfoundationChapterCount(of: clone)
        print("housemaidMend: AVFoundation reads \(avCount) chapters")
        #expect(avCount == 65)

        // Size within 64 KB.
        let mendedSize = try Real.stamp(clone).size
        print("housemaidMend: size \(originalSize) -> \(mendedSize)")
        #expect(abs(mendedSize - originalSize) <= 64 * 1024)

        // Every packet outside the 11 mended ones is byte for byte the original's.
        let tableAfter = try MP4Audio(clone).packets
        #expect(tableAfter.sizes == tableBefore.sizes)
        #expect(tableAfter.times == tableBefore.times)
        let mended = 1102439..<1102450
        let originalBytes = try Data(contentsOf: Real.housemaid, options: .alwaysMapped)
        let mendedBytes = try Data(contentsOf: clone, options: .alwaysMapped)
        var differing = 0
        for i in 0..<tableBefore.sizes.count {
            let a = originalBytes[tableBefore.offsets[i]..<(tableBefore.offsets[i] + tableBefore.sizes[i])]
            let b = mendedBytes[tableAfter.offsets[i]..<(tableAfter.offsets[i] + tableAfter.sizes[i])]
            if a != b {
                differing += 1
                #expect(mended.contains(i), "packet \(i) changed outside the mended packets")
            }
        }
        print("housemaidMend: \(differing) packets differ from the original")
        #expect(differing == mended.count)

        // Undo gives back the original.
        try Undo.revert(clone, with: undo)
        #expect(try SafeUpdate.sha256(of: clone) == shaBefore)
        #expect(try Real.sourceIsUnchanged())
    }

    @Test func mp3BookChecks() throws {
        let folder = Real.mp3Book
        let parts = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.lowercased() == "mp3" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        #expect(parts.count == 12)
        for part in parts {
            let quick = try QuickCheck.findings(for: part)
            let clock = ContinuousClock()
            let start = clock.now
            let listen = try ListenThrough.findings(for: part)
            let seconds = (clock.now - start).components.seconds
            print("mp3BookChecks: \(part.lastPathComponent): quick \(quick.map(\.sentence)), listened \(listen.listened) in \(seconds) s, findings \(listen.findings.map(\.sentence))")
        }
        let across = try Parts.findings(in: folder)
        print("mp3BookChecks: parts findings \(across.map(\.sentence))")
        #expect(try Real.sourceIsUnchanged())
    }
}
