import Accelerate
import Compression
import Foundation
import Synchronization

public struct PSDLayerRaster: Sendable, Equatable {
    public var sourceIndex: Int
    public var left: Int
    public var top: Int
    public var width: Int
    public var height: Int
    public var opacity: UInt8
    public var blendModeKey: String
    /// 8-bit straight-alpha RGBA。行はPSDと同じく上から下。
    public var rgba: Data
}

public struct PSDLayerRasterDocument: Sendable, Equatable {
    public var width: Int
    public var height: Int
    /// PSDレイヤーレコード順（背面→前面）。
    public var layers: [PSDLayerRaster]
}

public enum PSDLayerImageDecoderError: Error, Sendable {
    case unsupportedDepth(Int)
    case unsupportedColorMode(Int)
    case unsupportedCompression(Int)
    case corruptChannel
}

/// Apple純正の Compression フレームワークだけで、PSD/PSBの8-bit RGB/グレースケール
/// レイヤーを raw / PackBits RLE / ZIP / ZIP prediction から展開する。
public enum PSDLayerImageDecoder {
    public static func decode(url: URL) throws -> PSDLayerRasterDocument {
        try decode(data: Data(contentsOf: url))
    }

    public static func decode(data: Data) throws -> PSDLayerRasterDocument {
        var reader = PSDImageReader(data: data)
        guard try reader.ascii(count: 4) == "8BPS" else { throw PSDDocumentError.invalidHeader }
        let version = try reader.u16()
        guard version == 1 || version == 2 else { throw PSDDocumentError.unsupportedVersion }
        try reader.skip(6)
        _ = try reader.u16()
        let documentHeight = Int(try reader.u32())
        let documentWidth = Int(try reader.u32())
        let depth = Int(try reader.u16())
        let colorMode = Int(try reader.u16())
        guard depth == 8 else { throw PSDLayerImageDecoderError.unsupportedDepth(depth) }
        guard colorMode == 3 || colorMode == 1 else {
            throw PSDLayerImageDecoderError.unsupportedColorMode(colorMode)
        }

        try reader.skip(Int(try reader.u32()))
        try reader.skip(Int(try reader.u32()))
        let sectionLength = try reader.length(is64Bit: version == 2)
        guard sectionLength > 0 else {
            return PSDLayerRasterDocument(width: documentWidth, height: documentHeight, layers: [])
        }
        let sectionEnd = checkedEnd(reader.offset, length: sectionLength, limit: data.count)
        let layerInfoLength = try reader.length(is64Bit: version == 2)
        guard layerInfoLength > 0 else {
            return PSDLayerRasterDocument(width: documentWidth, height: documentHeight, layers: [])
        }
        let layerInfoEnd = checkedEnd(reader.offset, length: layerInfoLength, limit: sectionEnd)
        let layerCount = abs(Int(try reader.i16()))
        var records: [RasterRecord] = []
        records.reserveCapacity(layerCount)

        for sourceIndex in 0..<layerCount where reader.offset < layerInfoEnd {
            let top = Int(try reader.i32())
            let left = Int(try reader.i32())
            let bottom = Int(try reader.i32())
            let right = Int(try reader.i32())
            let channelCount = Int(try reader.u16())
            var channels: [ChannelRecord] = []
            channels.reserveCapacity(channelCount)
            for _ in 0..<channelCount {
                channels.append(ChannelRecord(
                    id: try reader.i16(),
                    dataLength: try reader.length(is64Bit: version == 2)
                ))
            }
            try reader.skip(4)
            let blendModeKey = try reader.ascii(count: 4)
            let opacity = try reader.u8()
            _ = try reader.u8()
            let flags = try reader.u8()
            try reader.skip(1)
            let extraLength = Int(try reader.u32())
            let extraEnd = checkedEnd(reader.offset, length: extraLength, limit: layerInfoEnd)

            let maskBytes = try reader.bytes(count: Int(try reader.u32()))
            var mask: RasterMask?
            if maskBytes.count >= 18 {
                var maskReader = PSDImageReader(data: maskBytes)
                let maskTop = Int(try maskReader.i32())
                let maskLeft = Int(try maskReader.i32())
                let maskBottom = Int(try maskReader.i32())
                let maskRight = Int(try maskReader.i32())
                let background = try maskReader.u8()
                let maskFlags = try maskReader.u8()
                mask = RasterMask(left: maskLeft, top: maskTop, width: maskRight - maskLeft,
                                  height: maskBottom - maskTop, background: background, flags: maskFlags)
            }
            try reader.skip(Int(try reader.u32()))
            let pascalLength = Int(try reader.u8())
            try reader.skip(pascalLength)
            let padded = (1 + pascalLength + 3) & ~3
            try reader.skip(max(0, padded - 1 - pascalLength))
            var dividerType = 0
            while reader.offset + 12 <= extraEnd {
                let signature = try reader.ascii(count: 4)
                let key = try reader.ascii(count: 4)
                let blockLength = try reader.length(is64Bit: version == 2 && signature == "8B64")
                let blockEnd = checkedEnd(reader.offset, length: blockLength, limit: extraEnd)
                if key == "lsct" || key == "lsdk", reader.offset + 4 <= blockEnd {
                    dividerType = Int(try reader.u32())
                }
                reader.offset = blockEnd
                if !blockLength.isMultiple(of: 2), reader.offset < extraEnd { try reader.skip(1) }
            }
            reader.offset = extraEnd
            records.append(RasterRecord(
                sourceIndex: sourceIndex,
                top: top,
                left: left,
                width: max(0, right - left),
                height: max(0, bottom - top),
                opacity: opacity,
                isVisible: flags & 0x02 == 0,
                blendModeKey: blendModeKey,
                dividerType: dividerType,
                mask: mask,
                channels: channels
            ))
        }

        var output: [PSDLayerRaster] = []
        output.reserveCapacity(records.count)
        // Decoding takes nearly all of a read, so its share follows the channel bytes decoded.
        // The progress joins the caller's current progress, if any.
        let progress = Progress(totalUnitCount: Int64(records.reduce(0) { total, record in
            total + record.channels.reduce(0) { $0 + $1.dataLength }
        }))
        for record in records {
            try Task.checkCancellation()
            defer { progress.completedUnitCount += Int64(record.channels.reduce(0) { $0 + $1.dataLength }) }
            let sampleCount = record.width * record.height
            let channels = try record.channels.compactMap { channel -> (id: Int16, block: Data, width: Int, height: Int)? in
                let block = try reader.bytes(count: channel.dataLength)
                guard sampleCount > 0, record.dividerType == 0 else { return nil }
                if channel.id == -2, let mask = record.mask, mask.width > 0, mask.height > 0 {
                    return (channel.id, block, mask.width, mask.height)
                }
                guard channel.id >= -1 else { return nil }
                return (channel.id, block, record.width, record.height)
            }
            guard sampleCount > 0, record.dividerType == 0 else { continue }
            // Each plane has its own compressed stream. Join before interleaving the pixels.
            let planes = Mutex([(Int, Result<[UInt8], any Error>)]())
            DispatchQueue.concurrentPerform(iterations: channels.count) { index in
                let channel = channels[index]
                let plane = Result {
                    try decodeChannel(channel.block, width: channel.width, height: channel.height, isPSB: version == 2)
                }
                planes.withLock { $0.append((index, plane)) }
            }
            var decoded: [Int16: [UInt8]] = [:]
            for (index, plane) in planes.withLock({ $0 }).sorted(by: { $0.0 < $1.0 }) {
                decoded[channels[index].id] = try plane.get()
            }
            func channel(_ id: Int16) -> [UInt8] { decoded[id] ?? [UInt8](repeating: 0, count: sampleCount) }
            let red = channel(0)
            let green = colorMode == 1 ? red : channel(1)
            let blue = colorMode == 1 ? red : channel(2)
            let alpha = decoded[-1] ?? [UInt8](repeating: 255, count: sampleCount)
            var rgba = Data(count: sampleCount * 4)
            try rgba.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
                try interleave(red, green, blue, alpha, into: bytes, width: record.width, height: record.height)
                if let mask = record.mask, mask.flags & 2 == 0 {
                    let samples = decoded[-2]
                    let left = mask.left + (mask.flags & 1 == 0 ? 0 : record.left)
                    let top = mask.top + (mask.flags & 1 == 0 ? 0 : record.top)
                    for row in 0..<record.height {
                        let y = record.top + row - top
                        for column in 0..<record.width {
                            let x = record.left + column - left
                            var value = Int(mask.background)
                            if let samples, x >= 0, x < mask.width, y >= 0, y < mask.height {
                                value = Int(samples[y * mask.width + x])
                            }
                            if mask.flags & 4 != 0 { value = 255 - value }
                            let index = (row * record.width + column) * 4 + 3
                            bytes[index] = UInt8((Int(bytes[index]) * value + 127) / 255)
                        }
                    }
                }
            }
            output.append(PSDLayerRaster(
                sourceIndex: record.sourceIndex,
                left: record.left,
                top: record.top,
                width: record.width,
                height: record.height,
                opacity: record.opacity,
                blendModeKey: record.blendModeKey,
                rgba: rgba
            ))
        }
        return PSDLayerRasterDocument(width: documentWidth, height: documentHeight, layers: output)
    }

    private static func interleave(_ red: UnsafePointer<UInt8>, _ green: UnsafePointer<UInt8>,
                                   _ blue: UnsafePointer<UInt8>, _ alpha: UnsafePointer<UInt8>,
                                   into rgba: UnsafeMutableRawBufferPointer, width: Int, height: Int) throws {
        func plane(_ bytes: UnsafePointer<UInt8>) -> vImage_Buffer {
            vImage_Buffer(data: UnsafeMutableRawPointer(mutating: bytes), height: UInt(height),
                          width: UInt(width), rowBytes: width)
        }
        var r = plane(red), g = plane(green), b = plane(blue), a = plane(alpha)
        var output = vImage_Buffer(data: rgba.baseAddress, height: UInt(height), width: UInt(width), rowBytes: width * 4)
        // vImage writes the four planes in argument order. The raster stores straight RGBA.
        let status = vImageConvert_Planar8toARGB8888(&r, &g, &b, &a, &output, vImage_Flags(kvImageNoFlags))
        if status != kvImageNoError { throw vImage.Error(vImageError: status) }
    }

    private static func decodeChannel(
        _ block: Data,
        width: Int,
        height: Int,
        isPSB: Bool
    ) throws -> [UInt8] {
        guard width >= 0, height >= 0 else { throw PSDLayerImageDecoderError.corruptChannel }
        let expected = width * height
        var reader = PSDImageReader(data: block)
        let compression = Int(try reader.u16())
        switch compression {
        case 0:
            return Array(try reader.bytes(count: expected))
        case 1:
            let entrySize = isPSB ? 4 : 2
            let tableSize = height * entrySize
            guard tableSize <= block.count - reader.offset else { throw PSDDocumentError.truncated }
            var result = [UInt8](repeating: 0, count: expected)
            try block.withUnsafeBytes { source in
                try result.withUnsafeMutableBytes { pixels in
                    var position = reader.offset + tableSize
                    for row in 0..<height {
                        let entry = reader.offset + row * entrySize
                        let length = isPSB
                            ? Int(source.loadUnaligned(fromByteOffset: entry, as: UInt32.self).bigEndian)
                            : Int(source.loadUnaligned(fromByteOffset: entry, as: UInt16.self).bigEndian)
                        guard length <= source.count - position else { throw PSDDocumentError.truncated }
                        let packed = UnsafeRawBufferPointer(rebasing: source[position..<(position + length)])
                        let start = row * width
                        let destination = UnsafeMutableRawBufferPointer(rebasing: pixels[start..<(start + width)])
                        try unpackRow(packed, into: destination)
                        position += length
                    }
                }
            }
            return result
        case 2, 3:
            let compressed = try reader.bytes(count: block.count - reader.offset)
            var result = [UInt8](repeating: 0, count: expected)
            let written = result.withUnsafeMutableBytes { destination in
                compressed.withUnsafeBytes { source in
                    guard let dst = destination.bindMemory(to: UInt8.self).baseAddress,
                          let src = source.bindMemory(to: UInt8.self).baseAddress
                    else { return 0 }
                    return compression_decode_buffer(
                        dst, expected, src, compressed.count, nil, COMPRESSION_ZLIB
                    )
                }
            }
            guard written == expected else { throw PSDLayerImageDecoderError.corruptChannel }
            if compression == 3, width > 1 {
                for row in 0..<height {
                    let start = row * width
                    for column in 1..<width {
                        result[start + column] = result[start + column] &+ result[start + column - 1]
                    }
                }
            }
            return result
        default:
            throw PSDLayerImageDecoderError.unsupportedCompression(compression)
        }
    }

    private static func unpackRow(_ bytes: UnsafeRawBufferPointer, into output: UnsafeMutableRawBufferPointer) throws {
        var read = 0, written = 0
        while read < bytes.count, written < output.count {
            let control = Int(Int8(bitPattern: bytes[read]))
            read += 1
            if control >= 0 {
                let count = control + 1
                guard count <= bytes.count - read, count <= output.count - written else { throw PSDLayerImageDecoderError.corruptChannel }
                UnsafeMutableRawBufferPointer(rebasing: output[written..<(written + count)])
                    .copyMemory(from: UnsafeRawBufferPointer(rebasing: bytes[read..<(read + count)]))
                read += count
                written += count
            } else if control >= -127 {
                let count = 1 - control
                guard read < bytes.count, count <= output.count - written else { throw PSDLayerImageDecoderError.corruptChannel }
                UnsafeMutableRawBufferPointer(rebasing: output[written..<(written + count)])
                    .initializeMemory(as: UInt8.self, repeating: bytes[read])
                read += 1
                written += count
            }
        }
        guard written == output.count else { throw PSDLayerImageDecoderError.corruptChannel }
    }

    private static func checkedEnd(_ offset: Int, length: Int, limit: Int) -> Int {
        min(limit, offset + max(0, length))
    }
}

private struct RasterRecord {
    var sourceIndex: Int
    var top: Int
    var left: Int
    var width: Int
    var height: Int
    var opacity: UInt8
    var isVisible: Bool
    var blendModeKey: String
    var dividerType: Int
    var mask: RasterMask?
    var channels: [ChannelRecord]
}

private struct RasterMask {
    var left: Int
    var top: Int
    var width: Int
    var height: Int
    var background: UInt8
    var flags: UInt8
}

private struct ChannelRecord {
    var id: Int16
    var dataLength: Int
}

private struct PSDImageReader {
    let data: Data
    var offset = 0

    mutating func bytes(count: Int) throws -> Data {
        guard count >= 0, offset <= data.count - count else { throw PSDDocumentError.truncated }
        defer { offset += count }
        let start = data.startIndex + offset
        return data[start..<(start + count)]
    }

    mutating func skip(_ count: Int) throws { _ = try bytes(count: count) }
    mutating func u8() throws -> UInt8 {
        let byte = try bytes(count: 1)
        return byte[byte.startIndex]
    }
    mutating func u16() throws -> UInt16 { try unsigned(count: 2) }
    mutating func i16() throws -> Int16 { Int16(bitPattern: try u16()) }
    mutating func u32() throws -> UInt32 { try unsigned(count: 4) }
    mutating func i32() throws -> Int32 { Int32(bitPattern: try u32()) }
    mutating func u64() throws -> UInt64 { try unsigned(count: 8) }
    mutating func ascii(count: Int) throws -> String { String(decoding: try bytes(count: count), as: UTF8.self) }

    mutating func length(is64Bit: Bool) throws -> Int {
        let value = is64Bit ? try u64() : UInt64(try u32())
        guard value <= UInt64(Int.max) else { throw PSDDocumentError.truncated }
        return Int(value)
    }

    private mutating func unsigned<T: FixedWidthInteger>(count: Int) throws -> T {
        try bytes(count: count).reduce(0) { ($0 << 8) | T($1) }
    }
}
