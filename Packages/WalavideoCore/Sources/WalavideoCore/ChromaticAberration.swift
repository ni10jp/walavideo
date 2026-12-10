import Foundation

/// A channel's offset in pixels and uniform scale, in the current effect space.
public struct ChromaticAberrationChannel: Codable, Sendable, Equatable, Hashable {
    public var x: Double
    public var y: Double
    public var scalePercent: Double

    public init(x: Double = 0, y: Double = 0, scalePercent: Double = 100) {
        self.x = x
        self.y = y
        self.scalePercent = scalePercent
    }
}

public struct ChromaticAberrationSettings: Codable, Sendable, Equatable, Hashable {
    public var red: ChromaticAberrationChannel
    public var green: ChromaticAberrationChannel
    public var blue: ChromaticAberrationChannel
    /// Percent from the boundary's top-left, or pixels from its center; Y increases downwards.
    public var centerX: Double
    public var centerY: Double
    public var centerUnit: ChromaticCenterUnit

    public init(red: ChromaticAberrationChannel = .init(),
                green: ChromaticAberrationChannel = .init(),
                blue: ChromaticAberrationChannel = .init(),
                centerX: Double = 50, centerY: Double = 50,
                centerUnit: ChromaticCenterUnit = .percentage) {
        self.red = red
        self.green = green
        self.blue = blue
        self.centerX = centerX
        self.centerY = centerY
        self.centerUnit = centerUnit
    }
}

public enum ChromaticCenterUnit: String, Codable, Sendable, CaseIterable, Hashable {
    case percentage, pixels
}

public extension Object {
    /// Convert this effect's own center values and tracks, without changing connected sources.
    mutating func convertChromaticCenterUnit(_ destination: ChromaticCenterUnit,
                                             effectID: UUID, boundarySize: CGSize) {
        var video = videoEffects
        guard let index = video.firstIndex(where: { $0.id == effectID }),
              case var .chromaticAberration(settings) = video[index].settings,
              settings.centerUnit != destination,
              boundarySize.width.isFinite, boundarySize.height.isFinite,
              boundarySize.width > 0, boundarySize.height > 0 else { return }
        let toPixels = destination == .pixels
        func convert(_ value: Double, length: Double) -> Double {
            toPixels ? (value - 50) * length / 100 : value * 100 / length + 50
        }
        settings.centerX = convert(settings.centerX, length: boundarySize.width)
        settings.centerY = convert(settings.centerY, length: boundarySize.height)
        settings.centerUnit = destination
        video[index].settings = .chromaticAberration(settings)
        videoEffects = video
        guard var timeline = animationTimeline else { return }
        for (parameter, length) in [(ChromaticAberrationParameter.centerX, boundarySize.width),
                                    (.centerY, boundarySize.height)] {
            let key = parameter.animationKey(effectID)
            guard var track = timeline.properties[key] else { continue }
            for index in track.values.indices {
                track.values[index].value = convert(track.values[index].value, length: length)
            }
            timeline.properties[key] = track
        }
        animationTimeline = timeline
    }
}

public enum ChromaticAberrationParameter: String, CaseIterable, Sendable {
    case redX, redY, redScale, greenX, greenY, greenScale, blueX, blueY, blueScale, centerX, centerY

    public var keyPath: WritableKeyPath<ChromaticAberrationSettings, Double> {
        switch self {
        case .redX: \.red.x
        case .redY: \.red.y
        case .redScale: \.red.scalePercent
        case .greenX: \.green.x
        case .greenY: \.green.y
        case .greenScale: \.green.scalePercent
        case .blueX: \.blue.x
        case .blueY: \.blue.y
        case .blueScale: \.blue.scalePercent
        case .centerX: \.centerX
        case .centerY: \.centerY
        }
    }

    public func animationKey(_ id: UUID) -> String {
        EffectAnimationKey.prefix(id) + "chromaticAberration." + rawValue
    }
}
