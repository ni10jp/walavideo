import Compression
import Darwin
import Foundation
import zlib

/// Reads and writes standard PKZIP archives natively in-process for App Sandbox safety and task cancellation.
public enum WalavideoZIP {
    private struct Entry {
        let name: String
        let compressionMethod: UInt16
        let crc32: UInt32
        let compressedSize: UInt64
        let uncompressedSize: UInt64
        let localHeaderOffset: UInt64
    }

    public static func withTemporaryDirectory<Result>(_ body: (URL) throws -> Result) throws -> Result {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appending(path: "walavideo-zip-\(UUID())", directoryHint: .isDirectory)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: directory) }
        return try body(directory)
    }

    public static func read(_ entry: String, from archive: URL) throws -> Data {
        try Task.checkCancellation()
        let file = try openArchive(at: archive)
        defer { try? file.close() }
        let entries = try readCentralDirectory(from: file)
        guard let target = entries.first(where: { $0.name == entry }) else {
            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSURLErrorKey: archive])
        }
        var output = Data()
        output.reserveCapacity(Int(min(target.uncompressedSize, 64 * 1024 * 1024)))
        try extractEntry(target, from: file) { chunk in
            output.append(contentsOf: chunk)
        }
        return output
    }

    public static func extract(_ entries: [String], from archive: URL, into directory: URL) throws {
        guard !entries.isEmpty else { return }
        try Task.checkCancellation()
        let file = try openArchive(at: archive)
        defer { try? file.close() }
        let catalog = try readCentralDirectory(from: file)
        let manager = FileManager.default
        let root = directory.standardizedFileURL.resolvingSymlinksInPath()
        let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"

        for item in catalog {
            try Task.checkCancellation()
            guard !item.name.hasSuffix("/"),
                  entries.contains(where: { fnmatch($0, item.name, FNM_NOESCAPE) == 0 }) else {
                continue
            }
            let destination = try validatedDestination(entryName: item.name, root: root, rootPath: rootPath)
            try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            manager.createFile(atPath: destination.path, contents: nil)
            let handle = try FileHandle(forWritingTo: destination)
            defer { try? handle.close() }
            try extractEntry(item, from: file) { chunk in
                try handle.write(contentsOf: chunk)
            }
            try handle.close()
        }
    }

    public static func write(contentsOf directory: URL, to destination: URL, compresses: Bool) throws {
        try Task.checkCancellation()
        let manager = FileManager.default
        let replacement = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                          appropriateFor: destination, create: true)
        defer { try? manager.removeItem(at: replacement) }
        let archive = replacement.appending(path: destination.lastPathComponent)
        manager.createFile(atPath: archive.path, contents: nil)
        let output = try FileHandle(forWritingTo: archive)
        defer { try? output.close() }

        let base = directory.standardizedFileURL.resolvingSymlinksInPath()
        let basePrefix = base.path.hasSuffix("/") ? base.path : base.path + "/"
        guard let enumerator = manager.enumerator(
            at: base,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            throw CocoaError(.fileReadUnknown)
        }
        var files: [(name: String, url: URL)] = []
        for case let fileURL as URL in enumerator {
            try Task.checkCancellation()
            let values = try fileURL.resourceValues(forKeys: [.isRegularFileKey])
            guard values.isRegularFile == true else { continue }
            let standardized = fileURL.standardizedFileURL.resolvingSymlinksInPath()
            guard standardized.path.hasPrefix(basePrefix) else { continue }
            let relative = String(standardized.path.dropFirst(basePrefix.count))
            guard !relative.isEmpty else { continue }
            files.append((relative, standardized))
        }
        files.sort { $0.name < $1.name }

        var records: [Entry] = []
        var offset: UInt64 = 0
        for item in files {
            try Task.checkCancellation()
            let nameData = Data(item.name.utf8)
            let localOffset = offset
            let prepared = try writeEntryData(from: item.url, compresses: compresses)
            let useZip64 = prepared.uncompressedSize >= UInt64(UInt32.max)
                || prepared.compressedSize >= UInt64(UInt32.max)

            var localHeader = Data()
            localHeader.appendLE(UInt32(0x0403_4B50))
            localHeader.appendLE(UInt16(useZip64 ? 45 : 20))
            localHeader.appendLE(UInt16(0x0800)) // UTF-8 filename
            localHeader.appendLE(prepared.method)
            localHeader.appendLE(UInt16(0)) // mod time
            localHeader.appendLE(UInt16(0x0021)) // mod date (1980-01-01)
            localHeader.appendLE(prepared.crc32)
            localHeader.appendLE(useZip64 ? UInt32.max : UInt32(prepared.compressedSize))
            localHeader.appendLE(useZip64 ? UInt32.max : UInt32(prepared.uncompressedSize))
            localHeader.appendLE(UInt16(nameData.count))
            let extraData: Data
            if useZip64 {
                var extra = Data()
                extra.appendLE(UInt16(0x0001))
                extra.appendLE(UInt16(16))
                extra.appendLE(prepared.uncompressedSize)
                extra.appendLE(prepared.compressedSize)
                extraData = extra
            } else {
                extraData = Data()
            }
            localHeader.appendLE(UInt16(extraData.count))
            localHeader.append(nameData)
            localHeader.append(extraData)

            try output.write(contentsOf: localHeader)
            offset += UInt64(localHeader.count)
            try prepared.writePayload(to: output)
            offset += prepared.compressedSize

            records.append(Entry(
                name: item.name,
                compressionMethod: prepared.method,
                crc32: prepared.crc32,
                compressedSize: prepared.compressedSize,
                uncompressedSize: prepared.uncompressedSize,
                localHeaderOffset: localOffset
            ))
        }

        let centralStart = offset
        var centralData = Data()
        var needsZip64End = records.count >= Int(UInt16.max) || centralStart >= UInt64(UInt32.max)
        for record in records {
            let nameData = Data(record.name.utf8)
            let needsSize64 = record.uncompressedSize >= UInt64(UInt32.max)
                || record.compressedSize >= UInt64(UInt32.max)
            let needsOffset64 = record.localHeaderOffset >= UInt64(UInt32.max)
            let useZip64 = needsSize64 || needsOffset64
            if useZip64 { needsZip64End = true }

            var extra = Data()
            if useZip64 {
                var body = Data()
                if needsSize64 {
                    body.appendLE(record.uncompressedSize)
                    body.appendLE(record.compressedSize)
                }
                if needsOffset64 {
                    body.appendLE(record.localHeaderOffset)
                }
                extra.appendLE(UInt16(0x0001))
                extra.appendLE(UInt16(body.count))
                extra.append(body)
            }

            centralData.appendLE(UInt32(0x0201_4B50))
            centralData.appendLE(UInt16(useZip64 ? 45 : 20))
            centralData.appendLE(UInt16(useZip64 ? 45 : 20))
            centralData.appendLE(UInt16(0x0800))
            centralData.appendLE(record.compressionMethod)
            centralData.appendLE(UInt16(0))
            centralData.appendLE(UInt16(0x0021))
            centralData.appendLE(record.crc32)
            centralData.appendLE(needsSize64 ? UInt32.max : UInt32(record.compressedSize))
            centralData.appendLE(needsSize64 ? UInt32.max : UInt32(record.uncompressedSize))
            centralData.appendLE(UInt16(nameData.count))
            centralData.appendLE(UInt16(extra.count))
            centralData.appendLE(UInt16(0)) // comment length
            centralData.appendLE(UInt16(0)) // disk start
            centralData.appendLE(UInt16(0)) // internal attrs
            centralData.appendLE(UInt32(0)) // external attrs
            centralData.appendLE(needsOffset64 ? UInt32.max : UInt32(record.localHeaderOffset))
            centralData.append(nameData)
            centralData.append(extra)
        }
        try output.write(contentsOf: centralData)
        let centralSize = UInt64(centralData.count)
        let zip64Start = centralStart + centralSize
        if centralSize >= UInt64(UInt32.max) { needsZip64End = true }

        var trailer = Data()
        if needsZip64End {
            trailer.appendLE(UInt32(0x0606_4B50))
            trailer.appendLE(UInt64(44))
            trailer.appendLE(UInt16(45))
            trailer.appendLE(UInt16(45))
            trailer.appendLE(UInt32(0))
            trailer.appendLE(UInt32(0))
            trailer.appendLE(UInt64(records.count))
            trailer.appendLE(UInt64(records.count))
            trailer.appendLE(centralSize)
            trailer.appendLE(centralStart)

            trailer.appendLE(UInt32(0x0706_4B50))
            trailer.appendLE(UInt32(0))
            trailer.appendLE(zip64Start)
            trailer.appendLE(UInt32(1))
        }
        trailer.appendLE(UInt32(0x0605_4B50))
        trailer.appendLE(UInt16(0))
        trailer.appendLE(UInt16(0))
        trailer.appendLE(records.count >= Int(UInt16.max) ? UInt16.max : UInt16(records.count))
        trailer.appendLE(records.count >= Int(UInt16.max) ? UInt16.max : UInt16(records.count))
        trailer.appendLE(centralSize >= UInt64(UInt32.max) ? UInt32.max : UInt32(centralSize))
        trailer.appendLE(centralStart >= UInt64(UInt32.max) ? UInt32.max : UInt32(centralStart))
        trailer.appendLE(UInt16(0))
        try output.write(contentsOf: trailer)
        try output.close()

        try Task.checkCancellation()
        if manager.fileExists(atPath: destination.path) {
            _ = try manager.replaceItemAt(destination, withItemAt: archive)
        } else {
            try manager.moveItem(at: archive, to: destination)
        }
    }

    // MARK: - Reading Helpers

    private static func openArchive(at url: URL) throws -> FileHandle {
        let input = try FileHandle(forReadingFrom: url)
        let size = try input.seekToEnd()
        guard size >= 22 else {
            try? input.close()
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: url])
        }
        try input.seek(toOffset: 0)
        return input
    }

    private static func readCentralDirectory(from file: FileHandle) throws -> [Entry] {
        let fileSize = try file.seekToEnd()
        let searchLength = min(fileSize, 65_557)
        try file.seek(toOffset: fileSize - searchLength)
        guard let tail = try file.read(upToCount: Int(searchLength)), tail.count >= 22 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        guard let eocdLocalOffset = findEOCD(in: tail) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let eocdOffset = fileSize - searchLength + UInt64(eocdLocalOffset)
        var entryCount = UInt64(tail.readUInt16LE(at: eocdLocalOffset + 10))
        var centralSize = UInt64(tail.readUInt32LE(at: eocdLocalOffset + 12))
        var centralOffset = UInt64(tail.readUInt32LE(at: eocdLocalOffset + 16))

        if (entryCount == UInt64(UInt16.max) || centralSize == UInt64(UInt32.max) || centralOffset == UInt64(UInt32.max)),
           eocdOffset >= 20 {
            let locatorOffset = eocdOffset - 20
            try file.seek(toOffset: locatorOffset)
            if let locator = try file.read(upToCount: 20), locator.count == 20,
               locator.readUInt32LE(at: 0) == 0x0706_4B50 {
                let zip64Offset = locator.readUInt64LE(at: 8)
                guard zip64Offset <= locatorOffset, locatorOffset - zip64Offset >= 56 else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                try file.seek(toOffset: zip64Offset)
                guard let zip64 = try file.read(upToCount: 56), zip64.count == 56,
                      zip64.readUInt32LE(at: 0) == 0x0606_4B50 else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                entryCount = zip64.readUInt64LE(at: 32)
                centralSize = zip64.readUInt64LE(at: 40)
                centralOffset = zip64.readUInt64LE(at: 48)
            }
        }
        guard centralOffset <= fileSize, centralSize <= fileSize - centralOffset else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try file.seek(toOffset: centralOffset)
        guard let directory = try file.read(upToCount: Int(centralSize)),
              directory.count == Int(centralSize) else {
            throw CocoaError(.fileReadCorruptFile)
        }

        var entries: [Entry] = []
        entries.reserveCapacity(Int(min(entryCount, 4096)))
        var cursor = 0
        for _ in 0..<entryCount {
            try Task.checkCancellation()
            guard cursor + 46 <= directory.count,
                  directory.readUInt32LE(at: cursor) == 0x0201_4B50 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let method = directory.readUInt16LE(at: cursor + 10)
            let crc = directory.readUInt32LE(at: cursor + 16)
            var compressed = UInt64(directory.readUInt32LE(at: cursor + 20))
            var uncompressed = UInt64(directory.readUInt32LE(at: cursor + 24))
            let nameLength = Int(directory.readUInt16LE(at: cursor + 28))
            let extraLength = Int(directory.readUInt16LE(at: cursor + 30))
            let commentLength = Int(directory.readUInt16LE(at: cursor + 32))
            var localOffset = UInt64(directory.readUInt32LE(at: cursor + 42))
            let nameStart = cursor + 46
            let extraStart = nameStart + nameLength
            let nextCursor = extraStart + extraLength + commentLength
            guard nextCursor <= directory.count else { throw CocoaError(.fileReadCorruptFile) }
            guard let name = String(data: directory[nameStart..<extraStart], encoding: .utf8) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            if compressed == UInt64(UInt32.max) || uncompressed == UInt64(UInt32.max) || localOffset == UInt64(UInt32.max) {
                parseZip64Extra(directory[extraStart..<(extraStart + extraLength)],
                                uncompressed: &uncompressed, compressed: &compressed, localOffset: &localOffset)
            }
            entries.append(Entry(
                name: name,
                compressionMethod: method,
                crc32: crc,
                compressedSize: compressed,
                uncompressedSize: uncompressed,
                localHeaderOffset: localOffset
            ))
            cursor = nextCursor
        }
        return entries
    }

    private static func findEOCD(in data: Data) -> Int? {
        guard data.count >= 22 else { return nil }
        for offset in stride(from: data.count - 22, through: 0, by: -1) {
            if data.readUInt32LE(at: offset) == 0x0605_4B50 {
                let commentLength = Int(data.readUInt16LE(at: offset + 20))
                if offset + 22 + commentLength == data.count {
                    return offset
                }
            }
        }
        return nil
    }

    private static func parseZip64Extra(_ data: Data.SubSequence, uncompressed: inout UInt64,
                                        compressed: inout UInt64, localOffset: inout UInt64) {
        var cursor = data.startIndex
        while cursor + 4 <= data.endIndex {
            let headerID = data.readUInt16LE(at: cursor)
            let size = Int(data.readUInt16LE(at: cursor + 2))
            let bodyStart = cursor + 4
            let bodyEnd = bodyStart + size
            guard bodyEnd <= data.endIndex else { break }
            if headerID == 0x0001 {
                var field = bodyStart
                if uncompressed == UInt64(UInt32.max), field + 8 <= bodyEnd {
                    uncompressed = data.readUInt64LE(at: field); field += 8
                }
                if compressed == UInt64(UInt32.max), field + 8 <= bodyEnd {
                    compressed = data.readUInt64LE(at: field); field += 8
                }
                if localOffset == UInt64(UInt32.max), field + 8 <= bodyEnd {
                    localOffset = data.readUInt64LE(at: field)
                }
                return
            }
            cursor = bodyEnd
        }
    }

    private static func validatedDestination(entryName: String, root: URL, rootPath: String) throws -> URL {
        guard !entryName.hasPrefix("/") else { throw CocoaError(.fileReadCorruptFile) }
        let components = entryName.split(separator: "/", omittingEmptySubsequences: true)
        guard !components.isEmpty, !components.contains(".."), !components.contains(".") else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let destination = components.reduce(root) { $0.appendingPathComponent(String($1)) }.standardizedFileURL
        guard destination.path.hasPrefix(rootPath) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return destination
    }

    private static func extractEntry(_ entry: Entry, from file: FileHandle,
                                     writeChunk: (ArraySlice<UInt8>) throws -> Void) throws {
        try file.seek(toOffset: entry.localHeaderOffset)
        guard let local = try file.read(upToCount: 30), local.count == 30,
              local.readUInt32LE(at: 0) == 0x0403_4B50 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let nameLength = UInt64(local.readUInt16LE(at: 26))
        let extraLength = UInt64(local.readUInt16LE(at: 28))
        try file.seek(toOffset: entry.localHeaderOffset + 30 + nameLength + extraLength)

        var crc: UInt = 0
        var produced: UInt64 = 0
        let chunkSize = 65_536

        switch entry.compressionMethod {
        case 0:
            var remaining = entry.compressedSize
            while remaining > 0 {
                try Task.checkCancellation()
                let count = Int(min(remaining, UInt64(chunkSize)))
                guard let chunk = try file.read(upToCount: count), !chunk.isEmpty else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                try chunk.withUnsafeBytes { raw in
                    let bytes = raw.bindMemory(to: UInt8.self)
                    crc = zlib.crc32(crc, bytes.baseAddress, uInt(bytes.count))
                    try writeChunk(Array(bytes)[...])
                }
                remaining -= UInt64(chunk.count)
                produced += UInt64(chunk.count)
            }
        case 8:
            let dummy = UnsafeMutablePointer<UInt8>(bitPattern: 1)!
            var stream = compression_stream(dst_ptr: dummy, dst_size: 0, src_ptr: dummy, src_size: 0, state: nil)
            guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
                throw CocoaError(.fileReadCorruptFile)
            }
            defer { compression_stream_destroy(&stream) }
            var outBuffer = [UInt8](repeating: 0, count: chunkSize)
            var remaining = entry.compressedSize
            var inputData = Data()
            while true {
                try Task.checkCancellation()
                if stream.src_size == 0, remaining > 0 {
                    let count = Int(min(remaining, UInt64(chunkSize)))
                    guard let chunk = try file.read(upToCount: count), !chunk.isEmpty else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    inputData = chunk
                    remaining -= UInt64(chunk.count)
                }
                let status: compression_status = inputData.withUnsafeBytes { inRaw in
                    let inBytes = inRaw.bindMemory(to: UInt8.self)
                    if stream.src_size == 0, let base = inBytes.baseAddress {
                        stream.src_ptr = base
                        stream.src_size = inBytes.count
                    }
                    return outBuffer.withUnsafeMutableBytes { outRaw in
                        let outBytes = outRaw.bindMemory(to: UInt8.self)
                        stream.dst_ptr = outBytes.baseAddress!
                        stream.dst_size = outBytes.count
                        let flags = remaining == 0 ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
                        return compression_stream_process(&stream, flags)
                    }
                }
                let wrote = chunkSize - stream.dst_size
                if wrote > 0 {
                    crc = outBuffer.withUnsafeBytes { raw in
                        zlib.crc32(crc, raw.bindMemory(to: UInt8.self).baseAddress, uInt(wrote))
                    }
                    try writeChunk(outBuffer[0..<wrote])
                    produced += UInt64(wrote)
                }
                if stream.src_size == 0 { inputData.removeAll(keepingCapacity: false) }
                if status == COMPRESSION_STATUS_END { break }
                guard status == COMPRESSION_STATUS_OK else { throw CocoaError(.fileReadCorruptFile) }
            }
        default:
            throw CocoaError(.fileReadCorruptFile)
        }

        guard produced == entry.uncompressedSize, UInt32(crc & 0xFFFF_FFFF) == entry.crc32 else {
            throw CocoaError(.fileReadCorruptFile)
        }
    }

    // MARK: - Writing Helpers

    private struct PreparedPayload {
        let method: UInt16
        let crc32: UInt32
        let compressedSize: UInt64
        let uncompressedSize: UInt64
        let sourceURL: URL
        let tempCompressedURL: URL?

        func writePayload(to output: FileHandle) throws {
            defer { if let tempCompressedURL { try? FileManager.default.removeItem(at: tempCompressedURL) } }
            let url = tempCompressedURL ?? sourceURL
            let input = try FileHandle(forReadingFrom: url)
            defer { try? input.close() }
            while let chunk = try input.read(upToCount: 65_536), !chunk.isEmpty {
                try Task.checkCancellation()
                try output.write(contentsOf: chunk)
            }
        }
    }

    private static func writeEntryData(from sourceURL: URL, compresses: Bool) throws -> PreparedPayload {
        let input = try FileHandle(forReadingFrom: sourceURL)
        defer { try? input.close() }
        var crc: UInt = 0
        var uncompressed: UInt64 = 0

        if !compresses {
            while let chunk = try input.read(upToCount: 65_536), !chunk.isEmpty {
                try Task.checkCancellation()
                chunk.withUnsafeBytes { raw in
                    let bytes = raw.bindMemory(to: UInt8.self)
                    crc = zlib.crc32(crc, bytes.baseAddress, uInt(bytes.count))
                }
                uncompressed += UInt64(chunk.count)
            }
            return PreparedPayload(
                method: 0, crc32: UInt32(crc & 0xFFFF_FFFF),
                compressedSize: uncompressed, uncompressedSize: uncompressed,
                sourceURL: sourceURL, tempCompressedURL: nil
            )
        }

        let tempURL = FileManager.default.temporaryDirectory.appending(path: "walavideo-zip-entry-\(UUID())")
        var keepTemp = false
        defer { if !keepTemp { try? FileManager.default.removeItem(at: tempURL) } }
        FileManager.default.createFile(atPath: tempURL.path, contents: nil)
        let compressedHandle = try FileHandle(forWritingTo: tempURL)
        defer { try? compressedHandle.close() }

        let dummy = UnsafeMutablePointer<UInt8>(bitPattern: 1)!
        var stream = compression_stream(dst_ptr: dummy, dst_size: 0, src_ptr: dummy, src_size: 0, state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_ENCODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { compression_stream_destroy(&stream) }

        var compressed: UInt64 = 0
        var outBuffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            try Task.checkCancellation()
            let chunk = try input.read(upToCount: 65_536) ?? Data()
            let isEOF = chunk.isEmpty
            if !isEOF {
                chunk.withUnsafeBytes { raw in
                    let bytes = raw.bindMemory(to: UInt8.self)
                    crc = zlib.crc32(crc, bytes.baseAddress, uInt(bytes.count))
                }
                uncompressed += UInt64(chunk.count)
            }
            var finished = false
            try chunk.withUnsafeBytes { inRaw in
                let inBytes = inRaw.bindMemory(to: UInt8.self)
                stream.src_ptr = inBytes.baseAddress ?? UnsafePointer<UInt8>(bitPattern: 1)!
                stream.src_size = inBytes.count
                while true {
                    let status = outBuffer.withUnsafeMutableBytes { outRaw in
                        let outBytes = outRaw.bindMemory(to: UInt8.self)
                        stream.dst_ptr = outBytes.baseAddress!
                        stream.dst_size = outBytes.count
                        return compression_stream_process(&stream, isEOF ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0)
                    }
                    let wrote = outBuffer.count - stream.dst_size
                    if wrote > 0 {
                        try compressedHandle.write(contentsOf: outBuffer[0..<wrote])
                        compressed += UInt64(wrote)
                    }
                    if status == COMPRESSION_STATUS_END {
                        finished = true
                        break
                    }
                    guard status == COMPRESSION_STATUS_OK else { throw CocoaError(.fileWriteUnknown) }
                    if stream.src_size == 0, stream.dst_size > 0 { break }
                }
            }
            if finished || isEOF && stream.src_size == 0 {
                if isEOF { break }
            }
        }
        try compressedHandle.close()
        if compressed >= uncompressed {
            return PreparedPayload(
                method: 0, crc32: UInt32(crc & 0xFFFF_FFFF),
                compressedSize: uncompressed, uncompressedSize: uncompressed,
                sourceURL: sourceURL, tempCompressedURL: nil
            )
        }
        keepTemp = true
        return PreparedPayload(
            method: 8, crc32: UInt32(crc & 0xFFFF_FFFF),
            compressedSize: compressed, uncompressedSize: uncompressed,
            sourceURL: sourceURL, tempCompressedURL: tempURL
        )
    }
}

private extension Data {
    mutating func appendLE(_ value: UInt16) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ value: UInt32) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ value: UInt64) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }
}

private extension Collection where Element == UInt8, Index == Int {
    func readUInt16LE(at offset: Int) -> UInt16 {
        UInt16(self[offset]) | (UInt16(self[offset + 1]) << 8)
    }

    func readUInt32LE(at offset: Int) -> UInt32 {
        UInt32(self[offset])
            | (UInt32(self[offset + 1]) << 8)
            | (UInt32(self[offset + 2]) << 16)
            | (UInt32(self[offset + 3]) << 24)
    }

    func readUInt64LE(at offset: Int) -> UInt64 {
        UInt64(readUInt32LE(at: offset)) | (UInt64(readUInt32LE(at: offset + 4)) << 32)
    }
}
