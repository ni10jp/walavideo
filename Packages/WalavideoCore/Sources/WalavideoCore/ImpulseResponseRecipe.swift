import Foundation

public struct AcousticPoint: Codable, Sendable, Equatable, Hashable {
    public var x: Double
    public var y: Double
    public var z: Double

    public init(x: Double, y: Double, z: Double) { self.x = x; self.y = y; self.z = z }
}

/// A finite planar face. Absorption is energy loss in each declared frequency band.
public struct AcousticSurface: Codable, Sendable, Equatable, Hashable {
    public var vertices: [Int]
    public var absorption: [Double]
    public var scattering: Double

    public init(vertices: [Int], absorption: [Double], scattering: Double) {
        self.vertices = vertices
        self.absorption = absorption
        self.scattering = scattering
    }
}

public struct AcousticSource: Codable, Sendable, Equatable, Hashable {
    public var position: AcousticPoint
    public var forward: AcousticPoint
    /// 0 is omnidirectional; positive values narrow a cardioid-derived radiation pattern.
    public var directivityExponent: Double

    public init(position: AcousticPoint, forward: AcousticPoint, directivityExponent: Double) {
        self.position = position
        self.forward = forward
        self.directivityExponent = directivityExponent
    }
}

/// AI supplies acoustic conditions; the application computes and stores the actual PCM response.
/// This is not an editable-room GUI model or a second copy of an effect's settings.
public struct ImpulseResponseRecipe: Codable, Sendable, Equatable, Hashable {
    public enum Boundary: String, Codable, Sendable, Hashable {
        case enclosed
        case open
    }

    public var boundary: Boundary
    public var vertices: [AcousticPoint]
    public var surfaces: [AcousticSurface]
    public var sources: [AcousticSource]
    public var inputLayout: SpatialAudioLayout
    public var receiver: AcousticPoint
    public var bandCentersHz: [Double]
    public var airAbsorptionDecibelsPerMeter: [Double]
    public var durationSeconds: Double
    public var speedOfSound: Double
    public var ambisonicOrder: Int
    public var seed: UInt64

    public init(vertices: [AcousticPoint], surfaces: [AcousticSurface], sources: [AcousticSource],
                inputLayout: SpatialAudioLayout, receiver: AcousticPoint, bandCentersHz: [Double],
                airAbsorptionDecibelsPerMeter: [Double], durationSeconds: Double,
                speedOfSound: Double, ambisonicOrder: Int, seed: UInt64,
                boundary: Boundary = .enclosed) {
        self.boundary = boundary
        self.vertices = vertices
        self.surfaces = surfaces
        self.sources = sources
        self.inputLayout = inputLayout
        self.receiver = receiver
        self.bandCentersHz = bandCentersHz
        self.airAbsorptionDecibelsPerMeter = airAbsorptionDecibelsPerMeter
        self.durationSeconds = durationSeconds
        self.speedOfSound = speedOfSound
        self.ambisonicOrder = ambisonicOrder
        self.seed = seed
    }
}
