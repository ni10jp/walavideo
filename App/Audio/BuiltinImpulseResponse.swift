import Foundation
import WalavideoCore

/// Reproducible acoustic conditions for the bundled responses. These describe
/// simulated spaces, not measurements of any particular building or material.
enum BuiltinImpulseResponse: String, CaseIterable, Sendable {
    case concertHall, liveHouse, theater, church, recordingStudio
    case meetingRoom, corridor, tunnel, outdoors, cityStreet
    case nearEar, station

    var displayName: String {
        switch self {
        case .concertHall: WStrings.irPresetConcertHall
        case .liveHouse: WStrings.irPresetLiveHouse
        case .theater: WStrings.irPresetTheater
        case .church: WStrings.irPresetChurch
        case .recordingStudio: WStrings.irPresetRecordingStudio
        case .meetingRoom: WStrings.irPresetMeetingRoom
        case .corridor: WStrings.irPresetCorridor
        case .tunnel: WStrings.irPresetTunnel
        case .outdoors: WStrings.irPresetOutdoors
        case .cityStreet: WStrings.irPresetCityStreet
        case .nearEar: WStrings.irPresetNearEar
        case .station: WStrings.irPresetStation
        }
    }

    var id: UUID {
        let index = UInt8(Self.allCases.firstIndex(of: self)! + 1)
        return UUID(uuid: (0x77,0x61,0x6c,0x61,0x76,0x69,0x64,0x65,0x80,0,0,0,0,0,0,index))
    }

    var recipe: ImpulseResponseRecipe {
        let dimensions: SIMD3<Double>
        let absorption: [Double]
        let scattering: Double
        let duration: Double
        var boundary = ImpulseResponseRecipe.Boundary.enclosed
        // The stereo pair 2 m in front of the listener, except where the space says otherwise.
        var sourcePositions: [AcousticPoint] = [-0.5, 0.5].map { .init(x: $0, y: 2, z: 1.6) }
        switch self {
        case .concertHall:
            dimensions = [20,32,14]; absorption = [0.15,0.12,0.12,0.16,0.25,0.4]
            scattering = 0.45; duration = 5
        case .liveHouse:
            dimensions = [12,18,6]; absorption = [0.22,0.28,0.4,0.45,0.5,0.65]
            scattering = 0.4; duration = 2
        case .theater:
            dimensions = [16,24,10]; absorption = [0.35,0.4,0.45,0.5,0.55,0.65]
            scattering = 0.5; duration = 2
        case .church:
            dimensions = [18,38,22]; absorption = [0.05,0.06,0.07,0.08,0.1,0.16]
            scattering = 0.35; duration = 17
        case .recordingStudio:
            dimensions = [7,9,3.5]; absorption = [0.55,0.65,0.75,0.8,0.85,0.85]
            scattering = 0.5; duration = 0.7
        case .meetingRoom:
            dimensions = [6,10,3]; absorption = [0.2,0.3,0.4,0.45,0.5,0.55]
            scattering = 0.3; duration = 1
        case .corridor:
            dimensions = [2.5,22,3]; absorption = [0.1,0.1,0.12,0.15,0.2,0.3]
            scattering = 0.15; duration = 2
        case .tunnel:
            dimensions = [5,50,5]; absorption = [0.04,0.04,0.05,0.06,0.1,0.15]
            scattering = 0.1; duration = 5; boundary = .open
        case .outdoors:
            dimensions = [300,300,1]; absorption = [0.1,0.1,0.2,0.35,0.6,0.8]
            scattering = 0.2; duration = 2; boundary = .open
        case .cityStreet:
            dimensions = [18,100,12]; absorption = [0.05,0.05,0.07,0.1,0.15,0.2]
            scattering = 0.3; duration = 3; boundary = .open
        case .nearEar:
            // Each channel a few centimetres beside its ear in a quiet, absorbent small room:
            // the direct sound outweighs every reflection.
            dimensions = [4,4,2.5]; absorption = [0.6,0.7,0.8,0.85,0.9,0.9]
            scattering = 0.5; duration = 0.5
            sourcePositions = [-0.12, 0.12].map { .init(x: $0, y: 0.03, z: 1.6) }
        case .station:
            // A concourse of tile, concrete and glass; people and columns scatter it.
            dimensions = [40,80,12]; absorption = [0.08,0.08,0.1,0.12,0.15,0.22]
            scattering = 0.6; duration = 4
        }
        let x = dimensions.x / 2
        let y = dimensions.y / 2
        let z = dimensions.z
        let vertices: [AcousticPoint] = [
            .init(x:-x,y:-y,z:0), .init(x:x,y:-y,z:0), .init(x:x,y:y,z:0), .init(x:-x,y:y,z:0),
            .init(x:-x,y:-y,z:z), .init(x:x,y:-y,z:z), .init(x:x,y:y,z:z), .init(x:-x,y:y,z:z)]
        // Ground, roof, two end walls, two side walls. Open presets omit the
        // actual openings; an escaping ray is never reflected by an invisible box.
        let faces: [[Int]]
        switch self {
        case .outdoors: faces = [[0,1,2,3]]
        case .cityStreet: faces = [[0,1,2,3], [1,2,6,5], [3,0,4,7]]
        case .tunnel: faces = [[0,1,2,3], [4,5,6,7], [1,2,6,5], [3,0,4,7]]
        default: faces = [[0,1,2,3], [4,5,6,7], [0,1,5,4], [1,2,6,5], [2,3,7,6], [3,0,4,7]]
        }
        return ImpulseResponseRecipe(vertices: vertices,
            surfaces: faces.map { .init(vertices: $0, absorption: absorption, scattering: scattering) },
            sources: sourcePositions.map {
                .init(position: $0, forward: .init(x:0,y:-1,z:0), directivityExponent: 0)
            }, inputLayout: .stereo, receiver: .init(x:0,y:0,z:1.6),
            bandCentersHz: [125,250,500,1000,2000,4000],
            airAbsorptionDecibelsPerMeter: [0.0001,0.0004,0.001,0.003,0.01,0.03],
            durationSeconds: duration, speedOfSound: 343, ambisonicOrder: 3,
            seed: UInt64(Self.allCases.firstIndex(of: self)! + 1), boundary: boundary)
    }
}
