import AppKit
import AVFoundation
import WalavideoAudioSeparation
import WalavideoCore

extension EditorModel {
    /// The same operation for Cockpit Mode and Walavi Insight. Results are
    /// editable proposals; only addAudioSources commits them to the live project.
    func proposeAudioSources(objectID: UUID, effectID: UUID) async throws -> [AudioSourceSeparationSettings.Source] {
        let policy = GenAIReadingPolicy.current()
        guard policy.reads(.audio) else { throw CocoaError(.featureUnsupported) }
        let snapshot = project
        var urls: [UUID: URL] = [:]
        for object in snapshot.allObjects {
            for media in object.mediaReferences { urls[media.token] = resolvedURL(for: media) }
        }
        let resolved = urls
        let sizes = mediaPixelSizes
        guard let audio = try await ExportCompositionBuilder.projectAudio(project: snapshot, output: .stereo,
            mediaURL: { resolved[$0.token] }, readingAllowed: { policy.allows(.audio, object: $0, in: snapshot) },
            inputTo: .init(objectID: objectID, effectID: effectID),
            mediaPixelSize: { sizes[$0.token] }) else { return [] }
        guard audio.allowsAIReading else { throw CocoaError(.featureUnsupported) }
        guard let object = snapshot.findObject(objectID) else { throw CocoaError(.coderInvalidValue) }
        let rate = snapshot.settings.frameRate
        let start = Int64((Double(max(0, object.startFrame)) * 48_000 / rate).rounded(.up))
        let end = min(audio.frameCount, Int64((Double(object.endFrame) * 48_000 / rate).rounded(.up)))
        let plan = try audio.plan(at: start)
        while plan.sampleFrame < start { _ = try await plan.render() }
        let file = try await RenderedAudioFile.make(plan: plan, frameCount: end - start, processingErrors: audio.processingErrors)
        return try await AudioSourceClassifier.proposals(in: file.url).map { .init(description: $0) }
    }

    @discardableResult
    func addAudioSources(objectID: UUID, effectID: UUID, sources: [AudioSourceSeparationSettings.Source],
                         onFailure: ((Error) -> Void)? = nil) throws -> [UUID] {
        let target = WalavideoAPI.audioSourceSeparation(objectID: objectID, effectID: effectID)
        guard let settings = target.value(in: project), sources.allSatisfy({ !$0.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
              Set(settings.sources.map(\.id) + sources.map(\.id)).count == settings.sources.count + sources.count else {
            throw CocoaError(.coderInvalidValue)
        }
        guard edit([target], onFailure: onFailure, { $0.sources.append(contentsOf: sources) }) else { return [] }
        return sources.map(\.id)
    }

    @discardableResult
    func removeAudioSources(objectID: UUID, effectID: UUID, sourceIDs: Set<UUID>,
                            onFailure: ((Error) -> Void)? = nil) -> Bool {
        edit([WalavideoAPI.audioSourceSeparation(objectID: objectID, effectID: effectID)], onFailure: onFailure) {
            $0.sources.removeAll { sourceIDs.contains($0.id) }
        }
    }

    func storeAudioSeparations(_ separations: [WalavideoAPI.CompletedAudioSeparation]) {
        guard !separations.isEmpty else { return }
        do {
            guard try applyAudioSeparationResults(separations) else { return }
        } catch {
            presentError(error)
            return
        }
        // Completion can follow an autosave of the edit that started the work.
        // Mark the document changed without adding a second undo step.
        if let window = documentWindow {
            NSDocumentController.shared.document(for: window)?.updateChangeCount(.changeDone)
        }
    }
}

extension Project {
    /// An edit made during separation may have captured a snapshot before completion.
    /// Undo keeps the result if the same classification still exists in that snapshot.
    mutating func retainAudioSeparations(from current: Project) {
        for object in allObjects {
            for effect in object.audioEffects {
                guard case let .sourceSeparation(settings) = effect.settings,
                      settings.sources.contains(where: { $0.result == nil }) else { continue }
                let target = WalavideoAPI.audioSourceSeparation(
                    objectID: object.id, effectID: effect.id)
                guard let latest = target.value(in: current) else { continue }
                target.update(in: &self) { restored in
                    for index in restored.sources.indices where restored.sources[index].result == nil {
                        let source = restored.sources[index]
                        restored.sources[index].result = latest.sources.first {
                            $0.id == source.id && $0.description == source.description
                        }?.result
                    }
                }
            }
        }
    }
}
