import Foundation

// Experimental VP8L encoder: fixed prefix codes and adjacent-pixel LZ77 matches.
struct BitWriter {
    var bytes: [UInt8] = []
    var pending: UInt64 = 0
    var count = 0
    mutating func write(_ value: UInt32, bits: Int) {
        pending |= UInt64(value) << count
        count += bits
        while count >= 8 {
            bytes.append(UInt8(truncatingIfNeeded: pending))
            pending >>= 8
            count -= 8
        }
    }
    mutating func finish() -> [UInt8] {
        if count > 0 { bytes.append(UInt8(truncatingIfNeeded: pending)) }
        return bytes
    }
}

func reversed(_ x: UInt8) -> UInt8 {
    var x = x
    x = (x >> 4) | (x << 4)
    x = ((x & 0xcc) >> 2) | ((x & 0x33) << 2)
    return ((x & 0xaa) >> 1) | ((x & 0x55) << 1)
}

func reverseBits(_ value: UInt32, count: Int) -> UInt32 {
    var source = value
    var result: UInt32 = 0
    for _ in 0..<count { result = (result << 1) | (source & 1); source >>= 1 }
    return result
}

func literalTree(_ writer: inout BitWriter, green: Bool) {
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

func encode(width: Int, height: Int, rgba: [UInt8]) -> Data {
    precondition((1...16384).contains(width) && (1...16384).contains(height))
    precondition(rgba.count == width * height * 4)
    var bits = BitWriter()
    bits.write(UInt32(width - 1), bits: 14)
    bits.write(UInt32(height - 1), bits: 14)
    bits.write(1, bits: 1) // alpha may be present
    bits.write(0, bits: 3) // version
    bits.write(0, bits: 1) // no transforms
    bits.write(0, bits: 1) // no color cache
    bits.write(0, bits: 1) // one prefix group
    literalTree(&bits, green: true)
    for _ in 0..<3 { literalTree(&bits, green: false) }
    bits.write(1, bits: 1) // simple distance code: 0 (above), 1 (left)
    bits.write(1, bits: 1)
    bits.write(0, bits: 1)
    bits.write(0, bits: 1)
    bits.write(1, bits: 8)
    let lookup = (0...255).map { reversed(UInt8($0)) }
    let greenCodes = (0..<280).map { symbol -> (UInt32, Int) in
        let length = symbol < 232 ? 8 : 9
        let code = symbol < 232 ? symbol : 464 + symbol - 232
        return (reverseBits(UInt32(code), count: length), length)
    }
    func emitGreen(_ symbol: Int) {
        let (code, length) = greenCodes[symbol]
        bits.write(code, bits: length)
    }
    let pixels = width * height
    var pixel = 0
    while pixel < pixels {
        let i = pixel * 4
        var bestLength = 0
        var distanceSymbol: UInt32 = 0
        for (offset, symbol) in [(width, UInt32(0)), (1, UInt32(1))] where pixel >= offset {
            var length = 0
            while length < min(4096, pixels - pixel) {
                let a = (pixel + length) * 4
                let b = (pixel + length - offset) * 4
                if rgba[a] != rgba[b] || rgba[a + 1] != rgba[b + 1] || rgba[a + 2] != rgba[b + 2] || rgba[a + 3] != rgba[b + 3] { break }
                length += 1
            }
            if length > bestLength { bestLength = length; distanceSymbol = symbol }
        }
        if bestLength >= 4 {
            let length = bestLength
            var prefix = 0
            var extra = 0
            var base = 1
            for code in 0..<24 {
                let n = code < 4 ? 0 : (code - 2) >> 1
                let start = code < 4 ? code + 1 : ((2 + (code & 1)) << n) + 1
                if length >= start && length < start + (1 << n) { prefix = code; extra = n; base = start; break }
            }
            emitGreen(256 + prefix)
            bits.write(UInt32(length - base), bits: extra)
            bits.write(distanceSymbol, bits: 1)
            pixel += length
            continue
        }
        emitGreen(Int(rgba[i + 1]))
        bits.write(UInt32(lookup[Int(rgba[i])]), bits: 8)
        bits.write(UInt32(lookup[Int(rgba[i + 2])]), bits: 8)
        bits.write(UInt32(lookup[Int(rgba[i + 3])]), bits: 8)
        pixel += 1
    }
    let payload = [UInt8(0x2f)] + bits.finish()
    var result = Data("RIFF".utf8)
    func appendLE(_ value: UInt32) {
        var value = value.littleEndian
        withUnsafeBytes(of: &value) { result.append(contentsOf: $0) }
    }
    appendLE(UInt32(12 + payload.count + payload.count % 2))
    result.append(contentsOf: "WEBPVP8L".utf8)
    appendLE(UInt32(payload.count))
    result.append(contentsOf: payload)
    if payload.count % 2 != 0 { result.append(0) }
    return result
}

let args = CommandLine.arguments
guard args.count == 5, let width = Int(args[1]), let height = Int(args[2]) else {
    fatalError("usage: walavideo-webp width height rgba-input webp-output")
}
let input = try Data(contentsOf: URL(fileURLWithPath: args[3]))
let start = Date()
let output = encode(width: width, height: height, rgba: Array(input))
try output.write(to: URL(fileURLWithPath: args[4]))
print("bytes=\(output.count) seconds=\(Date().timeIntervalSince(start))")
