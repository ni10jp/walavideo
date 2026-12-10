import Foundation

/// An ordered series of boundaries; the gain of the lowest band is separate
/// because it has no lower boundary. Each other gain belongs to its lower edge.
public struct AudioEqualizerSettings: Codable, Sendable, Equatable, Hashable {
    public struct Boundary: Identifiable, Codable, Sendable, Equatable, Hashable {
        public let id: UUID
        public var frequency: Double
        public var upperGainDB: Double

        public init(id: UUID = UUID(), frequency: Double, upperGainDB: Double = 0) {
            self.id = id
            self.frequency = frequency
            self.upperGainDB = upperGainDB
        }
    }

    public var lowestGainDB: Double
    public private(set) var boundaries: [Boundary]

    public init() {
        lowestGainDB = 0
        boundaries = [100, 400, 1000, 4000, 10000].map { Boundary(frequency: $0) }
    }

    private enum CodingKeys: String, CodingKey { case lowestGainDB, boundaries }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        lowestGainDB = try values.decode(Double.self, forKey: .lowestGainDB)
        boundaries = try values.decode([Boundary].self, forKey: .boundaries)
        guard !boundaries.isEmpty, Set(boundaries.map(\.id)).count == boundaries.count else {
            throw DecodingError.dataCorruptedError(forKey: .boundaries, in: values,
                                                    debugDescription: "Invalid equalizer boundaries")
        }
        boundaries.sort { $0.frequency < $1.frequency }
    }

    /// Both parts of a split retain the source band's gain.
    @discardableResult
    public mutating func insertBoundary(frequency: Double) -> UUID {
        let index = boundaries.firstIndex { $0.frequency > frequency } ?? boundaries.endIndex
        let gain = index == 0 ? lowestGainDB : boundaries[index - 1].upperGainDB
        let boundary = Boundary(frequency: frequency, upperGainDB: gain)
        boundaries.insert(boundary, at: index)
        return boundary.id
    }

    /// The owner chose to retain the lower band's gain on merge.
    public mutating func removeBoundary(id: UUID) {
        guard boundaries.count > 1 else { return }
        boundaries.removeAll { $0.id == id }
    }

    public mutating func setFrequency(_ frequency: Double, id: UUID) {
        guard let index = boundaries.firstIndex(where: { $0.id == id }) else { return }
        boundaries[index].frequency = frequency
        boundaries.sort { $0.frequency < $1.frequency }
    }

    public mutating func updateNumericValues(effectID: UUID, _ update: (String, inout Double) -> Void) {
        update(EffectAnimationKey.equalizerGain(effectID, boundaryID: nil), &lowestGainDB)
        for index in boundaries.indices {
            update(EffectAnimationKey.equalizerGain(effectID, boundaryID: boundaries[index].id),
                   &boundaries[index].upperGainDB)
        }
    }
}

public extension Project {
    /// The same edit is available to manual controls and Insight. A split copies
    /// the existing band's animation and graph source to the new band.
    @discardableResult
    mutating func insertEqualizerBoundary(objectID: UUID, effectID: UUID, frequency: Double) -> UUID? {
        guard let spaceIndex = spaces.firstIndex(where: { $0.timeline.find(objectID) != nil }),
              let object = findObject(objectID),
              let effect = object.audioEffects.first(where: { $0.id == effectID }),
              case var .equalizer(settings) = effect.settings else { return nil }
        let index = settings.boundaries.firstIndex { $0.frequency > frequency } ?? settings.boundaries.endIndex
        let preceding = index == 0 ? nil : settings.boundaries[index - 1].id
        let sourceKey = EffectAnimationKey.equalizerGain(effectID, boundaryID: preceding)
        let link = spaces[spaceIndex].graph.links.first {
            $0.destination == GraphPort(owner: objectID, key: sourceKey)
        }
        let id = settings.insertBoundary(frequency: frequency)
        let key = EffectAnimationKey.equalizerGain(effectID, boundaryID: id)
        updateObject(objectID) { target in
            guard let index = target.effects.firstIndex(where: { $0.id == effectID }),
                  case var .audio(effect) = target.effects[index] else { return }
            if let track = target.animationTimeline?.properties[sourceKey] {
                target.animationTimeline?.properties[key] = track
            }
            effect.settings = .equalizer(settings)
            target.effects[index] = .audio(effect)
        }
        if let link {
            spaces[spaceIndex].graph.links.append(GraphLink(source: link.source,
                destination: GraphPort(owner: objectID, key: key)))
        }
        return id
    }

    mutating func removeEqualizerBoundary(objectID: UUID, effectID: UUID, boundaryID: UUID) {
        updateObject(objectID) { target in
            guard let index = target.effects.firstIndex(where: { $0.id == effectID }),
                  case var .audio(effect) = target.effects[index],
                  case var .equalizer(settings) = effect.settings,
                  settings.boundaries.count > 1,
                  settings.boundaries.contains(where: { $0.id == boundaryID }) else { return }
            settings.removeBoundary(id: boundaryID)
            target.animationTimeline?.properties.removeValue(
                forKey: EffectAnimationKey.equalizerGain(effectID, boundaryID: boundaryID))
            effect.settings = .equalizer(settings)
            target.effects[index] = .audio(effect)
        }
    }

    mutating func setEqualizerBoundaryFrequency(objectID: UUID, effectID: UUID, boundaryID: UUID, frequency: Double) {
        updateObject(objectID) { target in
            guard let index = target.effects.firstIndex(where: { $0.id == effectID }),
                  case var .audio(effect) = target.effects[index],
                  case var .equalizer(settings) = effect.settings else { return }
            settings.setFrequency(frequency, id: boundaryID)
            effect.settings = .equalizer(settings)
            target.effects[index] = .audio(effect)
        }
    }
}
