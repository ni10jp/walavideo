import Foundation



public extension PositionParameter {
    var displayName: String {
        switch self {
        case .x: WStrings.axisX
        case .y: WStrings.axisY
        case .z: WStrings.axisZ
        case .rotationX: WStrings.rotationX
        case .rotationY: WStrings.rotationY
        case .rotationZ: WStrings.rotationZ
        case .scale: WStrings.scale
        case .scaleX: WStrings.scaleX
        case .scaleY: WStrings.scaleY
        case .scaleZ: WStrings.scaleZ
        case .centerX: WStrings.centreX
        case .centerY: WStrings.centreY
        case .centerZ: WStrings.centerZ
        }
    }
    var unit: String {
        switch self {
        case .rotationX, .rotationY, .rotationZ: "°"
        case .scale, .scaleX, .scaleY, .scaleZ: "%"
        default: "px"
        }
    }
}

public extension PlacementParameter {
    var displayName: String {
        switch self {
        case .x: WStrings.placementX
        case .y: WStrings.placementY
        case .z: WStrings.placementZ
        case .anchorX: WStrings.anchorX
        case .anchorY: WStrings.anchorY
        case .anchorZ: WStrings.anchorZ
        }
    }
}

public extension CameraParameter {
    var displayName: String {
        switch self {
        case .x: WStrings.axisX
        case .y: WStrings.axisY
        case .z: WStrings.axisZ
        case .targetX: WStrings.cameraTargetX
        case .targetY: WStrings.cameraTargetY
        case .targetZ: WStrings.cameraTargetZ
        case .roll: WStrings.cameraRoll
        case .fieldOfView: WStrings.cameraFieldOfView
        case .depthBlur: WStrings.depthBlurStrength
        case .focusDistance: WStrings.cameraFocusDistance
        }
    }
    var unit: String {
        switch self {
        case .roll, .fieldOfView: "°"
        case .depthBlur: "%"
        default: "px"
        }
    }
}
