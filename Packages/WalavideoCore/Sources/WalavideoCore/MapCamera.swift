import Foundation

public struct MapCameraSettings: Codable, Sendable, Equatable {
    public var latitude: Double
    public var longitude: Double
    public var altitude: Double
    public var pitch: Double
    public var heading: Double

    public static let hakoneYumoto = MapCameraSettings(
        latitude: 35.2332, longitude: 139.1035, altitude: 1000, pitch: 0, heading: 0
    )

    public init(latitude: Double, longitude: Double, altitude: Double, pitch: Double, heading: Double) {
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude
        self.pitch = pitch
        self.heading = heading
    }
}

public enum MapCameraParameter: String, CaseIterable, Sendable {
    case latitude, longitude, altitude, pitch, heading

    public var key: String { "map.camera." + rawValue }

    public var keyPath: WritableKeyPath<MapCameraSettings, Double> {
        switch self {
        case .latitude: \.latitude
        case .longitude: \.longitude
        case .altitude: \.altitude
        case .pitch: \.pitch
        case .heading: \.heading
        }
    }
}
