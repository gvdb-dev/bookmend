import AudioToolbox
import Foundation

public enum DecodeResult: Equatable {
    /// Decoded; the largest absolute sample of the output.
    case ok(peak: Int16)
    case damaged(OSStatus)
}

public enum DecodeError: Error, Equatable {
    case converter(OSStatus)
}

/// Decodes one compressed packet at a time, so damage can be placed to the packet.
public final class PacketDecoder {
    /// What the input callback hands over: one packet, once.
    private final class Feed {
        var bytes: UnsafeMutableRawPointer?
        var size = 0
        var description = AudioStreamPacketDescription()
        var delivered = false
        deinit { bytes?.deallocate() }
    }

    /// Returned by the input callback on its second call, so the fill call ends.
    private static let sentinel: OSStatus = 1

    private var converter: AudioConverterRef?
    private let channels: Int
    private let maxFrames: Int
    private let feed = Feed()

    public convenience init(aac: AACConfig) throws {
        var input = AudioStreamBasicDescription(
            mSampleRate: Float64(aac.sampleRate), mFormatID: kAudioFormatMPEG4AAC, mFormatFlags: 0,
            mBytesPerPacket: 0, mFramesPerPacket: 1024, mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(aac.channels), mBitsPerChannel: 0, mReserved: 0)
        // HE-AAC decodes to 2048 frames per packet.
        try self.init(input: &input, cookie: aac.cookie, maxFrames: 2048)
    }

    public convenience init(mp3SampleRate: Int, channels: Int) throws {
        var input = AudioStreamBasicDescription(
            mSampleRate: Float64(mp3SampleRate), mFormatID: kAudioFormatMPEGLayer3, mFormatFlags: 0,
            mBytesPerPacket: 0, mFramesPerPacket: 1152, mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 0, mReserved: 0)
        try self.init(input: &input, cookie: nil, maxFrames: 1152)
    }

    private init(input: inout AudioStreamBasicDescription, cookie: Data?, maxFrames: Int) throws {
        let channels = Int(input.mChannelsPerFrame)
        var output = AudioStreamBasicDescription(
            mSampleRate: input.mSampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(2 * channels), mFramesPerPacket: 1, mBytesPerFrame: UInt32(2 * channels),
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 16, mReserved: 0)
        var ref: AudioConverterRef?
        let status = AudioConverterNew(&input, &output, &ref)
        guard status == noErr, let ref else { throw DecodeError.converter(status) }
        if let cookie, !cookie.isEmpty {
            // This system takes the cookie as the ES descriptor chain, not the bare
            // AudioSpecificConfig; try the bytes as stored first, then wrapped.
            var s = Self.setCookie(cookie, on: ref)
            if s != noErr { s = Self.setCookie(Self.esDescriptor(wrapping: cookie), on: ref) }
            guard s == noErr else {
                AudioConverterDispose(ref)
                throw DecodeError.converter(s)
            }
        }
        self.converter = ref
        self.channels = channels
        self.maxFrames = maxFrames
    }

    private static func setCookie(_ cookie: Data, on ref: AudioConverterRef) -> OSStatus {
        cookie.withUnsafeBytes {
            AudioConverterSetProperty(ref, kAudioConverterDecompressionMagicCookie, UInt32($0.count), $0.baseAddress!)
        }
    }

    /// An MPEG-4 ES descriptor around an AudioSpecificConfig (AAC-LC style, 4-byte lengths).
    private static func esDescriptor(wrapping asc: Data) -> Data {
        func descriptor(_ tag: UInt8, _ body: [UInt8]) -> [UInt8] {
            let n = body.count
            return [tag, 0x80 | UInt8((n >> 21) & 0x7f), 0x80 | UInt8((n >> 14) & 0x7f),
                    0x80 | UInt8((n >> 7) & 0x7f), UInt8(n & 0x7f)] + body
        }
        let specific = descriptor(5, Array(asc))
        let config = descriptor(4, [0x40, 0x15, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0] + specific)
        let sl = descriptor(6, [2])
        return Data(descriptor(3, [0, 0, 0] + config + sl))
    }

    deinit {
        if let converter { AudioConverterDispose(converter) }
    }

    /// Decodes one packet. After `.damaged` call `reset()` before the next packet.
    public func decode(_ packet: Data) -> DecodeResult {
        guard let converter else { return .damaged(kAudioConverterErr_InvalidInputSize) }
        feed.bytes?.deallocate()
        let buf = UnsafeMutableRawPointer.allocate(byteCount: max(packet.count, 1), alignment: 16)
        packet.copyBytes(to: buf.assumingMemoryBound(to: UInt8.self), count: packet.count)
        feed.bytes = buf
        feed.size = packet.count
        feed.description = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0,
                                                        mDataByteSize: UInt32(packet.count))
        feed.delivered = false

        let capacity = maxFrames * channels * 2
        let out = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
        defer { out.deallocate() }
        var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
            mNumberChannels: UInt32(channels), mDataByteSize: UInt32(capacity), mData: out))
        var frames = UInt32(maxFrames)
        let status = AudioConverterFillComplexBuffer(converter, { _, count, data, descriptions, user in
            let feed = Unmanaged<Feed>.fromOpaque(user!).takeUnretainedValue()
            if feed.delivered {
                count.pointee = 0
                return PacketDecoder.sentinel
            }
            feed.delivered = true
            data.pointee.mNumberBuffers = 1
            data.pointee.mBuffers.mNumberChannels = 1
            data.pointee.mBuffers.mDataByteSize = UInt32(feed.size)
            data.pointee.mBuffers.mData = feed.bytes
            count.pointee = 1
            if let descriptions {
                withUnsafeMutablePointer(to: &feed.description) { descriptions.pointee = $0 }
            }
            return noErr
        }, Unmanaged.passUnretained(feed).toOpaque(), &frames, &list, nil)

        guard status == noErr || status == Self.sentinel else {
            reset()
            return .damaged(status)
        }
        // A good packet always yields sound. A damaged one can be swallowed without
        // an error and without output (seen with 0xFF filler), which is damage too.
        guard frames > 0 else {
            reset()
            return .damaged(kAudioCodecBadDataError)
        }
        let n = Int(frames) * channels
        var peak: Int16 = 0
        let samples = out.assumingMemoryBound(to: Int16.self)
        for i in 0..<min(n, capacity / 2) {
            let v = samples[i]
            let a = v == Int16.min ? Int16.max : Swift.abs(v)
            if a > peak { peak = a }
        }
        return .ok(peak: peak)
    }

    public func reset() {
        if let converter { AudioConverterReset(converter) }
    }
}
