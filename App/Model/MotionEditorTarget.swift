import Foundation

struct MotionEditorTarget: Codable, Hashable {
    let documentID: UUID
    let objectID: UUID
    let propertyKey: String
    let fromKeyframeID: UUID
}

struct WalavideoAnimationSpacingRequest: Identifiable {
    let objectID: UUID
    let fromPointID: UUID
    let clickedFrame: Double
    let clickedFraction: Double
    let initialFrames: Int
    var id: UUID { fromPointID }
}
