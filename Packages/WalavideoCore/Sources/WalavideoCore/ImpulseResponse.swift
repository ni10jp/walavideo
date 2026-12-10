import Foundation

/// A direction in a right-handed acoustic frame: x right, y forward, z up.
public struct AudioDirection: Codable, Sendable, Equatable, Hashable {
    public var azimuth: Double
    public var elevation: Double

    public init(azimuth: Double, elevation: Double) {
        self.azimuth = azimuth
        self.elevation = elevation
    }
}

/// Channel meaning is independent of the number of samples or the containing file.
public enum SpatialAudioLayout: Codable, Sendable, Equatable, Hashable {
    case mono
    case stereo
    case speakers([AudioDirection])
    case ambisonics(order: Int) // ACN, SN3D
    case binaural

    public var channelCount: Int {
        get throws {
            switch self {
            case .mono: return 1
            case .stereo, .binaural: return 2
            case let .speakers(directions):
                guard !directions.isEmpty,
                      directions.allSatisfy({ $0.azimuth.isFinite && $0.elevation.isFinite && abs($0.elevation) <= .pi / 2 })
                else { throw CocoaError(.coderInvalidValue) }
                return directions.count
            case let .ambisonics(order):
                guard (0...3).contains(order) else { throw CocoaError(.coderInvalidValue) }
                return (order + 1) * (order + 1)
            }
        }
    }
}

/// An explicit file-channel to transfer-path correspondence. Four channels alone
/// cannot distinguish true stereo from first-order Ambisonics. An input/output
/// pair without a path is declared to carry nothing, as stereo's left to right;
/// every file channel must belong to a declared path.
public struct ImpulseResponseRouting: Codable, Sendable, Equatable, Hashable {
    public struct Path: Codable, Sendable, Equatable, Hashable {
        public var input: Int
        public var output: Int
        public var fileChannel: Int

        public init(input: Int, output: Int, fileChannel: Int) {
            self.input = input
            self.output = output
            self.fileChannel = fileChannel
        }
    }

    public var input: SpatialAudioLayout
    public var output: SpatialAudioLayout
    public var paths: [Path]

    public init(input: SpatialAudioLayout, output: SpatialAudioLayout, paths: [Path]) {
        self.input = input
        self.output = output
        self.paths = paths
    }

    public func validate(fileChannelCount: Int) throws {
        let inputs = try input.channelCount
        let outputs = try output.channelCount
        let (count, overflow) = inputs.multipliedReportingOverflow(by: outputs)
        guard !overflow, !paths.isEmpty, paths.count <= count, fileChannelCount == paths.count else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var pairs: Set<Int> = []
        var channels: Set<Int> = []
        for path in paths {
            guard (0..<inputs).contains(path.input), (0..<outputs).contains(path.output),
                  (0..<fileChannelCount).contains(path.fileChannel),
                  pairs.insert(path.output * inputs + path.input).inserted,
                  channels.insert(path.fileChannel).inserted else { throw CocoaError(.fileReadCorruptFile) }
        }
    }
}

/// The meanings an imported file's channel count can have, in the order the file
/// stores them: each input's paths together (left input's, then right input's),
/// Ambisonic outputs in ACN/SN3D. A count with several meanings is declared by
/// the person; none is inferred.
public enum ImpulseResponseFileLayout: CaseIterable, Sendable {
    case mono, monoToStereo, stereo, trueStereo
    case firstOrder, secondOrder, thirdOrder, stereoToThirdOrder

    public static func layouts(channelCount: Int) -> [Self] {
        allCases.filter { (try? $0.routing.validate(fileChannelCount: channelCount)) != nil }
    }

    public var routing: ImpulseResponseRouting {
        func paths(inputs: Int, outputs: Int) -> [ImpulseResponseRouting.Path] {
            (0..<inputs).flatMap { input in
                (0..<outputs).map { .init(input: input, output: $0, fileChannel: input * outputs + $0) }
            }
        }
        switch self {
        case .mono: return .init(input: .mono, output: .mono, paths: paths(inputs: 1, outputs: 1))
        case .monoToStereo: return .init(input: .mono, output: .stereo, paths: paths(inputs: 1, outputs: 2))
        case .stereo:
            return .init(input: .stereo, output: .stereo, paths: (0..<2).map { .init(input: $0, output: $0, fileChannel: $0) })
        case .trueStereo: return .init(input: .stereo, output: .stereo, paths: paths(inputs: 2, outputs: 2))
        case .firstOrder: return .init(input: .mono, output: .ambisonics(order: 1), paths: paths(inputs: 1, outputs: 4))
        case .secondOrder: return .init(input: .mono, output: .ambisonics(order: 2), paths: paths(inputs: 1, outputs: 9))
        case .thirdOrder: return .init(input: .mono, output: .ambisonics(order: 3), paths: paths(inputs: 1, outputs: 16))
        case .stereoToThirdOrder:
            return .init(input: .stereo, output: .ambisonics(order: 3), paths: paths(inputs: 2, outputs: 16))
        }
    }
}

/// Confirmed samples are the playback source of truth, whether imported or generated.
public struct ImpulseResponseRef: Codable, Sendable, Equatable, Hashable {
    public var media: MediaRef
    public var routing: ImpulseResponseRouting

    public init(media: MediaRef, routing: ImpulseResponseRouting) {
        self.media = media
        self.routing = routing
    }
}

/// One stage of the integrated spatial effect: the input as a sound field, the
/// optional response mixed with it, then the whole result oriented.
public struct SpatialAudioSettings: Codable, Sendable, Equatable, Hashable {
    /// The adopted placement of ordinary stereo in a field: left/right at ±30°.
    public static let defaultSpreadDegrees = 60.0

    public var response: ImpulseResponseRef?
    public var amountPercent: Double
    public var delaySeconds: Double
    /// Positive to the listener's right (clockwise), as in Apple's 3D audio.
    public var azimuthDegrees: Double
    /// Positive up.
    public var elevationDegrees: Double
    /// Positive tilting to the right.
    public var rollDegrees: Double
    /// The angle between ordinary stereo's left and right sources. It has no
    /// meaning for an input that is already a sound field.
    public var spreadDegrees: Double

    public init(response: ImpulseResponseRef? = nil, amountPercent: Double = 100,
                delaySeconds: Double = 0, azimuthDegrees: Double = 0,
                elevationDegrees: Double = 0, rollDegrees: Double = 0,
                spreadDegrees: Double = Self.defaultSpreadDegrees) {
        self.response = response
        self.amountPercent = amountPercent
        self.delaySeconds = delaySeconds
        self.azimuthDegrees = azimuthDegrees
        self.elevationDegrees = elevationDegrees
        self.rollDegrees = rollDegrees
        self.spreadDegrees = spreadDegrees
    }

    public mutating func updateNumericValues(effectID: UUID, _ update: (String, inout Double) -> Void) {
        for parameter in SpatialAudioParameter.allCases {
            update(parameter.animationKey(effectID), &self[keyPath: parameter.keyPath])
        }
    }
}

/// Stable numeric field identities; these are not UI labels. Delay remains in
/// seconds in storage and DSP, independently of its displayed unit.
public enum SpatialAudioParameter: String, CaseIterable, Sendable {
    case amount, delay, azimuth, elevation, roll, spread

    public func animationKey(_ effectID: UUID) -> String {
        EffectAnimationKey.prefix(effectID) + "spatial." + rawValue
    }

    public var keyPath: WritableKeyPath<SpatialAudioSettings, Double> {
        switch self {
        case .amount: \.amountPercent
        case .delay: \.delaySeconds
        case .azimuth: \.azimuthDegrees
        case .elevation: \.elevationDegrees
        case .roll: \.rollDegrees
        case .spread: \.spreadDegrees
        }
    }
}
