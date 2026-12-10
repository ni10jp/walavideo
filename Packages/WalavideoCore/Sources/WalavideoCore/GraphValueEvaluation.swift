import Foundation

extension GraphOperation {
    /// One operation kernel for frame evaluation and prepared audio controls. Angles are in degrees.
    func evaluate(_ input: (String) -> Double) -> GraphValue {
        let a = input("a")
        let number: Double
        switch self {
        case .add: number = a + input("b")
        case .subtract: number = a - input("b")
        case .multiply: number = a * input("b")
        case .divide: number = a / input("b")
        case .remainder: number = a.truncatingRemainder(dividingBy: input("b"))
        case .power: number = pow(a, input("b"))
        case .minimum: number = min(a, input("b"))
        case .maximum: number = max(a, input("b"))
        case .squareRoot: number = a.squareRoot()
        case .absolute: number = abs(a)
        case .round: number = a.rounded(.toNearestOrAwayFromZero)
        case .roundDown: number = a.rounded(.down)
        case .roundUp: number = a.rounded(.up)
        case .sine: number = sin(a * .pi / 180)
        case .cosine: number = cos(a * .pi / 180)
        }
        // Every computation emits zero when its numeric result is not finite.
        return GraphValue.number(number.isFinite ? number : 0)
    }
}

extension GraphCalculationKind {
    /// One kernel for frame evaluation and prepared audio controls. `id` fixes a random calculation's
    /// numbers, so a project gives the same values every time.
    /// Reads an input only when the kind needs it: a branch reads only the result it gives. Nil when the
    /// kind gives nothing at this time, as an element for a position the array does not have.
    func evaluate(id: UUID, time: Double, frameRate: Double, input: (String) -> GraphValue) -> GraphValue? {
        func number(_ key: String) -> Double {
            guard case let .number(number) = input(key) else {
                preconditionFailure("A validated numeric input is a number.")
            }
            return number
        }
        switch self {
        case let .computation(operation):
            return operation.evaluate(number)
        case let .random(usesMaximum, usesMinimum):
            let value = SteppedRandom.value(time: time, interval: number("interval"), frameRate: frameRate) { index in
                var value = number("center") + number("amplitude") * (2 * SteppedRandom.unit(id: id, stream: 0, index: index) - 1)
                if usesMaximum { value = min(value, number("maximum")) }
                if usesMinimum { value = max(value, number("minimum")) }
                return value
            }
            return .number(value.isFinite ? value : 0)
        case let .branch(comparison, _, _):
            let keys = Self.branchComparedKeys
            return input(comparison.holds(input(keys[0]), input(keys[1])) ? Self.branchMatchedKey : Self.branchOtherwiseKey)
        case .tableCell:
            guard case let .table(rows) = input(Self.tableCellTableKey),
                  let row = Int(exactly: number(Self.tableCellRowKey)), row >= 1, row <= rows.count,
                  let column = Int(exactly: number(Self.tableCellColumnKey)), column >= 1, column <= rows[row - 1].count
            else { return nil }
            return .text(rows[row - 1][column - 1])
        }
    }
}

/// Immutable evaluation prepared before an audio callback. Curves and discontinuous operations
/// keep their own meaning at every requested sample time; no frame-to-frame interpolation is added.
public indirect enum PreparedGraphValue: Equatable, Sendable {
    case constant(GraphValue)
    case frames([Double], startFrame: Int, frameRate: Double)
    case sparseFrames([Int: Double], frameRate: Double)
    case animation(PreparedAnimationTrack, startTime: Double, frameRate: Double)
    case calculation(UUID, GraphCalculationKind, [String: PreparedGraphValue], frameRate: Double)
    case integer(PreparedGraphValue, fallback: Int)
    case timeWindow(PreparedGraphValue, lower: Double, upper: Double)
    case withFallback(PreparedGraphValue, PreparedGraphValue)
    /// The names of the voice layers speaking at the requested time. The tracks hold only the voice
    /// layers' playing intervals, so reading at a sample time never searches the whole timeline.
    case speakers([SpeakerTrack], frameRate: Double)
    /// A keyframed field that is not a number, a colour: the object resolves its own animation at the time.
    case objectField(Object, key: String, frameRate: Double)
    /// The body of a text that monitors a voice layer: the subtitle line of the voice playing at the time.
    case voiceSubtitle(PreparedVoiceSubtitle)

    /// Whether the value can be absent at some time, so a reader needs the field's own value behind it.
    var canBeAbsent: Bool {
        switch self {
        case .constant, .frames, .animation, .speakers, .objectField, .voiceSubtitle: false
        case .sparseFrames: true
        case let .calculation(_, kind, _, _): kind.canBeAbsent
        case let .integer(input, _), let .timeWindow(input, _, _): input.canBeAbsent
        case let .withFallback(input, fallback): input.canBeAbsent && fallback.canBeAbsent
        }
    }

    /// True when the value is the same at every time, so source time can be integrated in one step.
    public var isConstant: Bool {
        switch self {
        case .constant: true
        case let .speakers(tracks, _): tracks.isEmpty
        case .objectField, .voiceSubtitle: false
        case let .frames(values, _, _): values.dropFirst().allSatisfy { $0 == values.first }
        case let .sparseFrames(values, _): values.isEmpty
        case let .animation(track, _, _): track.isConstant
        case let .calculation(_, kind, inputs, _):
            if case .random = kind { false } else { inputs.values.allSatisfy(\.isConstant) }
        case let .integer(input, _), let .timeWindow(input, _, _): input.isConstant
        case let .withFallback(input, fallback): input.isConstant && fallback.isConstant
        }
    }

    public func value(at time: Double) -> GraphValue? {
        switch self {
        case let .constant(value): return value
        case let .speakers(tracks, rate): return .table(tracks.speakingRows(at: time, frameRate: rate))
        case let .voiceSubtitle(line): return line.value(at: time)
        case let .objectField(object, key, rate):
            return object.resolvedAnimation(atSpaceTime: time, frameRate: rate).graphValues[key]
        case let .frames(values, start, rate):
            let index = min(values.count - 1, max(0, TimelineMath.frame(containingTime: time, frameRate: rate) - start))
            return .number(values[index])
        case let .sparseFrames(values, rate):
            return values[TimelineMath.frame(containingTime: time, frameRate: rate)].map(GraphValue.number)
        case let .withFallback(input, fallback):
            return input.value(at: time) ?? fallback.value(at: time)
        case let .timeWindow(input, lower, upper):
            return input.value(at: min(upper, max(lower, time)))
        case let .animation(track, startTime, frameRate):
            return .number(track.value(at: (time - startTime) * frameRate))
        case let .calculation(id, kind, inputs, frameRate):
            return kind.evaluate(id: id, time: time, frameRate: frameRate) { key in
                guard let value = inputs[key]?.value(at: time) else {
                    preconditionFailure("A validated calculation input has a value.")
                }
                return value
            }
        case let .integer(input, fallback):
            guard case let .number(number) = input.value(at: time) else {
                preconditionFailure("A validated integer field receives a number.")
            }
            return .number(Double(Int(exactly: number.rounded()) ?? fallback))
        }
    }

    /// The number this value gives at `time`. Speed and other integrated controls are numbers.
    public func number(at time: Double) -> Double {
        guard case let .number(number) = value(at: time) else {
            preconditionFailure("A validated numeric field receives a number.")
        }
        return number
    }
}
