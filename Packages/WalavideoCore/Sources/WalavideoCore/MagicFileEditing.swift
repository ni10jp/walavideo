import Foundation

public enum MagicFileEdit {
    case move(URL, URL)
    case copy(URL, URL)
    case removeCopy(URL, source: URL)
    case trash(URL)
    case restoreTrash(URL, URL)
}

extension WalavideoAPI {
    /// A folder operation prepared from one timeline. Its pending changes stay in Core until
    /// the caller has performed the file operations and supplied the resulting file metadata.
    public struct MagicDragPlan {
        private let spaceID: UUID
        private let original: Timeline
        private let timeline: Timeline
        private let affected: Set<UUID>
        private let startFrames: [UUID: Int]

        public let fileEdits: [MagicFileEdit]
        public let replacements: [URL]
        public let updatedFilesForLayers: Set<UUID>

        fileprivate init(spaceID: UUID, original: Timeline, timeline: Timeline, affected: Set<UUID>,
                         startFrames: [UUID: Int], fileEdits: [MagicFileEdit], replacements: [URL]) {
            self.spaceID = spaceID
            self.original = original
            self.timeline = timeline
            self.affected = affected
            self.startFrames = startFrames
            self.fileEdits = fileEdits
            self.replacements = replacements
            updatedFilesForLayers = affected.filter { id in
                !fileEdits.isEmpty || timeline.findLayer(id)?.magic?.files != original.findLayer(id)?.magic?.files
            }
        }

        public func isCurrent(in project: Project) -> Bool {
            WalavideoAPI.space(spaceID).value(in: project)?.timeline == original
        }

        public func prepareEdit(in project: Project, folderURL: (UUID) throws -> URL,
                                files: (URL) throws -> [String: MagicLayer.File],
                                sidecars: (URL) -> [URL],
                                bookmark: (URL, MediaRef?) throws -> (data: Data, moved: Bool))
            throws -> (edit: Edit, boundObjects: [Object])? {
            guard isCurrent(in: project), let space = project.spaces.firstIndex(where: { $0.id == spaceID }) else { return nil }
            var updated = timeline
            var objects: [Object] = []
            for id in affected {
                if updatedFilesForLayers.contains(id) {
                    objects += try WalavideoAPI.adoptMagicFileChanges(id, in: &updated, folderURL: folderURL,
                        files: files, sidecars: sidecars, bookmark: bookmark)
                }
                updated.layoutMagicLayer(id, startFrames: startFrames)
            }
            guard let edit = try WalavideoAPI.prepareEdit(project, mutations: [Mutation { candidate in
                candidate.spaces[space].timeline = updated
                return true
            }]) else { return nil }
            return (edit, objects)
        }
    }

    public static func planMagicDrag(_ timings: [TimelineObjectTiming], in spaceID: UUID, project: Project,
                                     folderURL: (UUID) throws -> URL, sourceURL: (Object) throws -> URL?,
                                     sidecars: (URL) -> [URL]) throws -> MagicDragPlan? {
        guard let timeline = space(spaceID).value(in: project)?.timeline,
              validObjectTimings(timings, in: timeline) else { return nil }
        let placements = timings.compactMap { timing in
            timeline.find(timing.id).map { source in
                MagicPlacement(timing: timing, object: timing.applying(to: source), source: source)
            }
        }
        return try planMagicPlacement(placements, in: spaceID, timeline: timeline,
            folderURL: folderURL, sourceURL: sourceURL, sidecars: sidecars)
    }

    public static func planMagicImport(_ objects: [Object], in spaceID: UUID, layerIndex: Int, from frame: Int,
                                       project: Project, folderURL: (UUID) throws -> URL, sourceURL: (Object) throws -> URL?,
                                       sidecars: (URL) -> [URL]) throws -> MagicDragPlan? {
        guard let timeline = space(spaceID).value(in: project)?.timeline,
              timeline.layers.indices.contains(layerIndex), timeline.layers[layerIndex].magicParentID != nil,
              frame >= 0, sequentialDuration(of: objects, from: frame) != nil,
              Set(objects.map(\.id)).count == objects.count,
              objects.allSatisfy({ project.findObject($0.id) == nil }) else { return nil }
        var cursor = frame
        let placements = objects.map { source in
            let timing = TimelineObjectTiming(id: source.id, layerIndex: layerIndex, startFrame: cursor)
            let object = timing.applying(to: source)
            cursor = object.endFrame
            return MagicPlacement(timing: timing, object: object, source: source)
        }
        return try planMagicPlacement(placements, in: spaceID, timeline: timeline,
            folderURL: folderURL, sourceURL: sourceURL, sidecars: sidecars)
    }

    private struct MagicPlacement {
        let timing: TimelineObjectTiming
        let object: Object
        let source: Object
        var layerIndex: Int { timing.layerIndex }
    }

    private static func planMagicPlacement(_ placements: [MagicPlacement], in spaceID: UUID, timeline original: Timeline,
                                           folderURL: (UUID) throws -> URL, sourceURL: (Object) throws -> URL?,
                                           sidecars: (URL) -> [URL]) throws -> MagicDragPlan? {
        let layers = original.layers
        var changed = original
        let ordinary = placements.filter {
            $0.layerIndex >= 0 && (!layers.indices.contains($0.layerIndex) || layers[$0.layerIndex].magicParentID == nil)
        }
        changed.place(ordinary.map { $0.timing })
        let movingIDs = Set(placements.map { $0.object.id })
        var startFrames: [UUID: Int] = [:]
        var edits: [MagicFileEdit] = []
        var affected: Set<UUID> = []
        var replacements: [URL] = []
        for placement in placements {
            // Moving out to an ordinary row keeps the file in the folder and takes it out of the column.
            if changed.layers.indices.contains(placement.layerIndex), changed.layers[placement.layerIndex].magicParentID == nil {
                guard let oldParent = layers.first(where: { $0.objects.contains { $0.id == placement.object.id } })?.magicParentID
                else { continue }
                guard let parent = changed.layers.firstIndex(where: { $0.id == oldParent }),
                      let file = changed.layers[parent].magic?.files.first(where: { $0.objectID == placement.object.id })
                else { return nil }
                let url = try folderURL(oldParent).appendingPathComponent(file.name)
                changed.layers[parent].magic?.removeFiles(for: [placement.object.id])
                // Other pieces of the file keep it in the column; the last piece takes the file out.
                if changed.layers[parent].magic?.files.contains(where: { $0.name == file.name }) == false {
                    changed.layers[parent].magic?.excludedNames += [file.name] + sidecars(url).map(\.lastPathComponent)
                }
                affected.insert(oldParent)
                continue
            }
            guard layers.indices.contains(placement.layerIndex),
                  let parentID = layers[placement.layerIndex].magicParentID,
                  let parent = changed.layers.firstIndex(where: { $0.id == parentID }),
                  let sourceURL = try sourceURL(placement.source)
            else { return nil }
            let source = placement.source
            let folder = try folderURL(parentID)
            let oldParent = layers.first { $0.objects.contains { $0.id == source.id } }?.magicParentID
            let target = layers[placement.layerIndex]
            if let oldParent { affected.insert(oldParent) }
            affected.insert(parentID)
            var filename = sourceURL.lastPathComponent
            if let voice = target.voice {
                let identifier = voice.filenameIdentifier ?? target.name
                if let parsed = MagicFilename(filename) { filename = parsed.filename(identifier: identifier) }
                else {
                    let entries = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey])
                    let numbers = try entries.filter { try $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true }.compactMap {
                        Int($0.deletingPathExtension().lastPathComponent.prefix { $0 >= "0" && $0 <= "9" })
                    }
                    let number = (numbers.max() ?? 0) + 1
                    filename = "\(number)-\(identifier)-\(filename)"
                }
            }
            let destination = folder.appendingPathComponent(filename)
            let transfersFile = sourceURL.standardizedFileURL != destination.standardizedFileURL
            if transfersFile {
                // Renaming or moving a shared file would take it away from its remaining pieces.
                if let oldParent, layers.first(where: { $0.id == oldParent })?.magic?.files.contains(where: {
                    $0.name == sourceURL.lastPathComponent && $0.objectID != source.id
                }) == true { return nil }
                for url in [sourceURL] + sidecars(sourceURL) {
                    let to = url == sourceURL ? destination : destination.deletingPathExtension().appendingPathExtension(url.pathExtension)
                    if FileManager.default.fileExists(atPath: to.path) {
                        if !replacements.contains(to) { replacements.append(to) }
                        edits.append(.trash(to))
                    }
                    edits.append(oldParent == nil ? .copy(url, to) : .move(url, to))
                }
            }
            if oldParent == parentID, filename == sourceURL.lastPathComponent {
                // A timeline edit changes this piece only. Its record owns its order
                // among pieces of the same file, including after a folder refresh.
                changed.update(source.id) { $0 = placement.object }
            } else {
                for row in changed.layers.indices {
                    changed.layers[row].objects.removeAll { $0.id == source.id }
                    let isParent = changed.layers[row].id == parentID
                    changed.layers[row].magic?.files.removeAll {
                        $0.objectID == source.id || (isParent && transfersFile && $0.name == filename)
                    }
                }
                changed.layers[parent].objects.append(placement.object)
                if !transfersFile, var magic = changed.layers[parent].magic,
                   var piece = magic.files.first(where: { $0.name == filename }) {
                    piece.objectID = source.id
                    let next = magic.files.firstIndex {
                        $0.name == filename && (changed.find($0.objectID)?.startFrame ?? 0) > placement.object.startFrame
                    }
                    magic.insertPiece(piece, at: next ?? magic.files.endIndex, gap: 0)
                    changed.layers[parent].magic = magic
                    startFrames[source.id] = placement.object.startFrame
                    continue
                }
                changed.layers[parent].magic?.files.append(MagicLayer.File(name: filename, objectID: source.id))
            }
            let stem = (filename as NSString).deletingPathExtension
            changed.layers[parent].magic?.excludedNames.removeAll { ($0 as NSString).deletingPathExtension == stem }
            guard var magic = changed.layers[parent].magic else { return nil }
            let order = magic.orderedFiles
            let oldOrder = layers.first(where: { $0.id == parentID })?.magic?.orderedFiles ?? []
            let others = order.filter { $0.objectID != source.id }
            let successor = others.first { file in
                guard let object = changed.find(file.objectID) else { return false }
                return object.startFrame + object.durationFrame / 2 > placement.object.startFrame
            }?.objectID
            var requested = others
            requested.insert(MagicLayer.File(name: filename, objectID: source.id), at: successor.flatMap { next in others.firstIndex { $0.objectID == next } } ?? others.count)
            let collides = target.objects.contains { other in
                !movingIDs.contains(other.id) && other.startFrame < placement.object.endFrame && other.endFrame > placement.object.startFrame
            }
            let isResize = source.durationFrame != placement.object.durationFrame
            if !isResize && (oldParent != parentID || collides), requested.map(\.objectID) != oldOrder.map(\.objectID) {
                if magic.sort == .name {
                    // Stage all names before renumbering, including their subtitle sidecars.
                    var renames: [(URL, URL)] = []
                    // Only files in the notation carry a number; the others keep their own names and order.
                    // Pieces of one file share its name and number.
                    var counted: Set<String> = []
                    let numbered = requested.filter { MagicFilename($0.name) != nil && counted.insert($0.name).inserted }
                    for (position, file) in numbered.enumerated() {
                        guard let parsed = MagicFilename(file.name) else { continue }
                        let renamed = parsed.filename(number: position + 1)
                        if renamed != file.name {
                            let from = folder.appendingPathComponent(file.name), to = folder.appendingPathComponent(renamed)
                            renames.append((from,to))
                            if !["txt","srt","itt"].contains(from.pathExtension.lowercased()) {
                                for ext in ["txt","srt","itt"] {
                                    let sidecar = from.deletingPathExtension().appendingPathExtension(ext)
                                    let planned = edits.contains { edit in
                                        switch edit { case let .move(_, destination), let .copy(_, destination): return destination == sidecar
                                        default: return false }
                                    }
                                    if planned || FileManager.default.fileExists(atPath: sidecar.path) {
                                        renames.append((sidecar,to.deletingPathExtension().appendingPathExtension(ext)))
                                    }
                                }
                            }
                            let pieces = Set(requested.filter { $0.name == file.name }.map(\.objectID))
                            for index in magic.files.indices where pieces.contains(magic.files[index].objectID) { magic.files[index].name = renamed }
                        }
                    }
                    // Moves/copies above establish the input names; stage those same paths once.
                    var staged: [(URL,URL)] = []
                    var seen: Set<URL> = []
                    for (from,to) in renames where seen.insert(from).inserted {
                        let temp = folder.appendingPathComponent(".walavideo-\(UUID().uuidString)")
                        edits.append(.move(from,temp)); staged.append((temp,to))
                    }
                    edits += staged.map { .move($0.0,$0.1) }
                } else { magic.place(source.id, before: successor) }
            } else if oldParent == parentID {
                startFrames[source.id] = placement.object.startFrame
            }
            changed.layers[parent].magic = magic
        }
        return MagicDragPlan(spaceID: spaceID, original: original, timeline: changed, affected: affected,
                             startFrames: startFrames, fileEdits: edits, replacements: replacements)
    }

    /// Bind copied/renamed files without treating the operation as an external content update.
    private static func adoptMagicFileChanges(_ id: UUID, in timeline: inout Timeline,
                                              folderURL: (UUID) throws -> URL,
                                              files: (URL) throws -> [String: MagicLayer.File],
                                              sidecars: (URL) -> [URL],
                                              bookmark: (URL, MediaRef?) throws -> (data: Data, moved: Bool)) throws -> [Object] {
        guard let parent = timeline.layers.firstIndex(where: { $0.id == id }),
              var magic = timeline.layers[parent].magic else { return [] }
        let folder = try folderURL(id)
        let snapshots = try files(folder)
        var objects: [Object] = []
        for index in magic.files.indices {
            let file = magic.files[index]
            guard var snapshot = snapshots[file.name] else { throw CocoaError(.fileReadNoSuchFile) }
            snapshot.objectID = file.objectID
            let url = folder.appendingPathComponent(file.name)
            if let sidecar = sidecars(url).sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }).first,
               let metadata = snapshots[sidecar.lastPathComponent] {
                snapshot.subtitleSignature = "\(metadata.name):\(String(describing: metadata.modified)):\(String(describing: metadata.size))"
            }
            magic.files[index] = snapshot
            guard let row = timeline.layers.firstIndex(where: { $0.objects.contains { $0.id == file.objectID } }),
                  let objectIndex = timeline.layers[row].objects.firstIndex(where: { $0.id == file.objectID }) else { continue }
            var object = timeline.layers[row].objects[objectIndex]
            let binding = try bookmark(url, object.media)
            if var media = object.media {
                if binding.moved { media.token = UUID() }
                media.bookmark = binding.data
                if object.name == media.displayName { object.name = file.name }
                media.displayName = file.name
                object.media = media
            } else { object.text?.sourceFileBookmark = binding.data }
            timeline.layers[row].objects[objectIndex] = object
            objects.append(object)
        }
        timeline.layers[parent].magic = magic
        return objects
    }

}
