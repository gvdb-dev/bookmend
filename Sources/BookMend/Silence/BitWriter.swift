import Foundation

/// Writes bits most-significant first within each byte.
struct BitWriter {
    private(set) var bytes: [UInt8] = []
    private(set) var bitCount = 0

    mutating func write(_ value: Int, bits: Int) {
        precondition(bits >= 0 && bits <= 32 && value >= 0 && value < 1 << bits)
        for shift in stride(from: bits - 1, through: 0, by: -1) {
            if bitCount % 8 == 0 { bytes.append(0) }
            if (value >> shift) & 1 == 1 { bytes[bytes.count - 1] |= 0x80 >> UInt8(bitCount % 8) }
            bitCount += 1
        }
    }

    mutating func writeBytes(_ value: UInt8, count: Int) {
        for _ in 0..<count { write(Int(value), bits: 8) }
    }
}
