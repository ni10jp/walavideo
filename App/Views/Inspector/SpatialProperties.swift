import SwiftUI
import WalavideoCore

/// The property owns no value: every presentation uses the same effect address and numeric row.
struct WalavideoPositionNumericProperty: View {
    let bindings: VideoEffectPropertyBindings
    let parameter: PositionParameter

    var body: some View {
        let key = parameter.animationKey(bindings.effectID)
        let fallback = PositionEffectSettings()[keyPath: parameter.keyPath]
        let raw = bindings.numberBinding(key: key) ?? .constant(fallback)
        let center = parameter == .centerX || parameter == .centerY
        let percentage = center && bindings.positionBinding(\.centerUnit, fallback: .percentage).wrappedValue == .percentage
        let factor = percentage ? 100.0 : 1.0
        let value = Binding(get: { raw.wrappedValue * factor }, set: { raw.wrappedValue = $0 / factor })
        let rotation = [.rotationX, .rotationY, .rotationZ].contains(parameter)
        let scale = [.scale, .scaleX, .scaleY, .scaleZ].contains(parameter)
        let animation = WObjectAnimationBinding(objectID: bindings.object.wrappedValue.id,
            propertyKey: key, fallback: raw,
            displayValue: { $0 * factor }, storageValue: { $0 / factor })
        WNumericRow(title: parameter.displayName, value: value, suffix: percentage ? "%" : parameter.unit,
            animatable: true, animation: animation,
            sliderRange: rotation ? -180...180 : scale ? 0...200 : percentage ? 0...100 : -1000...1000,
            sliderTracksValue: true)
    }
}

struct PositionCenterProperty: View {
    let bindings: VideoEffectPropertyBindings
    private func boundarySize(of effect: (objectID: UUID, effectID: UUID)) -> CGSize? {
        guard let frame = bindings.model.previewFrame(forObjectID: effect.objectID),
              let geometry = bindings.model.effectBoundaryGeometry(objectID: effect.objectID,
                  effectID: effect.effectID, atFrame: frame) else { return nil }
        return geometry.boundaryRect.size
    }
    private var size: CGSize {
        boundarySize(of: (bindings.object.wrappedValue.id, bindings.effectID)) ?? .zero
    }
    private var center: Binding<CGPoint> {
        let point = bindings.positionBinding(\.center, fallback: CGPoint(x: 0.5, y: 0.5))
        let unit = bindings.positionBinding(\.centerUnit, fallback: .percentage).wrappedValue
        let bounds = CGRect(origin: .zero, size: size)
        return Binding(get: {
            var settings = PositionEffectSettings(center: point.wrappedValue, centerUnit: unit)
            settings.center = point.wrappedValue
            return settings.normalizedCenter(in: bounds)
        }, set: { value in
            point.wrappedValue = unit == .percentage ? value
                : CGPoint(x: (value.x - 0.5) * size.width, y: (value.y - 0.5) * size.height)
        })
    }
    var body: some View {
        WAnchorButton(title: WStrings.rotationCentre, anchor: center, details: AnyView(
            WalavideoNumericGroup {
                WalavideoInspectorRow(WStrings.blurOriginUnit) {
                    Picker(WStrings.blurOriginUnit, selection: Binding(get: {
                        bindings.positionBinding(\.centerUnit, fallback: .percentage).wrappedValue
                    }, set: { unit in
                        bindings.model.beginEditGesture()
                        for effect in bindings.effects {
                            guard let size = boundarySize(of: effect) else { continue }
                            bindings.model.edit(mutations: [WalavideoAPI.convertPositionCenter(unit,
                                effectID: effect.effectID, objectID: effect.objectID, size: size)])
                        }
                        bindings.model.endEditGesture(actionName: WStrings.edit)
                    })) {
                        Text(WStrings.radialBlurPercentUnit).tag(RadialBlurCenterUnit.percentage)
                        Text(WStrings.radialBlurPixelUnit).tag(RadialBlurCenterUnit.pixels)
                    }.pickerStyle(.segmented).labelsHidden()
                }
                ForEach([PositionParameter.centerX, .centerY, .centerZ], id: \.self) {
                    WalavideoPositionNumericProperty(bindings: bindings, parameter: $0)
                }
            }.frame(width: WalavideoInspectorLayout.idealWidth)
        ))
    }
}

struct SpatialLayerReferenceProperty: View {
    let title: String
    @Binding var selection: UUID?
    let model: EditorModel
    var isRangeEnd = false
    var ownerID: UUID? = nil

    private var layers: [Layer] {
        let layers = model.editingTimeline.layers
        guard isRangeEnd, let ownerID, let index = layers.firstIndex(where: { $0.objects.contains(where: { $0.id == ownerID }) })
        else { return layers }
        return Array(layers.dropFirst(index + 1))
    }
    var body: some View {
        WalavideoInspectorRow(title) {
            Picker(title, selection: $selection) {
                Text(isRangeEnd ? WStrings.spatialThroughLastLayer : WStrings.notSelected).tag(UUID?.none)
                ForEach(layers) { layer in Text(model.editingTimeline.displayName(ofLayer: layer.id) ?? layer.name).tag(Optional(layer.id)) }
            }.labelsHidden()
        }
    }
}

struct CameraProperties: View {
    let object: Binding<Object>
    let model: EditorModel
    let settings: CameraSettings
    private var target: WalavideoAPI.Field<CameraSettings> { WalavideoAPI.camera(in: object.wrappedValue.id) }

    private func binding<Value>(_ path: WritableKeyPath<CameraSettings, Value>) -> Binding<Value> {
        let prior = settings[keyPath: path]
        return Binding(get: { target.member(path).value(in: model.project) ?? prior },
                       set: { value in model.edit([target.member(path)]) { $0 = value } })
    }

    var body: some View {
        WalavideoInspectorGroup(WStrings.spatialPosition) {
            ForEach([CameraParameter.x, .y, .z], id: \.self) { numeric($0) }
        }
        WalavideoInspectorGroup(WStrings.cameraTarget) {
            WalavideoInspectorRow(WStrings.cameraTargetKind) {
                Picker(WStrings.cameraTargetKind, selection: binding(\.targetKind)) {
                    Text(WStrings.spatialCoordinates).tag(SpatialTargetKind.coordinates)
                    Text(WStrings.contourLayer).tag(SpatialTargetKind.layer)
                }.pickerStyle(.segmented).labelsHidden()
            }
            if object.wrappedValue.camera?.targetKind == .coordinates {
                ForEach([CameraParameter.targetX, .targetY, .targetZ], id: \.self) { numeric($0) }
            } else {
                SpatialLayerReferenceProperty(title: WStrings.cameraTargetLayer, selection: binding(\.targetLayerID), model: model)
            }
        }
        WalavideoNumericGroup {
            numeric(.roll)
            numeric(.fieldOfView)
            SpatialLayerReferenceProperty(title: WStrings.spatialRangeEnd, selection: binding(\.lastLayerID),
                                          model: model, isRangeEnd: true, ownerID: object.wrappedValue.id)
        }
        WalavideoInspectorGroup(WStrings.depthBlur, initiallyExpanded: false) {
            numeric(.depthBlur)
            WalavideoInspectorRow(WStrings.cameraFocusKind) {
                Picker(WStrings.cameraFocusKind, selection: binding(\.focusKind)) {
                    Text(WStrings.lensBlurDistance).tag(CameraFocusKind.distance)
                    Text(WStrings.contourLayer).tag(CameraFocusKind.layer)
                }.pickerStyle(.segmented).labelsHidden()
            }
            if object.wrappedValue.camera?.focusKind == .distance { numeric(.focusDistance) }
            else {
                SpatialLayerReferenceProperty(title: WStrings.cameraFocusLayer, selection: binding(\.focusLayerID), model: model)
            }
        }
    }

    private func numeric(_ p: CameraParameter) -> some View {
        let value = binding(p.keyPath)
        return WNumericRow(title: p.displayName, value: value, suffix: p.unit, animatable: true,
            animation: WObjectAnimationBinding(objectID: object.wrappedValue.id, propertyKey: p.animationKey,
                fallback: value, displayValue: { $0 }, storageValue: { $0 }),
            sliderRange: p == .fieldOfView ? 1...179 : p == .depthBlur ? 0...100 : p == .roll ? -180...180 : p == .focusDistance ? 1...2000 : -1000...1000,
            sliderTracksValue: p != .fieldOfView && p != .depthBlur,
            requiresPositive: p == .focusDistance, minimumExclusive: p == .fieldOfView ? 0 : nil,
            maximumExclusive: p == .fieldOfView ? 180 : nil)
    }
}

struct ParallelLightProperties: View {
    let object: Binding<Object>
    let model: EditorModel
    let settings: ParallelLightSettings
    private var target: WalavideoAPI.Field<ParallelLightSettings> { WalavideoAPI.parallelLight(in: object.wrappedValue.id) }
    private func binding<Value>(_ path: WritableKeyPath<ParallelLightSettings, Value>) -> Binding<Value> {
        let prior = settings[keyPath: path]
        return Binding(get: { target.member(path).value(in: model.project) ?? prior },
                       set: { value in model.edit([target.member(path)]) { $0 = value } })
    }
    var body: some View {
        WalavideoInspectorGroup(WStrings.parallelLight) {
            ForEach(ParallelLightParameter.allCases, id: \.self) { p in
                if let shown = WalavideoAPI.numericPresentation(of: object.wrappedValue, key: p.animationKey) {
                    let value = binding(p.keyPath)
                    WNumericRow(title: shown.name, value: value, suffix: shown.unit, animatable: true,
                        animation: WObjectAnimationBinding(objectID: object.wrappedValue.id, propertyKey: p.animationKey,
                            fallback: value, displayValue: { $0 }, storageValue: { $0 }),
                        sliderRange: shown.sliderRange, sliderTracksValue: shown.sliderTracksValue)
                }
            }
            WOKLCHColorField(title: WStrings.colour, color: binding(\.color),
                animation: WColorAnimationBinding(object: object, target: ParallelLightSettings.colorTarget, model: model))
            WalavideoInspectorToggle(WStrings.lightCastsShadow, isOn: binding(\.castsShadow))
            SpatialLayerReferenceProperty(title: WStrings.spatialRangeEnd, selection: binding(\.lastLayerID),
                                          model: model, isRangeEnd: true, ownerID: object.wrappedValue.id)
        }
    }
}

struct PlacementEffectProperties: View {
    @Environment(\.walavideoPropertyTargetIDs) private var targetIDs
    let object: Binding<Object>
    let effectID: UUID
    let model: EditorModel

    private var bindings: VideoEffectPropertyBindings {
        VideoEffectPropertyBindings(object: object, effectID: effectID, model: model, targetIDs: targetIDs ?? [])
    }

    var body: some View {
        Group {
            WalavideoInspectorRow(WStrings.placementReference) {
                WalavideoPlacementReferencePicker(bindings: bindings)
            }
            WalavideoNumericGroup {
                ForEach([PlacementParameter.x, .y, .z], id: \.self) {
                    WalavideoPlacementNumericProperty(bindings: bindings, parameter: $0)
                }
            }
            WalavideoInspectorToggle(WStrings.matchScaleX, sources: bindings.sources { $0.placementBinding(\.matchesScaleX, fallback: false) })
            WalavideoInspectorToggle(WStrings.matchScaleY, sources: bindings.sources { $0.placementBinding(\.matchesScaleY, fallback: false) })
            WalavideoInspectorToggle(WStrings.matchScaleZ, sources: bindings.sources { $0.placementBinding(\.matchesScaleZ, fallback: false) })
            WalavideoInspectorToggle(WStrings.matchRotationX, sources: bindings.sources { $0.placementBinding(\.matchesRotationX, fallback: false) })
            WalavideoInspectorToggle(WStrings.matchRotationY, sources: bindings.sources { $0.placementBinding(\.matchesRotationY, fallback: false) })
            WalavideoInspectorToggle(WStrings.matchRotationZ, sources: bindings.sources { $0.placementBinding(\.matchesRotationZ, fallback: false) })
            WalavideoInspectorRow(WStrings.anchorReference) {
                Picker(WStrings.anchorReference, selection: Binding(get: {
                    bindings.placementBinding(\.anchorUnit, fallback: .percentage).wrappedValue
                }, set: { unit in
                    bindings.model.beginEditGesture()
                    for effect in bindings.effects {
                        guard let frame = bindings.model.previewFrame(forObjectID: effect.objectID),
                              let geometry = bindings.model.effectBoundaryGeometry(objectID: effect.objectID,
                                  effectID: effect.effectID, atFrame: frame) else { continue }
                        bindings.model.edit(mutations: [WalavideoAPI.convertPlacementAnchor(unit,
                            effectID: effect.effectID, objectID: effect.objectID, boundary: geometry.spatialBoundary)])
                    }
                    bindings.model.endEditGesture(actionName: WStrings.edit)
                })) {
                    Text(WStrings.radialBlurPercentUnit).tag(RadialBlurCenterUnit.percentage)
                    Text(WStrings.radialBlurPixelUnit).tag(RadialBlurCenterUnit.pixels)
                }.pickerStyle(.segmented).labelsHidden()
            }
            WalavideoNumericGroup {
                ForEach([PlacementParameter.anchorX, .anchorY, .anchorZ], id: \.self) {
                    WalavideoPlacementNumericProperty(bindings: bindings, parameter: $0)
                }
            }
        }
    }
}

private struct WalavideoPlacementReferencePicker: View {
    let bindings: VideoEffectPropertyBindings

    var body: some View {
        Picker(WStrings.placementReference, selection: bindings.placementBinding(\.targetObjectID, fallback: nil)) {
            Text(WStrings.entireCanvas).tag(UUID?.none)
            ForEach(bindings.placementReferenceCandidates) { object in
                Text(WalavideoObjectDisplayName.displayName(for: object)).tag(Optional(object.id))
            }
        }.labelsHidden()
    }
}

struct WalavideoPlacementNumericProperty: View {
    let bindings: VideoEffectPropertyBindings
    let parameter: PlacementParameter

    var body: some View {
        let key = parameter.animationKey(bindings.effectID)
        let fallback = PlacementEffectSettings()[keyPath: parameter.keyPath]
        let raw = bindings.numberBinding(key: key) ?? .constant(fallback)
        let anchor = [PlacementParameter.anchorX, .anchorY, .anchorZ].contains(parameter)
        let percentage = !anchor || bindings.placementBinding(\.anchorUnit, fallback: .percentage).wrappedValue == .percentage
        let factor = percentage ? 100.0 : 1.0
        let value = Binding(get: { raw.wrappedValue * factor }, set: { raw.wrappedValue = $0 / factor })
        let animation = WObjectAnimationBinding(objectID: bindings.object.wrappedValue.id,
            propertyKey: key, fallback: raw,
            displayValue: { $0 * factor }, storageValue: { $0 / factor })
        WNumericRow(title: parameter.displayName, value: value, suffix: percentage ? "%" : "px",
            animatable: true, animation: animation, sliderRange: percentage ? 0...100 : -1000...1000,
            sliderTracksValue: true)
    }
}
