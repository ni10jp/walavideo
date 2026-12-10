import Foundation

public enum PSDDocumentError: Error, Sendable {
    case invalidHeader
    case unsupportedVersion
    case truncated
    case invalidLayerStructure
}

public enum PSDLayerKind: Sendable, Equatable {
    case pixel
    case folder
    /// Playback-only choice; never a PSD layer record.
    case automatic
}

public struct PSDLayerNode: Identifiable, Sendable, Equatable {
    public let id: UUID
    public var name: String
    public var isVisible: Bool
    public var kind: PSDLayerKind
    public var children: [PSDLayerNode]
    public let sourceIndex: Int?

    fileprivate var closingRecordID: UUID?

    public init(
        id: UUID = UUID(),
        name: String,
        isVisible: Bool,
        kind: PSDLayerKind,
        children: [PSDLayerNode] = [],
        sourceIndex: Int? = nil
    ) {
        self.id = id
        self.name = name
        self.isVisible = isVisible
        self.kind = kind
        self.children = children
        self.sourceIndex = sourceIndex
    }
}

/// PSD/PSB の未知データと画素チャンネルを保持したまま、レイヤーツリーだけを編集する文書。
public struct PSDDocument: Sendable {
    public let width: Int
    public let height: Int
    public let depth: Int
    public let colorMode: Int
    public let isLargeDocument: Bool
    public var layers: [PSDLayerNode]

    private var storage: Storage

    public init(data: Data) throws {
        var reader = PSDReader(data: data)
        guard try reader.ascii(4) == "8BPS" else { throw PSDDocumentError.invalidHeader }
        let version = Int(try reader.u16())
        guard version == 1 || version == 2 else { throw PSDDocumentError.unsupportedVersion }
        try reader.skip(6)
        let channelCount = Int(try reader.u16())
        height = Int(try reader.u32())
        width = Int(try reader.u32())
        depth = Int(try reader.u16())
        colorMode = Int(try reader.u16())
        isLargeDocument = version == 2

        let headerEnd = reader.offset
        let colorModeData = try reader.lengthPrefixed32()
        let imageResources = try reader.lengthPrefixed32()
        let layerMaskLengthSize = version == 2 ? 8 : 4
        let layerMaskData = try reader.lengthPrefixed(lengthSize: layerMaskLengthSize)
        let imageData = try reader.bytes(reader.remaining)

        let parsed = try Self.parseLayerMask(layerMaskData, version: version)
        layers = try Self.makeTree(parsed.records)
        storage = Storage(
            version: version,
            channelCount: channelCount,
            header: data.subdata(in: 0..<headerEnd),
            colorModeData: colorModeData,
            imageResources: imageResources,
            records: Dictionary(uniqueKeysWithValues: parsed.records.map { ($0.id, $0) }),
            layerMaskTail: parsed.tail,
            imageData: imageData,
            mergedAlphaIsFirst: parsed.mergedAlphaIsFirst
        )
    }

    public init(contentsOf url: URL) throws {
        try self.init(data: Data(contentsOf: url))
    }

    public func layerCompositing(id: UUID) -> (opacity: UInt8, blendMode: String, clipping: Bool)? {
        guard let record = storage.records[id] else { return nil }
        var blendMode = String(decoding: record.blendKey, as: UTF8.self)
        if let divider = record.additionalBlocks.first(where: { $0.key == "lsct" || $0.key == "lsdk" }), divider.data.count >= 12 {
            blendMode = String(decoding: divider.data[8..<12], as: UTF8.self)
        }
        return (record.opacity, blendMode, record.clipping != 0)
    }

    public func node(id: UUID) -> PSDLayerNode? {
        func find(_ nodes: [PSDLayerNode]) -> PSDLayerNode? {
            for node in nodes {
                if node.id == id { return node }
                if let child = find(node.children) { return child }
            }
            return nil
        }
        return find(layers)
    }

    public mutating func updateNode(id: UUID, _ update: (inout PSDLayerNode) -> Void) {
        func apply(_ nodes: inout [PSDLayerNode]) -> Bool {
            for index in nodes.indices {
                if nodes[index].id == id {
                    update(&nodes[index])
                    return true
                }
                if apply(&nodes[index].children) { return true }
            }
            return false
        }
        _ = apply(&layers)
    }

    /// Rename existing pairs using their pre-edit names. Direct edits never flow back from a variant.
    public mutating func renameLayers(_ names: [UUID: String]) {
        func rename(_ nodes: inout [PSDLayerNode]) {
            let before = nodes
            for index in nodes.indices {
                let node = before[index]
                if let name = names[node.id] {
                    nodes[index].name = name
                } else if let original = PSDPreviewLayers.original(for: node, in: before),
                          let name = names[original.id], name != original.name {
                    let control = TachieControlName.parse(node.name, isFolder: node.kind == .folder)
                    if let direction = control.flipDirection {
                        nodes[index].name = name + direction.rawValue + (control.overlaysOriginal ? "+" : "")
                    }
                }
                rename(&nodes[index].children)
            }
        }
        rename(&layers)
    }

    @discardableResult
    public mutating func addEmptyExclusiveLayer(relativeTo targetID: UUID, name: String) -> UUID? {
        func insert(in siblings: inout [PSDLayerNode]) -> UUID? {
            if siblings.contains(where: { $0.id == targetID }) {
                var insertion = siblings.endIndex
                for index in siblings.indices where TachieControlName.parse(
                    siblings[index].name,
                    isFolder: siblings[index].kind == .folder
                ).displayMode == .exclusive {
                    insertion = siblings.index(after: index)
                }
                let id = UUID()
                siblings.insert(PSDLayerNode(
                    id: id,
                    name: "*" + name,
                    isVisible: false,
                    kind: .pixel
                ), at: insertion)
                storage.records[id] = Self.emptyPixelRecord(
                    id: id,
                    name: "*" + name,
                    colorMode: colorMode
                )
                return id
            }
            for index in siblings.indices {
                if let id = insert(in: &siblings[index].children) { return id }
            }
            return nil
        }
        return insert(in: &layers)
    }

    @discardableResult
    public mutating func addFolder(name: String, at destination: PSDLayerDestination) -> UUID? {
        let siblings: [PSDLayerNode]
        if let parentID = destination.parentID {
            guard let parent = node(id: parentID), parent.kind == .folder else { return nil }
            siblings = parent.children
        } else {
            siblings = layers
        }
        guard (0...siblings.count).contains(destination.index) else { return nil }
        var folder = PSDLayerNode(name: name, isVisible: true, kind: .folder)
        let closingID = UUID()
        folder.closingRecordID = closingID
        var opening = Self.emptyPixelRecord(id: folder.id, name: name, colorMode: colorMode)
        opening.isVisible = true
        opening.dividerType = 1
        opening.additionalBlocks = [AdditionalBlock(signature: Data("8BIM".utf8), key: "lsct", lengthSize: 4,
            data: Data([0, 0, 0, 1]) + Data("8BIMpass".utf8))]
        var closing = Self.emptyPixelRecord(id: closingID, name: "", colorMode: colorMode)
        closing.dividerType = 3
        closing.additionalBlocks = [AdditionalBlock(signature: Data("8BIM".utf8), key: "lsct", lengthSize: 4,
            data: Data([0, 0, 0, 3]))]
        storage.records[folder.id] = opening
        storage.records[closingID] = closing
        if let parentID = destination.parentID {
            updateNode(id: parentID) { $0.children.insert(folder, at: destination.index) }
        } else {
            layers.insert(folder, at: destination.index)
        }
        return folder.id
    }

    public mutating func deleteLayers(_ selection: Set<UUID>) {
        func removeRecords(_ node: PSDLayerNode) {
            storage.records.removeValue(forKey: node.id)
            if let closing = node.closingRecordID { storage.records.removeValue(forKey: closing) }
            for child in node.children { removeRecords(child) }
        }
        func remove(_ nodes: inout [PSDLayerNode]) {
            for node in nodes where selection.contains(node.id) { removeRecords(node) }
            nodes.removeAll { selection.contains($0.id) }
            for index in nodes.indices { remove(&nodes[index].children) }
        }
        remove(&layers)
    }

    /// Keeps selected roots and their children, without the source document's merged image or resources.
    public func copyingLayers(_ selection: Set<UUID>) -> PSDDocument {
        var copy = self
        copy.layers = movementRoots(selection)
        copy.storage.imageResources = Data()
        copy.storage.layerMaskTail = Data(repeating: 0, count: 4)
        copy.storage.imageData = Data()
        return copy
    }

    /// Copies records as well as nodes; pasted layers never reuse a source layer's identity.
    public mutating func pasteLayers(
        from source: PSDDocument, at destination: PSDLayerDestination
    ) throws -> (ids: [UUID], sourceIndices: [Int: Int]) {
        // Channel samples and RLE row lengths depend on these PSD header fields.
        guard depth == source.depth, colorMode == source.colorMode,
              isLargeDocument == source.isLargeDocument else { throw CocoaError(.featureUnsupported) }
        let siblings: [PSDLayerNode]
        if let parentID = destination.parentID {
            guard let parent = node(id: parentID), parent.kind == .folder else {
                throw PSDDocumentError.invalidLayerStructure
            }
            siblings = parent.children
        } else {
            siblings = layers
        }
        guard (0...siblings.count).contains(destination.index) else {
            throw PSDDocumentError.invalidLayerStructure
        }
        var nextIndex = (try Self.flatten(layers).compactMap { $0.node?.sourceIndex }.max() ?? -1) + 1
        var sourceIndices: [Int: Int] = [:]
        var records: [UUID: LayerRecord] = [:]
        func copyRecord(_ id: UUID, as newID: UUID) throws {
            guard var record = source.storage.records[id] else { throw PSDDocumentError.invalidLayerStructure }
            record.id = newID
            // The optional PSD layer ID belongs to the original, not its copy.
            record.additionalBlocks.removeAll { $0.key == "lyid" }
            records[newID] = record
        }
        func copyNode(_ node: PSDLayerNode) throws -> PSDLayerNode {
            if let index = node.sourceIndex, sourceIndices[index] == nil {
                sourceIndices[index] = nextIndex
                nextIndex += 1
            }
            var copy = PSDLayerNode(name: node.name, isVisible: node.isVisible, kind: node.kind,
                children: try node.children.map(copyNode),
                sourceIndex: node.sourceIndex.flatMap { sourceIndices[$0] })
            try copyRecord(node.id, as: copy.id)
            if let closing = node.closingRecordID {
                let closingID = UUID()
                try copyRecord(closing, as: closingID)
                copy.closingRecordID = closingID
            }
            return copy
        }
        let copies = try source.layers.map(copyNode)
        storage.records.merge(records, uniquingKeysWith: { _, new in new })
        if let parentID = destination.parentID {
            updateNode(id: parentID) { $0.children.insert(contentsOf: copies, at: destination.index) }
        } else {
            layers.insert(contentsOf: copies, at: destination.index)
        }
        return (copies.map(\.id), sourceIndices)
    }

    public func data(mergedRGBA: Data? = nil) throws -> Data {
        let orderedIDs = try Self.flatten(layers).reversed()
        var records: [LayerRecord] = []
        records.reserveCapacity(orderedIDs.count)
        for id in orderedIDs {
            guard var record = storage.records[id.recordID] else {
                throw PSDDocumentError.invalidLayerStructure
            }
            if let node = id.node {
                record.name = node.name
                record.isVisible = node.isVisible
            }
            records.append(record)
        }

        var layerInfo = PSDWriter()
        guard records.count <= Int(Int16.max) else { throw PSDDocumentError.invalidLayerStructure }
        let count = Int16(records.count) * (storage.mergedAlphaIsFirst ? -1 : 1)
        layerInfo.i16(count)
        for record in records { layerInfo.data(record.encoded(version: storage.version)) }
        for record in records {
            for channel in record.channels { layerInfo.data(channel.data) }
        }
        layerInfo.pad(toMultipleOf: 2)

        var layerMask = PSDWriter()
        layerMask.length(layerInfo.value.count, size: storage.version == 2 ? 8 : 4)
        layerMask.data(layerInfo.value)
        layerMask.data(storage.layerMaskTail)

        var output = PSDWriter()
        output.data(storage.header)
        output.lengthPrefixed32(storage.colorModeData)
        output.lengthPrefixed32(storage.imageResources)
        output.length(layerMask.value.count, size: storage.version == 2 ? 8 : 4)
        output.data(layerMask.value)
        if let mergedRGBA {
            guard depth == 8, colorMode == 3 || colorMode == 1,
                  mergedRGBA.count == width * height * 4 else { throw PSDDocumentError.invalidHeader }
            let colorChannels = colorMode == 3 ? 3 : 1
            guard storage.channelCount == colorChannels || storage.channelCount == colorChannels + 1 else {
                throw PSDDocumentError.invalidHeader
            }
            output.u16(0)
            for channel in 0..<storage.channelCount {
                let component = channel == colorChannels ? 3 : channel
                for pixel in 0..<(width * height) { output.u8(mergedRGBA[pixel * 4 + component]) }
            }
        } else {
            output.data(storage.imageData)
        }
        return output.value
    }

    private static func parseLayerMask(_ data: Data, version: Int) throws -> ParsedLayerMask {
        guard !data.isEmpty else { return ParsedLayerMask(records: [], tail: Data(), mergedAlphaIsFirst: false) }
        var reader = PSDReader(data: data)
        let layerInfo = try reader.lengthPrefixed(lengthSize: version == 2 ? 8 : 4)
        let tail = try reader.bytes(reader.remaining)
        guard !layerInfo.isEmpty else {
            return ParsedLayerMask(records: [], tail: tail, mergedAlphaIsFirst: false)
        }
        var info = PSDReader(data: layerInfo)
        let signedCount = try info.i16()
        let count = abs(Int(signedCount))
        var records: [LayerRecord] = []
        records.reserveCapacity(count)
        for index in 0..<count {
            var record = try LayerRecord(reader: &info, version: version)
            record.sourceIndex = index
            records.append(record)
        }
        for index in records.indices {
            for channelIndex in records[index].channels.indices {
                let length = records[index].channels[channelIndex].declaredLength
                records[index].channels[channelIndex].data = try info.bytes(length)
            }
        }
        return ParsedLayerMask(records: records, tail: tail, mergedAlphaIsFirst: signedCount < 0)
    }

    private static func makeTree(_ records: [LayerRecord]) throws -> [PSDLayerNode] {
        struct Frame {
            var children: [PSDLayerNode]
            var closingRecordID: UUID
        }
        var root: [PSDLayerNode] = []
        var stack: [Frame] = []
        for record in records {
            switch record.dividerType {
            case 3:
                stack.append(Frame(children: [], closingRecordID: record.id))
            case 1, 2:
                let frame = stack.isEmpty ? nil : stack.removeLast()
                var node = PSDLayerNode(
                    id: record.id,
                    name: record.name,
                    isVisible: record.isVisible,
                    kind: .folder,
                    children: frame?.children.reversed() ?? [],
                    sourceIndex: record.sourceIndex
                )
                node.closingRecordID = frame?.closingRecordID
                if stack.isEmpty { root.append(node) } else { stack[stack.count - 1].children.append(node) }
            default:
                let node = PSDLayerNode(
                    id: record.id,
                    name: record.name,
                    isVisible: record.isVisible,
                    kind: .pixel,
                    sourceIndex: record.sourceIndex
                )
                if stack.isEmpty { root.append(node) } else { stack[stack.count - 1].children.append(node) }
            }
        }
        guard stack.isEmpty else { throw PSDDocumentError.invalidLayerStructure }
        return root.reversed()
    }

    private struct OrderedRecord {
        var recordID: UUID
        var node: PSDLayerNode?
    }

    private static func flatten(_ nodes: [PSDLayerNode]) throws -> [OrderedRecord] {
        var result: [OrderedRecord] = []
        for node in nodes where node.kind != .automatic {
            result.append(OrderedRecord(recordID: node.id, node: node))
            if node.kind == .folder {
                result.append(contentsOf: try flatten(node.children))
                guard let closingRecordID = node.closingRecordID else {
                    throw PSDDocumentError.invalidLayerStructure
                }
                result.append(OrderedRecord(recordID: closingRecordID, node: nil))
            }
        }
        return result
    }

    private static func emptyPixelRecord(id: UUID, name: String, colorMode: Int) -> LayerRecord {
        let baseChannels: Int
        switch colorMode {
        case 0, 1, 2, 8: baseChannels = 1
        case 3, 9: baseChannels = 3
        case 4: baseChannels = 4
        case 7: baseChannels = 1
        default: baseChannels = 1
        }
        let channels = ([-1] + Array(0..<baseChannels)).map {
            LayerChannel(id: Int16($0), declaredLength: 2, data: Data([0, 0]))
        }
        return LayerRecord(
            id: id,
            rectangle: Data(repeating: 0, count: 16),
            channels: channels,
            blendSignature: Data("8BIM".utf8),
            blendKey: Data("norm".utf8),
            opacity: 255,
            clipping: 0,
            flags: 2,
            filler: 0,
            maskData: Data(),
            blendingRanges: Data(),
            name: name,
            additionalBlocks: [],
            dividerType: 0
        )
    }
}

private extension UUID {
    var recordID: UUID { self }
}

private struct Storage: Sendable {
    var version: Int
    var channelCount: Int
    var header: Data
    var colorModeData: Data
    var imageResources: Data
    var records: [UUID: LayerRecord]
    var layerMaskTail: Data
    var imageData: Data
    var mergedAlphaIsFirst: Bool
}

private struct ParsedLayerMask {
    var records: [LayerRecord]
    var tail: Data
    var mergedAlphaIsFirst: Bool
}

private struct LayerChannel: Sendable {
    var id: Int16
    var declaredLength: Int
    var data: Data
}

private struct AdditionalBlock: Sendable {
    var signature: Data
    var key: String
    var lengthSize: Int
    var data: Data
}

private struct LayerRecord: Sendable {
    var id: UUID
    var rectangle: Data
    var channels: [LayerChannel]
    var blendSignature: Data
    var blendKey: Data
    var opacity: UInt8
    var clipping: UInt8
    var flags: UInt8
    var filler: UInt8
    var maskData: Data
    var blendingRanges: Data
    var name: String
    var additionalBlocks: [AdditionalBlock]
    var dividerType: Int
    var sourceIndex: Int?

    var isVisible: Bool {
        get { flags & 2 == 0 }
        set { flags = newValue ? flags & ~2 : flags | 2 }
    }

    init(reader: inout PSDReader, version: Int) throws {
        id = UUID()
        rectangle = try reader.bytes(16)
        let channelCount = Int(try reader.u16())
        channels = []
        for _ in 0..<channelCount {
            channels.append(LayerChannel(
                id: try reader.i16(),
                declaredLength: try reader.length(size: version == 2 ? 8 : 4),
                data: Data()
            ))
        }
        blendSignature = try reader.bytes(4)
        blendKey = try reader.bytes(4)
        opacity = try reader.u8()
        clipping = try reader.u8()
        flags = try reader.u8()
        filler = try reader.u8()
        let extra = try reader.lengthPrefixed32()
        var extraReader = PSDReader(data: extra)
        maskData = try extraReader.lengthPrefixed32()
        blendingRanges = try extraReader.lengthPrefixed32()
        let legacyLength = Int(try extraReader.u8())
        let legacy = try extraReader.bytes(legacyLength)
        let padded = (legacyLength + 1 + 3) & ~3
        try extraReader.skip(padded - legacyLength - 1)
        name = String(data: legacy, encoding: .macOSRoman) ?? String(decoding: legacy, as: UTF8.self)
        additionalBlocks = []
        dividerType = 0
        sourceIndex = nil
        while extraReader.remaining >= 12 {
            let signature = try extraReader.bytes(4)
            let keyData = try extraReader.bytes(4)
            let key = String(decoding: keyData, as: UTF8.self)
            let lengthSize = signature == Data("8B64".utf8) ? 8 : 4
            let block = try extraReader.bytes(extraReader.length(size: lengthSize))
            if block.count.isMultiple(of: 2) == false { try extraReader.skip(1) }
            if key == "luni" {
                var unicode = PSDReader(data: block)
                let count = Int(try unicode.u32())
                let bytes = try unicode.bytes(min(unicode.remaining, count * 2))
                if let decoded = String(data: bytes, encoding: .utf16BigEndian) { name = decoded }
            } else if key == "lsct" || key == "lsdk", block.count >= 4 {
                var divider = PSDReader(data: block)
                dividerType = Int(try divider.u32())
            }
            additionalBlocks.append(AdditionalBlock(
                signature: signature,
                key: key,
                lengthSize: lengthSize,
                data: block
            ))
        }
    }

    init(
        id: UUID,
        rectangle: Data,
        channels: [LayerChannel],
        blendSignature: Data,
        blendKey: Data,
        opacity: UInt8,
        clipping: UInt8,
        flags: UInt8,
        filler: UInt8,
        maskData: Data,
        blendingRanges: Data,
        name: String,
        additionalBlocks: [AdditionalBlock],
        dividerType: Int
    ) {
        self.id = id
        self.rectangle = rectangle
        self.channels = channels
        self.blendSignature = blendSignature
        self.blendKey = blendKey
        self.opacity = opacity
        self.clipping = clipping
        self.flags = flags
        self.filler = filler
        self.maskData = maskData
        self.blendingRanges = blendingRanges
        self.name = name
        self.additionalBlocks = additionalBlocks
        self.dividerType = dividerType
        sourceIndex = nil
    }

    func encoded(version: Int) -> Data {
        var extra = PSDWriter()
        extra.lengthPrefixed32(maskData)
        extra.lengthPrefixed32(blendingRanges)
        let legacy = Data(name.data(using: .macOSRoman, allowLossyConversion: true)?.prefix(255) ?? Data())
        extra.u8(UInt8(legacy.count))
        extra.data(legacy)
        extra.pad(toMultipleOf: 4)

        var blocks = additionalBlocks.filter { $0.key != "luni" }
        var unicode = PSDWriter()
        let utf16 = name.utf16
        unicode.u32(UInt32(utf16.count))
        for unit in utf16 { unicode.u16(unit) }
        blocks.append(AdditionalBlock(
            signature: Data("8BIM".utf8), key: "luni", lengthSize: 4, data: unicode.value
        ))
        for block in blocks {
            extra.data(block.signature)
            extra.data(Data(block.key.utf8.prefix(4)))
            extra.length(block.data.count, size: block.lengthSize)
            extra.data(block.data)
            extra.pad(toMultipleOf: 2)
        }

        var writer = PSDWriter()
        writer.data(rectangle)
        writer.u16(UInt16(channels.count))
        for channel in channels {
            writer.i16(channel.id)
            writer.length(channel.data.count, size: version == 2 ? 8 : 4)
        }
        writer.data(blendSignature)
        writer.data(blendKey)
        writer.u8(opacity)
        writer.u8(clipping)
        writer.u8(flags)
        writer.u8(filler)
        writer.lengthPrefixed32(extra.value)
        return writer.value
    }
}

private struct PSDReader {
    let data: Data
    var offset = 0
    var remaining: Int { data.count - offset }

    mutating func bytes(_ count: Int) throws -> Data {
        guard count >= 0, offset <= data.count - count else { throw PSDDocumentError.truncated }
        defer { offset += count }
        return data.subdata(in: offset..<(offset + count))
    }
    mutating func skip(_ count: Int) throws { _ = try bytes(count) }
    mutating func u8() throws -> UInt8 { try bytes(1)[0] }
    mutating func u16() throws -> UInt16 { try unsigned(2) }
    mutating func i16() throws -> Int16 { Int16(bitPattern: try u16()) }
    mutating func u32() throws -> UInt32 { try unsigned(4) }
    mutating func u64() throws -> UInt64 { try unsigned(8) }
    mutating func ascii(_ count: Int) throws -> String { String(decoding: try bytes(count), as: UTF8.self) }
    mutating func length(size: Int) throws -> Int {
        let value = size == 8 ? try u64() : UInt64(try u32())
        guard value <= UInt64(Int.max) else { throw PSDDocumentError.truncated }
        return Int(value)
    }
    mutating func lengthPrefixed32() throws -> Data { try lengthPrefixed(lengthSize: 4) }
    mutating func lengthPrefixed(lengthSize: Int) throws -> Data { try bytes(length(size: lengthSize)) }
    private mutating func unsigned<T: FixedWidthInteger>(_ count: Int) throws -> T {
        try bytes(count).reduce(0) { ($0 << 8) | T($1) }
    }
}

private struct PSDWriter {
    var value = Data()
    mutating func data(_ data: Data) { value.append(data) }
    mutating func u8(_ value: UInt8) { self.value.append(value) }
    mutating func u16(_ value: UInt16) { integer(value) }
    mutating func i16(_ value: Int16) { integer(UInt16(bitPattern: value)) }
    mutating func u32(_ value: UInt32) { integer(value) }
    mutating func length(_ value: Int, size: Int) {
        if size == 8 { integer(UInt64(value)) } else { integer(UInt32(value)) }
    }
    mutating func lengthPrefixed32(_ data: Data) { u32(UInt32(data.count)); self.data(data) }
    mutating func pad(toMultipleOf divisor: Int) {
        let count = (divisor - value.count % divisor) % divisor
        if count > 0 { value.append(Data(repeating: 0, count: count)) }
    }
    private mutating func integer<T: FixedWidthInteger>(_ number: T) {
        var bigEndian = number.bigEndian
        withUnsafeBytes(of: &bigEndian) { value.append(contentsOf: $0) }
    }
}

public extension PSDDocument {
    /// Replaces sibling objects with one pixel layer at the topmost object's position.
    /// `rgba` is the 8-bit canvas in straight alpha, rows from the top. Only the
    /// covered rectangle is stored, as PackBits rows in the PSD layer.
    mutating func replaceLayers(
        _ ids: [UUID], withPixels rgba: Data, name: String, isVisible: Bool,
        opacity: UInt8, blendKey: String, sourceIndex: Int
    ) throws -> (id: UUID, raster: PSDLayerRaster) {
        // Channel encoding follows the header; the layer decoder reads the same formats.
        guard depth == 8, colorMode == 3 || colorMode == 1,
              rgba.count == width * height * 4 else { throw CocoaError(.featureUnsupported) }
        let locations = ids.compactMap { location(of: $0) }
        guard locations.count == ids.count, let first = locations.min(by: { $0.index < $1.index }),
              locations.allSatisfy({ $0.parentID == first.parentID }) else {
            throw PSDDocumentError.invalidLayerStructure
        }
        let pixels = [UInt8](rgba)
        var minX = width, minY = height, maxX = -1, maxY = -1
        for y in 0..<height {
            for x in 0..<width where pixels[(y * width + x) * 4 + 3] != 0 {
                minX = min(minX, x); maxX = max(maxX, x)
                minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        let bounds = maxX < 0 ? (left: 0, top: 0, width: 0, height: 0)
            : (left: minX, top: minY, width: maxX - minX + 1, height: maxY - minY + 1)
        var cropped = [UInt8]()
        cropped.reserveCapacity(bounds.width * bounds.height * 4)
        for y in bounds.top..<(bounds.top + bounds.height) {
            let start = (y * width + bounds.left) * 4
            cropped.append(contentsOf: pixels[start..<(start + bounds.width * 4)])
        }
        var rectangle = PSDWriter()
        for value in [bounds.top, bounds.left, bounds.top + bounds.height, bounds.left + bounds.width] {
            rectangle.u32(UInt32(value))
        }
        let components: [(id: Int16, component: Int)] = [(-1, 3)]
            + (colorMode == 3 ? [(0, 0), (1, 1), (2, 2)] : [(0, 0)])
        let channels = components.map { channel -> LayerChannel in
            var data = PSDWriter()
            guard bounds.width > 0 else {
                data.u16(0)
                return LayerChannel(id: channel.id, declaredLength: 2, data: data.value)
            }
            let rows = (0..<bounds.height).map { y in
                Self.packBits((0..<bounds.width).map { cropped[(y * bounds.width + $0) * 4 + channel.component] })
            }
            data.u16(1)
            for row in rows {
                if storage.version == 2 { data.u32(UInt32(row.count)) } else { data.u16(UInt16(row.count)) }
            }
            for row in rows { data.data(Data(row)) }
            return LayerChannel(id: channel.id, declaredLength: data.value.count, data: data.value)
        }
        let id = UUID()
        var record = LayerRecord(id: id, rectangle: rectangle.value, channels: channels,
            blendSignature: Data("8BIM".utf8), blendKey: Data(blendKey.utf8), opacity: opacity,
            clipping: 0, flags: 0, filler: 0, maskData: Data(), blendingRanges: Data(),
            name: name, additionalBlocks: [], dividerType: 0)
        record.isVisible = isVisible
        storage.records[id] = record
        let node = PSDLayerNode(id: id, name: name, isVisible: isVisible, kind: .pixel, sourceIndex: sourceIndex)
        if let parentID = first.parentID {
            updateNode(id: parentID) { $0.children.insert(node, at: first.index) }
        } else {
            layers.insert(node, at: first.index)
        }
        deleteLayers(Set(ids))
        return (id, PSDLayerRaster(sourceIndex: sourceIndex, left: bounds.left, top: bounds.top,
            width: bounds.width, height: bounds.height, opacity: opacity, blendModeKey: blendKey,
            rgba: Data(cropped)))
    }

    private static func packBits(_ row: [UInt8]) -> [UInt8] {
        var output: [UInt8] = []
        var index = 0
        while index < row.count {
            var run = 1
            while index + run < row.count, run < 128, row[index + run] == row[index] { run += 1 }
            if run > 1 {
                output.append(UInt8(bitPattern: Int8(1 - run)))
                output.append(row[index])
                index += run
                continue
            }
            let start = index
            while index < row.count, index - start < 128,
                  !(index + 1 < row.count && row[index] == row[index + 1]) {
                index += 1
            }
            output.append(UInt8(index - start - 1))
            output.append(contentsOf: row[start..<index])
        }
        return output
    }

    static func normalizeVisibility(in nodes: inout [PSDLayerNode], preferred: Set<UUID> = []) {
        var indices: [Int] = []
        for index in nodes.indices {
            let mode = TachieControlName.parse(nodes[index].name, isFolder: nodes[index].kind == .folder).displayMode
            if mode == .exclusive {
                indices.append(index)
            } else if mode == .forced {
                nodes[index].isVisible = true
            }
        }
        if !indices.isEmpty {
            let selected = indices.first(where: { preferred.contains(nodes[$0].id) }) ?? indices.first(where: { nodes[$0].isVisible }) ?? indices[0]
            for index in indices { nodes[index].isVisible = index == selected }
        }
        for index in nodes.indices {
            normalizeVisibility(in: &nodes[index].children, preferred: preferred)
        }
    }

}
