import SwiftUI
import UniformTypeIdentifiers
import WalavideoCore

/// Shared source selection, used for geometric alpha inputs and numerical maps.
struct EffectImageSourceField: View {
  @Binding var source: EffectImageSource
  let title: String
  var noneTitle: String = WStrings.none
  var imageTitle: String = WStrings.image
  var layerTitle: String = WStrings.contourLayer
  var includesBackground = false
  var allowedContentTypes: [UTType] = [.image]
  let objectID: UUID
  let model: EditorModel
  private var kind: Binding<EffectImageSource.Kind> {
    Binding(
      get: { source.kind },
      set: { value in
        source =
          switch value {
          case .none: .none
          case .image: .image(nil)
          case .space: .space(nil)
          case .layer: .layer(spaceID: nil, layerID: nil)
          }
      })
  }
  private func allows(_ reference: RenderSourceReference) -> Bool {
    WalavideoAPI.canReferenceRenderSource(reference, fromObject: objectID, in: model.project)
  }
  var body: some View {
    WalavideoInspectorRow(title) {
      Picker(title, selection: kind) {
        ForEach(EffectImageSource.Kind.allCases, id: \.self) { kind in
          Text(kind == .none ? noneTitle : kind == .image ? imageTitle : kind.displayName).tag(kind)
        }
      }.labelsHidden()
    }
    if case .image = source {
      WMediaFileField(
        title: WStrings.file, objectID: objectID,
        media: source.media, model: model,
        allowedContentTypes: allowedContentTypes,
        onSelect: { url in
          do { source = .image(try model.registerMedia(url: url)) } catch {
            model.presentError(error)
          }
        })
    } else if source.kind == .space || source.kind == .layer {
      let reference = Binding<RenderSourceReference?>(
        get: { source.reference },
        set: { ref in
          switch ref {
          case .background(let id): source = .background(id)
          case .space(let id): source = .space(id)
          case .layer(let space, let layer): source = .layer(spaceID: space, layerID: layer)
          case nil:
            source = source.kind == .space ? .space(nil) : .layer(spaceID: nil, layerID: nil)
          }
        })
      WalavideoInspectorRow(source.kind == .space ? WStrings.space : layerTitle) {
        Picker(title, selection: reference) {
          Text(WStrings.notSelected).tag(RenderSourceReference?.none)
          ForEach(model.project.spaces) { space in
            if source.kind == .space {
              if allows(.space(space.id)) {
                Text(space.name).tag(Optional(RenderSourceReference.space(space.id)))
              }
            } else {
              if includesBackground {
                Text(space.name + " / " + WStrings.background).tag(Optional(RenderSourceReference.background(space.id)))
              }
              ForEach(space.timeline.layers) { layer in
                let allowed = allows(.layer(spaceID: space.id, layerID: layer.id))
                if allowed {
                  Text(space.name + " / " + (space.timeline.displayName(ofLayer: layer.id) ?? layer.name)).tag(
                    Optional(RenderSourceReference.layer(spaceID: space.id, layerID: layer.id)))
                }
              }
            }
          }
        }.labelsHidden()
      }
    }
  }
}

struct BlurOriginProperties: View {
    @Environment(\.walavideoPropertyTargetIDs) private var targetIDs
  let object: Binding<Object>
  let effectID: UUID
  let model: EditorModel
  private var target: WalavideoAPI.Field<BlurOrigin> {
    WalavideoAPI.videoSettings(
      effectID: effectID, objectID: object.wrappedValue.id
    )
    .field(get: { $0.storedBlurOrigin }, set: { $0.blurOrigin = $1 })
  }
  private var effects: [(objectID: UUID, effectID: UUID)] {
    VideoEffectPropertyBindings(object: object, effectID: effectID, model: model, targetIDs: targetIDs ?? []).effects
  }
  private func binding<V>(_ path: WritableKeyPath<BlurOrigin, V>) -> Binding<V> {
    Binding(
      get: { target.value(in: model.project)?[keyPath: path] ?? BlurOrigin()[keyPath: path] },
      set: { value in
        model.edit(VideoEffectPropertyBindings(object: object, effectID: effectID, model: model,
                                               targetIDs: targetIDs ?? [])
          .settingsFields(get: { $0.storedBlurOrigin }, set: { $0.blurOrigin = $1 })
          .map { $0.member(path) }) { $0 = value }
      })
  }
  private var origin: BlurOrigin { target.value(in: model.project) ?? BlurOrigin() }
  private func numeric(_ parameter: BlurOriginParameter) -> some View {
    WalavideoEffectNumericProperty(bindings: VideoEffectPropertyBindings(object: object, effectID: effectID, model: model,
                                                                         targetIDs: targetIDs ?? []),
                                   key: parameter.animationKey)
  }
  var body: some View {
    WalavideoNumericGroup {
      WalavideoInspectorRow(WStrings.blurOriginKind) {
        Picker(
          WStrings.blurOriginKind,
          selection: Binding(
            get: { origin.kind },
            set: { kind in
              // A line's path is laid out on the boundary of the object it belongs to.
              var sizes: [UUID: CGSize] = [:]
              for effect in effects {
                guard let frame = model.previewFrame(forObjectID: effect.objectID),
                  let size = model.effectBoundaryGeometry(
                    objectID: effect.objectID, effectID: effect.effectID, atFrame: frame)?.boundaryRect.size
                else { return }
                sizes[effect.effectID] = size
              }
              model.beginEditGesture()
              for effect in effects {
                let field = WalavideoAPI.videoSettings(effectID: effect.effectID, objectID: effect.objectID)
                  .field(get: { $0.storedBlurOrigin }, set: { $0.blurOrigin = $1 })
                model.edit([field]) {
                  $0.kind = kind
                  if kind == .line, let size = sizes[effect.effectID] { $0.shape.setKind(.path, canvasSize: size) }
                }
              }
              model.endEditGesture(actionName: WStrings.edit)
            })
        ) {
          ForEach(BlurOriginKind.allCases, id: \.self) { Text($0.displayName).tag($0) }
        }.pickerStyle(.segmented).labelsHidden()
      }
      if origin.kind == .point {
        WalavideoInspectorRow(WStrings.blurOriginUnit) {
          Picker(
            WStrings.blurOriginUnit,
            selection: Binding(
              get: { origin.centerUnit },
              set: { unit in
                model.beginEditGesture()
                for effect in effects {
                  guard let frame = model.previewFrame(forObjectID: effect.objectID) else { continue }
                  model.convertBlurOriginUnit(
                    objectID: effect.objectID, effectID: effect.effectID, to: unit, atFrame: frame)
                }
                model.endEditGesture(actionName: WStrings.edit)
              })
          ) {
            Text(WStrings.radialBlurPercentUnit).tag(RadialBlurCenterUnit.percentage)
            Text(WStrings.radialBlurPixelUnit).tag(RadialBlurCenterUnit.pixels)
          }.pickerStyle(.segmented).labelsHidden()
        }
        numeric(.centerX)
        numeric(.centerY)
      }
    }
    if origin.kind == .area {
      EffectImageSourceField(
        source: binding(\.source), title: WStrings.blurAreaSource,
        noneTitle: WStrings.shape, objectID: object.wrappedValue.id, model: model)
    }
    if origin.usesShape {
      ShapeProperties(
        shape: binding(\.shape), showsKind: origin.kind != .line,
        pathEditAddress: .effect(objectID: object.wrappedValue.id, effectID: effectID)
      ) { field, _ in
        numeric(Self.parameter(field))
      }
    }
  }
  private static func parameter(_ field: ShapeNumericField) -> BlurOriginParameter {
    switch field {
    case .width: .width
    case .height: .height
    case .aspectRatio: .aspectRatio
    case .cornerRadius: .cornerRadius
    case .cornerRadiusTopLeft: .cornerRadiusTopLeft
    case .cornerRadiusTopRight: .cornerRadiusTopRight
    case .cornerRadiusBottomLeft: .cornerRadiusBottomLeft
    case .cornerRadiusBottomRight: .cornerRadiusBottomRight
    case .polygonSides: .polygonSides
    }
  }
}

struct LensBlurFlowProperties: View {
    @Environment(\.walavideoPropertyTargetIDs) private var targetIDs
  let object: Binding<Object>
  let effectID: UUID
  let model: EditorModel
  private var target: WalavideoAPI.Field<VideoEffectSettings> {
    WalavideoAPI.videoSettings(effectID: effectID, objectID: object.wrappedValue.id)
  }
  private var settings: LensBlurSettings {
    switch target.value(in: model.project) {
    case .lensBlur(let s): s
    default: LensBlurSettings()
    }
  }
  private func binding<V>(_ path: WritableKeyPath<LensBlurSettings, V>) -> Binding<V> {
    Binding(
      get: { settings[keyPath: path] },
      set: { value in
        let targets = VideoEffectPropertyBindings(object: object, effectID: effectID, model: model,
                                                  targetIDs: targetIDs ?? [])
          .effects.map { WalavideoAPI.videoSettings(effectID: $0.effectID, objectID: $0.objectID) }
        model.edit(targets) {
          switch $0 {
          case .lensBlur(var s):
            s[keyPath: path] = value
            $0 = .lensBlur(s)
          default: break
          }
        }
      })
  }
  var body: some View {
    WEnumPicker(title: WStrings.lensBlurFlow, selection: binding(\.flow))
    if settings.flow != .none {
      DirectionMapProperties(object: object, effectID: effectID, model: model)
      WalavideoEffectNumericProperty(bindings: VideoEffectPropertyBindings(object: object, effectID: effectID, model: model,
            targetIDs: targetIDs ?? []), key: LensBlurParameter.flowAmount.animationKey)
      if settings.flow == .directional {
        WalavideoEffectNumericProperty(bindings: VideoEffectPropertyBindings(object: object, effectID: effectID, model: model,
            targetIDs: targetIDs ?? []), key: LensBlurParameter.angleDegrees.animationKey)
      } else {
        WalavideoInspectorRow(WStrings.lensBlurFlowUnit) {
          Picker(WStrings.lensBlurFlowUnit, selection: binding(\.flowUnit))
          {
            Text(WStrings.radialBlurPixelUnit).tag(RadialBlurCenterUnit.pixels)
            Text(WStrings.radialBlurPercentUnit).tag(RadialBlurCenterUnit.percentage)
          }.pickerStyle(.segmented).labelsHidden()
        }
      }
    }
  }
}

struct LensBlurProperties: View {
    @Environment(\.walavideoPropertyTargetIDs) private var targetIDs
  let object: Binding<Object>
  let effectID: UUID
  let model: EditorModel
  @Environment(\.openWindow) private var openWindow
  private var target: WalavideoAPI.Field<LensBlurSettings> {
    WalavideoAPI.videoSettings(
      effectID: effectID, objectID: object.wrappedValue.id
    )
    .field(get: { if case .lensBlur(let s) = $0 { s } else { nil } }, set: { $0 = .lensBlur($1) })
  }
  private func binding<V>(_ path: WritableKeyPath<LensBlurSettings, V>) -> Binding<V> {
    Binding(
      get: { target.value(in: model.project)?[keyPath: path] ?? LensBlurSettings()[keyPath: path] },
      set: { value in
        model.edit(VideoEffectPropertyBindings(object: object, effectID: effectID, model: model,
                                               targetIDs: targetIDs ?? [])
          .settingsFields(get: { if case .lensBlur(let s) = $0 { s } else { nil } }, set: { $0 = .lensBlur($1) })
          .map { $0.member(path) }) { $0 = value }
      })
  }
  private func sources(_ path: WritableKeyPath<LensBlurSettings, Bool>) -> [Binding<Bool>] {
    VideoEffectPropertyBindings(object: object, effectID: effectID, model: model, targetIDs: targetIDs ?? [])
      .settingSources(
        path, fallback: LensBlurSettings()[keyPath: path],
        get: { if case .lensBlur(let s) = $0 { s } else { nil } }, set: { $0 = .lensBlur($1) })
  }
  var body: some View {
    let settings = target.value(in: model.project) ?? LensBlurSettings()
    let bindings = VideoEffectPropertyBindings(object: object, effectID: effectID, model: model,
            targetIDs: targetIDs ?? [])
    WalavideoNumericGroup {
      WalavideoEffectNumericProperty(bindings: bindings, key: LensBlurParameter.radius.animationKey)
      WEnumPicker(title: WStrings.lensBlurDistribution, selection: binding(\.distribution))
      if settings.distribution == .distance {
        WalavideoEffectNumericProperty(bindings: bindings, key: LensBlurParameter.distance.animationKey)
        Button(WStrings.lensBlurCurve) {
          openWindow(
            id: WalavideoWindowID.propertyCurve,
            value: PropertyCurveEditorTarget(
              documentID: model.documentID,
              objectID: object.wrappedValue.id,
              source: .effect(id: effectID, key: "distribution", title: WStrings.lensBlurCurve)))
        }
      }
      LensBlurFlowProperties(object: object, effectID: effectID, model: model)
    }
    if settings.needsOrigin { BlurOriginProperties(object: object, effectID: effectID, model: model) }
    WalavideoInspectorToggle(WStrings.blurFixDrawingBounds, sources: sources(\.fixesDrawingBounds))
    WalavideoInspectorToggle(WStrings.extendEdges, sources: sources(\.extendsEdges))
  }
}

extension LensBlurFlow: DisplayNamed {}
extension LensBlurDistribution: DisplayNamed {}
