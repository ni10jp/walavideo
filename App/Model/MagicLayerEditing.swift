import AppKit
import AVFoundation
import Foundation
import SwiftUI
import WalavideoCore
import WalavideoUI

enum MagicInitialRead {
    case pending, reading, needsRescan
}

struct MagicFolderConfiguration: Equatable {
    struct Voice: Equatable {
        var id: UUID
        var name: String
        var identifier: String?
    }
    var spaceID: UUID
    var layerID: UUID
    var folderName: String
    var bookmark: Data
    var sort: MagicLayer.Sort
    var voices: [Voice]
}

typealias MagicFolderEntry = (url: URL, file: MagicLayer.File, kind: MediaKind?)

extension EditorModel {
    var magicFolderConfigurations: [MagicFolderConfiguration] {
        project.spaces.flatMap { space in
            var voices: [UUID: [MagicFolderConfiguration.Voice]] = [:]
            for (index, layer) in space.timeline.layers.enumerated() {
                guard let voice = layer.voice else { continue }
                voices[voice.parentID, default: []].append(
                    .init(id: layer.id, name: layer.displayName(number: index + 1), identifier: voice.filenameIdentifier))
            }
            return space.timeline.layers.enumerated().compactMap { index, layer in
                layer.magic.map { magic in
                    MagicFolderConfiguration(spaceID: space.id, layerID: layer.id, folderName: layer.displayName(number: index + 1), bookmark: magic.folderBookmark,
                        sort: magic.sort, voices: voices[layer.id] ?? [])
                }
            }
        }
    }

    func configureMagicFolders(previous: [MagicFolderConfiguration], current configurations: [MagicFolderConfiguration]) {
        let previousByID = Dictionary(uniqueKeysWithValues: previous.map { ($0.layerID, $0) })
        let ids = Set(configurations.map(\.layerID))
        magicInitialReads = magicInitialReads.filter { ids.contains($0.key) }
        for id in Array(magicObservers.keys) where !ids.contains(id) {
            magicReloads.removeValue(forKey: id)?.cancel()
            magicObservers.removeValue(forKey: id)
        }
        for configuration in configurations {
            if let observer = magicObservers[configuration.layerID],
               let previous = previousByID[configuration.layerID], previous.bookmark == configuration.bookmark,
               previous.folderName == configuration.folderName {
                if previous != configuration {
                    do {
                        if try applyUnrecorded(mutations: [WalavideoAPI.refreshMagicLayout(
                            in: configuration.spaceID, layerID: configuration.layerID, folderName: observer.url.lastPathComponent
                        )]) {
                            invalidatePreview(); ensureTimelineClock()
                            scheduleVoiceLayerFill()
                        }
                    } catch {
                        presentError(error)
                    }
                }
                continue
            }
            do {
                var stale = false
                let url = try URL(resolvingBookmarkData: configuration.bookmark, options: .withSecurityScope,
                                  relativeTo: nil, bookmarkDataIsStale: &stale)
                if magicObservers[configuration.layerID]?.url != url {
                    let id = configuration.layerID
                    magicObservers[id] = try MagicFolderObserver(url: url) { [weak self] in
                        Task { @MainActor in self?.scheduleMagicReload(id) }
                    }
                }
                scheduleMagicReload(configuration.layerID)
            } catch {
                magicInitialReads.removeValue(forKey: configuration.layerID)
                presentError(error)
            }
        }
    }

    func scheduleMagicReload(_ id: UUID) {
        let isInitial: Bool
        switch magicInitialReads[id] {
        case .pending:
            isInitial = true
            magicInitialReads[id] = .reading
        case .reading, .needsRescan:
            // Keep one progress request while a change invalidates the current scan.
            magicInitialReads[id] = .needsRescan
            return
        case nil:
            isInitial = false
        }
        magicReloads[id]?.cancel()
        magicReloads[id] = Task { [weak self] in
            guard let self else { return }
            defer { if isInitial { magicInitialReads.removeValue(forKey: id) } }
            do {
                let failures = try await (isInitial ? readNewMagicLayer(id) : reloadMagicLayer(id))
                presentUnreadableFiles(failures)
            } catch is CancellationError {} catch { presentError(error) }
        }
    }

    private func readNewMagicLayer(_ id: UUID) async throws -> [URL] {
        let folder = try magicFolderURL(id)
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        var entries: [MagicFolderEntry]
        repeat {
            try Task.checkCancellation()
            magicInitialReads[id] = .reading
            entries = try await readMagicFolder(folder)
        } while entries.isEmpty && magicInitialReads[id] == .needsRescan
        guard let first = entries.first else { return [] }
        let kind = first.kind.map { FileLoadingProgress.Kind.media($0, url: first.url) } ?? .text
        let listing = (folder: folder, entries: entries)
        return try await fileLoading.read(url: first.url, kind: kind) {
            var firstListing: (folder: URL, entries: [MagicFolderEntry])? = listing
            var failures: [URL]
            repeat {
                try Task.checkCancellation()
                self.magicInitialReads[id] = .reading
                failures = try await self.reloadMagicLayer(id, firstListing: firstListing)
                firstListing = nil
            } while self.magicInitialReads[id] == .needsRescan
            return failures
        }
    }

    private func reloadMagicLayer(_ id: UUID, firstListing: (folder: URL, entries: [MagicFolderEntry])? = nil) async throws -> [URL] {
        // A file may still be being written, so unreadable files are read again before reporting them.
        for attempt in 0..<4 {
            try Task.checkCancellation()
            if magicFileOperation { try await Task.sleep(for: .milliseconds(350)); continue }
            do {
                let failures = try await refreshMagicLayer(id, listing: attempt == 0 ? firstListing : nil,
                    publishesPartialResults: FileReadProgress.current == nil || attempt == 3)
                if failures.isEmpty || attempt == 3 { return failures }
            } catch is CancellationError { throw CancellationError() }
            catch { if attempt == 3 { throw error } }
            try await Task.sleep(for: .milliseconds(350 * (attempt + 1)))
        }
        return []
    }

    func magicFolderURL(_ id: UUID) throws -> URL {
        guard let bookmark = project.spaces.flatMap({ $0.timeline.layers }).first(where: { $0.id == id })?.magic?.folderBookmark
        else { throw CocoaError(.fileReadNoSuchFile) }
        var stale = false
        return try URL(resolvingBookmarkData: bookmark, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &stale)
    }

    @discardableResult
    func addMagicLayer(name: String, bookmark: Data, color: OKLCHColor, in spaceID: UUID,
                       onFailure: ((Error) -> Void)? = nil) -> UUID? {
        let layer = Layer(name: name, magic: MagicLayer(folderBookmark: bookmark, color: color))
        magicInitialReads[layer.id] = .pending
        guard edit(mutations: [WalavideoAPI.insertLayer(layer, in: spaceID)], onFailure: onFailure) else {
            magicInitialReads[layer.id] = nil
            return nil
        }
        return layer.id
    }

    func assignMagicFolder(_ id: UUID, name: String, bookmark: Data, in spaceID: UUID,
                           onFailure: ((Error) -> Void)? = nil) -> Bool {
        updateLayer(id, in: spaceID, changes: [.assignMagicFolder(name: name, bookmark: bookmark)],
                    onFailure: onFailure)
    }

    @discardableResult
    func addVoiceLayer(parentID: UUID, name: String, color: OKLCHColor, in spaceID: UUID,
                       onFailure: ((Error) -> Void)? = nil) -> UUID? {
        let layer = Layer(name: name, voice: VoiceLayer(parentID: parentID, color: color))
        let change = WalavideoAPI.insertVoiceLayer(layer, parentID: parentID, in: spaceID)
        return edit(mutations: [change], onFailure: onFailure) ? layer.id : nil
    }

    /// Adds the voice layers the folders' files call for. The color of each is supplied by
    /// `WalavideoRequiredValues`; a failure is shown and the files stay on the magic layer.
    func scheduleVoiceLayerFill() {
        guard voiceLayerFill == nil else { voiceLayerFillIsStale = true; return }
        voiceLayerFill = Task { [weak self] in
            while let self {
                self.voiceLayerFillIsStale = false
                do {
                    try await self.addMissingVoiceLayers()
                } catch is CancellationError {
                    break
                } catch {
                    self.presentError(error)
                    break
                }
                if !self.voiceLayerFillIsStale { break }
            }
            self?.voiceLayerFill = nil
        }
    }

    private func addMissingVoiceLayers() async throws {
        for space in project.spaces {
            for parent in space.timeline.layers where parent.magic != nil {
                for name in space.timeline.missingVoiceIdentifiers(parent.id) {
                    try Task.checkCancellation()
                    let used = (WalavideoAPI.space(space.id).value(in: project)?.timeline.layers ?? [])
                        .compactMap { $0.voice?.parentID == parent.id ? $0.voice?.color : nil } + [parent.magic?.color].compactMap { $0 }
                    let color = try await WalavideoRequiredValues.color(forVoiceLayerNamed: name, usedColors: used, in: self)
                    addVoiceLayer(parentID: parent.id, name: name, color: color, in: space.id)
                }
            }
        }
    }

    /// Removes voice layers whose objects and folder files remain covered by another voice layer
    /// (or none).
    @discardableResult
    func removeVoiceLayers(_ ids: Set<UUID>) -> Bool { removeVoiceLayers(ids, in: editingSpaceID) }

    @discardableResult
    func removeVoiceLayers(_ ids: Set<UUID>, in spaceID: UUID, onFailure: ((Error) -> Void)? = nil) -> Bool {
        edit(mutations: [WalavideoAPI.removeVoiceLayers(ids, in: spaceID)], actionName: WStrings.delete,
             onFailure: onFailure)
    }

    @discardableResult
    func moveVoiceLayers(parentID: UUID, from: IndexSet, to: Int, in spaceID: UUID,
                         onFailure: ((Error) -> Void)? = nil) -> Bool {
        edit(mutations: [WalavideoAPI.moveVoiceLayers(parentID: parentID, from: from, to: to, in: spaceID)],
             actionName: WStrings.moveObjects, onFailure: onFailure)
    }

    @concurrent
    private func readMagicFolder(_ url: URL) async throws -> [MagicFolderEntry] {
        try Task.checkCancellation()
        return try folderFiles(url)
    }

    nonisolated func folderFiles(_ url: URL) throws -> [MagicFolderEntry] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .addedToDirectoryDateKey, .contentModificationDateKey, .creationDateKey, .fileSizeKey]
        return try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(keys)).compactMap { url in
            try Task.checkCancellation()
            let values = try url.resourceValues(forKeys: keys)
            guard values.isRegularFile == true else { return nil }
            let isText = ["txt", "srt", "itt"].contains(url.pathExtension.lowercased())
            let kind = isText ? nil : Self.mediaKind(for: url)
            guard isText || kind != nil else { return nil }
            return (url, MagicLayer.File(name: url.lastPathComponent, added: values.addedToDirectoryDate,
                modified: values.contentModificationDate, created: values.creationDate, size: values.fileSize), kind)
        }
    }

    @concurrent
    private static func textFileSource(at url: URL) async throws -> (String, Data) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let body = try await SubtitleFileReader.subtitle(at: url)
        try Task.checkCancellation()
        let bookmark = try url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                            includingResourceValuesForKeys: nil, relativeTo: nil)
        return (body, bookmark)
    }

    func fileObject(at url: URL, reusing original: Object? = nil, showsProgress: Bool = false) async throws -> Object {
        if ["txt", "srt", "itt"].contains(url.pathExtension.lowercased()) {
            let (body, bookmark) = try await Self.textFileSource(at: url)
            var object = original ?? Object(kind: .text, name: url.lastPathComponent,
                                       durationFrame: project.settings.defaultObjectDurationFrames, text: .init(content: body))
            object.updateTextContent(body)
            object.text?.sourceFileBookmark = bookmark
            object.text?.isTimedSubtitle = SubtitleFileReader.isTimed(url)
            if object.text?.isTimedSubtitle == true, let end = SubtitleText.cues(body).last?.range.upperBound, end.isFinite {
                object.durationFrame = max(1, Int(ceil(end * project.settings.frameRate)))
            }
            return object
        }
        guard let entry = try prepareMediaImport(url: url) else { throw CocoaError(.fileReadUnsupportedScheme) }
        let url = entry.url
        let duration: Double?
        if entry.kind == .audio || entry.kind == .video {
            if showsProgress {
                duration = try await fileLoading.read(url: url, kind: .media(entry.kind, url: url)) {
                    await Self.resolvedMediaDurationSeconds(url: url)
                }
            } else { duration = await Self.resolvedMediaDurationSeconds(url: url) }
        } else { duration = nil }
        // A decoder may see an unfinished file. Treat that read as a failure and retry the scan.
        if (entry.kind == .audio || entry.kind == .video) && duration == nil { throw CocoaError(.fileReadCorruptFile) }
        let fresh = preparedMediaObject(entry, sourceDurationSeconds: duration)
        scheduleWaveformLoad(for: entry.media, url: url, showsProgress: showsProgress)
        var object = original ?? fresh
        object.media = entry.media
        if original != nil, let duration {
            mediaDurations[entry.media.token] = duration
            if let frames = naturalDurationFrame(for: object, sourceDurationSeconds: duration) { object.setDurationFrame(frames) }
        }
        return object
    }

    /// Returns the files that could not be read; everything else is placed.
    @discardableResult
    func refreshMagicLayer(_ id: UUID, listing: (folder: URL, entries: [MagicFolderEntry])? = nil,
                           publishesPartialResults: Bool = true) async throws -> [URL] {
        guard let space = project.spaces.first(where: { $0.timeline.layers.contains { $0.id == id } }),
              let originalParent = space.timeline.layers.firstIndex(where: { $0.id == id }),
              let originalMagic = space.timeline.layers[originalParent].magic else { return [] }
        let folder = try magicFolderURL(id)
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        let present: [MagicFolderEntry]
        if let listing, listing.folder == folder { present = listing.entries }
        else { present = try await readMagicFolder(folder) }
        let excluded = Set(originalMagic.excludedNames)
        let entries = present.filter { !excluded.contains($0.file.name) }
        let mediaStems = Set(entries.lazy.filter { $0.kind != nil }.map { ($0.file.name as NSString).deletingPathExtension })
        let subtitles = Dictionary(grouping: entries.filter { ["txt","srt","itt"].contains($0.url.pathExtension.lowercased()) },
                                   by: { ($0.file.name as NSString).deletingPathExtension })
        let files = entries.filter { !(["txt","srt","itt"].contains($0.url.pathExtension.lowercased())
            && mediaStems.contains(($0.file.name as NSString).deletingPathExtension)) }
        var records: [MagicLayer.File] = []
        var failures: [URL] = []
        let piecesByName = Dictionary(grouping: originalMagic.files, by: \.name)
        let originalObjects = Dictionary(uniqueKeysWithValues: space.timeline.layers.lazy
            .filter { $0.magicParentID == id }.flatMap(\.objects).map { ($0.id, $0) })
        var updated: [UUID: Object] = [:]
        let sourceUnchanged = files.map { entry in
            piecesByName[entry.file.name]?.first.map {
                $0.modified == entry.file.modified && $0.size == entry.file.size
            } ?? false
        }
        let reads = IndexSet(files.indices.filter { index in
            !sourceUnchanged[index] || !originalObjects.keys.contains(
                piecesByName[files[index].file.name]?.first?.objectID ?? files[index].file.objectID)
        })
        let progress = FileReadProgress.current
        progress?.completedUnitCount = 0
        progress?.totalUnitCount = Int64(reads.count) + 1
        @Sendable @MainActor func read(_ index: Int) async throws -> (Int, Result<Object, any Error>) {
            try Task.checkCancellation()
            let entry = files[index]
            let original = piecesByName[entry.file.name]?.first.flatMap { originalObjects[$0.objectID] }
            do {
                let object = try await fileObject(at: entry.url, reusing: original)
                try Task.checkCancellation()
                return (index, .success(object))
            } catch is CancellationError { throw CancellationError() }
            catch { return (index, .failure(error)) }
        }
        var imported = try await withThrowingTaskGroup(of: (Int, Result<Object, any Error>).self) { group in
            var results: [Int: Result<Object, any Error>] = [:]
            let parallelism = ProcessInfo.processInfo.activeProcessorCount
            for (offset, index) in reads.enumerated() {
                if offset >= parallelism, let (index, result) = try await group.next() {
                    results[index] = result
                    progress?.completedUnitCount += 1
                }
                try Task.checkCancellation()
                group.addTask { try await read(index) }
            }
            for try await (index, result) in group {
                results[index] = result
                progress?.completedUnitCount += 1
            }
            return results
        }
        for (index, (url, var file, kind)) in files.enumerated() {
            try Task.checkCancellation()
            // A file split inside Walavi has one entry for each piece, in order.
            let pieces = piecesByName[file.name] ?? []
            let old = pieces.first
            if let old { file.objectID = old.objectID }
            let sidecar = kind.flatMap { _ in
                subtitles[(file.name as NSString).deletingPathExtension]?.min {
                    $0.file.name.localizedStandardCompare($1.file.name) == .orderedAscending
                }
            }
            file.subtitleSignature = sidecar.map { "\($0.file.name):\(String(describing: $0.file.modified)):\(String(describing: $0.file.size))" }
            let unchanged = sourceUnchanged[index]
            let needsRead = reads.contains(index)
            if !needsRead, old?.subtitleSignature == file.subtitleSignature {
                for piece in pieces where originalObjects.keys.contains(piece.objectID) {
                    var record = file
                    record.objectID = piece.objectID
                    records.append(record)
                }
                continue
            }
            do {
                let original = old.flatMap { originalObjects[$0.objectID] }
                guard var object = try (needsRead ? imported.removeValue(forKey: index)?.get() : original) else {
                    preconditionFailure("A completed file read must provide its result")
                }
                if needsRead { file.objectID = object.id }
                if kind != nil {
                    if old == nil || old?.subtitleSignature != file.subtitleSignature {
                        if let sidecar {
                            object.mediaParams = object.mediaParams ?? MediaParams()
                            object.mediaParams?.subtitle = try await SubtitleFileReader.subtitle(at: sidecar.url)
                        } else { object.mediaParams?.subtitle = "" }
                    }
                }
                // A rewritten file keeps its pieces cut at the same seconds; only the last piece follows the new length.
                if !unchanged, pieces.count > 1, let original { object.durationFrame = original.durationFrame }
                records.append(file); updated[object.id] = object
                for (offset, piece) in pieces.dropFirst().enumerated() {
                    guard var pieceObject = originalObjects[piece.objectID] else { continue }
                    if old?.subtitleSignature != file.subtitleSignature {
                        pieceObject.mediaParams?.subtitle = object.mediaParams?.subtitle ?? ""
                    }
                    if !unchanged {
                        pieceObject.media = object.media
                        if let body = object.text?.content { pieceObject.updateTextContent(body) }
                        if offset == pieces.count - 2, let frames = naturalDurationFrame(for: pieceObject) {
                            pieceObject.setDurationFrame(frames)
                        }
                    }
                    var record = file
                    record.objectID = piece.objectID
                    records.append(record); updated[pieceObject.id] = pieceObject
                }
            } catch is CancellationError { throw CancellationError() } catch {
                // A file that cannot be read keeps what it showed before, and is reported.
                failures.append(url)
                for piece in pieces {
                    guard originalObjects.keys.contains(piece.objectID) else { continue }
                    records.append(piece)
                }
            }
        }
        imported.removeAll(keepingCapacity: false)
        try Task.checkCancellation()
        guard failures.isEmpty || publishesPartialResults else { return failures }
        guard let refresh = try await Self.makeMagicFolderRefresh(in: space, layerID: id,
            folderName: folder.lastPathComponent, files: records, updatedObjects: updated,
            presentNames: Set(present.map(\.file.name))) else { return failures }
        if refresh.hasChanges {
            let after = try await readMagicFolder(folder)
            let beforeByName = Dictionary(uniqueKeysWithValues: present.map { ($0.file.name, $0.file) })
            // Validate the read before publishing a changed column. An unchanged result publishes nothing.
            guard present.count == after.count, after.allSatisfy({ entry in
                guard let before = beforeByName[entry.file.name] else { return false }
                return before.modified == entry.file.modified && before.size == entry.file.size
            }) else { scheduleMagicReload(id); return [] }
        }
        try Task.checkCancellation()
        guard let index = project.spaces.firstIndex(where: { $0.id == space.id }),
              project.spaces[index].timeline.layers.contains(where: { $0.id == id && $0.magic != nil }) else { return [] }
        guard refresh.isCurrent(in: project) else { scheduleMagicReload(id); return [] }
        // The cancellable initial read publishes once the current folder scan is settled.
        guard progress == nil || magicInitialReads[id] != .needsRescan else { return [] }
        guard applyProjectEdit(try refresh.prepareEdit(in: project)) else { return failures }
        scheduleVoiceLayerFill()
        await voiceLayerFill?.value
        selectedObjectIDs.removeAll { project.findObject($0) == nil }
        invalidatePreview(); ensureTimelineClock()
        return failures
    }

    @concurrent
    private static func makeMagicFolderRefresh(in space: Space, layerID: UUID, folderName: String,
                                               files: [MagicLayer.File], updatedObjects: [UUID: Object],
                                               presentNames: Set<String>) async throws -> WalavideoAPI.MagicFolderRefresh? {
        try Task.checkCancellation()
        let refresh = WalavideoAPI.scanMagicFolder(in: space, layerID: layerID, folderName: folderName,
            files: files, updatedObjects: updatedObjects, presentNames: presentNames)
        try Task.checkCancellation()
        return refresh
    }
}
