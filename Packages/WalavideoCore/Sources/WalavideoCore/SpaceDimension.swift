import Foundation

/// Read-only values of the composed space at the requested video frame.
public enum SpaceOutputMeasurement: String, CaseIterable, Sendable {
    case volume = "space.volume"
    case brightness = "space.brightness"
}

public enum SpaceDimension: String, CaseIterable, Sendable {
    case width = "space.width"
    case height = "space.height"

    public var keyPath: WritableKeyPath<Space, Int> {
        switch self { case .width: \.width; case .height: \.height }
    }
}

public extension Object {
    var boundaryDependsOnSpaceSize: Bool {
        if drawsFromBackdrop { return true }
        if kind == .shape, shape == nil || shape?.kind.fillsProject == true { return true }
        return allVideoEffects.contains { $0.settings.declaration.boundaryDependsOnSpaceSize }
    }
}
