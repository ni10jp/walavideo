import Foundation

/// One folder is one shared column, distributed across its ordinary and voice layer rows.
public struct MagicLayer: Codable, Sendable, Equatable {
    public var folderBookmark: Data
    /// The one color of every object on this layer. Whoever adds the layer supplies it.
    public var color: OKLCHColor
    public var sort: Sort = .name
    public var files: [File] = []
    /// Each position's gap is added to the default gap of the row its object is on, so a larger
    /// default still lets one gap go down to nothing (or below, to overlap).
    public var gaps: [Int] = []
    public var defaultGap = 0
    public var precedence: [Precedence] = []
    /// Files moved out to ordinary rows. They stay in the folder but no longer belong to the column.
    public var excludedNames: [String] = []

    public init(folderBookmark: Data, color: OKLCHColor) { self.folderBookmark = folderBookmark; self.color = color }

    public enum Sort: String, Codable, Sendable, CaseIterable {
        case name, added, modified, created
    }

    public struct File: Codable, Sendable, Equatable {
        public var name: String
        public var objectID: UUID
        public var added: Date?
        public var modified: Date?
        public var created: Date?
        public var size: Int?
        public var subtitleSignature: String?
        public init(name: String, objectID: UUID = UUID(), added: Date? = nil,
                    modified: Date? = nil, created: Date? = nil, size: Int? = nil) {
            self.name = name; self.objectID = objectID; self.added = added
            self.modified = modified; self.created = created; self.size = size
        }
    }

    public struct Precedence: Codable, Sendable, Equatable {
        public var before: UUID
        public var after: UUID
        public init(before: UUID, after: UUID) { self.before = before; self.after = after }
    }

    public var orderedFiles: [File] {
        orderedFiles(existingOrder: nil)
    }

    public mutating func insertPiece(_ file: File, at index: Int, gap: Int) {
        files.insert(file, at: index)
        let position = orderedFiles.prefix { $0.objectID != file.objectID }.count
        gaps.insert(gap, at: min(position, gaps.count))
    }

    public mutating func removeFiles(for ids: Set<UUID>) {
        guard files.contains(where: { ids.contains($0.objectID) }) else { return }
        let order = orderedFiles
        var removed = IndexSet()
        // Splitting inserts an internal gap. Keep the file's leading gap when its first
        // piece is removed. Whole files keep the column's positional gap rule.
        for positions in Dictionary(grouping: order.indices, by: { order[$0].name }).values {
            guard positions.count > 1, let first = positions.first,
                  let survivor = positions.first(where: { !ids.contains(order[$0].objectID) }) else { continue }
            if first != survivor, gaps.indices.contains(survivor) { gaps[survivor] = gaps[first] }
            for position in positions where ids.contains(order[position].objectID) && gaps.indices.contains(position) {
                removed.insert(position)
            }
        }
        for position in removed.reversed() { gaps.remove(at: position) }
        files.removeAll { ids.contains($0.objectID) }
    }

    fileprivate func orderedFiles(existingOrder: [UUID]?) -> [File] {
        var input: [(offset: Int, element: File)]
        if let existingOrder, !existingOrder.isEmpty {
            let positions = Dictionary(uniqueKeysWithValues: files.enumerated().lazy.map { ($1.objectID, $0) })
            var seen: Set<Int> = []
            seen.reserveCapacity(min(files.count, existingOrder.count))
            var ordered: [(offset: Int, element: File)] = []
            ordered.reserveCapacity(files.count)
            for id in existingOrder {
                if let index = positions[id], seen.insert(index).inserted { ordered.append((index, files[index])) }
            }
            ordered.append(contentsOf: files.enumerated().filter { !seen.contains($0.offset) })
            input = ordered
        } else { input = Array(files.enumerated()) }
        // Row order only seeds the sort; the stored offsets still decide every tie.
        // The pieces of one file share its name and dates; their order in `files` decides.
        input.sort { lhs, rhs in
            let left = lhs.element, right = rhs.element
            func date(_ file: File) -> Date? {
                switch sort {
                case .name: return nil
                case .added: return file.added
                case .modified: return file.modified
                case .created: return file.created
                }
            }
            let a = date(left), b = date(right)
            if a != b {
                if let a, let b { return a < b }
                return a == nil
            }
            switch left.name.localizedStandardCompare(right.name) {
            case .orderedAscending: return true
            case .orderedDescending: return false
            case .orderedSame: return lhs.offset < rhs.offset
            }
        }
        let natural = input.map(\.element)
        guard sort != .name, !precedence.isEmpty else { return natural }
        let positions = Dictionary(uniqueKeysWithValues: natural.enumerated().map { ($1.objectID, $0) })
        var successors = Array(repeating: [Int](), count: natural.count)
        var predecessors = Array(repeating: 0, count: natural.count)
        for relation in precedence {
            guard let before = positions[relation.before], let after = positions[relation.after] else { continue }
            successors[before].append(after)
            predecessors[after] += 1
        }
        var available = IndexSet(natural.indices.filter { predecessors[$0] == 0 })
        var preferred = IndexSet(available.filter { !successors[$0].isEmpty })
        var ordered: [File] = []
        ordered.reserveCapacity(natural.count)
        while ordered.count < natural.count {
            // An explicitly moved predecessor is placed before the unmodified date-sorted objects.
            // B<A, C<B over DABC therefore produces CBDA.
            guard let next = preferred.first ?? available.first else { preconditionFailure("Magic layer precedence must be acyclic") }
            ordered.append(natural[next])
            available.remove(next)
            preferred.remove(next)
            for successor in successors[next] {
                predecessors[successor] -= 1
                if predecessors[successor] == 0 {
                    available.insert(successor)
                    if !successors[successor].isEmpty { preferred.insert(successor) }
                }
            }
        }
        return ordered
    }

    public mutating func place(_ id: UUID, before successor: UUID?) {
        precedence.removeAll { $0.before == id || $0.after == id }
        if let successor, successor != id {
            precedence.append(Precedence(before: id, after: successor))
        } else {
            for file in orderedFiles where file.objectID != id {
                precedence.append(Precedence(before: file.objectID, after: id))
            }
        }
    }
}

public struct VoiceLayer: Codable, Sendable, Equatable {
    public var parentID: UUID
    /// The one color of every object on this layer. Whoever adds the layer supplies it.
    public var color: OKLCHColor
    /// nil means use the voice layer's name.
    public var filenameIdentifier: String?
    public var defaultGap = 0
    public init(parentID: UUID, color: OKLCHColor, filenameIdentifier: String? = nil) {
        self.parentID = parentID; self.color = color; self.filenameIdentifier = filenameIdentifier
    }
}

public struct MagicFilename: Sendable, Equatable {
    public let number: Int
    private let originalNumber: String
    public let identifier: String
    public let remainder: String?
    public let fileExtension: String

    public init?(_ filename: String) {
        let components = autoreleasepool {
            let path = filename as NSString
            return (stem: (path.deletingPathExtension as NSString).lastPathComponent, fileExtension: path.pathExtension)
        }
        let parts = components.stem.split(separator: "-", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count >= 2, let number = Int(parts[0]), number >= 0, !parts[1].isEmpty,
              parts[0].allSatisfy({ $0 >= "0" && $0 <= "9" }) else { return nil }
        self.number = number; originalNumber = String(parts[0]); identifier = String(parts[1]); fileExtension = components.fileExtension
        remainder = parts.count == 3 ? String(parts[2]) : nil
    }

    public func filename(number: Int? = nil, identifier: String? = nil) -> String {
        let tail = remainder.map { "-\($0)" } ?? ""
        let ext = fileExtension.isEmpty ? "" : ".\(fileExtension)"
        return "\(number.map(String.init) ?? originalNumber)-\(identifier ?? self.identifier)\(tail)\(ext)"
    }
}

extension Timeline {
    /// A voice layer can be removed only when removing the requested set leaves no objects or
    /// folder files of that identifier without a voice layer.
    public func canRemoveVoiceLayers(_ ids: Set<UUID>) -> Bool {
        let targets = layers.filter { ids.contains($0.id) }
        guard !ids.isEmpty, targets.count == ids.count else { return false }
        for layer in targets {
            guard let voice = layer.voice else { return false }
            let identifier = voice.filenameIdentifier ?? layer.name
            let parent = findLayer(voice.parentID)
            let hasMatchingFiles = parent?.magic?.files.contains {
                MagicFilename($0.name)?.identifier == identifier
            } ?? false
            guard !layer.objects.isEmpty || hasMatchingFiles else { continue }
            let hasRemainingPeer = layers.contains {
                !ids.contains($0.id)
                    && $0.voice?.parentID == voice.parentID
                    && ($0.voice?.filenameIdentifier ?? $0.name) == identifier
            }
            if !hasRemainingPeer { return false }
        }
        return true
    }

    /// The identifiers of the folder's files that have no voice layer yet. Adding a voice layer needs a
    /// color that only the caller can supply, so the layout never adds one: those files stay on the magic layer.
    public func missingVoiceIdentifiers(_ parentID: UUID) -> [String] {
        guard let magic = findLayer(parentID)?.magic else { return [] }
        let identifiers = Set(magic.files.compactMap { MagicFilename($0.name)?.identifier })
        let registered = Set(layers.lazy.filter { $0.voice?.parentID == parentID }
            .map { $0.voice?.filenameIdentifier ?? $0.name })
        return identifiers.subtracting(registered).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// Reuse the stored objects while deriving their rows and times from the folder's column.
    public mutating func layoutMagicLayer(_ parentID: UUID, objects suppliedObjects: [UUID: Object]? = nil,
                                          startFrames: [UUID: Int] = [:]) {
        guard let parent = layers.firstIndex(where: { $0.id == parentID }), var magic = layers[parent].magic else { return }
        let objects = suppliedObjects ?? Dictionary(uniqueKeysWithValues: layers.lazy
            .filter { $0.magicParentID == parentID }.flatMap(\.objects).map { ($0.id, $0) })
        let existingOrder = Array(layers.lazy.filter { $0.magicParentID == parentID }.flatMap(\.objects).map(\.id))
        let files = magic.orderedFiles(existingOrder: existingOrder)
        let identifiers = Dictionary(uniqueKeysWithValues: Set(files.map(\.name)).compactMap { name in
            MagicFilename(name).map { (name, $0.identifier) }
        })
        magic.gaps = Array(magic.gaps.prefix(files.count))
        magic.gaps += Array(repeating: 0, count: max(0, files.count - magic.gaps.count))
        var voiceRows: [String: Int] = [:]
        for index in layers.indices where layers[index].voice?.parentID == parentID {
            let identifier = layers[index].voice?.filenameIdentifier ?? layers[index].name
            if voiceRows[identifier] == nil { voiceRows[identifier] = index }
        }
        for index in layers.indices where layers[index].magicParentID == parentID { layers[index].objects = [] }
        var end = 0
        for (position, file) in files.enumerated() {
            guard var object = objects[file.objectID] else { continue }
            let target = identifiers[file.name].flatMap { voiceRows[$0] } ?? parent
            // The head of the column is not a gap between objects, so the default gap is not added there.
            let defaultGap = position == 0 ? 0 : layers[target].voice?.defaultGap ?? magic.defaultGap
            if let start = startFrames[file.objectID] {
                magic.gaps[position] = start - end - defaultGap
            }
            object.startFrame = max(0, end + defaultGap + magic.gaps[position])
            // The layer owns the color of its objects, as it owns their start.
            object.color = layers[target].voice?.color ?? magic.color
            layers[target].objects.append(object)
            end = object.endFrame
        }
        layers[parent].magic = magic
    }
}

extension WalavideoAPI {
    public static func refreshMagicLayout(in spaceID: UUID, layerID: UUID, folderName: String) -> Mutation {
        Mutation { project in
            guard let index = project.spaces.firstIndex(where: { $0.id == spaceID }),
                  project.spaces[index].timeline.findLayer(layerID)?.magic != nil else { return false }
            var timeline = project.spaces[index].timeline
            timeline.updateLayer(layerID) { $0.name = folderName }
            timeline.layoutMagicLayer(layerID)
            project.spaces[index].timeline = timeline
            return true
        }
    }

    /// A completed scan can update its column only while the source timeline is current.
    public struct MagicFolderRefresh: Sendable {
        private let spaceID: UUID
        private let original: Timeline
        private let updated: Timeline

        fileprivate init(spaceID: UUID, original: Timeline, updated: Timeline) {
            self.spaceID = spaceID
            self.original = original
            self.updated = updated
        }

        public var hasChanges: Bool { updated != original }

        public func isCurrent(in project: Project) -> Bool {
            WalavideoAPI.space(spaceID).value(in: project)?.timeline == original
        }

        public func prepareEdit(in project: Project) throws -> Edit? {
            try WalavideoAPI.prepareEdit(project, mutations: [Mutation { candidate in
                guard hasChanges, let index = candidate.spaces.firstIndex(where: { $0.id == spaceID }),
                      candidate.spaces[index].timeline == original else { return false }
                candidate.spaces[index].timeline = updated
                return true
            }])
        }
    }

    public static func scanMagicFolder(in space: Space, layerID: UUID, folderName: String, files: [MagicLayer.File],
                                       updatedObjects: [UUID: Object], presentNames: Set<String>) -> MagicFolderRefresh? {
        var timeline = space.timeline
        guard let parent = timeline.layers.firstIndex(where: { $0.id == layerID }),
              var magic = timeline.layers[parent].magic else { return nil }
        let ids = Set(files.map(\.objectID))
        guard updatedObjects.allSatisfy({ ids.contains($0.key) && $0.key == $0.value.id }) else { return nil }
        var objects = Dictionary(uniqueKeysWithValues: timeline.layers.lazy
            .filter { $0.magicParentID == layerID }.flatMap(\.objects).map { ($0.id, $0) })
        let previousFiles = Dictionary(magic.files.map { ($0.objectID, $0) }, uniquingKeysWith: { first, _ in first })
        for file in files {
            guard let scanned = updatedObjects[file.objectID] else { continue }
            guard var object = objects[file.objectID] else {
                objects[file.objectID] = scanned
                continue
            }
            // Only values owned by the changed source file or its sidecar can update an existing object.
            let previous = previousFiles[file.objectID]
            if previous?.modified != file.modified || previous?.size != file.size {
                if object.kind == .text, let text = scanned.text {
                    object.updateTextContent(text.content)
                    object.text?.sourceFileBookmark = text.sourceFileBookmark
                    object.text?.isTimedSubtitle = text.isTimedSubtitle
                    if text.isTimedSubtitle { object.durationFrame = scanned.durationFrame }
                } else if object.media != nil, let media = scanned.media {
                    object.media = media
                    if (media.kind == .video || media.kind == .audio),
                       (object.kind == .video || object.kind == .audio || object.kind == .soundEffect),
                       object.durationFrame != scanned.durationFrame {
                        object.setDurationFrame(scanned.durationFrame)
                    }
                }
            }
            if object.media != nil, previous?.subtitleSignature != file.subtitleSignature,
               let subtitle = scanned.mediaParams?.subtitle {
                object.mediaParamsValue.subtitle = subtitle
            }
            objects[file.objectID] = object
        }
        timeline.layers[parent].name = folderName
        magic.files = files
        magic.excludedNames.removeAll { !presentNames.contains($0) }
        magic.precedence.removeAll { !ids.contains($0.before) || !ids.contains($0.after) }
        timeline.layers[parent].magic = magic
        timeline.layoutMagicLayer(layerID, objects: objects)
        return MagicFolderRefresh(spaceID: space.id, original: space.timeline, updated: timeline)
    }

    public static func removeMagicObjects(_ ids: Set<UUID>) -> Mutation {
        Mutation { project in
            guard !ids.isEmpty, ids.allSatisfy({ project.findObject($0) != nil }) else { return false }
            for index in project.spaces.indices {
                var timeline = project.spaces[index].timeline
                for row in timeline.layers.indices {
                    timeline.layers[row].objects.removeAll { ids.contains($0.id) }
                    timeline.layers[row].magic?.removeFiles(for: ids)
                }
                for parent in timeline.layers where parent.magic != nil {
                    timeline.layoutMagicLayer(parent.id)
                }
                project.spaces[index].timeline = timeline
            }
            return true
        }
    }
}
