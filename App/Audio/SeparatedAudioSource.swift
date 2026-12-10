import AVFoundation
import WalavideoAudioSeparation
import WalavideoCore

/// The project bar includes input preparation and classification. Each
/// classification advances through its windows and channels.
struct AudioSourcePreparation: Sendable {
    enum Presentation: Sendable { case sheet, proposal, hidden }

    private struct Address: Hashable, Sendable {
        let effect: EffectAddress
        let sourceID: UUID
    }

    struct EffectAddress: Hashable, Sendable {
        let objectID: UUID
        let effectID: UUID
    }

    let presentation: Presentation
    let overall: Progress
    private let sources: [Address: Progress]
    private let inputs: [EffectAddress: Progress]
    var effectAddresses: Dictionary<EffectAddress, Progress>.Keys { inputs.keys }

    @MainActor
    init?(project: Project, presentation: Presentation) {
        self.presentation = presentation
        var visited: Set<UUID> = []
        var addresses: [Address] = []
        func visit(_ spaceID: UUID) {
            guard visited.insert(spaceID).inserted else { return }
            for layer in project.spaces[project.spaceIndex(spaceID)].timeline.layers
                where !layer.isHidden && layer.effectiveVolumePercent > 0 {
                for object in layer.objects where !object.isHidden && object.durationFrame > 0 {
                    if let target = object.spaceID { visit(target) }
                    else if object.media == nil || object.mediaParams?.isMuted == true { continue }
                    for effect in object.audioEffects where effect.isEnabled {
                        guard case let .sourceSeparation(settings) = effect.settings else { continue }
                        addresses += settings.sources.filter { $0.result == nil }.map {
                            Address(effect: EffectAddress(objectID: object.id, effectID: effect.id), sourceID: $0.id)
                        }
                    }
                }
            }
        }
        visit(project.rootSpaceID)
        guard !addresses.isEmpty else { return nil }
        // The last unit completes only when the replacement player object is ready.
        let effects = Set(addresses.map(\.effect))
        let progress = Progress(totalUnitCount: Int64(addresses.count + effects.count) + 1)
        overall = progress
        inputs = Dictionary(uniqueKeysWithValues: effects.map { address in
            let child = Progress(totalUnitCount: -1)
            progress.addChild(child, withPendingUnitCount: 1)
            return (address, child)
        })
        sources = Dictionary(uniqueKeysWithValues: addresses.map { address in
            let child = Progress(totalUnitCount: -1)
            progress.addChild(child, withPendingUnitCount: 1)
            return (address, child)
        })
    }

    func progress(objectID: UUID, effectID: UUID, sourceID: UUID) -> Progress? {
        sources[Address(effect: EffectAddress(objectID: objectID, effectID: effectID), sourceID: sourceID)]
    }

    func inputProgress(objectID: UUID, effectID: UUID) -> Progress? {
        inputs[EffectAddress(objectID: objectID, effectID: effectID)]
    }
}

/// An immutable PCM source, aligned to the effect's input interval.
struct SeparatedAudioReader: AudioPCMSource {
    let result: AudioSourceSeparationSettings.Result
    let objectStartFrame: Int64

    func read(frame: Int64, into buffer: AVAudioPCMBuffer, isolation: isolated (any Actor)?) async throws {
        guard let channels = buffer.floatChannelData else { throw CocoaError(.coderInvalidValue) }
        let length = Int(buffer.frameLength)
        let stride = MemoryLayout<Float>.size
        let sampleCount = result.channels[0].count / stride
        let (start, startOverflow) = objectStartFrame.addingReportingOverflow(result.startFrame)
        let (position, positionOverflow) = frame.subtractingReportingOverflow(start)
        guard !startOverflow, !positionOverflow else { throw CocoaError(.fileReadCorruptFile) }
        for channel in result.channels.indices {
            channels[channel].update(repeating: 0, count: length)
        }
        guard position > -Int64(length), position < Int64(sampleCount) else { return }
        let leading = Int(max(0, -position))
        let offset = Int(max(0, position))
        let count = min(length - leading, sampleCount - offset)
        for channel in result.channels.indices {
            let data = result.channels[channel]
            let start = data.startIndex + offset * stride
            let destination = UnsafeMutableRawBufferPointer(start: channels[channel] + leading, count: count * stride)
            _ = data.copyBytes(to: destination, from: start..<(start + count * stride))
        }
    }
}

/// Shares only the loaded model. The effect owns every completed result.
actor AudioSourceSeparationStore {
    static let shared = AudioSourceSeparationStore()
    private var modelTask: Task<AudioSepPipeline, Error>?

    private static let modelDirectory = URL.applicationSupportDirectory.appending(path: "walavideo/audio-source-models/audio-agi/audiosep")

    nonisolated(nonsending) func prepare(plan: AudioRenderPlan, frames: Range<Int64>, objectStartFrame: Int64,
        sources: [AudioSourceSeparationSettings.Source],
        processingErrors: [AudioProcessingStatus], inputProgress: Progress? = nil,
        progressForSource: @Sendable (UUID) -> Progress? = { _ in nil }
    ) async throws -> [AudioSourceSeparationSettings.Result] {
        let start = plan.sampleFrame
        let preroll = frames.lowerBound - start
        let reportWrittenFrames: (@MainActor @Sendable (Int64) -> Void)?
        if let inputProgress {
            // SwiftUI observes Progress via KVO, which delivers on the updating thread.
            await MainActor.run { inputProgress.totalUnitCount = frames.upperBound - start }
            reportWrittenFrames = { inputProgress.completedUnitCount = preroll + $0 }
        } else {
            reportWrittenFrames = nil
        }
        var lastReported: Int64 = 0
        while plan.sampleFrame < frames.lowerBound {
            try Task.checkCancellation()
            _ = try await plan.render()
            let completed = plan.sampleFrame - start
            if let inputProgress, completed - lastReported >= 12_000 {
                await MainActor.run { inputProgress.completedUnitCount = completed }
                lastReported = completed
            }
        }
        await reportWrittenFrames?(0)
        let input = try await RenderedAudioFile.make(plan: plan, frameCount: frames.upperBound - frames.lowerBound,
                                                     processingErrors: processingErrors, progress: reportWrittenFrames)
        return try await separate(input: input.url, layout: plan.layout, startFrame: frames.lowerBound - objectStartFrame,
                                  sources: sources, progressForSource: progressForSource)
    }

    private func pipeline() async throws -> AudioSepPipeline {
        let task: Task<AudioSepPipeline, Error>
        if let existing = modelTask { task = existing }
        else {
            task = Task { try await AudioSepPipeline(directory: Self.modelDirectory) }
            modelTask = task
        }
        do { return try await task.value }
        catch { modelTask = nil; throw error }
    }

    private func separate(input: URL, layout: SpatialAudioLayout, startFrame: Int64,
                          sources: [AudioSourceSeparationSettings.Source],
                          progressForSource: @Sendable (UUID) -> Progress?) async throws -> [AudioSourceSeparationSettings.Result] {
        let file = try AVAudioFile(forReading: input, commonFormat: .pcmFormatFloat32, interleaved: false)
        let pipeline = try await pipeline()
        let window = AudioSepPipeline.windowFrames, hop = AudioSepPipeline.hopFrames
        let channels = Int(file.processingFormat.channelCount)
        // The last full or partial window already contains the overlap to EOF.
        let length = file.length
        let windows = length > 0 ? 1 + (max(0, length - Int64(window)) + Int64(hop) - 1) / Int64(hop) : 0
        var results: [AudioSourceSeparationSettings.Result] = []
        for source in sources {
            try Task.checkCancellation()
            let progress = progressForSource(source.id)
            if let progress {
                await MainActor.run { progress.totalUnitCount = windows * Int64(channels) + 2 }
            }
            let prompt = try await AudioModelLanguage.englishPrompt(source.description)
            let condition = try await pipeline.condition(for: prompt)
            if let progress { await MainActor.run { progress.completedUnitCount += 1 } }
            let samples = try await separate(file: file, condition: condition, pipeline: pipeline, progress: progress)
            try Task.checkCancellation()
            results.append(try .init(layout: layout, startFrame: startFrame, channels: samples))
            if let progress { await MainActor.run { progress.completedUnitCount += 1 } }
        }
        return results
    }

    private func separate(file: AVAudioFile, condition: [Float], pipeline: AudioSepPipeline,
                          progress: Progress?) async throws -> [Data] {
        let window = AudioSepPipeline.windowFrames, hop = AudioSepPipeline.hopFrames
        let channels = Int(file.processingFormat.channelCount), length = file.length
        guard let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(window)),
              let inputs = input.floatChannelData else { throw CocoaError(.coderInvalidValue) }
        var samples = (0..<channels).map { _ in Data(capacity: Int(length) * MemoryLayout<Float>.size) }
        var position: Int64 = 0
        var tail = [[Float]](repeating: [], count: channels)
        while position < length {
            try Task.checkCancellation()
            file.framePosition = position
            try file.read(into: input, frameCount: AVAudioFrameCount(window))
            let count = Int(input.frameLength)
            guard count > 0 else { throw CocoaError(.fileReadCorruptFile) }
            let hasNext = position + Int64(window) < length
            let writeCount = hasNext ? hop : count
            var firstTarget: [Float] = []
            for channel in 0..<channels {
                var target: [Float]
                // Identical channels share the same result.
                if channel != 0, memcmp(inputs[0], inputs[channel], count * MemoryLayout<Float>.stride) == 0 {
                    target = firstTarget
                } else {
                    var audio = [Float](UnsafeBufferPointer(start: inputs[channel], count: count))
                    audio += [Float](repeating: 0, count: window - count)
                    target = try await pipeline.separate(audio, condition: condition)
                    if channel == 0 { firstTarget = target }
                }
                for index in tail[channel].indices {
                    let amount = Float(index + 1) / Float(tail[channel].count + 1)
                    target[index] = tail[channel][index] * (1 - amount) + target[index] * amount
                }
                tail[channel] = hasNext ? Array(target[hop..<count]) : []
                target.withUnsafeBufferPointer { values in
                    samples[channel].append(UnsafeBufferPointer(rebasing: values.prefix(writeCount)))
                }
                if let progress { await MainActor.run { progress.completedUnitCount += 1 } }
            }
            if !hasNext { break }
            position += Int64(hop)
        }
        return samples
    }
}
