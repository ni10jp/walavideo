import AppKit
import WalavideoCore

extension EditorModel {
    enum MagicDragError: Error { case changed }

    struct MagicDragConfirmation {
        let replacements: [URL]
        let apply: @MainActor () throws -> Void
    }

    func magicSourceURL(_ object: Object) throws -> URL? {
        for space in project.spaces {
            for layer in space.timeline.layers {
                if let file = layer.magic?.files.first(where: { $0.objectID == object.id }) {
                    return try magicFolderURL(layer.id).appendingPathComponent(file.name)
                }
            }
        }
        if let media = object.media { return resolvedURL(for: media) }
        if let bookmark = object.text?.sourceFileBookmark {
            var stale = false
            return try URL(resolvingBookmarkData: bookmark, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &stale)
        }
        return nil
    }

    func magicSidecars(_ url: URL) -> [URL] {
        guard !["txt","srt","itt"].contains(url.pathExtension.lowercased()) else { return [] }
        return ["txt","srt","itt"].map { url.deletingPathExtension().appendingPathExtension($0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    func deleteMagicSelection(_ ids: [UUID], onFailure: ((Error) -> Void)? = nil) -> Bool {
        let managed = project.spaces.flatMap { $0.timeline.layers }.contains { layer in
            layer.magic?.files.contains { ids.contains($0.objectID) } == true
        }
        guard managed else { return false }
        let before = magicUndoSnapshot()
        do {
            var urls: Set<URL> = []
            let deleted = Set(ids)
            for id in ids {
                guard let object = project.findObject(id),
                      let magic = project.spaces.flatMap({ $0.timeline.layers }).compactMap(\.magic)
                          .first(where: { $0.files.contains { $0.objectID == id } }),
                      let name = magic.files.first(where: { $0.objectID == id })?.name,
                      // A file goes to the Trash only with its last piece.
                      magic.files.filter({ $0.name == name }).allSatisfy({ deleted.contains($0.objectID) }),
                      let url = try magicSourceURL(object) else { continue }
                urls.formUnion([url] + magicSidecars(url))
            }
            guard let edit = try WalavideoAPI.prepareEdit(project, mutations: [WalavideoAPI.removeMagicObjects(deleted)]),
                  edit.hasChanges else { return true }
            let inverse = try MagicFileEdit.perform(urls.sorted { $0.path < $1.path }.map { .trash($0) })
            if !applyProjectEdit(edit) { try rollbackMagicFiles(inverse, after: MagicDragError.changed) }
            selectedObjectIDs.removeAll { ids.contains($0) }
            registerMagicUndo(before: before, actionName: WStrings.deleteObjects, fileEdits: inverse)
        } catch {
            if let onFailure { onFailure(error) } else { presentError(error) }
        }
        return true
    }

    /// Intercept only operations involving a folder column. File operations and project state undo together.
    func commitMagicDrag(_ resolution: TimelineObjectDragResolution, spaceID: UUID, actionName: String,
                         onConfirmation: ((MagicDragConfirmation) -> Void)? = nil,
                         onFailure: ((Error) -> Void)? = nil) -> Bool {
        guard let layers = WalavideoAPI.space(spaceID).value(in: project)?.timeline.layers else { return false }
        let managed = resolution.placements.contains { placement in
            layers.first(where: { $0.objects.contains { $0.id == placement.object.id } })?.magicParentID != nil
                || (layers.indices.contains(placement.layerIndex) && layers[placement.layerIndex].magicParentID != nil)
        }
        guard managed else { return false }
        do {
            let timings = resolution.placements.compactMap { placement in
                WalavideoAPI.object(placement.object.id, in: spaceID, project: project).map(placement.timing)
            }
            guard timings.count == resolution.placements.count,
                  let plan = try WalavideoAPI.planMagicDrag(timings, in: spaceID, project: project,
                    folderURL: magicFolderURL, sourceURL: magicSourceURL, sidecars: magicSidecars) else { return true }
            try commitMagicPlan(plan, actionName: actionName, onConfirmation: onConfirmation)
        } catch {
            if let onFailure { onFailure(error) } else { presentError(error) }
        }
        return true
    }

    func importIntoMagicLayer(_ objects: [Object], in spaceID: UUID, layerIndex: Int, from frame: Int,
                              onConfirmation: ((MagicDragConfirmation) -> Void)?, onFailure: ((Error) -> Void)?) {
        do {
            guard let plan = try WalavideoAPI.planMagicImport(objects, in: spaceID, layerIndex: layerIndex, from: frame,
                project: project, folderURL: magicFolderURL, sourceURL: magicSourceURL, sidecars: magicSidecars) else { return }
            try commitMagicPlan(plan, actionName: WStrings.moveObjects, onConfirmation: onConfirmation)
        } catch {
            if let onFailure { onFailure(error) } else { presentError(error) }
        }
    }

    private func commitMagicPlan(_ plan: WalavideoAPI.MagicDragPlan, actionName: String,
                                 onConfirmation: ((MagicDragConfirmation) -> Void)?) throws {
        if plan.replacements.isEmpty {
            try applyMagicDrag(plan, actionName: actionName)
            return
        }
        let confirmation = MagicDragConfirmation(replacements: plan.replacements) { [weak self] in
            guard let self, plan.isCurrent(in: project) else { throw MagicDragError.changed }
            try applyMagicDrag(plan, actionName: actionName)
        }
        if let onConfirmation {
            onConfirmation(confirmation)
        } else {
            Task { [weak self] in
                guard let self else { return }
                for url in plan.replacements {
                    guard await WalavideoFolderActions.approveMagicReplacement(url, model: self) else { return }
                }
                guard documentWindow != nil else { return }
                do { try confirmation.apply() }
                catch is MagicDragError { }
                catch { presentError(error) }
            }
        }
    }

    private func applyMagicDrag(_ plan: WalavideoAPI.MagicDragPlan, actionName: String) throws {
        let before = magicUndoSnapshot()
        magicFileOperation = true
        defer { magicFileOperation = false }
        let inverse = try MagicFileEdit.perform(plan.fileEdits)
        if !plan.fileEdits.isEmpty { clearMagicURLCache() }
        let objects: [Object]
        do {
            guard let change = try plan.prepareEdit(in: project, folderURL: magicFolderURL, files: { folder in
                Dictionary(uniqueKeysWithValues: try self.folderFiles(folder).map { ($0.file.name, $0.file) })
            }, sidecars: magicSidecars, bookmark: { url, media in
                let bookmark = try url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                                    includingResourceValuesForKeys: nil, relativeTo: nil)
                return (bookmark, media.flatMap(self.resolvedURL)?.standardizedFileURL != url.standardizedFileURL)
            }) else { throw MagicDragError.changed }
            if change.edit.hasChanges, !applyProjectEdit(change.edit) { throw MagicDragError.changed }
            objects = change.boundObjects
        } catch {
            defer { if !plan.fileEdits.isEmpty { clearMagicURLCache() } }
            try rollbackMagicFiles(inverse, after: error)
        }
        registerMagicUndo(before: before, actionName: actionName, fileEdits: inverse)
        hydrateMediaCaches(for: objects, showsProgress: false)
        for id in plan.updatedFilesForLayers { scheduleMagicReload(id) }
    }

    private func rollbackMagicFiles(_ inverse: [MagicFileEdit], after operationError: Error) throws -> Never {
        do { _ = try MagicFileEdit.perform(inverse) }
        catch {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSMultipleUnderlyingErrorsKey: [operationError, error]])
        }
        throw operationError
    }
}
