import AVFoundation
import Foundation

/// The format a re-encode writes: AAC-LC at this rate, channel count and bit rate.
public struct AudioTarget: Equatable, Sendable {
    public var sampleRate: Int
    public var channels: Int
    /// Bits per second.
    public var bitRate: Int

    public init(sampleRate: Int, channels: Int, bitRate: Int) {
        self.sampleRate = sampleRate
        self.channels = channels
        self.bitRate = bitRate
    }
}

/// The one mend that changes the sound: the whole book is decoded and encoded again in one
/// format. The original is kept beside the result as `<name>.before-bookmend.<ext>`, and that
/// kept file is the way back: there is no undo record.
public enum Reencode {
    /// Why a re-encode was not done. Nothing was changed.
    public struct Refused: Error, Equatable, CustomStringConvertible {
        public let reason: String
        public init(_ reason: String) { self.reason = reason }
        public var description: String { reason }
    }

    static let mp3Reason = "MP3 books are not re-encoded"
    static let keptReason = "an earlier original is still kept beside this file"
    /// The new file's length may differ from the original's by this many seconds.
    static let lengthTolerance = 0.010
    private static let chapterTimescale: Int32 = 1000

    /// The name the original is kept under: `<name>.before-bookmend.<ext>`.
    public static func keptURL(for url: URL) -> URL {
        let name = url.deletingPathExtension().lastPathComponent + ".before-bookmend." + url.pathExtension
        return url.deletingLastPathComponent().appendingPathComponent(name)
    }

    /// The first sample entry's rate and channels, and the file's average bit rate rounded to
    /// the nearest 8 kbps, at least 32 kbps.
    public static func target(matching url: URL) throws -> AudioTarget {
        try checkExtension(url)
        let mp4 = try MP4Audio(url)
        guard let config = mp4.config else { throw Refused("the first part is not AAC") }
        let bits = mp4.packets.sizes.reduce(0.0) { $0 + Double($1) } * 8
        let average = mp4.soundDuration > 0 ? bits / mp4.soundDuration : 0
        guard let rounded = Int(rounding: (average / 8000).rounded() * 8000) else {
            throw Refused("the bit rate cannot be worked out")
        }
        return AudioTarget(sampleRate: config.sampleRate, channels: config.channels, bitRate: max(32_000, rounded))
    }

    /// Writes the whole sound again as `target` into a hidden file beside `url`, checks it, then
    /// renames the original to `<name>.before-bookmend.<ext>` and puts the new file in its
    /// place, with the original's permissions and extended attributes. The new file is flushed
    /// to disk (`F_FULLFSYNC`, or `fsync` where that is not supported) before the rename, and
    /// the folder after it. The QuickTime chapter list is written from the chosen list, cleaned;
    /// the original `moov/udta` (tags, cover, Nero list) is carried over byte for byte, except
    /// its gapless info, which is the new file's, and a Nero list that disagreed with the chosen
    /// one. Returns the kept original.
    ///
    /// Throws `Refused` when it will not or cannot be done, `SafeUpdateError` for a link,
    /// folder or locked file. On any failure the original is left untouched.
    ///
    /// It blocks until the whole book is written and checked, and waits on AVFoundation's
    /// loading: call it from a plain thread (a `Thread`, or a global dispatch queue), not from
    /// an actor or a task on the cooperative pool.
    @discardableResult
    public static func reencode(_ url: URL, to target: AudioTarget) throws -> URL {
        try reencode(url, to: target, link: { Darwin.link($0.path, $1.path) == 0 ? 0 : errno },
                     rename: { Darwin.rename($0.path, $1.path) == 0 ? 0 : errno })
    }

    /// As `reencode`, with the hard link and the final rename given, for tests of a failed swap
    /// only. Each returns 0, or an `errno`.
    static func reencode(_ url: URL, to target: AudioTarget, link: (URL, URL) -> Int32,
                         rename: (URL, URL) -> Int32, flush: (URL) throws -> Void = SafeUpdate.flush,
                         flushFolder: (URL) -> Void = SafeUpdate.flushFolder) throws -> URL {
        try checkExtension(url)
        try SafeUpdate.checkReplaceable(url)
        let kept = keptURL(for: url)
        if try FileCheck.exists(kept, link: true) { throw Refused(keptReason) }

        let plan = try Plan(url)
        let ftyp = try fileType(of: url)
        let temp = url.deletingLastPathComponent().appendingPathComponent(".bookmend-\(UUID().uuidString).\(url.pathExtension)")
        do {
            let length = try write(url, to: temp, target: target, chapters: plan.quickTime)
            try finish(temp, userData: plan.userData, ftyp: ftyp)
            try verify(temp, length: length, plan: plan)
            try SafeUpdate.copyAttributes(from: url, to: temp)
            // On disk before it takes the original's name, as `SafeUpdate` does.
            try flush(temp)
            try swap(url, kept: kept, temp: temp, link: link, rename: rename, flush: flush)
        } catch {
            if !SafeUpdate.discard(temp) { throw SafeUpdateError.cleanupFailed(temp.path, after: "\(error)") }
            throw error
        }
        flushFolder(url.deletingLastPathComponent())
        return kept
    }

    /// The original gets a second name, `kept`, by a hard link (refused if that name is taken),
    /// then the new file is renamed over the original's name: the name always holds a whole
    /// book. Where hard links are not available (exFAT, FAT, some SMB shares) the original is
    /// copied to `kept` instead, and the copy's SHA-256 checked and the copy flushed, before the
    /// rename. If anything fails, `kept` is removed again. Every failure is `Refused`: nothing
    /// has changed.
    private static func swap(_ url: URL, kept: URL, temp: URL, link: (URL, URL) -> Int32,
                             rename: (URL, URL) -> Int32, flush: (URL) throws -> Void) throws {
        func posix(_ code: Int32) -> POSIXError { POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
        /// Removes `kept`, then refuses with `why`; says where it is if it cannot be removed.
        func undo(_ why: String) -> Refused {
            if unlink(kept.path) != 0 && errno != ENOENT {
                return Refused(why + ", and the copy of the original at \(kept.path) could not be removed")
            }
            return Refused(why)
        }
        let linked = link(url, kept)
        if linked == EEXIST { throw Refused(keptReason) }
        if linked != 0 {
            // Exclusive: fails if `kept` has appeared meanwhile.
            if copyfile(url.path, kept.path, nil, copyfile_flags_t(COPYFILE_ALL | COPYFILE_EXCL)) != 0 {
                let code = errno
                if code == EEXIST { throw Refused(keptReason) }
                throw undo("the original could not be kept beside the file (\(posix(code)))")
            }
            let same: Bool
            do {
                same = try SafeUpdate.sha256(of: kept) == SafeUpdate.sha256(of: url)
            } catch {
                throw undo("the copy of the original could not be checked (\(error))")
            }
            guard same else { throw undo("the copy of the original does not match it") }
            // The copy is the only original once the rename is made: it is on disk first.
            do { try flush(kept) } catch { throw undo("the copy of the original could not be flushed (\(error))") }
        }
        let renamed = rename(temp, url)
        if renamed != 0 { throw undo("the new file could not take the original's name (\(posix(renamed)))") }
    }

    /// Why a re-encode could not be put back. Nothing was changed.
    public enum RevertError: Error, Equatable, LocalizedError {
        /// The kept original is not there; the path looked at.
        case noOriginal(String)
        /// The kept original is a link, folder or other special file; its path.
        case notAFile(String)

        public var errorDescription: String? {
            switch self {
            case .noOriginal(let path): "The original was not found at \(path), so nothing was changed."
            case .notAFile(let path): "The original at \(path) is not a plain file, so nothing was changed."
            }
        }
    }

    /// Puts the kept original back at `url` with one `rename(2)`, which removes the
    /// re-encoded file. Throws `RevertError.noOriginal` when the kept original is missing, and
    /// `RevertError.notAFile` when it is a link, folder or other special file, and a
    /// `POSIXError` if the rename fails; each way nothing is changed.
    ///
    /// `url` must be the file the re-encode wrote: this cannot tell. Callers check it (the app
    /// by the file's identity, the CLI because the user names the file).
    public static func revert(_ url: URL) throws {
        let kept = keptURL(for: url)
        guard try FileCheck.exists(kept, link: true) else { throw RevertError.noOriginal(kept.path) }
        var info = stat()
        guard lstat(kept.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard info.st_mode & S_IFMT == S_IFREG else { throw RevertError.notAFile(kept.path) }
        guard Darwin.rename(kept.path, url.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        SafeUpdate.flushFolder(url.deletingLastPathComponent())
    }

    /// The whole `ftyp` box of a file.
    private static func fileType(of url: URL) throws -> Data {
        let f = try ByteReader(url)
        guard let ftyp = try Boxes.children(of: 0..<f.count, in: f).first, ftyp.type == "ftyp" else {
            throw MP4Error.malformed("ftyp")
        }
        return try f.bytes(ftyp.start..<(ftyp.start + ftyp.size))
    }

    private static func checkExtension(_ url: URL) throws {
        switch url.pathExtension.lowercased() {
        case "m4b", "m4a": return
        case "mp3": throw Refused(mp3Reason)
        default: throw MP4Error.notMP4
        }
    }

    // MARK: Chapters and tags

    /// What the new file carries over from the original.
    struct Plan {
        /// The QuickTime chapter list to write; empty for none.
        let quickTime: [Chapter]
        /// What the Nero list must read back as, or nil when there is none to check.
        let nero: [Chapter]?
        /// The original `udta` box, with the Nero list replaced when it disagreed.
        let userData: Data?

        init(_ url: URL) throws {
            let audio = try MP4Audio(url)
            let f = try ByteReader(url)
            let lists = try FoundLists.read(f, moov: audio.moov)
            let sound = audio.soundDuration
            let target = ChapterList.cleaned(
                ChapterList.chosen(quickTime: lists.quickTime, nero: lists.nero?.chapters, soundDuration: sound),
                soundDuration: sound)
            // A file with only a Nero list keeps only that.
            quickTime = lists.hasQuickTime ? ChapterList.cut(target, to: ChapterList.quickTimeTitleLimit) : []

            guard let udta = try Boxes.child("udta", of: audio.moov, in: f) else {
                userData = nil
                nero = nil
                return
            }
            var data = try f.bytes(udta.start..<(udta.start + udta.size))
            var nero = lists.nero?.chapters
            if let list = lists.nero, !target.isEmpty {
                let wanted = ChapterList.cut(target, to: ChapterList.neroTitleLimit)
                if !ChapterList.same(list.chapters, wanted), let chpl = NeroList.box(wanted, header: list.header) {
                    let local = ByteReader(data: data)
                    guard let box = try Boxes.children(of: 0..<local.count, in: local).first,
                          let old = try Boxes.child("chpl", of: box, in: local) else { throw MP4Error.malformed("udta") }
                    try MoovEdit.apply([MoovEdit.Change(range: old.start..<(old.start + old.size), bytes: chpl, parents: [box])],
                                       to: &data)
                    nero = wanted
                }
            }
            self.nero = nero
            userData = data
        }
    }

    /// Gives the new file the original's `ftyp` (`M4B ` for a book, where the writer puts
    /// `M4A `), and puts `userData` into its `moov` in place of its own `udta`, with the new
    /// gapless info (`iTunSMPB`): the original's describes the old encoding's priming and length.
    private static func finish(_ temp: URL, userData: Data?, ftyp: Data) throws {
        let audio = try MP4Audio(temp)
        let f = try ByteReader(temp)
        var moov = try f.bytes(audio.moov.start..<(audio.moov.start + audio.moov.size))
        if let userData {
            let local = ByteReader(data: moov)
            guard let top = try Boxes.children(of: 0..<local.count, in: local).first else { throw MP4Error.malformed("moov") }
            let old = try Boxes.child("udta", of: top, in: local)
            var fresh: (item: Data, meta: Data)?
            if let old, let item = try UserData.gaplessItem(in: local, udta: old),
               let meta = try Boxes.child("meta", of: old, in: local) {
                fresh = (try local.bytes(item.start..<(item.start + item.size)),
                         try local.bytes(meta.start..<(meta.start + meta.size)))
            }
            let udta = try UserData.withGapless(userData, from: fresh)
            let range = old.map { $0.start..<($0.start + $0.size) } ?? (top.size..<top.size)
            try MoovEdit.apply([MoovEdit.Change(range: range, bytes: udta, parents: [top])], to: &moov)
        }
        try MovieWriter.write(moov: moov, into: temp, placement: .front, fileType: ftyp)
    }

    // MARK: Writing

    /// Decodes the original to PCM at the target's rate and channels and encodes it, with the
    /// chapter text track, into `temp`. Returns the length decoded, in seconds.
    private static func write(_ source: URL, to temp: URL, target: AudioTarget, chapters: [Chapter]) throws -> Double {
        let asset = AVURLAsset(url: source)
        let (track, duration) = try wait {
            guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw Refused("there is no sound track") }
            return (track, try await track.load(.timeRange).duration)
        }
        guard let reader = try? AVAssetReader(asset: asset) else { throw Refused("the sound cannot be read") }
        let pcm: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: target.sampleRate,
            AVNumberOfChannelsKey: target.channels, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: pcm)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw Refused("the sound cannot be read") }
        reader.add(output)

        let writer = try AVAssetWriter(outputURL: temp, fileType: .m4a)
        writer.shouldOptimizeForNetworkUse = true
        let bitRate = encoderBitRate(nearest: target.bitRate, sampleRate: target.sampleRate, channels: target.channels)
        let aac: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: target.sampleRate,
            AVNumberOfChannelsKey: target.channels, AVEncoderBitRateKey: bitRate,
        ]
        guard writer.canApply(outputSettings: aac, forMediaType: .audio) else {
            throw Refused("AAC at \(target.sampleRate) Hz with \(target.channels) channels cannot be written")
        }
        let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: aac)
        audio.expectsMediaDataInRealTime = false
        guard writer.canAdd(audio) else { throw Refused("the new file cannot be written") }
        writer.add(audio)
        var text: AVAssetWriterInput?
        if !chapters.isEmpty {
            let input = AVAssetWriterInput(mediaType: .text, outputSettings: nil, sourceFormatHint: try textFormat())
            input.expectsMediaDataInRealTime = false
            input.marksOutputTrackAsEnabled = false
            let chapterList = AVAssetTrack.AssociationType.chapterList.rawValue
            guard writer.canAdd(input), audio.canAddTrackAssociation(withTrackOf: input, type: chapterList) else {
                throw Refused("the chapters cannot be written")
            }
            writer.add(input)
            audio.addTrackAssociation(withTrackOf: input, type: chapterList)
            text = input
        }

        guard writer.startWriting() else { throw Refused("the new file cannot be written") }
        writer.startSession(atSourceTime: .zero)
        guard reader.startReading() else {
            writer.cancelWriting()
            throw Refused("the sound cannot be read")
        }
        do {
            // The writer interleaves the tracks and takes from each input only while it is not
            // too far ahead of the others, so neither input is waited on alone: each is fed
            // whenever it is ready, until both are done.
            let end = duration.seconds.isFinite ? duration.seconds : 0
            let format = text == nil ? nil : try textFormat()
            var nextChapter = 0
            var frames = 0
            var soundDone = false
            var lastProgress = Date()
            while !soundDone || nextChapter < chapters.count {
                // Each pass releases the sample buffers it made.
                let progressed = try autoreleasepool { () throws -> Bool in
                    var progressed = false
                    if let text, let format, nextChapter < chapters.count, text.isReadyForMoreMediaData {
                        let c = chapters[nextChapter]
                        let next = nextChapter + 1 < chapters.count ? chapters[nextChapter + 1].start : end
                        guard text.append(try textSample(c.title, from: c.start, to: next, format: format)) else {
                            throw Refused("the chapters cannot be written")
                        }
                        nextChapter += 1
                        if nextChapter == chapters.count { text.markAsFinished() }
                        progressed = true
                    }
                    if !soundDone, audio.isReadyForMoreMediaData {
                        if let buffer = output.copyNextSampleBuffer() {
                            frames += CMSampleBufferGetNumSamples(buffer)
                            guard audio.append(buffer) else { throw Refused("the new file cannot be written") }
                        } else {
                            guard reader.status == .completed else { throw Refused("the sound could not be read through") }
                            audio.markAsFinished()
                            soundDone = true
                        }
                        progressed = true
                    }
                    return progressed
                }
                guard writer.status == .writing else { throw Refused("the new file cannot be written") }
                if progressed {
                    lastProgress = Date()
                } else {
                    guard Date().timeIntervalSince(lastProgress) < 60 else { throw Refused("the new file cannot be written") }
                    Thread.sleep(forTimeInterval: 0.001)
                }
            }
            let done = DispatchSemaphore(value: 0)
            writer.finishWriting { done.signal() }
            done.wait()
            guard writer.status == .completed else { throw Refused("the new file could not be written") }
            try removeWriterLeftovers(beside: temp)
            return Double(frames) / Double(target.sampleRate)
        } catch {
            reader.cancelReading()
            if writer.status == .writing { writer.cancelWriting() }
            if case SafeUpdateError.cleanupFailed = error { throw error }
            try removeWriterLeftovers(beside: temp, after: error)
            throw error
        }
    }

    /// The bit rate nearest `wanted` that the AAC encoder takes at this rate and channel count:
    /// it takes only some (64 and 80 kbps at 44.1 kHz stereo, say, but not 72). `wanted` when
    /// the encoder cannot be asked.
    static func encoderBitRate(nearest wanted: Int, sampleRate: Int, channels: Int) -> Int {
        let frame = UInt32(4 * channels)
        var input = AudioStreamBasicDescription(
            mSampleRate: Double(sampleRate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: frame, mFramesPerPacket: 1,
            mBytesPerFrame: frame, mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
        var output = AudioStreamBasicDescription(
            mSampleRate: Double(sampleRate), mFormatID: kAudioFormatMPEG4AAC, mFormatFlags: 0, mBytesPerPacket: 0,
            mFramesPerPacket: 1024, mBytesPerFrame: 0, mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 0, mReserved: 0)
        var made: AudioConverterRef?
        guard AudioConverterNew(&input, &output, &made) == noErr, let converter = made else { return wanted }
        defer { AudioConverterDispose(converter) }
        var size: UInt32 = 0
        guard AudioConverterGetPropertyInfo(converter, kAudioConverterApplicableEncodeBitRates, &size, nil) == noErr else {
            return wanted
        }
        var ranges = [AudioValueRange](repeating: AudioValueRange(), count: Int(size) / MemoryLayout<AudioValueRange>.size)
        guard !ranges.isEmpty,
              AudioConverterGetProperty(converter, kAudioConverterApplicableEncodeBitRates, &size, &ranges) == noErr
        else { return wanted }
        let w = Double(wanted)
        let nearest = ranges.map { min(max(w, $0.mMinimum), $0.mMaximum) }.min { abs($0 - w) < abs($1 - w) } ?? w
        return Int(rounding: nearest) ?? wanted
    }

    /// The writer works in `<temp>.sb-…` beside its output and deletes it some time after it
    /// has finished, or not at all when it fails: delete it now. Throws `cleanupFailed` with
    /// the path of one that cannot be deleted; `after` says what went wrong before, if anything.
    private static func removeWriterLeftovers(beside temp: URL, after earlier: Error? = nil) throws {
        let folder = temp.deletingLastPathComponent()
        let prefix = temp.lastPathComponent + ".sb-"
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        } catch {
            throw SafeUpdateError.cleanupFailed(folder.appendingPathComponent(prefix).path, after: "\(earlier ?? error)")
        }
        for name in names where name.hasPrefix(prefix) {
            let leftover = folder.appendingPathComponent(name)
            if !SafeUpdate.discard(leftover) {
                throw SafeUpdateError.cleanupFailed(leftover.path, after: earlier.map { "\($0)" } ?? "the new file was written")
            }
        }
    }

    /// A QuickTime text sample description (`text`), as Apple writes for chapter tracks:
    /// reserved, data reference 1, display flags, justification, background colour, text box,
    /// reserved, font number and face, reserved, foreground colour, an empty font name.
    private static func textFormat() throws -> CMFormatDescription {
        var body = Data(count: 6) + Data(MoovEdit.be(UInt16(1)))
        body.append(Data(count: 4 + 4 + 6 + 16 + 2 + 2 + 1 + 2 + 6 + 1))
        let entry = MoovEdit.box("text", body)
        var format: CMFormatDescription?
        let status = entry.withUnsafeBytes { raw in
            CMTextFormatDescriptionCreateFromBigEndianTextDescriptionData(
                allocator: kCFAllocatorDefault, bigEndianTextDescriptionData: raw.bindMemory(to: UInt8.self).baseAddress!,
                size: entry.count, flavor: nil, mediaType: kCMMediaType_Text, formatDescriptionOut: &format)
        }
        guard status == noErr, let format else { throw Refused("the chapters cannot be written") }
        return format
    }

    /// One chapter sample: a 16-bit length, the UTF-8 title, an `encd` box.
    private static func textSample(_ title: String, from start: Double, to end: Double,
                                   format: CMFormatDescription) throws -> CMSampleBuffer {
        let text = ChapterList.truncated(title, to: ChapterList.quickTimeTitleLimit)
        var bytes = Data(MoovEdit.be(UInt16(text.count)))
        bytes.append(text)
        bytes.append(ChapterMend.encd)
        let scale = Double(chapterTimescale)
        guard let from = Int64(rounding: start * scale), let until = Int64(rounding: end * scale) else {
            throw Refused("the chapter times are too large to write")
        }
        let to = max(from + 1, until)

        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: bytes.count, blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil, offsetToData: 0, dataLength: bytes.count, flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block) == noErr, let block else { throw Refused("the chapters cannot be written") }
        let copied = bytes.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0,
                                          dataLength: bytes.count)
        }
        guard copied == noErr else { throw Refused("the chapters cannot be written") }
        var timing = CMSampleTimingInfo(duration: CMTime(value: to - from, timescale: chapterTimescale),
                                        presentationTimeStamp: CMTime(value: from, timescale: chapterTimescale),
                                        decodeTimeStamp: .invalid)
        var size = bytes.count
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: 1,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size,
            sampleBufferOut: &sample) == noErr, let sample else { throw Refused("the chapters cannot be written") }
        return sample
    }

    // MARK: Verifying

    /// One sample description, a full decode with no damage, the original's length within
    /// 10 ms, and the chapters as planned.
    private static func verify(_ temp: URL, length: Double, plan: Plan) throws {
        let audio = try MP4Audio(temp)
        guard audio.sampleEntryCount == 1 else { throw Refused("the new file still has more than one format") }
        let listen = try ListenThrough.findings(for: temp)
        guard listen.listened, listen.damagedPackets.isEmpty else { throw Refused("the new file does not decode cleanly") }
        let asset = AVURLAsset(url: temp)
        let playable = try wait {
            guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw Refused("the new file has no sound") }
            return try await track.load(.timeRange).duration
        }.seconds
        guard abs(playable - length) <= lengthTolerance else { throw Refused("the new file is not as long as the original") }
        let lists = try FoundLists.read(try ByteReader(temp), moov: audio.moov)
        let quickTimeRight = plan.quickTime.isEmpty
            ? !lists.hasQuickTime
            : lists.quickTime.map { ChapterList.same($0, plan.quickTime, within: lengthTolerance) } == true
        let neroRight = plan.nero.map { wanted in lists.nero.map { ChapterList.same($0.chapters, wanted) } == true } ?? true
        guard quickTimeRight, neroRight else { throw Refused("the chapters do not read back as written") }
    }

    // MARK: Waiting

    private final class Outcome<T>: @unchecked Sendable {
        var result: Result<T, Error>?
    }

    /// Runs `work` and waits for it. For AVFoundation's loading, which is only asynchronous.
    private static func wait<T>(_ work: @escaping @Sendable () async throws -> T) throws -> T {
        let outcome = Outcome<T>()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            do { outcome.result = .success(try await work()) } catch { outcome.result = .failure(error) }
            done.signal()
        }
        done.wait()
        guard let result = outcome.result else { throw Refused("the sound cannot be read") }
        return try result.get()
    }
}
