import SwiftUI
import WalavideoCore

struct ContourMorphProperties: View {
    @Environment(\.walavideoPropertyTargetIDs) private var targetIDs
  let object: Binding<Object>
  let effectID: UUID
  let model: EditorModel
  @Environment(\.openWindow) private var openWindow

  private var target: WalavideoAPI.Field<ContourMorphSettings> {
    WalavideoAPI.videoSettings(
      effectID: effectID, objectID: object.wrappedValue.id
    )
    .field(
      get: { if case .contourMorph(let s) = $0 { s } else { nil } },
      set: { value, s in if case .contourMorph = value { value = .contourMorph(s) } })
  }
  private func binding<Value>(_ path: WritableKeyPath<ContourMorphSettings, Value>) -> Binding<
    Value
  > {
    Binding(
      get: {
        target.value(in: model.project)?[keyPath: path] ?? ContourMorphSettings()[keyPath: path]
      },
      set: { value in model.edit([target.member(path)]) { $0 = value } })
  }
  private var kind: Binding<ContourTargetKind> {
    Binding(
      get: { binding(\.targetKind).wrappedValue },
      set: { kind in
        model.edit([target]) {
          $0.targetKind = kind
          $0.reference = nil
        }
      })
  }
  private func allows(_ reference: RenderSourceReference) -> Bool {
    WalavideoAPI.canReferenceRenderSource(reference, fromObject: object.wrappedValue.id, in: model.project)
  }
  var body: some View {
    WalavideoInspectorGroup(WStrings.contourTargetGroup) {
      WalavideoInspectorRow(WStrings.contourTargetKind) {
        Picker(WStrings.contourTargetKind, selection: kind) {
          ForEach(ContourTargetKind.allCases, id: \.self) { Text($0.displayName).tag($0) }
        }.labelsHidden()
      }
      if kind.wrappedValue != .shape {
        WalavideoInspectorRow(WStrings.contourTargetGroup) {
          Picker(WStrings.contourTargetGroup, selection: binding(\.reference)) {
            Text(WStrings.notSelected).tag(RenderSourceReference?.none)
            ForEach(model.project.spaces) { space in
              if kind.wrappedValue == .space {
                if allows(.space(space.id)) {
                  Text(space.name).tag(Optional(RenderSourceReference.space(space.id)))
                }
              } else {
                ForEach(space.timeline.layers) { layer in
                  if allows(.layer(spaceID: space.id, layerID: layer.id)) {
                    Text(space.name + " / " + (space.timeline.displayName(ofLayer: layer.id) ?? layer.name)).tag(
                      Optional(RenderSourceReference.layer(spaceID: space.id, layerID: layer.id)))
                  }
                }
              }
            }
          }.labelsHidden()
        }
      }
      numeric(.amount)
    }
    if kind.wrappedValue == .shape {
      WalavideoInspectorGroup(WStrings.shape) {
        ShapeProperties(
          shape: binding(\.shape),
          pathEditAddress: .effect(objectID: object.wrappedValue.id, effectID: effectID)
        ) { field, _ in
          numeric(shapeParameter(field))
        }
      }
    }
    WalavideoInspectorGroup(WStrings.contourPlacementTime) {
      WEnumPicker(title: WStrings.contourAlignment, selection: binding(\.alignment))
      WEnumPicker(title: WStrings.contourSizing, selection: binding(\.sizing))
      numeric(.x)
      numeric(.y)
      numeric(.scalePercent)
      numeric(.aspect)
      numeric(.rotationDegrees)
      if kind.wrappedValue != .shape {
        WalavideoInspectorToggle(WStrings.contourFollowsTime, isOn: binding(\.followsTargetTime))
        if binding(\.followsTargetTime).wrappedValue {
          numeric(.timeOffsetSeconds)
          numeric(.speedPercent)
          WEnumPicker(title: WStrings.mediaEnd, selection: binding(\.tailMode))
        } else {
          numeric(.referenceSeconds)
        }
      }
    }
    WalavideoInspectorGroup(WStrings.contourGroup) {
      WalavideoInspectorRow(WStrings.contourHoles) {
        Picker(WStrings.contourHoles, selection: binding(\.holes)) {
          ForEach(ContourHolePolicy.allCases, id: \.self) { Text($0.displayName).tag($0) }
        }.labelsHidden()
      }
      WalavideoInspectorRow(WStrings.contourMethod) {
        Picker(WStrings.contourMethod, selection: binding(\.method)) {
          ForEach(ContourMorphMethod.allCases, id: \.self) { Text($0.displayName).tag($0) }
        }.labelsHidden()
      }
      numeric(.threshold)
      numeric(.outlineBlur)
      if binding(\.method).wrappedValue == .correspondence { correspondence }
    }
    WalavideoInspectorGroup(WStrings.contourPattern) {
      WalavideoInspectorToggle(WStrings.contourDeformsPattern, isOn: binding(\.deformsPattern))
      WEnumPicker(title: WStrings.contourInterpolation, selection: binding(\.interpolation))
      if kind.wrappedValue != .shape {
        WEnumPicker(title: WStrings.contourExpansion, selection: binding(\.expansion))
      }
      if binding(\.method).wrappedValue == .correspondence {
        numeric(.patternUniformity)
        numeric(.fixedStrength)
        fixedPoints
      }
    }
    WalavideoInspectorGroup(WStrings.contourAmountMap) {
      mapSource(\.amountMap, title: WStrings.contourAmountMap)
      WalavideoInspectorToggle(WStrings.invert, isOn: binding(\.invertsAmountMap))
      numeric(.amountMapStrength)
      Button(WStrings.contourDistribution) {
        openWindow(
          id: WalavideoWindowID.propertyCurve,
          value: PropertyCurveEditorTarget(
            documentID: model.documentID,
            objectID: object.wrappedValue.id,
            source: .effect(id: effectID, key: "distribution", title: WStrings.contourDistribution)))
      }
    }
    WalavideoInspectorGroup(WStrings.contourTimeMap) {
      mapSource(\.timeMap, title: WStrings.contourTimeMap)
      numeric(.timeShiftSeconds)
    }
    WalavideoInspectorGroup(WStrings.contourPrecision) {
      WEnumPicker(title: WStrings.contourBoundaryPrecision, selection: binding(\.boundaryPrecision))
      if binding(\.method).wrappedValue == .correspondence
        || binding(\.holes).wrappedValue != .target
      {
        numeric(.extractionResolution)
      }
      if binding(\.method).wrappedValue == .correspondence {
        numeric(.tolerance)
        numeric(.pointSpacing)
        numeric(.gridSpacing)
      }
    }
  }

  private func mapSource(_ path: WritableKeyPath<ContourMorphSettings, EffectImageSource>, title: String) -> some View {
    EffectImageSourceField(source: binding(path), title: title, objectID: object.wrappedValue.id, model: model)
  }

  private var correspondence: some View {
    Group {
      WalavideoInspectorRow(WStrings.contourMatchBasis) {
        Picker(WStrings.contourMatchBasis, selection: binding(\.matchBasis)) {
          ForEach(ContourMatchBasis.allCases, id: \.self) { Text($0.displayName).tag($0) }
        }.labelsHidden()
      }
      WalavideoInspectorToggle(
        WStrings.contourTopologyChanges, isOn: binding(\.allowsTopologyChanges))
      numeric(.startOffset)
      WalavideoInspectorToggle(WStrings.contourReverseDirection, isOn: binding(\.reversesDirection))
      WalavideoInspectorRow(WStrings.contourUnmatched) {
        Picker(WStrings.contourUnmatched, selection: binding(\.unmatched)) {
          ForEach(ContourUnmatchedPolicy.allCases, id: \.self) { Text($0.displayName).tag($0) }
        }.labelsHidden()
      }
      WalavideoInspectorGroup(WStrings.contourConvergence) {
        numeric(.convergenceX)
        numeric(.convergenceY)
      }
      numeric(.mergeTarget)
      numeric(.cornerRetention)
      numeric(.smoothness)
      numeric(.areaPreservation)
      numeric(.minimumRegion)
      WalavideoInspectorToggle(
        WStrings.contourSuppressIntersection, isOn: binding(\.suppressesSelfIntersection))
      contourPairs
      pointPairs
    }
  }
  private func fieldBinding<Value>(_ field: WalavideoAPI.Field<Value>, fallback: Value) -> Binding<
    Value
  > {
    Binding(
      get: { field.value(in: model.project) ?? fallback },
      set: { value in model.edit([field]) { $0 = value } })
  }
  private var contourPairs: some View {
    WalavideoInspectorGroup(WStrings.contourPairs) {
      ForEach(binding(\.pairs).wrappedValue) { pair in
        let field = target.member(\.pairs).element(pair.id)
        WNumericRow(
          title: WStrings.contourSourceOutline,
          intValue: fieldBinding(field.member(\.source), fallback: pair.source))
        WNumericRow(
          title: WStrings.contourTargetOutline,
          intValue: fieldBinding(field.member(\.target), fallback: pair.target))
        Button(WStrings.delete) {
          model.edit([target.member(\.pairs)]) { $0.removeAll { $0.id == pair.id } }
        }
      }
      HStack {
        Button(WStrings.add) { model.edit([target.member(\.pairs)]) { $0.append(ContourPair()) } }
        Button(WStrings.contourAutoMatch) {
          model.edit([target.member(\.pairs)]) { $0.removeAll() }
        }
      }
    }
  }
  private var pointPairs: some View {
    WalavideoInspectorGroup(WStrings.contourPointPairs) {
      ForEach(binding(\.pointPairs).wrappedValue) { pair in
        let prefix =
          EffectAnimationKey.prefix(effectID) + "contourMorph.point." + pair.id.uuidString + "."
        WalavideoInspectorGroup(WStrings.contourSourcePoint) {
          pointRow(WStrings.contourX, key: prefix + "sourceX")
          pointRow(WStrings.contourY, key: prefix + "sourceY")
        }
        WalavideoInspectorGroup(WStrings.contourTargetPoint) {
          pointRow(WStrings.contourX, key: prefix + "targetX")
          pointRow(WStrings.contourY, key: prefix + "targetY")
        }
        Button(WStrings.delete) {
          model.edit([target.member(\.pointPairs)]) { $0.removeAll { $0.id == pair.id } }
        }
      }
      Button(WStrings.add) {
        model.edit([target.member(\.pointPairs)]) { $0.append(ContourPointPair()) }
      }
      numeric(.pointPairStrength)
    }
  }
  private var fixedPoints: some View {
    WalavideoInspectorGroup(WStrings.contourFixedPoints) {
      ForEach(binding(\.fixedPoints).wrappedValue) { pin in
        let prefix =
          EffectAnimationKey.prefix(effectID) + "contourMorph.fixed." + pin.id.uuidString + "."
        pointRow(WStrings.contourX, key: prefix + "x")
        pointRow(WStrings.contourY, key: prefix + "y")
        Button(WStrings.delete) {
          model.edit([target.member(\.fixedPoints)]) { $0.removeAll { $0.id == pin.id } }
        }
      }
      Button(WStrings.add) {
        model.edit([target.member(\.fixedPoints)]) { $0.append(ContourFixedPoint()) }
      }
    }
  }
  private func pointRow(_ title: String, key: String) -> some View {
    VideoEffectPropertyBindings(object: object, effectID: effectID, model: model,
            targetIDs: targetIDs ?? [])
      .numericRow(title: title, suffix: "px", key: key)
  }

  private func shapeParameter(_ field: ShapeNumericField) -> ContourMorphParameter {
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
  private func numeric(_ parameter: ContourMorphParameter) -> some View {
    WalavideoEffectNumericProperty(bindings: VideoEffectPropertyBindings(object: object, effectID: effectID, model: model,
                                                                         targetIDs: targetIDs ?? []),
                                   key: parameter.animationKey)
  }
}

extension ContourAlignment: DisplayNamed {}
extension ContourSizing: DisplayNamed {}
extension ContourExpansion: DisplayNamed {}
extension ContourInterpolation: DisplayNamed {}
extension ContourBoundaryPrecision: DisplayNamed {}
extension EffectImageSource.Kind: DisplayNamed {}
