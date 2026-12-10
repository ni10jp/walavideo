import Foundation

/// 時間の指定。割合はオブジェクトの長さを100%とし、時間はフレームで保存する。
public struct AnimationTime: Codable, Sendable, Equatable {
    public enum Unit: String, Codable, Sendable, CaseIterable {
        case percent
        case frames
    }

    public var unit: Unit
    public var amount: Double

    public init(unit: Unit, amount: Double) {
        self.unit = unit
        self.amount = amount
    }

    public func frames(in duration: Double) -> Double {
        unit == .percent ? amount / 100 * duration : amount
    }

    /// 同じ時刻を保ったまま基準を切り替える。
    public func converted(to newUnit: Unit, duration: Double) -> AnimationTime {
        let frames = self.frames(in: duration)
        return AnimationTime(unit: newUnit, amount: newUnit == .percent ? frames / max(duration, .leastNonzeroMagnitude) * 100 : frames)
    }
}

/// 登場・退場の一方。時間の基準は登場ならオブジェクトの始端、退場なら終端から。
public struct AnimationStageTiming: Codable, Sendable, Equatable {
    /// 効果時間（フレーム）。
    public var duration: Double
    public var time: AnimationTime

    public init(duration: Double, time: AnimationTime) {
        self.duration = duration
        self.time = time
    }
}

/// 一つの数値に選べるアニメーションの種類は一つだけ。値と区間カーブは `ObjectPropertyAnimation` の
/// `values` / `intervals` に、`ObjectAnimationRole` の固定IDで保存する。
public enum ObjectAnimationMethod: Codable, Sendable, Equatable {
    case cycle(period: AnimationTime)
    case stage(entrance: AnimationStageTiming?, exit: AnimationStageTiming?)

    var isValid: Bool {
        func validStage(_ stage: AnimationStageTiming) -> Bool {
            stage.duration.isFinite && stage.duration > 0 && stage.time.amount.isFinite
        }
        switch self {
        case let .cycle(period):
            return period.amount.isFinite && period.amount > 0
        case let .stage(entrance, exit):
            return (entrance != nil || exit != nil) && (entrance.map(validStage) ?? true) && (exit.map(validStage) ?? true)
        }
    }

    public var kind: ObjectAnimationKind {
        switch self {
        case .cycle: .cycle
        case let .stage(entrance, exit):
            switch (entrance, exit) {
            case (.some, .some): .entranceExit
            case (.none, .some): .exit
            case (.some, .none), (.none, .none): .entrance
            }
        }
    }
}

public enum ObjectAnimationKind: String, Codable, Sendable, CaseIterable {
    case keyframes
    case cycle
    case entrance
    case exit
    case entranceExit
}

/// 中間点を使わない種類の値・カーブの保存先。値とその値から始まる区間カーブは同じIDを使う。
public enum ObjectAnimationRole {
    /// 反復の値A。区間カーブは AからBへ。
    public static let valueA = UUID(uuidString: "00000000-0000-0000-0000-00000000A001")!
    public static let valueB = UUID(uuidString: "00000000-0000-0000-0000-00000000A002")!
    public static let firstValue = UUID(uuidString: "00000000-0000-0000-0000-00000000A003")!
    /// 登場時の値。登場時の補間カーブは登場時の値から保持値へ。
    public static let entranceValue = UUID(uuidString: "00000000-0000-0000-0000-00000000A004")!
    /// 保持値。退場時の補間カーブは保持値から退場時の値へ。
    public static let holdValue = UUID(uuidString: "00000000-0000-0000-0000-00000000A005")!
    public static let exitValue = UUID(uuidString: "00000000-0000-0000-0000-00000000A006")!
}

public extension ObjectAnimationTimeline {
    /// 登場・退場の間では設定を引き継ぐ。他の種類へ切り替えるときは現在値から初期化する。
    /// 登場・退場の値の初期値は0、効果時間は0.3秒。
    mutating func setKind(_ kind: ObjectAnimationKind, for key: String, current: Double, frameRate: Double) {
        guard let track = properties[key], track.kind != kind else { return }
        let duration = keyframes.last?.frame ?? 1
        let stage = AnimationStageTiming(duration: 0.3 * frameRate, time: AnimationTime(unit: .frames, amount: 0))
        func value(_ id: UUID, _ value: Double) -> ObjectKeyframeValue { ObjectKeyframeValue(keyframeID: id, value: value) }
        func curve(_ id: UUID) -> ObjectAnimationInterval { ObjectAnimationInterval(fromKeyframeID: id) }
        switch kind {
        case .keyframes:
            properties[key] = nil
            ensureProperty(key, fallback: current, durationFrame: duration)
        case .cycle:
            properties[key] = ObjectPropertyAnimation(
                values: [ObjectAnimationRole.valueA, ObjectAnimationRole.valueB, ObjectAnimationRole.firstValue]
                    .map { value($0, current) },
                intervals: [curve(ObjectAnimationRole.valueA)],
                method: .cycle(period: AnimationTime(unit: .frames, amount: frameRate)))
        case .entrance, .exit, .entranceExit:
            var next = track
            if case let .stage(entrance, exit) = track.method {
                var entranceTiming = entrance ?? track.inactiveStageTiming
                var exitTiming = exit ?? track.inactiveStageTiming
                // 初めて反対側を使うときだけ、値と効果時間をコピーする。
                if entranceTiming == nil, let exit {
                    entranceTiming = AnimationStageTiming(duration: exit.duration, time: stage.time)
                    next.copyStageValue(from: ObjectAnimationRole.exitValue, to: ObjectAnimationRole.entranceValue)
                } else if exitTiming == nil, let entrance {
                    exitTiming = AnimationStageTiming(duration: entrance.duration, time: stage.time)
                    next.copyStageValue(from: ObjectAnimationRole.entranceValue, to: ObjectAnimationRole.exitValue)
                }
                switch kind {
                case .entrance: next.inactiveStageTiming = exitTiming
                case .exit: next.inactiveStageTiming = entranceTiming
                default: next.inactiveStageTiming = nil
                }
                next.method = .stage(entrance: kind == .exit ? nil : entranceTiming,
                                     exit: kind == .entrance ? nil : exitTiming)
            } else {
                next = ObjectPropertyAnimation(
                    values: [value(ObjectAnimationRole.entranceValue, kind == .exit ? current : 0),
                             value(ObjectAnimationRole.holdValue, current),
                             value(ObjectAnimationRole.exitValue, kind == .entrance ? current : 0)],
                    intervals: [curve(ObjectAnimationRole.entranceValue), curve(ObjectAnimationRole.holdValue)],
                    method: .stage(entrance: kind == .exit ? nil : stage, exit: kind == .entrance ? nil : stage))
            }
            properties[key] = next
        }
    }

    /// 時間・効果時間・基準を書き換える。種類は変えない。
    @discardableResult
    mutating func setMethod(_ method: ObjectAnimationMethod, for key: String) -> Bool {
        guard var track = properties[key], track.kind == method.kind, method.isValid else { return false }
        track.method = method
        properties[key] = track
        return true
    }
}

private extension ObjectPropertyAnimation {
    mutating func copyStageValue(from source: UUID, to destination: UUID) {
        guard let value = storedValue(for: source)?.value,
              let index = values.firstIndex(where: { $0.keyframeID == destination }) else { return }
        values[index].value = value
    }
}
