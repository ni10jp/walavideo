import Foundation

// VP8L encoder with fixed prefix codes and adjacent-pixel LZ77 matches.
private struct WalavideoWebPBitWriter {
    var bytes: [UInt8] = [0x2f]
    var pending: UInt64 = 0
    var count = 0
    mutating func write(_ value: UInt32, bits: Int) {
        pending |= UInt64(value) << count
        count += bits
        if count >= 32 {
            var word = UInt32(truncatingIfNeeded: pending).littleEndian
            withUnsafeBytes(of: &word) { bytes.append(contentsOf: $0) }
            pending >>= 32
            count -= 32
        }
    }
    mutating func finish() -> [UInt8] {
        while count > 0 {
            bytes.append(UInt8(truncatingIfNeeded: pending))
            pending >>= 8
            count -= 8
        }
        return bytes
    }
}

private func walavideoWebPReversed(_ x: UInt8) -> UInt8 {
    var x = x
    x = (x >> 4) | (x << 4)
    x = ((x & 0xcc) >> 2) | ((x & 0x33) << 2)
    return ((x & 0xaa) >> 1) | ((x & 0x55) << 1)
}

private func walavideoWebPReverseBits(_ value: UInt32, count: Int) -> UInt32 {
    var source = value
    var result: UInt32 = 0
    for _ in 0..<count { result = (result << 1) | (source & 1); source >>= 1 }
    return result
}

private func walavideoWebPLiteralTree(_ writer: inout WalavideoWebPBitWriter, green: Bool) {
    writer.write(0, bits: 1) // normal code lengths
    writer.write(green ? 9 : 8, bits: 4)
    for index in 0..<(green ? 13 : 12) {
        writer.write((green ? index == 11 || index == 12 : index == 2 || index == 11) ? 1 : 0, bits: 3)
    }
    writer.write(0, bits: 1) // full alphabet
    if green {
        for _ in 0..<232 { writer.write(0, bits: 1) } // length 8
        for _ in 0..<48 { writer.write(1, bits: 1) } // length 9
    } else {
        for _ in 0..<256 { writer.write(1, bits: 1) }
    }
}

public enum WalavideoWebPEncoder {
    /// Encodes non-premultiplied, top-to-bottom 8-bit RGBA with its ICC profile.
    public static func encode(width: Int, height: Int, rgba: [UInt8], iccProfile: Data) throws -> Data {
        guard (1...16384).contains(width), (1...16384).contains(height),
              rgba.count == width * height * 4, !iccProfile.isEmpty,
              iccProfile.count <= Int(UInt32.max) - width * height * 5 - 1024 else {
            throw CocoaError(.fileWriteUnknown)
        }
        var bits = WalavideoWebPBitWriter()
        bits.write(UInt32(width - 1), bits: 14)
        bits.write(UInt32(height - 1), bits: 14)
        bits.write(1, bits: 1) // alpha may be present
        bits.write(0, bits: 3) // version
        bits.write(0, bits: 1) // no transforms
        bits.write(0, bits: 1) // no color cache
        bits.write(0, bits: 1) // one prefix group
        walavideoWebPLiteralTree(&bits, green: true)
        for _ in 0..<3 { walavideoWebPLiteralTree(&bits, green: false) }
        bits.write(1, bits: 1) // simple distance code: 0 (above), 1 (left)
        bits.write(1, bits: 1)
        bits.write(0, bits: 1)
        bits.write(0, bits: 1)
        bits.write(1, bits: 8)
        let lookup = (0...255).map { walavideoWebPReversed(UInt8($0)) }
        let greenCodes = (0..<280).map { symbol -> (UInt32, Int) in
            let length = symbol < 232 ? 8 : 9
            let code = symbol < 232 ? symbol : 464 + symbol - 232
            return (walavideoWebPReverseBits(UInt32(code), count: length), length)
        }
        rgba.withUnsafeBytes { bytes in
            func matchLength(at start: Int, distance: Int, limit: Int) -> Int {
                let index = start * 4
                let previous = index - distance * 4
                let maximum = limit * 4
                var matched = 0
                // Compare repeated runs in blocks, then locate the first mismatch by pixel.
                if bytes.loadUnaligned(fromByteOffset: index, as: UInt32.self)
                    != bytes.loadUnaligned(fromByteOffset: previous, as: UInt32.self) {
                    return 0
                }
                while matched + 64 <= maximum,
                      bytes.loadUnaligned(fromByteOffset: index + matched, as: SIMD4<UInt64>.self)
                        == bytes.loadUnaligned(fromByteOffset: previous + matched, as: SIMD4<UInt64>.self),
                      bytes.loadUnaligned(fromByteOffset: index + matched + 32, as: SIMD4<UInt64>.self)
                        == bytes.loadUnaligned(fromByteOffset: previous + matched + 32, as: SIMD4<UInt64>.self) {
                    matched += 64
                }
                while matched < maximum,
                      bytes.loadUnaligned(fromByteOffset: index + matched, as: UInt32.self)
                        == bytes.loadUnaligned(fromByteOffset: previous + matched, as: UInt32.self) {
                    matched += 4
                }
                return matched / 4
            }

            let pixels = width * height
            var pixel = 0
            while pixel < pixels {
                let limit = min(4096, pixels - pixel)
                let above = pixel >= width ? matchLength(at: pixel, distance: width, limit: limit) : 0
                // Above wins ties. A full match cannot be improved by looking left.
                let left = pixel > 0 && above < limit ? matchLength(at: pixel, distance: 1, limit: limit) : 0
                let length = max(above, left)
                if length >= 4 {
                    // VP8L encodes the highest two bits in the prefix and the lower bits verbatim.
                    let value = length - 1
                    let highestBit = Int.bitWidth - value.leadingZeroBitCount - 1
                    let extra = max(0, highestBit - 1)
                    let prefix = extra == 0 ? value : (highestBit * 2) + ((value >> extra) & 1)
                    let (code, codeLength) = greenCodes[256 + prefix]
                    bits.write(code, bits: codeLength)
                    bits.write(UInt32(value & ((1 << extra) - 1)), bits: extra)
                    bits.write(left > above ? 1 : 0, bits: 1)
                    pixel += length
                    continue
                }
                let index = pixel * 4
                let (green, greenLength) = greenCodes[Int(bytes[index + 1])]
                let red = UInt32(lookup[Int(bytes[index])])
                let blue = UInt32(lookup[Int(bytes[index + 2])])
                let alpha = UInt32(lookup[Int(bytes[index + 3])])
                let components = red | (blue << 8) | (alpha << 16)
                bits.write(green, bits: greenLength)
                bits.write(components, bits: 24)
                pixel += 1
            }
        }
        let payload = bits.finish()
        var result = Data("RIFF".utf8)
        func appendLE(_ value: UInt32) {
            var value = value.littleEndian
            withUnsafeBytes(of: &value) { result.append(contentsOf: $0) }
        }
        let profilePadding = iccProfile.count % 2
        let payloadPadding = payload.count % 2
        let riffSize = 4 + 18 + 8 + iccProfile.count + profilePadding + 8 + payload.count + payloadPadding
        result.reserveCapacity(8 + riffSize)
        appendLE(UInt32(riffSize))
        result.append(contentsOf: "WEBPVP8X".utf8)
        appendLE(10)
        result.append(contentsOf: [0x30, 0, 0, 0]) // ICC profile and alpha
        for dimension in [width - 1, height - 1] {
            result.append(UInt8(truncatingIfNeeded: dimension))
            result.append(UInt8(truncatingIfNeeded: dimension >> 8))
            result.append(UInt8(truncatingIfNeeded: dimension >> 16))
        }
        result.append(contentsOf: "ICCP".utf8)
        appendLE(UInt32(iccProfile.count))
        result.append(iccProfile)
        if profilePadding != 0 { result.append(0) }
        result.append(contentsOf: "VP8L".utf8)
        appendLE(UInt32(payload.count))
        result.append(contentsOf: payload)
        if payloadPadding != 0 { result.append(0) }
        return result
    }
}
