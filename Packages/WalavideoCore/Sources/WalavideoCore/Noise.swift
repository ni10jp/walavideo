import Foundation

public enum NoiseKind: String, Codable, Sendable, CaseIterable, Hashable {
    case random
}

public extension NoiseKind {
    var displayName: String {
        switch self {
        case .random: WStrings.random
        }
    }
}

public enum NoiseCenterUnit: String, Codable, Sendable, CaseIterable, Hashable {
    case percentage, pixels
}

public struct NoiseSettings: Codable, Sendable, Equatable, Hashable {
    public var kind: NoiseKind = .random
    public var isColored: Bool = false
    public var content: ColorContent = .solid(.white)
    public var grainSize: Double = 1
    public var effectStrengthPercent: Double = 100
    public var blendMode: BlendMode = .normal
    public var centerX: Double = 50
    public var centerY: Double = 50
    public var centerUnit: NoiseCenterUnit = .percentage
    /// このフレーム数ごとに、パターンが別のものへ入れ替わる。0なら入れ替わらない。
    public var switchInterval: Double = 0
    /// 入れ替わりの回数から求めたパターンのずれ(px)。保存せず、評価のたびに `resolved` が決める。
    public var shiftX: Double = 0
    public var shiftY: Double = 0

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case kind, isColored, content, grainSize, effectStrengthPercent, blendMode, centerX, centerY, centerUnit, switchInterval
    }

    /// `localTime` 秒時点で何回入れ替わったかから、ずれを決めた設定。同じ時刻・同じ `id` なら必ず同じ結果になる。
    func resolved(id: UUID, localTime: Double, frameRate: Double) -> NoiseSettings {
        var result = self
        guard switchInterval >= 1, frameRate > 0 else { return result }
        let count = (localTime * frameRate / switchInterval).rounded(.down)
        result.shiftX = (SteppedRandom.unit(id: id, stream: 1, index: count) * 65536).rounded()
        result.shiftY = (SteppedRandom.unit(id: id, stream: 2, index: count) * 65536).rounded()
        return result
    }
}

public enum NoiseParameter: String, CaseIterable, Sendable {
    case grainSize, centerX, centerY, switchInterval

    public var keyPath: WritableKeyPath<NoiseSettings, Double> {
        switch self {
        case .grainSize: \.grainSize
        case .centerX: \.centerX
        case .centerY: \.centerY
        case .switchInterval: \.switchInterval
        }
    }

    public func animationKey(_ id: UUID) -> String {
        EffectAnimationKey.prefix(id) + "noise." + rawValue
    }
}

public extension Object {
    /// 中心の単位を切り替える。前段までの境界で換算し、静的値とキーフレームを揃える。
    mutating func convertNoiseCenterUnit(_ destination: NoiseCenterUnit, effectID: UUID, boundarySize: CGSize) {
        var video = videoEffects
        guard let index = video.firstIndex(where: { $0.id == effectID }),
              case var .noise(settings) = video[index].settings,
              settings.centerUnit != destination,
              boundarySize.width.isFinite, boundarySize.height.isFinite,
              boundarySize.width > 0, boundarySize.height > 0 else { return }
        func convert(_ value: Double, length: Double) -> Double {
            destination == .pixels ? (value - 50) * length / 100 : value * 100 / length + 50
        }
        settings.centerX = convert(settings.centerX, length: boundarySize.width)
        settings.centerY = convert(settings.centerY, length: boundarySize.height)
        settings.centerUnit = destination
        video[index].settings = .noise(settings)
        videoEffects = video
        guard var timeline = animationTimeline else { return }
        for (parameter, length) in [(NoiseParameter.centerX, boundarySize.width), (.centerY, boundarySize.height)] {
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
