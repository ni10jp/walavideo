import Foundation

public enum ObjectBoundaryComponent: String, CaseIterable, Sendable {
    case sizeX = "object.boundary.sizeX"
    case sizeY = "object.boundary.sizeY"
    case sizeZ = "object.boundary.sizeZ"
    case rotationX = "object.boundary.rotationX"
    case rotationY = "object.boundary.rotationY"
    case rotationZ = "object.boundary.rotationZ"
    case cornerRadius = "object.boundary.cornerRadius"

    public func value(in boundary: SpatialObjectBoundary) -> Double {
        switch self {
        case .sizeX: boundary.size.x
        case .sizeY: boundary.size.y
        case .sizeZ: boundary.size.z
        case .rotationX: boundary.rotationDegrees.x
        case .rotationY: boundary.rotationDegrees.y
        case .rotationZ: boundary.rotationDegrees.z
        case .cornerRadius: boundary.cornerRadius
        }
    }

    public var displayName: String {
        switch self {
        case .sizeX: WStrings.objectBoundaryX
        case .sizeY: WStrings.objectBoundaryY
        case .sizeZ: WStrings.objectBoundaryZ
        case .rotationX: WStrings.objectBoundaryRotationX
        case .rotationY: WStrings.objectBoundaryRotationY
        case .rotationZ: WStrings.objectBoundaryRotationZ
        case .cornerRadius: WStrings.objectBoundaryCornerRadius
        }
    }
}

public extension Object {
    /// Fields consumed by source measurement, geometric stages, or the pixels read by a contour.
    var boundaryInputKeys: Set<String> {
        boundaryInputKeys(in: graphValues.keys)
    }

    internal func boundaryInputKeys(in fields: some Collection<String>,
                                    followedBy stageEffects: [VideoEffect] = []) -> Set<String> {
        let boundary = boundaryEffectInputs(in: fields, followedBy: stageEffects)
        var result = boundary.keys
        result.formUnion(fields.filter {
            ObjectBoundaryComponent(rawValue: $0) == nil && !EffectAnimationKey.isEffectKey($0)
        })
        if kind == .spaceReference || boundary.measuresContour {
            result.formUnion(speedEffects.map { EffectAnimationKey.speed($0.id) })
        }
        return result
    }

    internal func boundaryEffectInputKeys(in fields: some Sequence<String>,
                                          followedBy stageEffects: [VideoEffect]) -> Set<String> {
        boundaryEffectInputs(in: fields, followedBy: stageEffects).keys
    }

    private func boundaryEffectInputs(in fields: some Sequence<String>,
                                      followedBy stageEffects: [VideoEffect]) -> (keys: Set<String>, measuresContour: Bool) {
        let fieldsByEffect = Dictionary(grouping: fields.compactMap { key in
            EffectAnimationKey.referencedEffectID(in: key).map { (id: $0, key: key) }
        }, by: \.id)
        var keys: Set<String> = []
        var measuresContour = false
        var readsDrawingBounds = false
        func includeInputs(of effect: VideoEffect, contributesBoundary: Bool) -> VideoEffectGeometry.BoundaryImpact {
            let impact = VideoEffectGeometry.boundaryImpact(of: effect.settings)
            let readsGeometry = (contributesBoundary && impact.changesBoundary)
                || (readsDrawingBounds && impact.changesDrawingBounds)
            for field in fieldsByEffect[effect.id, default: []] {
                if measuresContour || (readsGeometry && impact.geometryUses(effect.id, field.key)) {
                    keys.insert(field.key)
                }
            }
            return impact
        }
        // Trace each boundary input back through the chain. A measurement reads the image,
        // while fitting to the drawing bounds reads the support polygon at that stage.
        for effect in (boundaryVideoEffects + stageEffects).reversed() where effect.isEnabled {
            let impact = includeInputs(of: effect, contributesBoundary: true)
            measuresContour = measuresContour || impact.measuresContour
            readsDrawingBounds = readsDrawingBounds || impact.fitsDrawingBounds
        }
        if let text {
            for effect in text.partCustomizations.lazy.flatMap(\.effects) where effect.isEnabled {
                _ = includeInputs(of: effect, contributesBoundary: false)
            }
        }
        return (keys, measuresContour)
    }
}
