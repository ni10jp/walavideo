import SwiftUI
import WalavideoCore

struct MeshWarpProperties: View {
    @Environment(\.walavideoPropertyTargetIDs) private var targetIDs
    @AppStorage(WalavideoPreferenceKey.usesGenAI) private var usesGenAI = WalavideoPreferenceKey.usesGenAIDefault
    let object: Binding<Object>
    let effectID: UUID
    let model: EditorModel

    private var target: WalavideoAPI.Field<MeshWarpSettings> {
        WalavideoAPI.meshWarp(effectID: effectID, objectID: object.wrappedValue.id)
    }

    private var bindings: VideoEffectPropertyBindings {
        VideoEffectPropertyBindings(object: object, effectID: effectID, model: model, targetIDs: targetIDs ?? [])
    }

    private func number(key: String) -> some View {
        WalavideoEffectNumericProperty(bindings: bindings, key: { EffectAnimationKey.prefix($0) + "meshWarp." + key })
    }

    private func dimension(_ dimension: WalavideoInsightConversation.MeshDimension, fallback: Int) -> Binding<Int> {
        Binding(get: {
            guard let mesh = target.value(in: model.project) else { return fallback }
            return dimension == .columns ? mesh.columns : mesh.rows
        }, set: { value in
            let targets = bindings.effects
            Task {
                do {
                    try await model.insight.changeMeshDimension(dimension, to: value, targets: targets, in: model)
                } catch is CancellationError {
                } catch {
                    model.presentError(error)
                }
            }
        })
    }

    var body: some View {
        if let settings = target.value(in: model.project) {
            let targets = bindings.effects
            let canChangeDimensions = usesGenAI && model.insight.canChangeMeshDimension
                && !targets.isEmpty && targets.allSatisfy { model.project.allowsAIReading(objectID: $0.objectID) }
            WalavideoInspectorGroup(WStrings.warpGeneral) {
                WNumericRow(title: WStrings.meshWarpColumns, intValue: dimension(.columns, fallback: settings.columns))
                    .disabled(!canChangeDimensions)
                WNumericRow(title: WStrings.meshWarpRows, intValue: dimension(.rows, fallback: settings.rows))
                    .disabled(!canChangeDimensions)
                number(key: "smoothness")
                WalavideoInspectorToggle(WStrings.warpFitsObjectBounds, sources: bindings.settingSources(
                    \.includesInObjectBounds, fallback: false,
                    get: { if case let .meshWarp(value) = $0 { value } else { nil } },
                    set: { settings, value in if case .meshWarp = settings { settings = .meshWarp(value) } }))
            }
            ForEach(Array(settings.points.enumerated()), id: \.element.id) { index, point in
                let prefix = "point." + point.id.uuidString + "."
                WalavideoInspectorGroup(WStrings.meshWarpPoint((index + 1).formatted())) {
                    number(key: prefix + "x")
                    number(key: prefix + "y")
                }
            }
        }
    }
}
