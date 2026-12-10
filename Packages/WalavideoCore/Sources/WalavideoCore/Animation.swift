import Foundation

/// すべての数値アニメーションで共有するプロパティ識別子。
/// 保存形式では rawValue をキーとして使い、未知の将来キーはそのまま保持する。
public enum AnimatedProperty: String, Codable, Sendable, CaseIterable {
    case shapeWidth
    case shapeHeight
    case shapeAspectRatio
    case cornerRadius
    case cornerRadiusTopLeft
    case cornerRadiusTopRight
    case cornerRadiusBottomLeft
    case cornerRadiusBottomRight
    case polygonSides
    /// 線(`ShapeKind.path`)の線の描き方。
    case strokeWidth
    case dashLength
    case dashGap
    case dashOffset
    case trimStart
    case trimEnd
    case trimOffset
    case partialEffectX
    case partialEffectY
}

/// 共通キーフレーム列で色を識別する接頭辞。
/// 映像エフェクトでは `effect.<エフェクトID>.color` を rawValue にする。
public struct AnimatedColorTarget: RawRepresentable, Codable, Sendable, Hashable {
    public let rawValue: String

    public init(rawValue: String) { self.rawValue = rawValue }

}

/// カラーピッカーで独立して保持する色モデル。
public enum AnimatedColorModel: String, Codable, Sendable, CaseIterable {
    case oklch
    case hsb
    case rgb

    public var componentNames: [String] {
        switch self {
        case .oklch: ["lightness", "chroma", "hue"]
        case .hsb: ["hue", "saturation", "brightness"]
        case .rgb: ["red", "green", "blue"]
        }
    }

    public func propertyKeys(for target: AnimatedColorTarget) -> [String] {
        componentNames.map { "\(target.rawValue).\(rawValue).\($0)" }
    }
}

public extension AnimatedColorTarget {
    var alphaPropertyKey: String { "\(rawValue).alpha" }

    // A colour part keeps every keyframe of its contents under its own name, so the part moves
    // between effects and variables with its keyframes.
    var gradientCenterX: String { "\(rawValue).gradient.centerX" }
    var gradientCenterY: String { "\(rawValue).gradient.centerY" }
    var gradientAngle: String { "\(rawValue).gradient.angle" }
    var gradientWidth: String { "\(rawValue).gradient.width" }
    var gradientHeight: String { "\(rawValue).gradient.height" }
    var patternSize: String { "\(rawValue).pattern.size" }
    var patternPositionX: String { "\(rawValue).pattern.positionX" }
    var patternPositionY: String { "\(rawValue).pattern.positionY" }
    var patternAngle: String { "\(rawValue).pattern.angle" }
    func patternColor(_ index: Int) -> AnimatedColorTarget {
        AnimatedColorTarget(rawValue: "\(rawValue).pattern.color.\(index)")
    }

    func patternColorIndex(of target: AnimatedColorTarget) -> Int? {
        let prefix = "\(rawValue).pattern.color."
        guard target.rawValue.hasPrefix(prefix) else { return nil }
        return Int(target.rawValue.dropFirst(prefix.count))
    }
    var mediaKey: String { "\(rawValue).media" }
    func gradientStopPosition(_ stopID: UUID) -> String { "\(rawValue).gradient.stop.\(stopID.uuidString).position" }
    func gradientStopColor(_ stopID: UUID) -> AnimatedColorTarget {
        AnimatedColorTarget(rawValue: "\(rawValue).gradient.stop.\(stopID.uuidString).color")
    }

    /// The stop a target under this colour part names.
    func gradientStopID(of target: AnimatedColorTarget) -> UUID? {
        let prefix = "\(rawValue).gradient.stop."
        guard target.rawValue.hasPrefix(prefix), target.rawValue.hasSuffix(".color") else { return nil }
        return UUID(uuidString: String(target.rawValue.dropFirst(prefix.count).dropLast(".color".count)))
    }
}

private extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}

// MARK: - オブジェクト共通キーフレーム

/// 中間キーフレームの値を直接保持するか、前後の手動値から算出するか。
public enum KeyframeValueMode: String, Codable, Sendable, CaseIterable {
    case manual
    case automatic
}

/// カスタムモーションカーブの制御点。座標は正規化値（0...1 が標準範囲）。
/// Y はオーバーシュートを許可するためクランプしない。
public struct MotionCoordinate: Codable, Sendable, Equatable, Hashable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

public enum MotionHandleMode: String, Codable, Sendable, CaseIterable {
    case independent
    case smooth
    case symmetric
}

/// ハンドル座標はアンカーからの相対値ではなく、編集面上の絶対座標として保存する。
/// 描画・評価時の時間単調化はコピーに対して行い、この生データを変更しない。
public struct MotionCurvePoint: Identifiable, Codable, Sendable, Equatable, Hashable {
    public var id: UUID
    public var anchor: MotionCoordinate
    public var incomingHandle: MotionCoordinate?
    public var outgoingHandle: MotionCoordinate?
    public var handleMode: MotionHandleMode

    public init(
        id: UUID = UUID(),
        anchor: MotionCoordinate,
        incomingHandle: MotionCoordinate? = nil,
        outgoingHandle: MotionCoordinate? = nil,
        handleMode: MotionHandleMode = .smooth
    ) {
        self.id = id
        self.anchor = anchor
        self.incomingHandle = incomingHandle
        self.outgoingHandle = outgoingHandle
        self.handleMode = handleMode
    }
}

/// 任意個のアンカーを持つカスタムモーションカーブ。
public struct MotionCurve: Codable, Sendable, Equatable, Hashable {
    public var points: [MotionCurvePoint]

    public init(points: [MotionCurvePoint] = MotionCurve.defaultPoints) {
        self.points = points
        ensureEndpoints()
    }

    /// Accept explicit editing data without inserting or changing points.
    public init?(validating points: [MotionCurvePoint]) {
        guard points.count >= 2,
              points.first?.anchor == MotionCoordinate(x: 0, y: 0),
              points.last?.anchor == MotionCoordinate(x: 1, y: 1),
              points.first?.incomingHandle == nil, points.last?.outgoingHandle == nil,
              Set(points.map(\.id)).count == points.count,
              zip(points, points.dropFirst()).allSatisfy({ pair in pair.0.anchor.x <= pair.1.anchor.x }),
              points.allSatisfy({ point in
                  [point.anchor, point.incomingHandle, point.outgoingHandle].compactMap { $0 }
                      .allSatisfy { $0.x.isFinite && $0.y.isFinite }
              }) else { return nil }
        self.points = points
    }

    public static let defaultPoints: [MotionCurvePoint] = [
        MotionCurvePoint(
            anchor: MotionCoordinate(x: 0, y: 0),
            outgoingHandle: MotionCoordinate(x: 1.0 / 3.0, y: 1.0 / 3.0)
        ),
        MotionCurvePoint(
            anchor: MotionCoordinate(x: 1, y: 1),
            incomingHandle: MotionCoordinate(x: 2.0 / 3.0, y: 2.0 / 3.0)
        ),
    ]

    public static let linear = MotionCurve()

    /// 標準カーブからカスタムへ移る際の決定論的な初期形状。
    public static func approximating(_ preset: ObjectAnimationCurvePreset) -> MotionCurve {
        switch preset {
        case .none:
            return MotionCurve(points: [
                MotionCurvePoint(
                    anchor: MotionCoordinate(x: 0, y: 0),
                    outgoingHandle: MotionCoordinate(x: 1.0 / 3.0, y: 0)
                ),
                MotionCurvePoint(
                    anchor: MotionCoordinate(x: 1, y: 0),
                    incomingHandle: MotionCoordinate(x: 2.0 / 3.0, y: 0),
                    outgoingHandle: MotionCoordinate(x: 1, y: 1.0 / 3.0),
                    handleMode: .independent
                ),
                MotionCurvePoint(
                    anchor: MotionCoordinate(x: 1, y: 1),
                    incomingHandle: MotionCoordinate(x: 1, y: 2.0 / 3.0)
                ),
            ])
        case .linear, .custom:
            return .linear
        case .decelerate, .accelerate, .accelerateDecelerate, .decelerateAccelerate:
            // Hermite handles from the exact speed at evenly spaced anchors.
            let xs = [0, 0.25, 0.5, 0.75, 1.0]
            return MotionCurve(points: xs.indices.map { index in
                let x = xs[index]
                let y = preset.progress(x, customCurve: nil)
                let slope = preset.speed(x)
                func handle(toward neighbor: Double) -> MotionCoordinate {
                    let dx = (neighbor - x) / 3
                    return MotionCoordinate(x: x + dx, y: y + slope * dx)
                }
                return MotionCurvePoint(
                    anchor: MotionCoordinate(x: x, y: y),
                    incomingHandle: index > 0 ? handle(toward: xs[index - 1]) : nil,
                    outgoingHandle: index < xs.count - 1 ? handle(toward: xs[index + 1]) : nil)
            })
        }
    }

    public mutating func ensureEndpoints() {
        if points.isEmpty { points = Self.defaultPoints }
        // 同じXの点は定義順を保つ。同時刻評価で「後の枝」を選ぶ根拠になる。
        points = points.enumerated().sorted { lhs, rhs in
            if lhs.element.anchor.x == rhs.element.anchor.x {
                return lhs.offset < rhs.offset
            }
            return lhs.element.anchor.x < rhs.element.anchor.x
        }.map { $0.element }
        if points.first?.anchor.x != 0 {
            points.insert(MotionCurvePoint(anchor: MotionCoordinate(x: 0, y: 0)), at: 0)
        }
        if points.last?.anchor.x != 1 {
            points.append(MotionCurvePoint(anchor: MotionCoordinate(x: 1, y: 1)))
        }
        points[0].anchor = MotionCoordinate(x: 0, y: 0)
        points[points.count - 1].anchor = MotionCoordinate(x: 1, y: 1)
        points[0].incomingHandle = nil
        points[points.count - 1].outgoingHandle = nil
    }

    /// ハンドルの生座標は保持したまま、評価用だけを時間単調にして進行率を返す。
    public func value(at input: Double) -> Double {
        var normalized = self
        normalized.ensureEndpoints()
        return normalized.evaluatedValue(at: input)
    }

    /// Sample the same curve as individual evaluations, normalizing the anchors once.
    public func sampledValues(intervals: Int) -> [Double] {
        precondition(intervals > 0)
        var normalized = self
        normalized.ensureEndpoints()
        return (0...intervals).map { normalized.evaluatedValue(at: Double($0) / Double(intervals)) }
    }

    fileprivate func evaluatedValue(at input: Double) -> Double {
        let target = input.clamped(to: 0...1)
        let anchors = points

        // 同一時刻のアンカーでは、後に定義された枝を採用する。
        if let exact = anchors.last(where: { abs($0.anchor.x - target) <= 1e-12 }) {
            return exact.anchor.y
        }
        guard let segment = (0..<(anchors.count - 1)).first(where: {
            target > anchors[$0].anchor.x && target < anchors[$0 + 1].anchor.x
        }) else {
            return target <= 0 ? anchors[0].anchor.y : anchors[anchors.count - 1].anchor.y
        }

        let from = anchors[segment]
        let to = anchors[segment + 1]
        let lowerX = from.anchor.x
        let upperX = to.anchor.x
        if upperX <= lowerX { return to.anchor.y }

        let raw1 = from.outgoingHandle ?? from.anchor
        let raw2 = to.incomingHandle ?? to.anchor
        let x1 = raw1.x.clamped(to: lowerX...upperX)
        // 交差したハンドルは評価用コピーだけを前方向へ畳む。
        let x2 = raw2.x.clamped(to: x1...upperX)
        let targetInSegment = (target - lowerX) / (upperX - lowerX)
        let c1x = (x1 - lowerX) / (upperX - lowerX)
        let c2x = (x2 - lowerX) / (upperX - lowerX)

        var low = 0.0
        var high = 1.0
        for _ in 0..<28 {
            let t = (low + high) / 2
            if Self.cubic(t, a: c1x, b: c2x, end: 1) < targetInSegment {
                low = t
            } else {
                high = t
            }
        }
        let t = (low + high) / 2
        return Self.cubic(t, start: from.anchor.y, a: raw1.y, b: raw2.y, end: to.anchor.y)
    }

    private static func cubic(_ t: Double, start: Double = 0, a: Double, b: Double, end: Double) -> Double {
        let inverse = 1 - t
        return inverse * inverse * inverse * start
            + 3 * inverse * inverse * t * a
            + 3 * inverse * t * t * b
            + t * t * t * end
    }
}

/// 区間で現在有効なカーブ。カスタムの生データは別フィールドに保持する。
public enum ObjectAnimationCurvePreset: Codable, Sendable, Equatable, Hashable {
    /// Stored legacy name. The interval holds its value, then switches at the next point.
    case none
    case linear
    case decelerate(Int)
    case accelerate(Int)
    case accelerateDecelerate(Int)
    case decelerateAccelerate(Int)
    case custom

    public static let defaultCurve: ObjectAnimationCurvePreset = .linear

    public var displayName: String {
        switch self {
        case .none: WStrings.animationSwitch
        case .linear: WStrings.linear
        case let .decelerate(strength): WStrings.decelerateValue(String(describing: strength.clamped(to: 1...10)))
        case let .accelerate(strength): WStrings.accelerateValue(String(describing: strength.clamped(to: 1...10)))
        case let .accelerateDecelerate(strength):
            WStrings.accelerateDecelerateValue(String(describing: strength.clamped(to: 1...10)))
        case let .decelerateAccelerate(strength):
            WStrings.decelerateAccelerateValue(String(describing: strength.clamped(to: 1...10)))
        case .custom: WStrings.custom
        }
    }

    func progress(_ input: Double, customCurve: MotionCurve?) -> Double {
        let t = input.clamped(to: 0...1)
        switch self {
        case .none: return 0
        case .linear: return t
        case .decelerate, .accelerate, .accelerateDecelerate, .decelerateAccelerate:
            return motion(t).progress
        case .custom:
            return (customCurve ?? .linear).value(at: t)
        }
    }

    /// d(progress)/d(time) of a physical preset.
    fileprivate func speed(_ input: Double) -> Double {
        motion(input.clamped(to: 0...1)).speed
    }

    private func motion(_ t: Double) -> (progress: Double, speed: Double) {
        switch self {
        case let .decelerate(strength):
            return JerkLimitedMotion.braking(strength).state(at: t)
        case let .accelerate(strength):
            let mirrored = JerkLimitedMotion.braking(strength).state(at: 1 - t)
            return (1 - mirrored.progress, mirrored.speed)
        case let .accelerateDecelerate(strength):
            return JerkLimitedMotion.accelerateDecelerate(strength).state(at: t)
        case let .decelerateAccelerate(strength):
            return JerkLimitedMotion.decelerateAccelerate(strength).state(at: t)
        case .none, .linear, .custom:
            return (t, 1)
        }
    }
}

/// Motion whose jerk is piecewise constant, so acceleration changes continuously
/// and speed follows an S-shape. Progress is distance travelled over the whole distance.
private struct JerkLimitedMotion: Sendable, Equatable {
    struct Segment: Sendable, Equatable {
        let jerk: Double
        let duration: Double
    }
    let initialSpeed: Double
    /// (jerk, duration); durations sum to 1.
    let segments: [Segment]

    /// Each speed change ramps acceleration up for a third of its time, holds it, then ramps down.
    private static func change(_ duration: Double, sign: Double) -> [Segment] {
        [Segment(jerk: sign, duration: duration / 3), Segment(jerk: 0, duration: duration / 3),
         Segment(jerk: -sign, duration: duration / 3)]
    }

    /// Speed lost or gained by `change(duration:)` with unit jerk.
    private static func speedChange(_ duration: Double) -> Double {
        let ramp = duration / 3
        return ramp * (duration - ramp)
    }

    private static func fraction(_ strength: Int) -> Double {
        Double(strength.clamped(to: 1...10)) / 10
    }

    /// Cruises, then brakes to rest. Strength is the share of time spent braking.
    static func braking(_ strength: Int) -> Self {
        let duration = fraction(strength)
        return Self(initialSpeed: speedChange(duration),
            segments: [Segment(jerk: 0, duration: 1 - duration)] + change(duration, sign: -1))
    }

    /// Starts at rest, speeds up, cruises, then brakes to rest. Strength is the share of time changing speed.
    static func accelerateDecelerate(_ strength: Int) -> Self {
        let duration = fraction(strength) / 2
        return Self(initialSpeed: 0,
            segments: change(duration, sign: 1) + [Segment(jerk: 0, duration: 1 - duration * 2)] + change(duration, sign: -1))
    }

    /// Slows down toward the middle, then regains the starting speed.
    /// Strength is how much speed is lost; 10 comes momentarily to rest.
    static func decelerateAccelerate(_ strength: Int) -> Self {
        Self(initialSpeed: speedChange(0.5) / fraction(strength),
            segments: change(0.5, sign: -1) + change(0.5, sign: 1))
    }

    func raw(at t: Double) -> (position: Double, speed: Double) {
        var position = 0.0, speed = initialSpeed, acceleration = 0.0, elapsed = 0.0
        for segment in segments where elapsed < t {
            let dt = min(segment.duration, t - elapsed)
            position += speed * dt + acceleration * dt * dt / 2 + segment.jerk * dt * dt * dt / 6
            speed += acceleration * dt + segment.jerk * dt * dt / 2
            acceleration += segment.jerk * dt
            elapsed += segment.duration
        }
        return (position, speed)
    }

    func state(at t: Double) -> (progress: Double, speed: Double) {
        let distance = raw(at: 1).position
        let current = raw(at: t)
        return (current.position / distance, current.speed / distance)
    }
}

public struct ObjectKeyframe: Identifiable, Codable, Sendable, Equatable, Hashable {
    public var id: UUID
    /// オブジェクト開始を 0 とする整数フレーム。
    public var frame: Int

    public init(id: UUID = UUID(), frame: Int) {
        self.id = id
        self.frame = frame
    }
}

public struct ObjectKeyframeValue: Codable, Sendable, Equatable, Hashable {
    public var keyframeID: UUID
    public var value: Double
    public var mode: KeyframeValueMode

    public init(keyframeID: UUID, value: Double, mode: KeyframeValueMode = .manual) {
        self.keyframeID = keyframeID
        self.value = value
        self.mode = mode
    }
}

/// One property track with its points resolved. Evaluation is a binary search and the interval curve.
public struct PreparedAnimationTrack: Sendable, Equatable {
    fileprivate enum Curve: Sendable, Equatable {
        case hold, linear
        case custom(MotionCurve)
        case physical(JerkLimitedMotion, distance: Double, reversed: Bool)

        init(_ interval: ObjectAnimationInterval) {
            switch interval.preset {
            case .none: self = .hold
            case .linear: self = .linear
            case .custom:
                var curve = interval.customCurve ?? .linear
                curve.ensureEndpoints()
                self = .custom(curve)
            case let .decelerate(strength):
                self = Self.physical(.braking(strength))
            case let .accelerate(strength):
                self = Self.physical(.braking(strength), reversed: true)
            case let .accelerateDecelerate(strength):
                self = Self.physical(.accelerateDecelerate(strength))
            case let .decelerateAccelerate(strength):
                self = Self.physical(.decelerateAccelerate(strength))
            }
        }

        private static func physical(_ motion: JerkLimitedMotion, reversed: Bool = false) -> Self {
            .physical(motion, distance: motion.raw(at: 1).position, reversed: reversed)
        }

        func progress(_ input: Double) -> Double {
            let t = input.clamped(to: 0...1)
            switch self {
            case .hold: return 0
            case .linear: return t
            case let .custom(curve): return curve.evaluatedValue(at: t)
            case let .physical(motion, distance, reversed):
                let progress = motion.raw(at: reversed ? 1 - t : t).position / distance
                return reversed ? 1 - progress : progress
            }
        }
    }

    let frames: [Double]
    let values: [Double]
    fileprivate let intervals: [Curve]
    var method: ObjectAnimationMethod? = nil
    var duration: Double = 0
    var phase: Double = 0

    /// Every point holds one value, so every curve between them gives that value.
    var isConstant: Bool { values.allSatisfy { $0 == values[0] } }

    public func value(at localFrame: Double) -> Double {
        if let method { return methodValue(at: localFrame, method: method) }
        guard let first = frames.first else { return values[0] }
        if localFrame <= first { return values[0] }
        if !(localFrame < frames[frames.count - 1]) { return values[values.count - 1] }
        var next = 1
        if frames.count > 2 {
            var upper = frames.count - 1
            while next < upper {
                let middle = (next + upper) / 2
                if frames[middle] <= localFrame { next = middle + 1 } else { upper = middle }
            }
        }
        let from = next - 1
        let interval = intervals[from]
        if case .hold = interval { return values[from] }
        let raw = (localFrame - frames[from]) / max(1, frames[next] - frames[from])
        return values[from] + (values[next] - values[from]) * interval.progress(raw)
    }
}

extension PreparedAnimationTrack {
    /// 中間点を使わない種類の評価。`values` は反復なら [A, B]、登場・退場なら
    /// [登場時の値, 保持値, 退場時の値]、`intervals` は上のIDの順に対応する。
    fileprivate func methodValue(at localFrame: Double, method: ObjectAnimationMethod) -> Double {
        switch method {
        case let .cycle(period):
            let length = max(1, period.frames(in: duration))
            var position = (phase + 2 * localFrame / length).truncatingRemainder(dividingBy: 2)
            if position < 0 { position += 2 }
            return values[0] + (values[1] - values[0]) * shape(intervals[0], position <= 1 ? position : 2 - position)
        case let .stage(entrance, exit):
            var value = values[1]
            if let entrance {
                let start = entrance.time.frames(in: duration)
                value = ramp(from: values[0], to: values[1], intervals[0], localFrame, start: start, length: entrance.duration)
            }
            if let exit {
                let start = duration - exit.time.frames(in: duration) - exit.duration
                if localFrame >= start {
                    value = ramp(from: values[1], to: values[2], intervals[1], localFrame, start: start, length: exit.duration)
                }
            }
            return value
        }
    }

    private func ramp(from: Double, to: Double, _ interval: Curve,
                      _ frame: Double, start: Double, length: Double) -> Double {
        let progress = min(1, max(0, (frame - start) / max(length, .leastNonzeroMagnitude)))
        return from + (to - from) * shape(interval, progress)
    }

    private func shape(_ interval: Curve, _ progress: Double) -> Double {
        if case .hold = interval { return progress >= 1 ? 1 : 0 }
        return interval.progress(progress)
    }

    /// 時刻0で最初の値になる位相（0…1の往路上の位置）。カーブの逆は二分探索で求める。
    fileprivate static func cyclePhase(first: Double, a: Double, b: Double, curve: Curve) -> Double {
        guard a != b else { return 0 }
        let target = min(1, max(0, (first - a) / (b - a)))
        if target == 0 || target == 1 { return target }
        if case .hold = curve { return 0 }
        var lower = 0.0
        var upper = 1.0
        for _ in 0..<32 {
            let middle = (lower + upper) / 2
            if curve.progress(middle) < target { lower = middle } else { upper = middle }
        }
        return (lower + upper) / 2
    }
}

public struct ObjectAnimationInterval: Codable, Sendable, Equatable, Hashable {
    public var fromKeyframeID: UUID
    public var preset: ObjectAnimationCurvePreset
    /// 標準カーブへ戻した後も捨てず、再びカスタムを選んだとき復元する。
    public var customCurve: MotionCurve?

    public init(
        fromKeyframeID: UUID,
        preset: ObjectAnimationCurvePreset = .defaultCurve,
        customCurve: MotionCurve? = nil
    ) {
        self.fromKeyframeID = fromKeyframeID
        self.preset = preset
        self.customCurve = customCurve
    }

    public mutating func select(_ newPreset: ObjectAnimationCurvePreset) {
        if newPreset == .custom, customCurve == nil {
            customCurve = .approximating(preset)
        }
        preset = newPreset
    }

    public func progress(_ input: Double) -> Double {
        preset.progress(input, customCurve: customCurve)
    }
}

public struct ObjectPropertyAnimation: Codable, Sendable, Equatable {
    public var values: [ObjectKeyframeValue]
    public var intervals: [ObjectAnimationInterval]
    public var method: ObjectAnimationMethod?
    /// 「登場」または「退場」だけを使う間、以前に設定した反対側の効果時間とタイミングを保持する。
    var inactiveStageTiming: AnimationStageTiming?

    public var kind: ObjectAnimationKind { method?.kind ?? .keyframes }

    public init(values: [ObjectKeyframeValue] = [], intervals: [ObjectAnimationInterval] = [],
                method: ObjectAnimationMethod? = nil) {
        self.values = values
        self.intervals = intervals
        self.method = method
    }

    public func storedValue(for keyframeID: UUID) -> ObjectKeyframeValue? {
        values.first { $0.keyframeID == keyframeID }
    }

    public func interval(from keyframeID: UUID) -> ObjectAnimationInterval? {
        intervals.first { $0.fromKeyframeID == keyframeID }
    }

    /// Automatic values interpolate manual anchors; their stored values are not anchors.
    public var constantValue: Double? {
        let manual = values.lazy.filter { $0.mode == .manual }
        guard let first = manual.first, manual.allSatisfy({ $0.value == first.value }) else { return nil }
        return first.value
    }
}

/// Evaluates an object's fields at one frame using the same index for their shared points.
struct AnimationFrameSampler {
    let timeline: ObjectAnimationTimeline
    let frame: Double
    private let pointIndices: [UUID: Int]?

    init(_ timeline: ObjectAnimationTimeline, frame: Double) {
        self.timeline = timeline
        self.frame = frame
        var indices = [UUID: Int](minimumCapacity: timeline.keyframes.count)
        var previousFrame: Double?
        for (index, point) in timeline.keyframes.enumerated() {
            let frame = Double(point.frame)
            guard previousFrame.map({ $0 < frame }) ?? true,
                  indices.updateValue(index, forKey: point.id) == nil else {
                pointIndices = nil
                return
            }
            previousFrame = frame
        }
        pointIndices = indices
    }

    func value(for key: String) -> Double? {
        guard let track = timeline.properties[key] else { return nil }
        return value(in: track)
    }

    private func value(in track: ObjectPropertyAnimation) -> Double {
        guard track.method == nil, let pointIndices else { return timeline.preparedTrack(track).value(at: frame) }
        var previous: (index: Int, point: ObjectKeyframeValue)?
        var next: (index: Int, point: ObjectKeyframeValue)?
        for point in track.values {
            guard let index = pointIndices[point.keyframeID] else { continue }
            if !(frame < Double(timeline.keyframes[index].frame)) {
                if previous.map({ $0.index < index }) ?? true { previous = (index, point) }
            } else if next.map({ $0.index > index }) ?? true {
                next = (index, point)
            }
        }
        func resolved(_ entry: (index: Int, point: ObjectKeyframeValue)) -> Double {
            guard entry.point.mode == .automatic, entry.index > 0,
                  entry.index < timeline.keyframes.count - 1 else { return entry.point.value }
            var left: (index: Int, point: ObjectKeyframeValue)?
            var right: (index: Int, point: ObjectKeyframeValue)?
            for point in track.values where point.mode == .manual {
                guard let index = pointIndices[point.keyframeID] else { continue }
                if index < entry.index {
                    if left.map({ $0.index < index }) ?? true { left = (index, point) }
                } else if index > entry.index, right.map({ $0.index > index }) ?? true {
                    right = (index, point)
                }
            }
            guard let left, let right else { return entry.point.value }
            let start = timeline.keyframes[left.index]
            let end = timeline.keyframes[right.index]
            return track.interpolatedAutomaticValue(at: timeline.keyframes[entry.index].frame,
                from: start, value: left.point.value, to: end, value: right.point.value)
        }
        guard let previous else { return next.map(resolved) ?? track.values.first?.value ?? 0 }
        let previousValue = resolved(previous)
        guard let next else { return previousValue }
        let start = timeline.keyframes[previous.index]
        let firstFrame = Double(start.frame)
        let lastFrame = Double(timeline.keyframes[next.index].frame)
        let interval = track.interval(from: start.id).map(PreparedAnimationTrack.Curve.init) ?? .linear
        if case .hold = interval { return previousValue }
        let raw = (frame - firstFrame) / max(1, lastFrame - firstFrame)
        return previousValue + (resolved(next) - previousValue) * interval.progress(raw)
    }
}

private extension ObjectPropertyAnimation {
    func interpolatedAutomaticValue(at frame: Int, from start: ObjectKeyframe, value leftValue: Double,
                                    to end: ObjectKeyframe, value rightValue: Double) -> Double {
        let span = max(1, end.frame - start.frame)
        let raw = Double(frame - start.frame) / Double(span)
        let curve = interval(from: start.id) ?? ObjectAnimationInterval(fromKeyframeID: start.id)
        return leftValue + (rightValue - leftValue) * curve.progress(raw)
    }
}

/// 1 オブジェクト内の全数値プロパティが共有するキーフレーム列。
public struct ObjectAnimationTimeline: Codable, Sendable, Equatable {
    public var keyframes: [ObjectKeyframe]
    /// キーは `AnimatedProperty.rawValue`。未知の将来キーも保持する。
    public var properties: [String: ObjectPropertyAnimation]
    /// 塗り／枠線ごとの選択中モデル。
    public var colorModels: [String: AnimatedColorModel]

    public init(
        durationFrame: Int,
        properties: [String: ObjectPropertyAnimation] = [:],
        colorModels: [String: AnimatedColorModel] = [:]
    ) {
        let end = max(1, durationFrame)
        keyframes = [ObjectKeyframe(frame: 0), ObjectKeyframe(frame: end)]
        self.properties = properties
        self.colorModels = colorModels
    }

    public init(
        keyframes: [ObjectKeyframe],
        properties: [String: ObjectPropertyAnimation],
        colorModels: [String: AnimatedColorModel] = [:]
    ) {
        self.keyframes = keyframes
        self.properties = properties
        self.colorModels = colorModels
    }

    public func colorModel(for target: AnimatedColorTarget) -> AnimatedColorModel {
        colorModels[target.rawValue] ?? .oklch
    }

    public mutating func setColorModel(
        _ model: AnimatedColorModel,
        for target: AnimatedColorTarget
    ) {
        colorModels[target.rawValue] = model
    }

    public mutating func normalize(durationFrame: Int) {
        let end = max(1, durationFrame)
        keyframes.sort {
            if $0.frame == $1.frame { return $0.id.uuidString < $1.id.uuidString }
            return $0.frame < $1.frame
        }
        if keyframes.isEmpty {
            keyframes = [ObjectKeyframe(frame: 0), ObjectKeyframe(frame: end)]
        }
        if keyframes.first?.frame != 0 { keyframes.insert(ObjectKeyframe(frame: 0), at: 0) }
        keyframes[0].frame = 0
        if keyframes.count == 1 { keyframes.append(ObjectKeyframe(frame: end)) }
        keyframes[keyframes.count - 1].frame = end

        let validIDs = Set(keyframes.map(\.id))
        for key in properties.keys {
            guard var track = properties[key], track.method == nil else { continue }
            track.values.removeAll { !validIDs.contains($0.keyframeID) }
            let used = Set(track.values.map(\.keyframeID))
            let points = keyframes.filter { used.contains($0.id) }
            let starts = Set(points.dropLast().map(\.id))
            track.intervals.removeAll { !starts.contains($0.fromKeyframeID) }
            for point in points.dropLast() where track.interval(from: point.id) == nil {
                track.intervals.append(ObjectAnimationInterval(fromKeyframeID: point.id))
            }
            properties[key] = track
        }
    }

    public mutating func ensureProperty(_ key: String, fallback: Double, durationFrame: Int) {
        normalize(durationFrame: durationFrame)
        guard properties[key] == nil else { return }
        properties[key] = ObjectPropertyAnimation(
            values: keyframes.map { ObjectKeyframeValue(keyframeID: $0.id, value: fallback) },
            intervals: keyframes.dropLast().map { ObjectAnimationInterval(fromKeyframeID: $0.id) }
        )
    }

    /// The property owns references and values, never the shared point times.
    public func points(for propertyKey: String) -> [ObjectKeyframe] {
        let used = Set(properties[propertyKey]?.values.map(\.keyframeID) ?? [])
        return keyframes.filter { used.contains($0.id) }
    }

    /// Names use the object's shared time order, independent of property references.
    public func pointName(_ point: ObjectKeyframe) -> String {
        if point.id == keyframes.first?.id { return WStrings.animationStartPoint }
        if point.id == keyframes.last?.id { return WStrings.animationEndPoint }
        let number = keyframes.prefix { $0.frame < point.frame }.count
        return WStrings.animationIntermediatePoint(number.formatted())
    }

    /// The closest interval is also used before the first and after the last point.
    public func intervalPoints(at frame: Double, propertyKey: String? = nil) -> [ObjectKeyframe] {
        let points = propertyKey.map { self.points(for: $0) } ?? keyframes
        guard points.count >= 2 else { return points }
        let upper = points.dropFirst().firstIndex { Double($0.frame) > frame }
            ?? points.index(before: points.endIndex)
        return [points[upper - 1], points[upper]]
    }

    @discardableResult
    public mutating func setValue(_ value: Double, for propertyKey: String, keyframeID: UUID) -> Bool {
        guard value.isFinite, var track = properties[propertyKey],
              let index = track.values.firstIndex(where: { $0.keyframeID == keyframeID }) else { return false }
        track.values[index].value = value
        track.values[index].mode = .manual
        properties[propertyKey] = track
        return true
    }

    @discardableResult
    public mutating func addValue(for propertyKey: String, keyframeID: UUID) -> Bool {
        guard var track = properties[propertyKey], track.method == nil,
              let point = keyframes.first(where: { $0.id == keyframeID }),
              track.storedValue(for: keyframeID) == nil else { return false }
        let value = self.value(in: track, at: Double(point.frame))
        let previous = points(for: propertyKey).last { $0.frame < point.frame }
        let curve = previous.flatMap { track.interval(from: $0.id) }
        track.values.append(ObjectKeyframeValue(keyframeID: keyframeID, value: value))
        track.intervals.append(ObjectAnimationInterval(fromKeyframeID: keyframeID,
            preset: curve?.preset ?? .linear, customCurve: curve?.customCurve))
        properties[propertyKey] = track
        normalize(durationFrame: keyframes.last?.frame ?? 1)
        return true
    }

    @discardableResult
    public mutating func removeValue(for propertyKey: String, keyframeID: UUID) -> Bool {
        guard canRemoveValue(for: propertyKey, keyframeID: keyframeID),
              var track = properties[propertyKey] else { return false }
        track.values.removeAll { $0.keyframeID == keyframeID }
        track.intervals.removeAll { $0.fromKeyframeID == keyframeID }
        properties[propertyKey] = track
        normalize(durationFrame: keyframes.last?.frame ?? 1)
        return true
    }

    public func canRemoveValue(for propertyKey: String, keyframeID: UUID) -> Bool {
        guard let track = properties[propertyKey], track.method == nil else { return false }
        return track.values.count > 2 && track.storedValue(for: keyframeID) != nil
            && keyframeID != keyframes.first?.id && keyframeID != keyframes.last?.id
    }

    @discardableResult
    public mutating func replaceReference(for propertyKey: String, from sourceID: UUID, to targetID: UUID) -> Bool {
        guard var track = properties[propertyKey],
              let index = track.values.firstIndex(where: { $0.keyframeID == sourceID }),
              track.storedValue(for: targetID) == nil,
              let target = keyframes.first(where: { $0.id == targetID }) else { return false }
        let points = points(for: propertyKey)
        guard let position = points.firstIndex(where: { $0.id == sourceID }),
              position == 0 || points[position - 1].frame < target.frame,
              position == points.count - 1 || target.frame < points[position + 1].frame else { return false }
        if sourceID == keyframes.first?.id || sourceID == keyframes.last?.id {
            // Keep the endpoint's value when its row selects an unused interior point.
            var value = track.values[index]
            value.keyframeID = targetID
            track.values.append(value)
            let from = position == 0 ? sourceID : points[position - 1].id
            let curve = track.interval(from: from)
            track.intervals.append(ObjectAnimationInterval(fromKeyframeID: targetID,
                preset: curve?.preset ?? .linear, customCurve: curve?.customCurve))
        } else {
            track.values[index].keyframeID = targetID
            for index in track.intervals.indices where track.intervals[index].fromKeyframeID == sourceID {
                track.intervals[index].fromKeyframeID = targetID
            }
        }
        properties[propertyKey] = track
        return true
    }

    public mutating func mergeProperties(
        from incoming: ObjectAnimationTimeline,
        durationFrame: Int
    ) {
        let duration = max(1, durationFrame)
        normalize(durationFrame: duration)
        var source = incoming
        source.normalize(durationFrame: duration)

        for keyframe in source.keyframes.dropFirst().dropLast()
        where !keyframes.contains(where: { $0.frame == keyframe.frame }) {
            _ = addKeyframe(frame: keyframe.frame, durationFrame: duration)
        }

        let destinationIDs = Dictionary(uniqueKeysWithValues: keyframes.map { ($0.frame, $0.id) })
        let sourceFrames = Dictionary(uniqueKeysWithValues: source.keyframes.map { ($0.id, $0.frame) })
        for (key, track) in source.properties {
            if track.method != nil {
                properties[key] = track
                continue
            }
            func destination(_ id: UUID) -> UUID? { sourceFrames[id].flatMap { destinationIDs[$0] } }
            properties[key] = ObjectPropertyAnimation(
                values: track.values.compactMap { entry in
                    guard let id = destination(entry.keyframeID) else { return nil }
                    return ObjectKeyframeValue(keyframeID: id, value: entry.value, mode: entry.mode)
                },
                intervals: track.intervals.compactMap { interval in
                    guard let id = destination(interval.fromKeyframeID) else { return nil }
                    return ObjectAnimationInterval(fromKeyframeID: id,
                        preset: interval.preset, customCurve: interval.customCurve)
                })
        }
        for (target, model) in source.colorModels where colorModels[target] == nil {
            colorModels[target] = model
        }
        normalize(durationFrame: duration)
    }

    /// Creates an intermediate point and controls for already animated properties.
    @discardableResult
    public mutating func addIntermediatePoint(frame: Int, durationFrame: Int) -> UUID? {
        guard let id = addKeyframe(frame: frame, durationFrame: durationFrame) else { return nil }
        for key in properties.keys {
            addValue(for: key, keyframeID: id)
        }
        return id
    }

    /// Inserts a shared time without property edits, as required by transfer and split.
    @discardableResult
    public mutating func addKeyframe(frame: Int, durationFrame: Int) -> UUID? {
        normalize(durationFrame: durationFrame)
        let target = frame.clamped(to: 0...max(1, durationFrame))
        guard target > 0, target < durationFrame,
              !keyframes.contains(where: { $0.frame == target }) else { return nil }
        guard let insertion = keyframes.firstIndex(where: { $0.frame > target }), insertion > 0 else { return nil }
        let inserted = ObjectKeyframe(frame: target)
        keyframes.insert(inserted, at: insertion)
        return inserted.id
    }

    public mutating func removeKeyframe(frame: Int, durationFrame: Int) {
        normalize(durationFrame: durationFrame)
        guard let index = keyframes.firstIndex(where: { $0.frame == frame }),
              index > 0, index < keyframes.count - 1 else { return }
        let source = self
        let removedID = keyframes[index].id
        keyframes.remove(at: index)
        for key in properties.keys {
            properties[key]?.values.removeAll { $0.keyframeID == removedID }
            // 前区間のカーブを維持し、削除点から始まる区間だけを捨てる。
            properties[key]?.intervals.removeAll { $0.fromKeyframeID == removedID }
            if let track = properties[key], track.values.count == 1,
               let replacement = keyframes.filter({ track.storedValue(for: $0.id) == nil })
                .min(by: { abs($0.frame - frame) < abs($1.frame - frame) }) {
                properties[key]?.values.append(ObjectKeyframeValue(keyframeID: replacement.id,
                    value: source.value(for: key, at: Double(replacement.frame), fallback: track.values[0].value)))
            }
        }
        normalize(durationFrame: durationFrame)
    }

    public mutating func moveKeyframe(id: UUID, to frame: Int, durationFrame: Int) {
        normalize(durationFrame: durationFrame)
        guard let index = keyframes.firstIndex(where: { $0.id == id }),
              index > 0, index < keyframes.count - 1 else { return }
        let lower = keyframes[index - 1].frame + 1
        let upper = keyframes[index + 1].frame - 1
        guard lower <= upper else { return }
        keyframes[index].frame = frame.clamped(to: lower...upper)
    }

    /// The same tracks seen over `start..<start + duration` of this object's own frames, as another
    /// object at that time sees them. Outside this object's time every track holds its end value.
    /// Inside, the cut uses `split`, so curves keep their shape.
    public func viewed(from start: Int, duration: Int, ownDuration: Int) -> ObjectAnimationTimeline {
        var source = self
        source.normalize(durationFrame: ownDuration)
        let lower = min(max(start, 0), ownDuration)
        let upper = min(max(start + duration, 0), ownDuration)
        func held(_ timeline: ObjectAnimationTimeline, at frame: Int) -> [String: Double] {
            timeline.properties.keys.reduce(into: [:]) { $0[$1] = timeline.value(for: $1, at: Double(frame), fallback: 0) }
        }
        guard lower < upper else {
            var constant = ObjectAnimationTimeline(durationFrame: duration, colorModels: source.colorModels)
            for (key, value) in held(source, at: lower) {
                constant.properties[key] = ObjectPropertyAnimation(values: constant.keyframes.map {
                    ObjectKeyframeValue(keyframeID: $0.id, value: value)
                })
            }
            return constant
        }
        var part = source
        if upper < ownDuration, let split = part.split(at: upper, durationFrame: ownDuration) { part = split.left }
        if lower > 0, let split = part.split(at: lower, durationFrame: upper) { part = split.right }
        let shift = lower - start
        let first = held(part, at: 0)
        let last = held(part, at: upper - lower)
        for index in part.keyframes.indices { part.keyframes[index].frame += shift }
        func add(_ frame: Int, values: [String: Double]) {
            let keyframe = ObjectKeyframe(frame: frame)
            part.keyframes.append(keyframe)
            for (key, value) in values where part.properties[key]?.method == nil {
                part.properties[key]?.values.append(ObjectKeyframeValue(keyframeID: keyframe.id, value: value))
            }
        }
        if shift > 0 { add(0, values: first) }
        if shift + upper - lower < duration { add(duration, values: last) }
        part.normalize(durationFrame: duration)
        return part
    }

    /// 分割位置を両側の必須端点にし、共通列と全プロパティを左右へ分配する。
    public func split(at splitFrame: Int, durationFrame: Int) -> (
        left: ObjectAnimationTimeline,
        right: ObjectAnimationTimeline
    )? {
        guard splitFrame > 0, splitFrame < durationFrame else { return nil }
        var source = self
        source.normalize(durationFrame: durationFrame)
        if !source.keyframes.contains(where: { $0.frame == splitFrame }) {
            _ = source.addKeyframe(frame: splitFrame, durationFrame: durationFrame)
        }
        guard let splitIndex = source.keyframes.firstIndex(where: { $0.frame == splitFrame }) else {
            return nil
        }

        let leftKeys = Array(source.keyframes[...splitIndex])
        let rightKeys = source.keyframes[splitIndex...].map {
            ObjectKeyframe(id: $0.id, frame: $0.frame - splitFrame)
        }
        let leftIDs = Set(leftKeys.map(\.id))
        let rightIDs = Set(rightKeys.map(\.id))
        let splitID = source.keyframes[splitIndex].id
        var leftProperties: [String: ObjectPropertyAnimation] = [:]
        var rightProperties: [String: ObjectPropertyAnimation] = [:]

        for (key, track) in source.properties {
            if track.method != nil {
                leftProperties[key] = track
                rightProperties[key] = track
                continue
            }
            let boundary = source.value(in: track, at: Double(splitFrame))
            let previous = source.points(for: key).last { $0.frame < splitFrame }
            let curve = previous.flatMap { track.interval(from: $0.id) }
            func portion(_ keys: [ObjectKeyframe], ids: Set<UUID>) -> ObjectPropertyAnimation {
                var values = track.values.filter { ids.contains($0.keyframeID) && $0.keyframeID != splitID }
                values.append(ObjectKeyframeValue(keyframeID: splitID, value: boundary))
                if values.count == 1, let endpoint = keys.first(where: { $0.id != splitID }) {
                    values.append(ObjectKeyframeValue(keyframeID: endpoint.id, value: boundary))
                }
                var intervals = track.intervals.filter { ids.contains($0.fromKeyframeID) }
                intervals.removeAll { $0.fromKeyframeID == splitID }
                intervals.append(ObjectAnimationInterval(fromKeyframeID: splitID,
                    preset: curve?.preset ?? .linear, customCurve: curve?.customCurve))
                return ObjectPropertyAnimation(values: values, intervals: intervals)
            }
            leftProperties[key] = portion(leftKeys, ids: leftIDs)
            rightProperties[key] = portion(rightKeys, ids: rightIDs)
        }

        var left = ObjectAnimationTimeline(
            keyframes: leftKeys,
            properties: leftProperties,
            colorModels: source.colorModels
        )
        var right = ObjectAnimationTimeline(
            keyframes: rightKeys,
            properties: rightProperties,
            colorModels: source.colorModels
        )
        left.normalize(durationFrame: splitFrame)
        right.normalize(durationFrame: durationFrame - splitFrame)
        return (left, right)
    }

    public func value(for propertyKey: String, at localFrame: Double, fallback: Double) -> Double {
        guard let track = properties[propertyKey] else { return fallback }
        return value(in: track, at: localFrame)
    }

    /// Legacy automatic entries remain readable; unreferenced common points never split a property.
    public func resolvedValues(in track: ObjectPropertyAnimation) -> [UUID: Double] {
        guard !keyframes.isEmpty else { return [:] }
        let stored = Dictionary(uniqueKeysWithValues: track.values.map { ($0.keyframeID, $0) })
        var result: [UUID: Double] = [:]
        for (index, keyframe) in keyframes.enumerated() {
            guard let entry = stored[keyframe.id] else { continue }
            guard entry.mode == .automatic, index > 0, index < keyframes.count - 1 else {
                result[keyframe.id] = entry.value
                continue
            }
            let left = stride(from: index - 1, through: 0, by: -1).first {
                stored[keyframes[$0].id]?.mode == .manual
            }
            let right = ((index + 1)..<keyframes.count).first {
                stored[keyframes[$0].id]?.mode == .manual
            }
            guard let left, let right,
                  let leftValue = stored[keyframes[left].id]?.value,
                  let rightValue = stored[keyframes[right].id]?.value else {
                result[keyframe.id] = entry.value
                continue
            }
            result[keyframe.id] = track.interpolatedAutomaticValue(at: keyframe.frame,
                from: keyframes[left], value: leftValue, to: keyframes[right], value: rightValue)
        }
        return result
    }

    private func value(in track: ObjectPropertyAnimation, at localFrame: Double) -> Double {
        preparedTrack(track).value(at: localFrame)
    }

    /// Resolves a track once so repeated evaluation allocates nothing. `value(for:at:fallback:)` uses it too.
    public func preparedTrack(_ track: ObjectPropertyAnimation) -> PreparedAnimationTrack {
        if let method = track.method {
            let duration = Double(keyframes.last?.frame ?? 0)
            func stored(_ id: UUID) -> Double { track.storedValue(for: id)?.value ?? 0 }
            func curve(_ id: UUID) -> PreparedAnimationTrack.Curve {
                track.interval(from: id).map(PreparedAnimationTrack.Curve.init) ?? .linear
            }
            switch method {
            case .cycle:
                let a = stored(ObjectAnimationRole.valueA)
                let b = stored(ObjectAnimationRole.valueB)
                let interval = curve(ObjectAnimationRole.valueA)
                let phase = PreparedAnimationTrack.cyclePhase(first: stored(ObjectAnimationRole.firstValue),
                                                              a: a, b: b, curve: interval)
                return PreparedAnimationTrack(frames: [], values: [a, b], intervals: [interval],
                                              method: method, duration: duration, phase: phase)
            case .stage:
                return PreparedAnimationTrack(frames: [],
                    values: [stored(ObjectAnimationRole.entranceValue), stored(ObjectAnimationRole.holdValue),
                             stored(ObjectAnimationRole.exitValue)],
                    intervals: [curve(ObjectAnimationRole.entranceValue), curve(ObjectAnimationRole.holdValue)],
                    method: method, duration: duration)
            }
        }
        let used = Set(track.values.map(\.keyframeID))
        let keyframes = self.keyframes.filter { used.contains($0.id) }
        guard let first = keyframes.first else {
            return PreparedAnimationTrack(frames: [], values: [track.values.first?.value ?? 0], intervals: [])
        }
        let resolved = resolvedValues(in: track)
        let firstValue = resolved[first.id] ?? track.storedValue(for: first.id)?.value ?? 0
        var values: [Double] = []
        var previous = firstValue
        for keyframe in keyframes {
            previous = resolved[keyframe.id] ?? track.storedValue(for: keyframe.id)?.value ?? previous
            values.append(previous)
        }
        return PreparedAnimationTrack(
            frames: keyframes.map { Double($0.frame) }, values: values,
            intervals: keyframes.dropLast().map {
                track.interval(from: $0.id).map(PreparedAnimationTrack.Curve.init) ?? .linear
            })
    }

}
