import Foundation

/// Editable classifications, shared by direct controls and Insight. Proposal
/// drafts belong to the operation that requested them, never to the project.
public struct AudioSourceSeparationSettings: Codable, Sendable, Equatable, Hashable {
    public enum Unit: String, Codable, Sendable, CaseIterable {
        case percentage = "%"
        case decibels = "dB"

        public func displayValue(_ gain: Double) -> Double {
            switch self { case .percentage: gain * 100; case .decibels: 20 * log10(gain) }
        }

        public func gain(from value: Double) -> Double {
            switch self { case .percentage: value / 100; case .decibels: pow(10, value / 20) }
        }
    }

    /// The effect's completed 48 kHz Float32 PCM, one little-endian plane per channel.
    public struct Result: Codable, Sendable, Equatable, Hashable {
        public let layout: SpatialAudioLayout
        public private(set) var startFrame: Int64
        public private(set) var channels: [Data]

        public init(layout: SpatialAudioLayout, startFrame: Int64, channels: [Data]) throws {
            guard startFrame >= 0, try channels.count == layout.channelCount, let bytes = channels.first?.count,
                  bytes.isMultiple(of: MemoryLayout<Float>.size), channels.allSatisfy({ $0.count == bytes }) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            self.layout = layout
            self.startFrame = startFrame
            self.channels = channels
        }

        private enum CodingKeys: String, CodingKey { case layout, startFrame, channels }

        public init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            try self.init(layout: values.decode(SpatialAudioLayout.self, forKey: .layout),
                          startFrame: values.decode(Int64.self, forKey: .startFrame),
                          channels: values.decode([Data].self, forKey: .channels))
        }

        /// Split baked PCM at the same boundary as its owning object's audio.
        func split(at frame: Int64) -> (left: Self, right: Self) {
            let stride = MemoryLayout<Float>.size
            let bytes = channels[0].count
            let offset = Int(min(max(0, frame - startFrame), Int64(bytes / stride))) * stride
            var left = self, right = self
            left.channels = channels.map { Data($0.prefix(offset)) }
            right.channels = channels.map { Data($0.dropFirst(offset)) }
            right.startFrame = max(frame, startFrame) - frame
            return (left, right)
        }
    }

    public struct Source: Identifiable, Codable, Sendable, Equatable, Hashable {
        public let id: UUID
        public var description: String
        /// Nonnegative amplitude ratio; presentation units never change it.
        public var gain: Double {
            didSet { gain = max(0, gain) }
        }
        public var result: Result?
        public init(id: UUID = UUID(), description: String, gain: Double = 1) {
            self.id = id
            self.description = description
            self.gain = max(0, gain)
        }
    }

    public var unit: Unit
    public var sources: [Source]

    public init(unit: Unit = .percentage, sources: [Source] = []) {
        self.unit = unit
        self.sources = sources
    }

    private enum CodingKeys: String, CodingKey { case unit, sources }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        unit = try values.decode(Unit.self, forKey: .unit)
        sources = try values.decode([Source].self, forKey: .sources)
        guard Set(sources.map(\.id)).count == sources.count,
              sources.allSatisfy({ $0.gain.isFinite && $0.gain >= 0 }) else {
            throw DecodingError.dataCorruptedError(forKey: .sources, in: values,
                                                  debugDescription: "Invalid audio source identities or gains")
        }
    }

    public mutating func updateNumericValues(effectID: UUID, _ update: (String, inout Double) -> Void) {
        for index in sources.indices {
            update(EffectAnimationKey.audioSourceGain(effectID, sourceID: sources[index].id), &sources[index].gain)
        }
    }
}

public extension WalavideoAPI {
    static func audioSourceSeparation(objectID: UUID, effectID: UUID) -> Field<AudioSourceSeparationSettings> {
        WalavideoAPI.effectAddress(effectID, in: objectID).field(get: { effect in
            guard case let .audio(audio) = effect, case let .sourceSeparation(settings) = audio.settings else { return nil }
            return settings
        }, set: { effect, settings in
            guard case var .audio(audio) = effect else { return }
            audio.settings = .sourceSeparation(settings)
            effect = .audio(audio)
        })
    }
}

public extension WalavideoAPI {
    static func audioSource(objectID: UUID, effectID: UUID, sourceID: UUID) -> Field<AudioSourceSeparationSettings.Source> {
        WalavideoAPI.audioSourceSeparation(objectID: objectID, effectID: effectID)
            .field(get: { $0.sources.first { $0.id == sourceID } }, set: { settings, source in
                guard let index = settings.sources.firstIndex(where: { $0.id == sourceID }) else { return }
                settings.sources[index] = source
            })
    }
}

public extension EffectAnimationKey {
    static func audioSourceGain(_ effectID: UUID, sourceID: UUID) -> String {
        prefix(effectID) + "source.gain." + sourceID.uuidString
    }
}

extension WalavideoAPI {
    public struct CompletedAudioSeparation: Sendable {
        public let objectID: UUID
        public let effectID: UUID
        public let sourceID: UUID
        public let description: String
        public let result: AudioSourceSeparationSettings.Result

        public init(objectID: UUID, effectID: UUID, sourceID: UUID, description: String,
                    result: AudioSourceSeparationSettings.Result) {
            self.objectID = objectID
            self.effectID = effectID
            self.sourceID = sourceID
            self.description = description
            self.result = result
        }
    }

    public static func storeAudioSeparations(_ results: [CompletedAudioSeparation]) -> Mutation {
        Mutation { project in
            project.storeAudioSeparations(results)
            return true
        }
    }

    /// Replaces the settings and gain tracks of one existing separation, or removes it.
    public static func replaceAudioSourceSeparation(objectID: UUID, effectID: UUID, with previous: AudioEffect?,
                                                    gainTracks: [UUID: ObjectPropertyAnimation] = [:],
                                                    keyframes: [ObjectKeyframe] = []) -> Mutation {
        let settings = audioSourceSeparation(objectID: objectID, effectID: effectID)
        let enabled = effectEnabled(effectID, in: objectID)
        let animation = objectAnimation(objectID)
        return Mutation { project in
            guard settings.value(in: project) != nil else { return true }
            guard let previous else { return removeEffects([effectID], from: objectID, in: &project) }
            guard previous.id == effectID, case let .sourceSeparation(restored) = previous.settings,
                  settings.update(in: &project, { $0 = restored }),
                  enabled.update(in: &project, { $0 = previous.isEnabled }) else { return false }

            return animation.update(in: &project) { timeline in
                if var current = timeline {
                    for source in restored.sources {
                        let key = EffectAnimationKey.audioSourceGain(effectID, sourceID: source.id)
                        current.properties[key] = gainTracks[source.id]
                    }
                    timeline = current
                } else {
                    let properties = restored.sources.reduce(into: [String: ObjectPropertyAnimation]()) {
                        properties, source in
                        let key = EffectAnimationKey.audioSourceGain(effectID, sourceID: source.id)
                        properties[key] = gainTracks[source.id]
                    }
                    if !properties.isEmpty {
                        timeline = ObjectAnimationTimeline(keyframes: keyframes, properties: properties)
                    }
                }
            }
        }
    }
}

extension Project {
    public mutating func storeAudioSeparations(_ separations: [WalavideoAPI.CompletedAudioSeparation]) {
        for separation in separations {
            WalavideoAPI.audioSourceSeparation(
                objectID: separation.objectID, effectID: separation.effectID
            ).update(in: &self) { settings in
                guard let index = settings.sources.firstIndex(where: {
                          $0.id == separation.sourceID && $0.description == separation.description && $0.result == nil
                      }) else { return }
                settings.sources[index].result = separation.result
            }
        }
    }
}
