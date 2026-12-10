import SwiftUI
import WalavideoCore

struct VectorFieldWarpProperties: View {
    @Environment(\.walavideoPropertyTargetIDs) private var targetIDs
    let object: Binding<Object>
    let effectID: UUID
    let model: EditorModel

    private var target: WalavideoAPI.Field<VectorFieldWarpSettings> {
        WalavideoAPI.vectorFieldWarp(effectID: effectID, objectID: object.wrappedValue.id)
    }

    private var bindings: VideoEffectPropertyBindings {
        VideoEffectPropertyBindings(object: object, effectID: effectID, model: model, targetIDs: targetIDs ?? [])
    }

    private func binding<Value>(_ path: WritableKeyPath<VectorFieldWarpSettings, Value>, fallback: Value) -> Binding<Value> {
        Binding(get: { target.value(in: model.project)?[keyPath: path] ?? fallback },
                set: { value in
                    let fields = bindings.effects.map { effect in
                        WalavideoAPI.vectorFieldWarp(effectID: effect.effectID, objectID: effect.objectID).member(path)
                    }
                    model.edit(fields) { $0 = value }
                })
    }

    private func number(key: String) -> some View {
        WalavideoEffectNumericProperty(bindings: bindings, key: { EffectAnimationKey.prefix($0) + "vectorFieldWarp." + key })
    }

    var body: some View {
        if let settings = target.value(in: model.project) {
            WalavideoInspectorGroup(WStrings.warpGeneral) {
                number(key: "amount")
                number(key: "maximumDisplacement")
                WNumericRow(title: WStrings.warpIterations, intValue: Binding(
                    get: { settings.iterations },
                    set: { binding(\.iterations, fallback: settings.iterations).wrappedValue = min(16, max(1, $0)) }
                ), graphField: bindings.effects.count == 1 ? GraphPort(owner: object.wrappedValue.id,
                    key: GraphFieldKey.vectorFieldWarpIterations(effectID)) : nil)
                WalavideoInspectorToggle(WStrings.warpFitsObjectBounds, sources: bindings.settingSources(
                    \.includesInObjectBounds, fallback: false,
                    get: { if case let .vectorFieldWarp(value) = $0 { value } else { nil } },
                    set: { settings, value in if case .vectorFieldWarp = settings { settings = .vectorFieldWarp(value) } }))
            }
            ForEach(Array(settings.points.enumerated()), id: \.element.id) { index, point in
                let prefix = "point." + point.id.uuidString + "."
                WalavideoInspectorGroup(WStrings.vectorWarpPoint((index + 1).formatted())) {
                    number(key: prefix + "x")
                    number(key: prefix + "y")
                    number(key: prefix + "radius")
                    number(key: prefix + "rotation")
                    number(key: prefix + "radial")
                }
            }
        }
    }
}
