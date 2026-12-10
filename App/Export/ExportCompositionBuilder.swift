import AVFoundation
import Accelerate
import AudioToolbox
import CoreMedia
import Foundation
import WalavideoCore

/// 音声だけの合成を組み立てる。
/// 映像は `ProjectFrameRenderer` から Writer Receiver へ直接渡し、プレビューと同じ値評価を使う。
enum ExportCompositionBuilder {
    /// Prepared outside the audio callback so scalar animation evaluation allocates no collections.
    struct AudioEffectInput: Equatable, Sendable {
        struct Control: Equatable, Sendable {
            /// The value as the graph evaluation of the object's space gives it: its keyframes or its link.
            let signal: PreparedGraphValue
            let objectStartFrame: Double
            let frameRate: Double

            func value(at frame: Double) -> Double { signal.number(at: (frame + objectStartFrame) / frameRate) }
        }
        /// One enabled effect in list order. Its controls follow the order of its numeric fields.
        struct Effect: Equatable, Sendable {
            let id: UUID
            let settings: AudioEffectSettings
            let controls: [Control]
        }
        let effects: [Effect]
        /// The leaf's own speed effects, read only for the pitch the track's algorithm keeps but they change.
        let speed: SpeedCurve?
        let outputStartFrame: Double
        let localStartFrame: Double
        let localEndFrame: Double
        let timeScale: Double

        /// `evaluator` evaluates the graph of the space holding `object`.
        init(object: Object, evaluator: SpaceGraphEvaluator, outputStartFrame: Double, localStartFrame: Double,
             localEndFrame: Double, timeScale: Double, correctsChangingPitch: Bool = false,
             beforeEffect: UUID? = nil) {
            self.outputStartFrame = outputStartFrame
            self.localStartFrame = localStartFrame
            self.localEndFrame = localEndFrame
            self.timeScale = timeScale
            effects = object.audioEffects.prefix { $0.id != beforeEffect }.filter(\.isEnabled).map { effect in
                var controls: [Control] = []
                var settings = effect.settings
                settings.updateNumericValues(effectID: effect.id) { key, _ in
                    guard let signal = evaluator.preparedValue(of: GraphPort(owner: object.id, key: key)) else {
                        preconditionFailure("An audio effect's numeric field is present in the graph.")
                    }
                    controls.append(Control(signal: signal, objectStartFrame: Double(object.startFrame),
                                            frameRate: evaluator.project.settings.frameRate))
                }
                if case var .sourceSeparation(separation) = settings {
                    // Display units are not an input to audio evaluation.
                    separation.unit = .percentage
                    settings = .sourceSeparation(separation)
                }
                return Effect(id: effect.id, settings: settings, controls: controls)
            }
            speed = correctsChangingPitch ? evaluator.speedCurve(of: object) : nil
        }

        func localFrame(atOutputFrame frame: Double) -> Double {
            min(localEndFrame, max(localStartFrame, localStartFrame + (frame - outputStartFrame) / timeScale))
        }

        /// The pitch ratio of the speed effects that let pitch follow speed, 1 when not corrected here.
        func changingPitch(atOutputFrame frame: Double) -> Double {
            speed?.factors(atLocalFrame: localFrame(atOutputFrame: frame)).changingPitch ?? 1
        }

        /// The pitch ratio range, sampled at local frames and at the end of the input.
        func changingPitchRange() -> ClosedRange<Double> {
            guard let speed else { return 1...1 }
            let endValue = speed.factors(atLocalFrame: localEndFrame).changingPitch
            if speed.isConstant { return endValue...endValue }
            var lower = Double.infinity
            var upper = -Double.infinity
            for frame in stride(from: localStartFrame, through: localEndFrame, by: 1) {
                let value = speed.factors(atLocalFrame: frame).changingPitch
                lower = min(lower, value)
                upper = max(upper, value)
            }
            return min(lower, endValue)...max(upper, endValue)
        }

        func value(of effect: Int, control: Int, atOutputFrame frame: Double) -> Double {
            effects[effect].controls[control].value(at: localFrame(atOutputFrame: frame))
        }

        /// The largest `measure` of the controls' values over this input, at a quarter of a timeline frame.
        func maximum(of effect: Int, controls: [Int], _ measure: ([Double]) -> Double) -> Double {
            let inputs = controls.map { effects[effect].controls[$0] }
            func measured(at frame: Double) -> Double { measure(inputs.map { $0.value(at: frame) }) }
            if inputs.allSatisfy({ $0.signal.isConstant }) { return measured(at: localStartFrame) }
            return stride(from: localStartFrame, through: localEndFrame, by: 0.25)
                .reduce(measured(at: localEndFrame)) { max($0, measured(at: $1)) }
        }

        /// The largest value over this input, at a quarter of a timeline frame.
        func maximum(of effect: Int, control: Int) -> Double {
            let input = effects[effect].controls[control]
            if input.signal.isConstant { return input.value(at: localStartFrame) }
            return stride(from: localStartFrame, through: localEndFrame, by: 0.25)
                .reduce(input.value(at: localEndFrame)) { max($0, input.value(at: $1)) }
        }
    }

    /// The actual audio inputs, shared by composition building and preview invalidation.
    struct AudioClip: Equatable {
        let object: Object
        let startFrame: Double
        let endFrame: Double
        let localStartFrame: Double
        let localEndFrame: Double
        let volume: Double
        let effectInputs: [AudioEffectInput]
        let pitchCorrection: Double
        let path: SpaceMediaPath
        /// The leaf's speed from the graph evaluation of its space; maps its local time to source time.
        let speed: SpeedCurve

        // Equality must read the same animation inputs as the audio builder.
        private var audioAnimation: ObjectAnimationTimeline? {
            guard let timeline = object.animationTimeline else { return nil }
            var audioKeys = Set(object.speedEffects.map { EffectAnimationKey.speed($0.id) })
            for effect in object.audioEffects {
                var settings = effect.settings
                settings.updateNumericValues(effectID: effect.id) { key, _ in audioKeys.insert(key) }
            }
            let properties = timeline.properties.filter { audioKeys.contains($0.key) }
            guard !properties.isEmpty else { return nil }
            return ObjectAnimationTimeline(keyframes: timeline.keyframes, properties: properties)
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.startFrame == rhs.startFrame && lhs.endFrame == rhs.endFrame &&
            lhs.localStartFrame == rhs.localStartFrame && lhs.localEndFrame == rhs.localEndFrame &&
            lhs.volume == rhs.volume && lhs.effectInputs == rhs.effectInputs &&
            lhs.pitchCorrection == rhs.pitchCorrection &&
            lhs.path == rhs.path && lhs.speed == rhs.speed &&
            lhs.object.durationFrame == rhs.object.durationFrame &&
            lhs.object.media == rhs.object.media &&
            lhs.object.mediaParams?.sourceOffsetSeconds == rhs.object.mediaParams?.sourceOffsetSeconds &&
            lhs.object.mediaParams?.tailMode == rhs.object.mediaParams?.tailMode &&
            lhs.object.mediaParams?.isMuted == rhs.object.mediaParams?.isMuted &&
            lhs.audioAnimation == rhs.audioAnimation &&
            lhs.object.speedEffects == rhs.object.speedEffects
        }
    }

    /// Pitch follows speed only when every enabled speed effect requests it.
    /// Mixed choices use explicit pitch correction after Spectral.
    static func usesVarispeed(_ object: Object) -> Bool {
        let enabled = object.speedEffects.filter(\.isEnabled)
        return !enabled.isEmpty && enabled.allSatisfy { !$0.preservesPitch }
    }

    static func audioClips(in project: Project, mediaPixelSize: @escaping (MediaRef) -> CGSize? = { _ in nil },
                           shouldInclude: (Object) -> Bool) -> [AudioClip] {
        var result: [AudioClip] = []
        let fps = project.settings.frameRate
        func visit(_ id: UUID, from a: Double, to b: Double,
                   outputStart: Double, outputEnd: Double, volume: Double, effects: [AudioEffectInput],
                   preservingRate: Double, changingRate: Double, path: [UUID]) {
            guard b > a else { return }
            let timeline = project.spaces[project.spaceIndex(id)].timeline
            let evaluator = AppObjectPlacementResolver.graphEvaluator(project: project, spaceID: id, time: 0,
                mediaPixelSize: mediaPixelSize)
            let outputRate = (outputEnd - outputStart) / (b - a)
            for layer in timeline.layers where !layer.isHidden && layer.effectiveVolumePercent > 0 {
                for object in layer.objects where !object.isHidden && shouldInclude(object) {
                    let lower = max(a, Double(object.startFrame))
                    let upper = min(b, Double(object.endFrame))
                    guard upper > lower else { continue }
                    let start = outputStart + (lower - a) * outputRate
                    let gain = volume * layer.effectiveVolumePercent / 100
                    let localLower = lower - Double(object.startFrame)
                    let localUpper = upper - Double(object.startFrame)
                    if let target = object.spaceID {
                        let duration = Double(project.spaces[project.spaceIndex(target)].timeline.durationFrame)
                        guard duration > 0 else { continue }
                        let speed = evaluator.speedCurve(of: object)
                        let step = speed.isConstant ? localUpper - localLower : 1
                        var local = localLower
                        while local < localUpper {
                            var limit = min(localUpper, local + step)
                            let unwrapped = object.spaceSourcePosition(localFrame: local, frameRate: fps, speed: speed)
                            let sourceEnd = object.spaceSourcePosition(localFrame: limit, frameRate: fps, speed: speed)
                            guard sourceEnd > unwrapped else { local = limit; continue }
                            let loop = object.spacePlayback?.tailMode == .loop
                            if !loop && unwrapped >= duration { break }
                            let sourceStart = loop ? unwrapped.truncatingRemainder(dividingBy: duration) : unwrapped
                            let span = min(sourceEnd - unwrapped, duration - sourceStart)
                            limit = local + (limit - local) * span / (sourceEnd - unwrapped)
                            let destStart = start + (local - localLower) * outputRate
                            let destEnd = start + (limit - localLower) * outputRate
                            let rate = span / (limit - local)
                            // The reference's own pitch choices split its rate.
                            let changing = speed.factors(atLocalFrame: (local + limit) / 2).changingPitch
                            let nextPreservingRate = preservingRate * rate / changing
                            let nextChangingRate = changingRate * changing
                            visit(target, from: sourceStart, to: sourceStart + span,
                                  outputStart: destStart, outputEnd: destEnd, volume: gain,
                                  effects: [AudioEffectInput(object: object, evaluator: evaluator, outputStartFrame: destStart,
                                      localStartFrame: local, localEndFrame: limit, timeScale: outputRate)] + effects,
                                  preservingRate: nextPreservingRate, changingRate: nextChangingRate,
                                  path: path + [object.id])
                            local = limit
                        }
                    } else if object.kind == .audio || object.kind == .soundEffect || object.kind == .video {
                        // With Spectral, the object's own pitch-following speed is corrected over time like volume.
                        let varispeed = usesVarispeed(object)
                        result.append(AudioClip(object: object, startFrame: start,
                            endFrame: start + (localUpper - localLower) * outputRate,
                            localStartFrame: localLower, localEndFrame: localUpper,
                            volume: gain, effectInputs: [AudioEffectInput(object: object, evaluator: evaluator, outputStartFrame: start,
                                localStartFrame: localLower, localEndFrame: localUpper, timeScale: outputRate,
                                correctsChangingPitch: !varispeed)] + effects,
                            pitchCorrection: varispeed ? 1 / preservingRate : changingRate,
                            path: SpaceMediaPath(path + [object.id]), speed: evaluator.speedCurve(of: object)))
                    }
                }
            }
        }
        let duration = Double(project.timeline.durationFrame)
        visit(project.rootSpaceID, from: 0, to: duration, outputStart: 0, outputEnd: duration,
              volume: 100, effects: [], preservingRate: 1, changingRate: 1, path: [])
        return result
    }

    final class Result {
        let composition: AVMutableComposition
        let audioMix: AVAudioMix?
        let processingErrors: [AudioProcessingStatus]
        /// Native compositions refer to URLs without owning their temporary files.
        private let resources: [RenderedAudioFile]

        init(composition: AVMutableComposition, audioMix: AVAudioMix,
             processingErrors: [AudioProcessingStatus], resources: [RenderedAudioFile]) {
            self.composition = composition
            self.audioMix = audioMix
            self.processingErrors = processingErrors
            self.resources = resources
        }
    }

    /// One leaf's native source-time and pitch mapping. Ordered effects and
    /// layer gain belong to the common PCM tree, never to a second audio mix.
    static func sourceAudio(project: Project, clip: AudioClip, url: URL, durationFrame: Int,
        renderer: AudioRateRenderer = AudioRateRenderer(), retaining resource: RenderedAudioFile? = nil) async throws -> Result? {
        let fps = max(1, project.settings.frameRate)
        let duration = CMTime(seconds: Double(max(1, durationFrame)) / fps, preferredTimescale: 60_000)
        let composition = AVMutableComposition()
        var resources = resource.map { [$0] } ?? []
        guard let track = try await insertAudio(clip: clip, into: composition, project: project,
            compositionDuration: duration, url: url, renderer: renderer, resources: &resources) else { return nil }
        let parameters = AVMutableAudioMixInputParameters(track: track)
        // Pitch-following edits are already resampled at their full rate below.
        // Keep their joins transparent: Spectral crossfades even unity-rate edits.
        parameters.audioTimePitchAlgorithm = usesVarispeed(clip.object) ? .varispeed : .spectral
        var errors: [AudioProcessingStatus] = []
        if let status = try applyPitchCorrection(clip: clip, fps: fps, parameters: parameters) {
            errors.append(status)
        }
        let mix = AVMutableAudioMix()
        mix.inputParameters = [parameters]
        return Result(composition: composition, audioMix: mix, processingErrors: errors, resources: resources)
    }

    /// The project's audio as a reusable recipe. Every `plan(at:)` builds fresh
    /// readers and processors; only immutable responses are shared between plans.
    struct ProjectAudio {
        /// The work's length in 48 kHz frames; the output is never extended for reverb.
        let frameCount: Int64
        /// Frames that must be processed before a position for the result to equal
        /// continuous rendering: response lengths and delays along the longest path.
        let prerollFrames: Int64
        let processingErrors: [AudioProcessingStatus]
        let allowsAIReading: Bool
        let separations: [WalavideoAPI.CompletedAudioSeparation]
        fileprivate let make: (Int64) throws -> AudioRenderPlan.Operation

        /// A plan whose block boundary falls on `frame`, started early enough to
        /// rebuild every stage's history. Before frame 0 the input is silence.
        func plan(at frame: Int64, blockSize: Int = 256) throws -> AudioRenderPlan {
            guard blockSize > 0 else { throw CocoaError(.coderInvalidValue) }
            let block = Int64(blockSize)
            let blocks = (min(prerollFrames, max(0, frame)) + block - 1) / block
            let start = frame - blocks * block
            return try AudioRenderPlan(make(start), blockSize: blockSize, startFrame: start)
        }

        /// One continuous 48 kHz render, split at the exact sample boundaries of the video frames.
        nonisolated(nonsending) func volumes(in frames: Range<Int>, frameRate: Double) async throws -> [Double] {
            func boundary(_ frame: Int) -> Int64 { Int64((Double(frame) * 48_000 / frameRate).rounded(.up)) }
            guard !frames.isEmpty else { return [] }
            let first = boundary(frames.lowerBound)
            var levels = Array(repeating: 0.0, count: frames.count)
            guard first < frameCount else { return levels }
            let plan = try plan(at: first)
            let channels = Int(plan.format.channelCount)
            var videoFrame = frames.lowerBound
            let end = min(frameCount, boundary(frames.upperBound))
            while plan.sampleFrame < end {
                try Task.checkCancellation()
                let start = plan.sampleFrame
                let pcm = try await plan.render()
                for status in processingErrors { try status.check() }
                guard start >= first else { continue }
                guard let data = pcm.floatChannelData else { throw CocoaError(.coderInvalidValue) }
                let limit = min(end, start + Int64(pcm.frameLength))
                var cursor = start
                while cursor < limit {
                    let next = boundary(videoFrame + 1)
                    let stop = min(limit, next)
                    let length = Int(stop - cursor)
                    for channel in 0..<channels {
                        let samples = UnsafeBufferPointer(start: data[channel] + Int(cursor - start), count: length)
                        levels[videoFrame - frames.lowerBound] += vDSP.sumOfSquares(vDSP.floatToDouble(samples))
                    }
                    cursor = stop
                    if cursor == next { videoFrame += 1 }
                }
            }
            for frame in frames {
                let samples = boundary(frame + 1) - boundary(frame)
                if samples > 0 {
                    let i = frame - frames.lowerBound
                    levels[i] = 100 * sqrt(levels[i] / (Double(samples) * Double(channels)))
                }
            }
            return levels
        }
    }

    struct EffectInputTarget {
        let objectID: UUID
        let effectID: UUID
    }

    /// Keep native source-time/pitch mapping, but run every object's ordered
    /// effect list on actual PCM: an object's list on its own audio, a reference's
    /// list once on its children's mix. Paths distinguish two uses of one space.
    /// `output` is the delivered representation; previewing may choose another.
    /// `reuse` lends immutable results of an earlier preparation of exactly the same inputs.
    static func projectAudio(
        project: Project, output: ProjectAudioOutput,
        mediaURL: @escaping @Sendable (MediaRef) async throws -> URL?,
        shouldInclude: @escaping @Sendable (Object) -> Bool = { _ in true },
        readingAllowed: @Sendable (Object) -> Bool = { _ in true },
        reuse: ProjectAudioReuse? = nil,
        inputTo: EffectInputTarget? = nil,
        mediaPixelSize: @escaping @Sendable (MediaRef) -> CGSize? = { _ in nil },
        separationPreparation: AudioSourcePreparation? = nil
    ) async throws -> ProjectAudio? {
        let fps = project.settings.frameRate
        let field = SpatialAudioLayout.ambisonics(order: 3)
        var errors: [AudioProcessingStatus] = []
        var separations: [WalavideoAPI.CompletedAudioSeparation] = []
        // Immutable responses are shared; every stage still owns its history.
        var responses: [ImpulseResponseRef: SpatialAudioResponse] = [:]
        var usedResponses: [(ProjectAudioReuse.ResponseKey, SpatialAudioResponse)] = []
        var usedSpaces: [(ProjectAudioReuse.SpaceKey, RenderedAudioFile)] = []
        let rateRenderer = AudioRateRenderer()
        let rootID: UUID
        if let inputTo {
            guard let space = project.spaces.first(where: { $0.timeline.find(inputTo.objectID) != nil }),
                  project.findObject(inputTo.objectID)?.audioEffects.contains(where: { $0.id == inputTo.effectID }) == true else {
                throw CocoaError(.coderInvalidValue)
            }
            rootID = space.id
        } else { rootID = project.rootSpaceID }

        struct Node {
            let layout: SpatialAudioLayout
            let preroll: Int64
            let allowsAIReading: Bool
            let make: (Int64) throws -> AudioRenderPlan.Operation
        }

        func response(_ reference: ImpulseResponseRef) async throws -> SpatialAudioResponse {
            if let prepared = responses[reference] { return prepared }
            guard let url = try await mediaURL(reference.media) else { throw CocoaError(.fileNoSuchFile) }
            let key = ProjectAudioReuse.ResponseKey(reference: reference, url: url)
            let prepared: SpatialAudioResponse
            if let earlier = reuse?.response(for: key) {
                prepared = earlier
            } else {
                let accessing = url.startAccessingSecurityScopedResource()
                defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                let samples = try ImpulseResponseFile.read(url: url, routing: reference.routing)
                prepared = try SpatialAudioResponse(kernel: samples.prepare(), input: reference.routing.input,
                                                    output: reference.routing.output)
            }
            responses[reference] = prepared
            usedResponses.append((key, prepared))
            return prepared
        }

        /// Every stage runs in the clock of the space that owns this object.
        func applyEffects(_ values: AudioEffectInput, to input: Node, objectID: UUID, volumePercent: Double,
                          spaceEndFrame: Int64) async throws -> Node {
            func control(_ effect: Int, _ field: Int,
                         transform: @escaping (Float) -> Float = { $0 }) -> AudioRenderPlan.Control {
                let input = values.effects[effect].controls[field]
                if input.signal.isConstant {
                    let value = transform(Float(input.value(at: values.localFrame(atOutputFrame: values.outputStartFrame))))
                    return { _, buffer in buffer.update(repeating: value) }
                }
                return { frame, buffer in
                    for sample in buffer.indices {
                        let outputFrame = Double(frame + Int64(sample)) * fps / 48_000
                        buffer[sample] = transform(Float(input.value(at: values.localFrame(atOutputFrame: outputFrame))))
                    }
                }
            }
            let end = values.outputStartFrame + (values.localEndFrame - values.localStartFrame) * values.timeScale
            let frames = Int64((values.outputStartFrame * 48_000 / fps).rounded(.up)) ..< Int64((end * 48_000 / fps).rounded(.up))
            var stages: [(AudioRenderPlan.Operation) throws -> AudioRenderPlan.Operation] = []
            var outputEnd = frames.upperBound
            var layout = input.layout
            var preroll = input.preroll
            for (index, effect) in values.effects.enumerated() {
                switch effect.settings {
                case .volume:
                    let volume = control(index, 0) { max(0, $0) / 100 }
                    stages.append { .volume(input: $0, gain: volume) }
                case .echo:
                    let stage = AudioRenderPlan.EchoStage(intervalSeconds: control(index, 0),
                        feedbackPercent: control(index, 1), gain: control(index, 2) { max(0, $0) / 100 })
                    let active = max(0, frames.lowerBound)..<max(max(0, frames.lowerBound), spaceEndFrame)
                    stages.append { .echo(input: $0, stage: stage, frames: active) }
                    outputEnd = max(outputEnd, spaceEndFrame)
                    preroll = max(preroll, spaceEndFrame - max(0, frames.lowerBound))
                case let .frequencyFilter(settings):
                    let stage = AudioRenderPlan.FrequencyStage(kind: settings.kind, frequency: control(index, 0),
                        q: control(index, 1), gain: settings.gain == nil ? { _, buffer in buffer.update(repeating: 0) } : control(index, 2))
                    stages.append { .frequencyFilter(input: $0, stage: stage) }
                    // An IIR filter needs the preceding samples until its history has decayed.
                    let settling = values.maximum(of: index, controls: settings.gain == nil ? [0, 1] : [0, 1, 2]) { value in
                        AudioFrequencyFilter.coefficients(kind: settings.kind, frequency: value[0], q: value[1],
                            gainDB: value.count > 2 ? value[2] : 0, sampleRate: 48_000)
                            .map(AudioFrequencyFilter.settlingFrames) ?? 0
                    }
                    guard settling.isFinite else { throw CocoaError(.coderInvalidValue) }
                    preroll += Int64(settling)
                case let .equalizer(settings):
                    let stage = AudioRenderPlan.EqualizerStage(frequencies: settings.boundaries.map(\.frequency),
                        gains: (0..<(settings.boundaries.count + 1)).map { control(index, $0) { pow(10, $0 / 20) } })
                    stages.append { .equalizer(input: $0, stage: stage) }
                    preroll += AudioEqualizerProcessor.settlingFrames(
                        frequencies: stage.frequencies, sampleRate: 48_000)
                case let .sourceSeparation(settings):
                    // The empty sum is the identity, without loading a model.
                    guard !settings.sources.isEmpty else { continue }
                    guard input.allowsAIReading else { throw CocoaError(.featureUnsupported) }
                    let active = frames.lowerBound..<max(frames.lowerBound, outputEnd)
                    let objectStart = Int64(((values.outputStartFrame - values.localStartFrame) * 48_000 / fps).rounded(.up))
                    var sources = settings.sources
                    let pending = sources.indices.filter { sources[$0].result == nil }
                    if !pending.isEmpty {
                        let history = min(preroll, max(0, active.lowerBound))
                        let start = active.lowerBound - ((history + 255) / 256) * 256
                        let source = try AudioRenderPlan.Operation.window(input: input.make(start), frames: frames, gain: 1)
                        let operation = try stages.reduce(source) { try $1($0) }
                        let prepared = try await AudioSourceSeparationStore.shared.prepare(
                            plan: AudioRenderPlan(operation, startFrame: start), frames: active, objectStartFrame: objectStart,
                            sources: pending.map { sources[$0] }, processingErrors: errors,
                            inputProgress: separationPreparation?.inputProgress(objectID: objectID, effectID: effect.id)) { sourceID in
                                separationPreparation?.progress(objectID: objectID, effectID: effect.id, sourceID: sourceID)
                            }
                        for (source, result) in zip(pending, prepared) {
                            sources[source].result = result
                            separations.append(.init(objectID: objectID, effectID: effect.id,
                                sourceID: sources[source].id, description: sources[source].description, result: result))
                        }
                    }
                    let audible = try sources.enumerated().compactMap { indexOfSource, source
                        -> (AudioSourceSeparationSettings.Result, AudioRenderPlan.Control)? in
                        guard let result = source.result else { throw CocoaError(.coderInvalidValue) }
                        if effect.controls[indexOfSource].signal.isConstant,
                           Float(values.value(of: index, control: indexOfSource, atOutputFrame: values.outputStartFrame)) == 1 {
                            return nil
                        }
                        return (result, control(index, indexOfSource) { max(0, $0) - 1 })
                    }
                    guard !audible.isEmpty else { continue }
                    let outputLayout = layout
                    stages.append { original in
                        let sources = audible.map { samples, gain in
                            let operation = AudioRenderPlan.Operation.source(layout: samples.layout,
                                reader: SeparatedAudioReader(result: samples, objectStartFrame: objectStart))
                            let converted = samples.layout == outputLayout ? operation
                                : AudioRenderPlan.Operation.convert(input: operation, output: outputLayout)
                            return AudioRenderPlan.Operation.volume(
                                input: .window(input: converted, frames: active, gain: 1), gain: gain)
                        }
                        return .mix(layout: outputLayout, children: [original] + sources)
                    }
                case .pitchShift:
                    let stage = AudioRenderPlan.PitchShiftStage(cents: control(index, 0))
                    stages.append { .pitchShift(input: $0, stage: stage) }
                    // The unit's own latency, and as much again for it to settle.
                    preroll = max(preroll, 2 * AudioPitchShiftProcessor.latencyFrames)
                case .vibrato:
                    let stage = AudioRenderPlan.VibratoStage(intensityPercent: control(index, 0),
                        widthMilliseconds: control(index, 1), rateHz: control(index, 2))
                    stages.append { .vibrato(input: $0, stage: stage) }
                    preroll = max(preroll, AudioVibratoProcessor.historyFrames)
                case let .spatial(settings):
                    func field(_ parameter: SpatialAudioParameter) -> Int {
                        SpatialAudioParameter.allCases.firstIndex(of: parameter)!
                    }
                    let delay = field(.delay)
                    let impulse: SpatialAudioResponse?
                    if let reference = settings.response {
                        impulse = try await response(reference)
                    } else {
                        impulse = nil
                    }
                    let stage = AudioRenderPlan.SpatialStage(
                        response: impulse, order: 3,
                        amountPercent: control(index, field(.amount)), delaySeconds: control(index, delay),
                        maximumDelaySeconds: values.maximum(of: index, control: delay),
                        spreadDegrees: control(index, field(.spread)), azimuthDegrees: control(index, field(.azimuth)),
                        elevationDegrees: control(index, field(.elevation)), rollDegrees: control(index, field(.roll)))
                    if let response = stage.response {
                        preroll += Int64(response.kernel.frameCount)
                            + Int64((max(0, stage.maximumDelaySeconds) * 48_000).rounded(.up))
                    }
                    stages.append { .spatial(input: $0, stage: stage) }
                    layout = .ambisonics(order: 3)
                }
            }
            let gain = Float(max(0, volumePercent) / 100)
            let outputFrames = frames.lowerBound..<max(frames.lowerBound, outputEnd)
            return Node(layout: layout, preroll: preroll, allowsAIReading: input.allowsAIReading) { start in
                let source = try AudioRenderPlan.Operation.window(input: input.make(start), frames: frames, gain: 1)
                let output = try stages.reduce(source) { try $1($0) }
                return .window(input: output, frames: outputFrames, gain: gain)
            }
        }

        func source(_ native: Result, from lower: Double, allowsAIReading: Bool) async throws -> Node? {
            errors += native.processingErrors
            let tracks = try await native.composition.loadTracks(withMediaType: .audio)
            guard let track = tracks.first else { return nil }
            let descriptions = try await track.load(.formatDescriptions)
            guard let description = descriptions.first, let format = AVAudioFormat(formatDescription: description)
            else { throw CocoaError(.fileReadCorruptFile) }
            let layout: SpatialAudioLayout
            let outputTag: AudioChannelLayoutTag
            if let tag = format.channelLayout?.layoutTag,
               tag & 0xffff0000 == kAudioChannelLayoutTag_HOA_ACN_SN3D
                || tag & 0xffff0000 == kAudioChannelLayoutTag_HOA_ACN_N3D
                || tag == kAudioChannelLayoutTag_Ambisonic_B_Format {
                layout = try AudioAssetRenderSource.declaredLayout(of: format)
                outputTag = tag
            } else {
                layout = .stereo
                outputTag = kAudioChannelLayoutTag_Stereo
            }
            guard let outputLayout = AVAudioChannelLayout(layoutTag: outputTag)
            else { throw CocoaError(.coderInvalidValue) }
            let outputSettings = AVAudioFormat(standardFormatWithSampleRate: 48_000,
                                               channelLayout: outputLayout).settings
            let duration = try await native.composition.load(.duration)
            return Node(layout: layout, preroll: 0, allowsAIReading: allowsAIReading) { start in
                let reader = try AVAssetReader(asset: native.composition)
                let time = max(CMTime(value: start, timescale: 48_000),
                               CMTime(seconds: lower, preferredTimescale: 60_000))
                if time > .zero, time < duration {
                    reader.timeRange = CMTimeRange(start: time, end: .positiveInfinity)
                }
                // Past this leaf's end, read through EOF. Seeking a pitch
                // processor into its last sample cannot prime its history.
                let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: outputSettings)
                output.audioMix = native.audioMix
                return try AudioAssetRenderSource.operation(reader: reader, output: output, layout: layout,
                                                            startFrame: start, retaining: native)
            }
        }

        // Completed PCM is immutable. Two references share samples, never running processors.
        var renderedSpaces: [UUID: RenderedAudioFile] = [:]
        /// Everything a space's completed audio is made from: it and the spaces it
        /// references, the frame rate and where its files resolve.
        func spaceKey(_ id: UUID) async throws -> ProjectAudioReuse.SpaceKey {
            var ids: [UUID] = []
            func visit(_ id: UUID) {
                guard !ids.contains(id) else { return }
                ids.append(id)
                project.spaces[project.spaceIndex(id)].timeline.layers.flatMap(\.objects).compactMap(\.spaceID).forEach(visit)
            }
            visit(id)
            let spaces = ids.map { project.spaces[project.spaceIndex($0)] }
            var urls: [UUID: URL] = [:]
            for object in spaces.flatMap({ $0.timeline.layers.flatMap(\.objects) }) {
                for media in object.mediaReferences { urls[media.token] = try await mediaURL(media) }
            }
            let denied = Set(spaces.flatMap { $0.timeline.layers.flatMap(\.objects) }
                .filter { !project.allowsAIReading(objectID: $0.id) || !readingAllowed($0) }.map(\.id))
            return .init(spaces: spaces, frameRate: fps, urls: urls, deniedAudioReading: denied)
        }
        func build(_ id: UUID) async throws -> Node? {
            let timeline = project.spaces[project.spaceIndex(id)].timeline
            let durationFrame = timeline.durationFrame
            let evaluator = AppObjectPlacementResolver.graphEvaluator(project: project, spaceID: id, time: 0,
                mediaPixelSize: mediaPixelSize)
            var children: [Node] = []
            let inputObjectID = id == rootID ? inputTo?.objectID : nil
            for layer in timeline.layers where !layer.isHidden && (inputObjectID != nil || layer.effectiveVolumePercent > 0) {
                for object in layer.objects where !object.isHidden && object.mediaParams?.isMuted != true && shouldInclude(object) {
                    if let inputObjectID, object.id != inputObjectID { continue }
                    try Task.checkCancellation()
                    guard object.spaceID != nil || object.kind == .audio
                            || object.kind == .soundEffect || object.kind == .video else { continue }
                    let lower = max(0, Double(object.startFrame))
                    let upper = min(Double(durationFrame), Double(object.endFrame))
                    guard upper > lower else { continue }
                    let controls = AudioEffectInput(object: object, evaluator: evaluator, outputStartFrame: lower,
                        localStartFrame: lower - Double(object.startFrame), localEndFrame: upper - Double(object.startFrame),
                        timeScale: 1, correctsChangingPitch: !usesVarispeed(object),
                        beforeEffect: object.id == inputTo?.objectID ? inputTo?.effectID : nil)
                    let clip = AudioClip(object: object, startFrame: lower, endFrame: upper,
                        localStartFrame: lower - Double(object.startFrame), localEndFrame: upper - Double(object.startFrame),
                        volume: layer.effectiveVolumePercent, effectInputs: [controls], pitchCorrection: 1,
                        path: SpaceMediaPath([object.id]), speed: evaluator.speedCurve(of: object))
                    if let error = evaluator.evaluationError { throw error }
                    let resource: RenderedAudioFile?
                    let url: URL
                    if let target = object.spaceID {
                        let rendered: RenderedAudioFile
                        if let existing = renderedSpaces[target] { rendered = existing }
                        else {
                            let key = reuse == nil ? nil : try await spaceKey(target)
                            if let key, let earlier = reuse?.space(for: key) {
                                rendered = earlier
                            } else {
                                guard let child = try await build(target) else { continue }
                                let duration = Double(project.spaces[project.spaceIndex(target)].timeline.durationFrame) / fps
                                let frames = Int64((duration * 48_000).rounded(.up))
                                rendered = try await RenderedAudioFile.make(plan: AudioRenderPlan(child.make(0)),
                                    frameCount: frames, processingErrors: errors, allowsAIReading: child.allowsAIReading)
                            }
                            renderedSpaces[target] = rendered
                            if let key { usedSpaces.append((key, rendered)) }
                        }
                        resource = rendered
                        url = rendered.url
                    } else {
                        guard let media = object.media, let resolved = try await mediaURL(media) else { continue }
                        resource = nil
                        url = resolved
                    }
                    guard let native = try await sourceAudio(project: project, clip: clip, url: url,
                        durationFrame: durationFrame, renderer: rateRenderer, retaining: resource),
                          let child = try await source(native, from: lower / fps,
                              allowsAIReading: project.allowsAIReading(objectID: object.id) && readingAllowed(object)
                                && (resource?.allowsAIReading ?? true)) else { continue }
                    let spaceEnd = Int64((Double(durationFrame) * 48_000 / fps).rounded(.up))
                    children.append(try await applyEffects(controls, to: child, objectID: object.id,
                        volumePercent: object.id == inputObjectID ? 100 : layer.effectiveVolumePercent,
                                                     spaceEndFrame: spaceEnd))
                }
            }
            guard !children.isEmpty else { return nil }
            let preroll = children.map(\.preroll).max()!
            let allowsAIReading = children.allSatisfy(\.allowsAIReading)
            // A sound field among the children makes the mix a field; ordinary
            // stereo enters it at the adopted ±30°.
            guard children.contains(where: { $0.layout != .stereo }) else {
                return Node(layout: .stereo, preroll: preroll, allowsAIReading: allowsAIReading) { start in
                    .mix(layout: .stereo, children: try children.map { try $0.make(start) })
                }
            }
            return Node(layout: field, preroll: preroll, allowsAIReading: allowsAIReading) { start in
                .mix(layout: field, children: try children.map { .convert(input: try $0.make(start), output: field) })
            }
        }

        guard let root = try await build(rootID) else { return nil }
        let decoder: SpatialAudioRenderer.Output?
        switch output {
        case .stereo: decoder = root.layout == .stereo ? nil : .stereo
        case .binaural: decoder = .binaural
        case .ambisonics: decoder = nil
        }
        let preroll = try root.preroll + (decoder.map { try SpatialAudioRenderer.prerollFrames(order: 3, output: $0) } ?? 0)
        if let reuse {
            var referenced: Set<ProjectAudioReuse.ResponseKey> = []
            for object in project.allObjects {
                for effect in object.audioEffects {
                    if case let .spatial(settings) = effect.settings, let response = settings.response,
                       let url = try await mediaURL(response.media) {
                        referenced.insert(.init(reference: response, url: url))
                    }
                }
            }
            reuse.keep(responses: usedResponses, spaces: usedSpaces, referenced: referenced)
        }
        let duration = CMTime(seconds: Double(max(1, project.spaces[project.spaceIndex(rootID)].timeline.durationFrame)) / max(1, fps),
                              preferredTimescale: 60_000)
        let frames = CMTimeConvertScale(duration, timescale: 48_000, method: .roundAwayFromZero).value
        return ProjectAudio(frameCount: frames, prerollFrames: preroll, processingErrors: errors,
                            allowsAIReading: root.allowsAIReading, separations: separations) { start in
            let operation = try root.make(start)
            guard let decoder else {
                return output == .ambisonics ? .convert(input: operation, output: field) : operation
            }
            return .decodeField(input: .convert(input: operation, output: field), output: decoder, offline: true)
        }
    }

    /// The object's own source-time mapping for local seconds `localLower..<localUpper`, placed from
    /// `outputStart` at `timeScale`. Audio and preview video share it. Each range stops at the source end,
    /// or wraps to the source start when the object loops; nothing is mapped after the end with a held last frame.
    static func mappedSegments(object: Object, speed: SpeedCurve, fps: Double, sourceDuration: Double, outputStart: Double,
                               localLower: Double, localUpper: Double,
                               timeScale: Double) throws -> [(source: CMTimeRange, destination: CMTimeRange)] {
        let tailMode = object.spacePlayback?.tailMode ?? object.mediaParams?.tailMode ?? .holdLastFrame
        let objectDuration = Double(max(1, object.durationFrame)) / fps
        let segmentDuration = speed.isConstant ? localUpper - localLower : 1.0 / 30.0
        func unwrappedSourceTime(_ local: Double) -> Double {
            object.unwrappedMediaSourceTime(localTime: local, durationSeconds: objectDuration, speed: speed)
        }
        var segments: [(source: CMTimeRange, destination: CMTimeRange)] = []
        var localStart = localLower
        while localStart < localUpper - 0.000_001 {
            try Task.checkCancellation()
            var localEnd = min(localUpper, localStart + segmentDuration)
            let sourceStartUnwrapped = unwrappedSourceTime(localStart)
            if tailMode == .holdLastFrame, sourceStartUnwrapped >= sourceDuration { break }
            let sourceStart = tailMode == .loop
                ? sourceStartUnwrapped.truncatingRemainder(dividingBy: sourceDuration) : sourceStartUnwrapped

            var sourceSpan = max(0.000_001, unwrappedSourceTime(localEnd) - sourceStartUnwrapped)
            let untilBoundary = tailMode == .loop
                ? sourceDuration - sourceStart
                : sourceDuration - sourceStartUnwrapped
            if untilBoundary > 0.000_001, sourceSpan > untilBoundary {
                let fraction = untilBoundary / sourceSpan
                localEnd = localStart + (localEnd - localStart) * fraction
                sourceSpan = max(0.000_001, unwrappedSourceTime(localEnd) - sourceStartUnwrapped)
            }
            let available = min(sourceSpan, max(0, untilBoundary))
            if available > 0.000_001 {
                let sourceRange = CMTimeRange(
                    start: CMTime(seconds: sourceStart, preferredTimescale: 60_000),
                    end: CMTime(seconds: sourceStart + available, preferredTimescale: 60_000)
                )
                let destinationRange = CMTimeRange(
                    start: CMTime(seconds: outputStart + (localStart - localLower) * timeScale, preferredTimescale: 60_000),
                    end: CMTime(seconds: outputStart + (localEnd - localLower) * timeScale, preferredTimescale: 60_000)
                )
                // A remainder shorter than one composition tick rounds to an empty range, which cannot be inserted.
                if sourceRange.duration > .zero, destinationRange.duration > .zero {
                    segments.append((sourceRange, destinationRange))
                }
            }
            localStart = localEnd
        }
        return segments
    }

    private static func insertAudio(
        clip: AudioClip, into composition: AVMutableComposition, project: Project,
        compositionDuration: CMTime, url: URL, renderer: AudioRateRenderer, resources: inout [RenderedAudioFile]
    ) async throws -> AVMutableCompositionTrack? {
        let fps = max(1, project.settings.frameRate)
        try Task.checkCancellation()
        let object = clip.object
        guard clip.endFrame > clip.startFrame,
              clip.localEndFrame > clip.localStartFrame else { return nil }
        let asset = MediaDurationResolver.asset(for: url)
        guard let source = try await asset.loadTracks(withMediaType: .audio).first,
              let assetDuration = await MediaDurationResolver.seconds(for: asset) else { return nil }
        let trackRange = try await source.load(.timeRange)
        let sourceDuration = min(assetDuration, trackRange.duration.seconds)
        guard sourceDuration > 0 else { return nil }
        let localLower = clip.localStartFrame / fps
        let timeScale = (clip.endFrame - clip.startFrame) / (clip.localEndFrame - clip.localStartFrame)
        let objectStart = clip.startFrame / fps
        let audibleDuration = min((clip.localEndFrame / fps - localLower) * timeScale,
                                  max(0, compositionDuration.seconds - objectStart))
        let segments = try mappedSegments(object: object, speed: clip.speed, fps: fps, sourceDuration: sourceDuration,
            outputStart: objectStart, localLower: localLower,
            localUpper: localLower + audibleDuration / timeScale, timeScale: timeScale)
        guard !segments.isEmpty else { return nil }
        guard let track = composition.addMutableTrack(withMediaType: .audio,
            preferredTrackID: kCMPersistentTrackID_Invalid) else { throw CocoaError(.fileWriteUnknown) }
        let preservesPitch = !usesVarispeed(object)
        func factor(_ segment: (source: CMTimeRange, destination: CMTimeRange)) -> Double {
            let rate = segment.source.duration.seconds / segment.destination.duration.seconds
            return preservesPitch ? AudioRateRenderer.excessFactor(for: rate) : rate
        }
        // Source ranges beyond one stage are rendered once per factor, merging touching ranges.
        // The asset is kept with its track: an AVAssetTrack does not retain its asset.
        var rendered: [Double: [(range: CMTimeRange, asset: AVURLAsset, track: AVAssetTrack)]] = [:]
        for (excess, group) in Dictionary(grouping: segments.filter { factor($0) != 1 }, by: factor) {
            var merged: [CMTimeRange] = []
            for range in group.map(\.source).sorted(by: { $0.start < $1.start }) {
                if let last = merged.last, range.start <= last.end {
                    merged[merged.count - 1] = CMTimeRangeGetUnion(last, otherRange: range)
                } else {
                    merged.append(range)
                }
            }
            for range in merged {
                let file = try await renderer.file(source: url, asset: asset, track: source,
                    range: range, factor: excess, preservesPitch: preservesPitch)
                resources.append(file)
                let renderedAsset = AVURLAsset(url: file.url)
                guard let renderedTrack = try await renderedAsset.loadTracks(withMediaType: .audio).first
                else { throw CocoaError(.fileReadCorruptFile) }
                rendered[excess, default: []].append((range, renderedAsset, renderedTrack))
            }
        }
        for segment in segments {
            try Task.checkCancellation()
            let excess = factor(segment)
            var insertedRange = segment.source
            var insertedTrack = source
            if excess != 1 {
                guard let file = rendered[excess]?.first(where: {
                    CMTimeRangeContainsTimeRange($0.range, otherRange: segment.source)
                }) else { throw CocoaError(.fileReadCorruptFile) }
                let available = try await file.track.load(.timeRange)
                let start = CMTime(seconds: (segment.source.start - file.range.start).seconds / excess,
                                   preferredTimescale: 60_000)
                let end = CMTime(seconds: (segment.source.end - file.range.start).seconds / excess,
                                 preferredTimescale: 60_000)
                insertedRange = CMTimeRange(start: max(available.start, start), end: min(end, available.end))
                insertedTrack = file.track
            } else {
                insertedRange = CMTimeRange(
                    start: max(trackRange.start, trackRange.start + segment.source.start),
                    end: min(trackRange.end, trackRange.start + segment.source.end)
                )
            }
            guard insertedRange.duration > .zero else { continue }
            try track.insertTimeRange(insertedRange, of: insertedTrack, at: segment.destination.start)
            track.scaleTimeRange(
                CMTimeRange(start: segment.destination.start, duration: insertedRange.duration),
                toDuration: segment.destination.duration
            )
        }

        return track
    }

    private static func applyPitchCorrection(
        clip: AudioClip, fps: Double, parameters: AVMutableAudioMixInputParameters
    ) throws -> AudioProcessingStatus? {
        guard clip.pitchCorrection.isFinite, clip.pitchCorrection > 0 else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_InvalidParameter))
        }
        let range = clip.effectInputs.reduce(clip.pitchCorrection...clip.pitchCorrection) { range, input in
            let own = input.changingPitchRange()
            return range.lowerBound * own.lowerBound...range.upperBound * own.upperBound
        }
        let maximum = max(abs(1200 * log2(range.lowerBound)), abs(1200 * log2(range.upperBound)))
        guard maximum != 0 else { return nil }
        let correction = clip.pitchCorrection
        let inputs = clip.effectInputs
        let processor = try AudioPitchProcessor(maximumPitchCents: maximum) { time in
            let ratio = inputs.reduce(correction) { $0 * $1.changingPitch(atOutputFrame: time * fps) }
            return 1200 * log2(ratio)
        }
        parameters.audioTapProcessor = try processor.makeTap()
        return processor.status
    }
}

/// Immutable results of the latest completed preparation, lent to the next one
/// only for exactly the same inputs: prepared responses and completed spaces.
/// Running processors and readers are never shared. The preview's model owns it.
final class ProjectAudioReuse: @unchecked Sendable {
    struct ResponseKey: Hashable {
        let reference: ImpulseResponseRef
        let url: URL
    }
    struct SpaceKey: Equatable {
        let spaces: [Space]
        let frameRate: Double
        let urls: [UUID: URL]
        let deniedAudioReading: Set<UUID>
    }
    // Prepared responses are immutable after preparation; access is serialized here.
    private let lock = NSLock()
    private var responses: [(ResponseKey, SpatialAudioResponse)] = []
    private var spaces: [(SpaceKey, RenderedAudioFile)] = []

    func response(for key: ResponseKey) -> SpatialAudioResponse? {
        lock.withLock { responses.first { $0.0 == key }?.1 }
    }

    func space(for key: SpaceKey) -> RenderedAudioFile? {
        lock.withLock { spaces.first { $0.0 == key }?.1 }
    }

    /// What the completed preparation used replaces everything held before. A held
    /// response the work still refers to stays, though a reused space did not read it.
    func keep(responses: [(ResponseKey, SpatialAudioResponse)], spaces: [(SpaceKey, RenderedAudioFile)],
              referenced: Set<ResponseKey>) {
        lock.withLock {
            let used = Set(responses.map(\.0))
            self.responses = responses + self.responses.filter { referenced.contains($0.0) && !used.contains($0.0) }
            self.spaces = spaces
        }
    }
}

/// Completed, uncompressed PCM for native file consumers and reference time mapping.
/// Ownership is tied to the prepared work and each reader, rather than a global cache.
final class RenderedAudioFile: Sendable {
    let url: URL
    let allowsAIReading: Bool

    fileprivate init(allowsAIReading: Bool = true) {
        self.allowsAIReading = allowsAIReading
        url = FileManager.default.temporaryDirectory.appending(path: "walavideo-rendered-audio-\(UUID()).caf")
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    nonisolated(nonsending) static func make(plan: AudioRenderPlan, frameCount: Int64,
        processingErrors: [AudioProcessingStatus], allowsAIReading: Bool = true,
        progress: (@MainActor @Sendable (Int64) -> Void)? = nil) async throws -> RenderedAudioFile {
        let result = RenderedAudioFile(allowsAIReading: allowsAIReading)
        var settings = plan.format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        let file = try AVAudioFile(forWriting: result.url, settings: settings)
        defer { file.close() }
        var lastReported: Int64 = 0
        var remaining = frameCount
        while remaining > 0 {
            try Task.checkCancellation()
            let pcm = try await plan.render()
            for status in processingErrors { try status.check() }
            let count = AVAudioFrameCount(min(remaining, Int64(pcm.frameLength)))
            let fullLength = pcm.frameLength
            pcm.frameLength = count
            defer { pcm.frameLength = fullLength }
            try file.write(from: pcm)
            remaining -= Int64(count)
            if let progress {
                let completed = frameCount - remaining
                if completed - lastReported >= 12_000 || remaining == 0 {
                    await progress(completed)
                    lastReported = completed
                }
            }
        }
        for status in processingErrors { try status.check() }
        return result
    }
}

/// Renders pitch-following edits with native sample-rate conversion, and the
/// excess of pitch-preserving edits beyond the native time-pitch range 1/32...32.
/// Every stage stays within that range; completed PCM keeps its channel meaning.
final class AudioRateRenderer {
    /// The documented limit of one stage of every AVAudioTimePitchAlgorithm and of AVAudioUnitTimePitch.
    static let stageLimit = 32.0

    /// The factor rendered offline; the remainder `rate / factor` is within one stage.
    static func excessFactor(for rate: Double) -> Double {
        // Spans are mapped through floating-point seconds; their rounding is not a rate change.
        let tolerance = 1 + 1e-9
        guard rate > stageLimit * tolerance || rate < 1 / stageLimit / tolerance else { return 1 }
        let stages = ceil(abs(log(rate)) / log(stageLimit)) - 1
        return pow(rate > 1 ? stageLimit : 1 / stageLimit, stages)
    }

    private struct Key: Hashable {
        let url: URL
        let start: CMTime
        let end: CMTime
        let factor: Double
        let preservesPitch: Bool
    }

    /// One preparation shares immutable files. Readers retain what they use;
    /// rebuilding a project never reuses a global file from older source data.
    private var rendered: [Key: RenderedAudioFile] = [:]

    /// Returns a file holding `range` of the source played `factor` times faster.
    func file(source url: URL, asset: AVAsset, track: AVAssetTrack, range: CMTimeRange,
              factor: Double, preservesPitch: Bool) async throws -> RenderedAudioFile {
        let key = Key(url: url, start: range.start, end: range.end, factor: factor, preservesPitch: preservesPitch)
        if let existing = rendered[key] { return existing }
        let excess = Self.excessFactor(for: factor)
        if !preservesPitch, excess != 1 {
            let intermediate = try await file(source: url, asset: asset, track: track, range: range,
                                               factor: excess, preservesPitch: false)
            let prepared = AVURLAsset(url: intermediate.url)
            guard let source = try await prepared.loadTracks(withMediaType: .audio).first
            else { throw CocoaError(.fileReadCorruptFile) }
            let result = try await file(source: intermediate.url, asset: prepared, track: source,
                range: try await source.load(.timeRange), factor: factor / excess, preservesPitch: false)
            rendered[key] = result
            return result
        }
        let destination = RenderedAudioFile()
        try await Self.render(asset: asset, track: track, range: range, factor: factor,
                              preservesPitch: preservesPitch, to: destination.url)
        rendered[key] = destination
        return destination
    }

    /// Pitch-preserving stages whose product is `factor` (rate 1/32...32).
    private static func stages(factor: Double) -> [AVAudioUnit] {
        let count = Int((abs(log(factor)) / log(stageLimit)).rounded())
        let up = factor > 1
        return (0..<count).map { _ in
            let unit = AVAudioUnitTimePitch()
            unit.rate = Float(up ? stageLimit : 1 / stageLimit)
            return unit
        }
    }

    private static func render(asset: AVAsset, track: AVAssetTrack, range: CMTimeRange, factor: Double,
                               preservesPitch: Bool, to destination: URL) async throws {
        guard let description = try await track.load(.formatDescriptions).first,
              let sourceFormat = AVAudioFormat(formatDescription: description)
        else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_FormatNotSupported)) }
        let format: AVAudioFormat
        if let layout = sourceFormat.channelLayout {
            format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channelLayout: layout)
        } else {
            guard let standard = AVAudioFormat(standardFormatWithSampleRate: 48_000,
                                                channels: sourceFormat.channelCount)
            else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_FormatNotSupported)) }
            format = standard
        }

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: format.settings)

        if !preservesPitch {
            let first = Int64((range.start.seconds * 48_000).rounded())
            let end = Int64((range.end.seconds * 48_000).rounded())
            let expected = Int64((range.duration.seconds * 48_000 / factor).rounded())
            guard expected > 0 else { throw CocoaError(.coderInvalidValue) }
            var description = format.streamDescription.pointee
            description.mSampleRate *= factor
            guard let inputFormat = AVAudioFormat(streamDescription: &description, channelLayout: format.channelLayout),
                  let converter = AVAudioConverter(from: inputFormat, to: format),
                  let converted = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)
            else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_FormatNotSupported)) }
            converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
            converter.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Mastering
            converter.channelMap = (0..<Int(format.channelCount)).map { NSNumber(value: $0) }
            converter.primeMethod = .pre
            let prime = converter.primeInfo
            var cursor = first - Int64(prime.leadingFrames)
            let last = end + Int64(prime.trailingFrames)
            reader.timeRange = CMTimeRange(start: CMTime(value: max(0, cursor), timescale: 48_000),
                                          end: .positiveInfinity)
            let tag = format.channelLayout?.layoutTag
            let fieldTag = tag.flatMap { $0 & 0xffff0000 == kAudioChannelLayoutTag_HOA_ACN_SN3D ? $0 : nil }
            let source = try AudioAssetRenderSource(reader: reader, output: output, channelCount: format.channelCount,
                                                    ambisonicTag: fieldTag, startFrame: cursor)
            let file = try AVAudioFile(forWriting: destination, settings: format.settings,
                                      commonFormat: .pcmFormatFloat32, interleaved: false)
            defer { file.close() }
            func nextInput() async throws -> AVAudioPCMBuffer? {
                guard cursor < last else { return nil }
                let count = AVAudioFrameCount(min(4096, last - cursor))
                guard let buffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: count)
                else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_FailedInitialization)) }
                buffer.frameLength = count
                try await source.read(frame: cursor, into: buffer, isolation: #isolation)
                cursor += Int64(count)
                return buffer
            }
            var input = try await nextInput()
            var supplied = false
            var written: Int64 = 0
            while true {
                try Task.checkCancellation()
                var error: NSError?
                let status = converter.convert(to: converted, error: &error) { _, state in
                    if let input, !supplied {
                        supplied = true
                        state.pointee = .haveData
                        return input
                    }
                    state.pointee = input == nil ? .endOfStream : .noDataNow
                    return nil
                }
                if let error { throw error }
                switch status {
                case .haveData, .inputRanDry, .endOfStream:
                    converted.frameLength = AVAudioFrameCount(min(Int64(converted.frameLength), expected - written))
                    if converted.frameLength > 0 { try file.write(from: converted) }
                    written += Int64(converted.frameLength)
                    if status == .endOfStream {
                        guard abs(written - expected) <= 4 else { throw CocoaError(.fileReadCorruptFile) }
                        return
                    }
                    if status == .inputRanDry {
                        input = try await nextInput()
                        supplied = false
                    }
                case .error:
                    throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_CannotDoInCurrentContext))
                @unknown default:
                    throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_InvalidPropertyValue))
                }
            }
        }

        reader.timeRange = range
        let provider = reader.outputProvider(for: output)
        try reader.start()
        defer { reader.cancelReading() }

        let chunk: AVAudioFrameCount = 4096
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let units = stages(factor: factor)
        engine.attach(player)
        units.forEach(engine.attach)
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: chunk)
        var previous: AVAudioNode = player
        for unit in units {
            try engine.connectNode(previous, to: unit, format: format)
            previous = unit
        }
        try engine.connectNode(previous, to: engine.mainMixerNode, format: format)
        try engine.start()
        defer { engine.stop() }
        try player.playAudio()

        guard let rendered = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: chunk)
        else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_FailedInitialization)) }
        let file = try AVAudioFile(forWriting: destination, settings: format.settings,
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        defer { file.close() }

        var inputFrames = 0
        var outputFrames = 0
        var inputEnded = false
        var expectedOutput = Int((range.duration.seconds * format.sampleRate / factor).rounded(.up))
        while outputFrames < expectedOutput {
            try Task.checkCancellation()
            // Keep the input scheduled ahead of what the stages consume for the next block.
            while !inputEnded, Double(inputFrames) < Double(outputFrames + Int(chunk) * 2) * factor {
                guard let sample = try await provider.next() else {
                    inputEnded = true
                    expectedOutput = min(expectedOutput, Int((Double(inputFrames) / factor).rounded(.up)))
                    break
                }
                let frames = sample.withUnsafeSampleBuffer { CMSampleBufferGetNumSamples($0) }
                guard frames > 0 else { continue }
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))
                else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_FailedInitialization)) }
                buffer.frameLength = AVAudioFrameCount(frames)
                let code = sample.withUnsafeSampleBuffer {
                    CMSampleBufferCopyPCMDataIntoAudioBufferList($0, at: 0,
                        frameCount: Int32(frames), into: buffer.mutableAudioBufferList)
                }
                guard code == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(code)) }
                // The async variant waits for playback of the buffer, which only this loop's rendering advances.
                player.scheduleBuffer(buffer, completionHandler: nil)
                inputFrames += Int(buffer.frameLength)
            }
            let count = AVAudioFrameCount(min(Int(chunk), expectedOutput - outputFrames))
            guard count > 0 else { break }
            let status = try engine.renderOffline(count, to: rendered)
            guard status == .success else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_CannotDoInCurrentContext))
            }
            try file.write(from: rendered)
            outputFrames += Int(rendered.frameLength)
        }
    }
}
