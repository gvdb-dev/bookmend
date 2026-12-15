import Foundation

/// Silent AAC-LC frames (ISO 14496-3 raw_data_block) of an exact byte size.
public enum AACSilence {
    /// The most payload bytes one FIL element holds (esc_count 255 gives 14 + 255).
    private static let maxFill = 269

    /// A silent frame of exactly `size` bytes, or nil when `size` is below the smallest
    /// frame or `channels` is not 1 or 2.
    public static func frame(channels: Int, size: Int) -> Data? {
        guard channels == 1 || channels == 2, size > 0, size <= 1_000_000 else { return nil }
        // Fewest fills: full FILs while the frame stays at or under `size`.
        var fills: [Int] = []
        while byteSize(channels, fills + [maxFill]) <= size { fills.append(maxFill) }
        let plainSize = byteSize(channels, fills)
        if plainSize == size { return build(channels, fills) }
        guard plainSize < size else { return nil }
        for count in 0...maxFill {
            if byteSize(channels, fills + [count]) == size { return build(channels, fills + [count]) }
        }
        // One count length is unreachable alone (the escape byte makes counts 14 and 15
        // differ by two bytes): a second, smaller FIL fills that gap.
        for extra in 0...maxFill {
            for count in 0...maxFill {
                if byteSize(channels, fills + [extra, count]) == size {
                    return build(channels, fills + [extra, count])
                }
            }
        }
        return nil
    }

    private static func fillBits(_ count: Int) -> Int {
        7 + (count >= 15 ? 8 : 0) + (count > 0 ? 8 * count : 0)
    }

    /// The byte size `build` gives, without building.
    private static func byteSize(_ channels: Int, _ fills: [Int]) -> Int {
        let base = channels == 1 ? 3 + 4 + 22 : 3 + 4 + 1 + 22 + 22
        return (base + fills.reduce(0) { $0 + fillBits($1) } + 3 + 7) / 8
    }

    private static func build(_ channels: Int, _ fills: [Int]) -> Data {
        var w = BitWriter()
        func ics() {
            w.write(100, bits: 8)   // global_gain
            w.write(0, bits: 1)     // ics_reserved_bit
            w.write(0, bits: 2)     // window_sequence
            w.write(0, bits: 1)     // window_shape
            w.write(0, bits: 6)     // max_sfb
            w.write(0, bits: 1)     // predictor_data_present
            w.write(0, bits: 1)     // pulse_data_present
            w.write(0, bits: 1)     // tns_data_present
            w.write(0, bits: 1)     // gain_control_data_present
        }
        if channels == 1 {
            w.write(0, bits: 3)     // ID_SCE
            w.write(0, bits: 4)     // element_instance_tag
            ics()
        } else {
            w.write(1, bits: 3)     // ID_CPE
            w.write(0, bits: 4)
            w.write(0, bits: 1)     // common_window
            ics()
            ics()
        }
        for count in fills {
            w.write(6, bits: 3)     // ID_FIL
            if count < 15 {
                w.write(count, bits: 4)
            } else {
                w.write(15, bits: 4)
                w.write(count - 14, bits: 8)
            }
            if count > 0 {
                // Decoders skip the counted payload; this layout is the one proven on a real file.
                w.write(0, bits: 4) // EXT_FILL
                w.write(0, bits: 4) // fill_nibble
                w.writeBytes(0xA5, count: count - 1)
            }
        }
        w.write(7, bits: 3)         // ID_END
        return Data(w.bytes)
    }
}
