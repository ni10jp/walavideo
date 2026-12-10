import SwiftUI
import WalavideoCore

struct DirectionMapProperties: View {
  @Environment(\.walavideoPropertyTargetIDs) private var targetIDs
  let object: Binding<Object>
  let effectID: UUID
  let model: EditorModel
  private var targets: [WalavideoAPI.Field<EffectImageSource>] {
    VideoEffectPropertyBindings(object: object, effectID: effectID, model: model, targetIDs: targetIDs ?? [])
      .settingsFields(get: { $0.directionMap }, set: { $0.directionMap = $1 })
  }
  private var target: WalavideoAPI.Field<EffectImageSource> {
    WalavideoAPI.videoSettings(
      effectID: effectID, objectID: object.wrappedValue.id
    )
    .field(get: { $0.directionMap }, set: { $0.directionMap = $1 })
  }
  var body: some View {
    EffectImageSourceField(
      source: Binding(
        get: { target.value(in: model.project) ?? .none },
        set: { value in
          model.edit(targets) { $0 = value }
        }), title: WStrings.directionMap, objectID: object.wrappedValue.id, model: model)
  }
}
