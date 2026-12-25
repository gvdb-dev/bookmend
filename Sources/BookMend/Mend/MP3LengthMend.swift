import Foundation

/// Corrects the length an MP3 file states: the counts of frames and bytes and the places to seek
/// to, in the Xing or Info tag of the first frame. The tag keeps its size and no other byte of the
/// file changes, so nothing moves.
enum MP3LengthMend {
    struct Plan {
        let edit: SilenceMend.Edit
        let frames: Int
    }

    /// Decides what to write, or refuses. Changes nothing.
    static func prepare(_ url: URL, into outcome: inout MendOutcome) throws -> Plan? {
        guard url.pathExtension.lowercased() == "mp3" else { return nil }
        let f = try ByteReader(url)
        let length: MP3Length
        do {
            guard let wrong = try MP3Length.wrong(in: f) else { return nil }
            length = wrong
        } catch is MP3Error {
            return nil
        }
        func refuse(_ why: String) -> Plan? {
            outcome.refused.append((.wrongLength, why))
            return nil
        }
        // Less sound than stated is most often a file cut short: the length it states is then the
        // one sign that some of the book is not there, and is not to be tidied away.
        guard length.sound > length.stated else {
            return refuse("there is less sound than the length says, so the end may be missing; look for another copy")
        }
        let audio = try MP3Audio(f), info = length.info
        guard info.kind != .vbri, let framesAt = info.framesAt else {
            return refuse("the length is stored in a way (VBRI) that is not mended yet")
        }
        guard audio.isOneRate else {
            return refuse("the sample rate changes on the way, and the file can state only one")
        }
        guard let last = audio.frames.last, let count = UInt32(exactly: audio.frames.count),
              let bytes = UInt32(exactly: last.offset + last.size - info.frame.lowerBound)
        else { return refuse("the length is too long to be stored in this file") }

        let original = try f.bytes(info.frame)
        var tag = original
        func put(_ value: UInt32, at: Int) {
            for i in 0..<4 { tag[at - info.frame.lowerBound + i] = UInt8(truncatingIfNeeded: value >> (24 - 8 * i)) }
        }
        put(count, at: framesAt)
        if let at = info.bytesAt { put(bytes, at: at) }
        if let at = info.seekAt {
            for (i, place) in seekPlaces(audio, from: info.frame.lowerBound, bytes: Int(bytes)).enumerated() {
                tag[at - info.frame.lowerBound + i] = place
            }
        }
        // Info says that the bit rate never changes, and players then go by the size of the file and
        // not by the count. That is wrong when the rate varies, and when the size is not all sound:
        // the pieces of a joined file bring their covers with them.
        let bySize = Double(bytes) * 8 / Double(length.bitrate)
        if info.kind == .info, try abs(bySize - length.sound) > QuickCheck.tolerance || audio.bitrateVaries(in: f) { put(0x5869_6E67, at: info.at) }
        // The encoder's part ends with a checksum of the frame up to it. One that was right is kept
        // right; the length in bytes in it is corrected, and its checksum of the sound is left, as
        // it is when damaged sound is silenced.
        if let at = info.encoderAt {
            let sum = at + 34 - info.frame.lowerBound
            if checksum(original[..<sum]) == UInt16(original[sum]) << 8 | UInt16(original[sum + 1]) {
                put(bytes, at: at + 28)
                let new = checksum(tag[..<sum])
                tag[sum] = UInt8(new >> 8)
                tag[sum + 1] = UInt8(new & 0xFF)
            }
        }
        return Plan(edit: SilenceMend.Edit(offset: info.frame.lowerBound, original: original, replacement: tag),
                    frames: Int(count))
    }

    /// For each hundredth of the time, how far into the bytes it is, in 256ths.
    private static func seekPlaces(_ audio: MP3Audio, from start: Int, bytes: Int) -> [UInt8] {
        (0..<100).map { i in
            UInt8(min(255, (audio.frames[i * audio.frames.count / 100].offset - start) * 256 / bytes))
        }
    }

    /// The CRC-16 of a tag written by LAME and those that follow it.
    static func checksum(_ data: Data) -> UInt16 {
        data.reduce(0) { sum, byte in
            (0..<8).reduce(sum ^ UInt16(byte)) { s, _ in s & 1 == 1 ? s >> 1 ^ 0xA001 : s >> 1 }
        }
    }

    /// The copy states the length of its sound. That no byte but the planned ones changed is shown
    /// by the undo record, which must give the original back.
    static func check(_ copy: URL, plan: Plan) throws {
        let f = try ByteReader(copy)
        let audio = try MP3Audio(f)
        guard audio.frames.count == plan.frames, try MP3Audio.outline(f).info?.frames == plan.frames,
              try MP3Length.wrong(in: f) == nil else { throw SilenceMend.VerifyError("the stated length is still wrong") }
    }
}
