import Foundation
import WalavideoCore

/// Insight can provide a frame explicitly; Cockpit Mode uses the owning space's preview frame.
struct WalavideoManipulationTarget: Equatable {
    let objectID: UUID
    let effectID: UUID
    var frame: Int?
}

extension EditorModel {
    /// The panel follows the selection.
    func followManipulationSelection() {
        manipulationTarget = selectedManipulationTarget
    }

    /// The path view follows a single selected line.
    var selectedPathViewTarget: ShapeEditAddress? {
        guard selectedObjectIDs.count == 1,let object=selectedObject else {return nil}
        for id in selectedEffectIDs(in:object) {
            let address=ShapeEditAddress.effect(objectID:object.id,effectID:id)
            if address.shape(in:object)?.kind == .path {return address}
        }
        return object.kind == .shape && object.shape?.kind == .path ? .object(object.id):nil
    }

    func followPathViewSelection() {pathViewTarget=selectedPathViewTarget}

    var selectedManipulationTarget: WalavideoManipulationTarget? {
        guard selectedObjectIDs.count == 1, let object = selectedObject,
              let effectID = selectedEffectIDs(in: object).first,
              let effect = object.videoEffects.first(where: { $0.id == effectID }),
              case .position = effect.settings else { return nil }
        return WalavideoManipulationTarget(objectID: object.id, effectID: effectID)
    }
}
