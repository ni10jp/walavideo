import CoreGraphics
import Foundation
import WalavideoCore

struct WalavideoManipulationPoint: Identifiable {
    var id: UUID? { keyframeID }
    let keyframeID: UUID?
    let localFrame: Int
    let anchor: CGPoint
    let center: CGPoint
    let boundary: ObjectBoundary?
    let effectToCanvas: CGAffineTransform
    let settings: PositionEffectSettings
}

/// The same animation, effect geometry and placement used by rendering, without rendering pixels.
struct WalavideoManipulationGeometry: Equatable, Sendable {
    let project: Project
    let source: Object
    let effectID: UUID
    let mediaSizes: [UUID: CGSize]

    func point(localFrame: Int, keyframeID: UUID? = nil,
               overriding values: [WalavideoManipulationComponent: Double] = [:]) throws -> WalavideoManipulationPoint? {
        var prefix: PrefixGeometry?
        return try point(localFrame: localFrame, keyframeID: keyframeID, overriding: values, prefix: &prefix)
    }

    /// Reuse unchanged effects before the edited position within one trajectory calculation.
    private struct PrefixGeometry {
        let bounds: CGRect
        let effects: [VideoEffect]
        let geometry: VideoEffectGeometry
        let references: [UUID: SpatialObjectBoundary]
        let enclosures: [UUID: [SpatialObjectBoundary]]
    }

    private func point(localFrame: Int, keyframeID: UUID? = nil,
                       overriding values: [WalavideoManipulationComponent: Double] = [:],
                       prefix: inout PrefixGeometry?) throws -> WalavideoManipulationPoint? {
        let project = try AppObjectPlacementResolver.resolvingSpaceDimensions(in: self.project,
            spaceID: self.project.rootSpaceID, frame: source.startFrame + localFrame,
            mediaPixelSize: { mediaSizes[$0.token] })
        let resolver = AppObjectPlacementResolver(project: project, frame: source.startFrame + localFrame,
            mediaPixelSize: { mediaSizes[$0.token] })
        var object = resolver.evaluated(source)
        if !values.isEmpty, let index = object.videoEffects.firstIndex(where: { $0.id == effectID }),
           case var .position(settings) = object.videoEffects[index].settings {
            for (component, value) in values { settings[keyPath: component.keyPath] = value }
            object.videoEffects[index].settings = .position(settings)
        }
        let projectSize = project.rootSpace.pixelSize
        let references = try resolver.placementBoundaries(of: object)
        let enclosures = try resolver.enclosureBoundaries(of: object)
        let isRegion = object.regionEffects.contains { $0.id == effectID }
        let bounds = isRegion ? object.partialEffect?.bounds(in: projectSize) : resolver.effectBaseBounds(of: object)
        guard let bounds else { return nil }
        let effects = isRegion ? object.regionEffects.compactMap(\.video) : object.imageVideoEffects
        guard let index = effects.firstIndex(where: { $0.id == effectID && $0.isEnabled }) else { return nil }
        let prefixEffects = Array(effects[..<index])
        if prefix?.bounds != bounds || prefix?.effects != prefixEffects || prefix?.references != references
            || prefix?.enclosures != enclosures {
            var geometry = VideoEffectGeometry(bounds: bounds, yAxisPointsDown: true)
            geometry.applyEnabled(prefixEffects, projectSize: projectSize, placementBoundaries: references,
                                  enclosureBoundaries: enclosures)
            prefix = PrefixGeometry(bounds: bounds, effects: prefixEffects, geometry: geometry,
                                    references: references, enclosures: enclosures)
        }
        guard var geometry = prefix?.geometry else { return nil }
        var settings: PositionEffectSettings?
        var anchor: CGPoint?
        var center: CGPoint?
        var suffix = CGAffineTransform.identity
        for effect in effects[index...] where effect.isEnabled {
            if effect.id == effectID, case let .position(value) = effect.settings {
                settings = value
                let point = geometry.spatialBoundary.point(at: SIMD3(repeating: 0.5))
                anchor = CGPoint(x: point.x, y: point.y)
                center = geometry.objectBoundary.point(at: value.center)
            }
            if let transform = geometry.apply(effect.settings, projectSize: projectSize, placementBoundary: references[effect.id],
                                              enclosureBoundaries: enclosures[effect.id] ?? []), settings != nil {
                anchor = anchor?.applying(transform)
                center = center?.applying(transform)
                if effect.id != effectID { suffix = suffix.concatenating(transform) }
            }
        }
        guard let settings, let anchor, let center else { return nil }
        let placement = try resolver.resolveEvaluated(object, bounds: isRegion ? nil : bounds,
            geometry: isRegion ? nil : geometry).drawingTransform
        return WalavideoManipulationPoint(
            keyframeID: keyframeID, localFrame: localFrame,
            anchor: anchor.applying(placement), center: center.applying(placement),
            boundary: geometry.drawingBoundary?.applying(placement),
            effectToCanvas: suffix.concatenating(placement), settings: settings
        )
    }

    func points(displayFrame: Int) throws -> [WalavideoManipulationPoint] {
        let keyframes = source.manipulationPoints(effectID: effectID)
        if keyframes.isEmpty {
            return [try point(localFrame: max(0, displayFrame - source.startFrame))].compactMap { $0 }
        }
        var prefix: PrefixGeometry?
        return try keyframes.compactMap { try point(localFrame: $0.frame, keyframeID: $0.id, prefix: &prefix) }
    }

    /// Integer frames are actual animation samples, including different X/Y reference sets and curves.
    @concurrent
    func trajectory() async throws -> [CGPoint] {
        let keyframes = source.manipulationPoints(effectID: effectID)
        guard let first = keyframes.first, let last = keyframes.last, first.frame < last.frame else { return [] }
        var prefix: PrefixGeometry?
        var points: [CGPoint] = []
        points.reserveCapacity(last.frame - first.frame + 1)
        for frame in first.frame...last.frame {
            if Task.isCancelled { throw CancellationError() }
            if let point = try point(localFrame: frame, prefix: &prefix) { points.append(point.anchor) }
        }
        return points
    }

    /// Evaluate the actual chain's response: later transform centers may move with the boundary.
    func translationValues(from point: WalavideoManipulationPoint, canvasDelta: CGSize)
        throws -> [WalavideoManipulationComponent: Double] {
        guard let x = try self.point(localFrame: point.localFrame, overriding: [.x: point.settings.x + 1]),
              let y = try self.point(localFrame: point.localFrame, overriding: [.y: point.settings.y + 1]) else { return [:] }
        let a = x.anchor.x - point.anchor.x, b = x.anchor.y - point.anchor.y
        let c = y.anchor.x - point.anchor.x, d = y.anchor.y - point.anchor.y
        let determinant = a * d - b * c
        // A collapsed downstream transform has no inverse for a two-axis drag.
        guard determinant != 0 else { return [:] }
        return [
            .x: point.settings.x + Double((d * canvasDelta.width - c * canvasDelta.height) / determinant),
            .y: point.settings.y + Double((a * canvasDelta.height - b * canvasDelta.width) / determinant)
        ]
    }

    func scaleValues(from point: WalavideoManipulationPoint, handle: CGPoint, canvasDelta: CGSize)
        throws -> [WalavideoManipulationComponent: Double] {
        let component: WalavideoManipulationComponent
        if handle.x == 0.5 { component = .scaleY }
        else if handle.y == 0.5 { component = .scaleX }
        else { component = .scale }
        let value = point.settings[keyPath: component.keyPath]
        guard let changed = try self.point(localFrame: point.localFrame, overriding: [component: value + 1]),
              let start = point.boundary?.point(at: handle),
              let end = changed.boundary?.point(at: handle) else { return [:] }
        let dx = end.x - start.x, dy = end.y - start.y
        let lengthSquared = dx * dx + dy * dy
        guard lengthSquared != 0 else { return [:] }
        return [component: value + Double((canvasDelta.width * dx + canvasDelta.height * dy) / lengthSquared)]
    }

    func rotationValues(from point: WalavideoManipulationPoint, start: CGPoint, end: CGPoint)
        -> [WalavideoManipulationComponent: Double] {
        let transform = point.effectToCanvas
        guard transform.a * transform.d - transform.b * transform.c != 0 else { return [:] }
        let inverse = transform.inverted()
        let center = point.center.applying(inverse)
        let from = start.applying(inverse), to = end.applying(inverse)
        let angle = atan2(to.y - center.y, to.x - center.x) - atan2(from.y - center.y, from.x - center.x)
        // Use the shortest angular change for one event; callers retain the accumulated angle.
        let delta = atan2(sin(angle), cos(angle)) * 180 / .pi
        return [.rotation: point.settings.rotationDegrees + Double(delta)]
    }
}
