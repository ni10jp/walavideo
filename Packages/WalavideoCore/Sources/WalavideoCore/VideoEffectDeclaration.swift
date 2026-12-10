import CoreGraphics
import Foundation

/// What one effect tells the shared machinery about itself.
/// Each effect answers from its own settings here, in one place, so the rest of Core and the app
/// ask the answer instead of listing effect kinds.
public struct VideoEffectDeclaration {
    /// The colour part the effect paints with, and the settings with that colour part replaced.
    public var colorContent: ColorContent?
    public var replacingColorContent: ((ColorContent) -> VideoEffectSettings)?
    /// The effect's boundary follows the size of the space.
    public var boundaryDependsOnSpaceSize = false
    /// The shape stored in the effect, and the settings with that shape replaced.
    public var ownedShape: ShapeSpec?
    public var replacingOwnedShape: ((ShapeSpec) -> VideoEffectSettings)?
    /// The stored shape is the one the effect draws with now.
    public var ownedShapeIsUsed = true
    /// Animation tracks of points the effect owns besides the points of its shape.
    public var ownedPointScalarKeys: ((UUID) -> Set<String>)?
    /// The effect keeps ordered control points with their own identifiers; the name is the part of
    /// their animation keys between the effect's prefix and `.point.`.
    public var controlPoints: (name: String, ids: [UUID])?
    /// Inserting the effect sizes its shape to the boundary it is inserted into.
    public var shapeFitsBoundaryWhenInserted = false
    /// Where the shape's own coordinates sit in the boundary the effect receives: the geometry
    /// before the effect, the project size and the shape's geometry box.
    public var shapeToBoundary: ((VideoEffectGeometry, CGSize, CGRect) -> CGAffineTransform)?
    /// The settings that keep the effect's origin on the same spot of the screen when the path
    /// it follows changes from the first box to the second. Arguments: previous box (null if
    /// none), current box, project size.
    public var keepingOriginInPlace: ((CGRect, CGRect, CGSize) -> VideoEffectSettings?)?
    /// The external image choices stored by the effect: files, other spaces or layers.
    public var imageInputs: [ImageInput] = []

    /// One external image. `source` is the stored choice; `replacing` gives the settings with it
    /// replaced, so a caller that moves or relinks a source needs no knowledge of the effect.
    public struct ImageInput {
        enum ReadMode {
            case localTime, playback, unused
        }

        public var slot: EffectImageSlot
        public var source: EffectImageSource
        public var replacing: (EffectImageSource) -> VideoEffectSettings
        /// Whether and how drawing can read the input, based on static selections.
        /// Animated and linked values are resolved later, so a stored numeric value cannot disable a read here.
        var readMode: ReadMode
        /// The image is read at the owning object's local time and resolved by the compositor.
        public var readsAtLocalTime: Bool { readMode == .localTime }
    }

    public init() {}
}

private extension VideoEffectDeclaration {
    static func originShapeToBoundary(_ origin: BlurOrigin) -> (VideoEffectGeometry, CGSize, CGRect) -> CGAffineTransform {
        { geometry, projectSize, _ in
            origin.pathTransform(in: geometry.boundaryRect, transform: geometry.boundaryTransform,
                                 projectSize: projectSize, yAxisPointsDown: true)
        }
    }
}

public extension VideoEffectSettings {
    var declaration: VideoEffectDeclaration {
        var result = VideoEffectDeclaration()
        switch self {
        case let .fill(settings):
            result.colorContent = settings.content
            result.replacingColorContent = { var copy = settings; copy.content = $0; return .fill(copy) }
        case let .outline(settings):
            result.colorContent = settings.content
            result.replacingColorContent = { var copy = settings; copy.content = $0; return .outline(copy) }
        case let .shadow(settings):
            result.colorContent = settings.content
            result.replacingColorContent = { var copy = settings; copy.content = $0; return .shadow(copy) }
        case let .noise(settings):
            result.colorContent = settings.content
            result.replacingColorContent = { var copy = settings; copy.content = $0; return .noise(copy) }
        case let .fold(settings):
            if case let .color(content) = settings.backContent {
                result.colorContent = content
                result.replacingColorContent = { var copy = settings; copy.backContent = .color($0); return .fold(copy) }
            }
            if case let .space(id) = settings.backContent {
                result.imageInputs = [
                    .init(slot: .back, source: .space(id),
                          replacing: {
                              guard case let .space(replacement?) = $0 else { return self }
                              var copy = settings; copy.backContent = .space(replacement); return .fold(copy)
                          },
                          readMode: .localTime),
                ]
            }
        case let .shapeCutout(settings):
            result.boundaryDependsOnSpaceSize = settings.shape.kind.fillsProject
            result.ownedShape = settings.shape
            result.replacingOwnedShape = { var copy = settings; copy.shape = $0; return .shapeCutout(copy) }
            result.shapeFitsBoundaryWhenInserted = true
            result.shapeToBoundary = { geometry, projectSize, box in
                let rect = geometry.shapeCutoutRect(settings, projectSize: projectSize)
                return CGAffineTransform(translationX: rect.minX - (box.isNull ? 0 : box.minX),
                                         y: rect.minY - (box.isNull ? 0 : box.minY))
                    .concatenating(geometry.boundaryTransform)
            }
        case let .contourMorph(settings):
            result.imageInputs = [
                .init(slot: .primary, source: EffectImageSource(settings.reference),
                      replacing: { var copy = settings; copy.reference = $0.reference; return .contourMorph(copy) },
                      readMode: settings.targetKind == .shape ? .unused : .playback),
                .init(slot: .amount, source: settings.amountMap,
                      replacing: { var copy = settings; copy.amountMap = $0; return .contourMorph(copy) },
                      readMode: .localTime),
                .init(slot: .time, source: settings.timeMap,
                      replacing: { var copy = settings; copy.timeMap = $0; return .contourMorph(copy) },
                      readMode: .localTime),
            ]
            result.boundaryDependsOnSpaceSize = settings.targetKind != .shape || settings.shape.kind.fillsProject
            result.ownedShape = settings.shape
            result.replacingOwnedShape = { var copy = settings; copy.shape = $0; return .contourMorph(copy) }
            result.ownedPointScalarKeys = { settings.pointScalarKeys(effectID: $0) }
            result.shapeToBoundary = { geometry, projectSize, box in
                let rect = settings.targetRect(in: geometry.boundaryRect, projectSize: projectSize)
                let transform = settings.targetTransform(source: geometry.boundaryRect, target: rect, yAxisPointsDown: true)
                return CGAffineTransform(translationX: rect.minX - (box.isNull ? 0 : box.minX),
                                         y: rect.minY - (box.isNull ? 0 : box.minY))
                    .concatenating(transform).concatenating(geometry.boundaryTransform)
            }
        case let .lensBlur(settings):
            result.boundaryDependsOnSpaceSize = true
            result.ownedShape = settings.origin.shape
            result.ownedShapeIsUsed = settings.needsOrigin && settings.origin.usesShape
            result.replacingOwnedShape = { var copy = settings; copy.origin.shape = $0; return .lensBlur(copy) }
            let readsOriginImage = settings.needsOrigin && settings.origin.kind == .area
            result.imageInputs = [
                .init(slot: .origin, source: settings.origin.source,
                      replacing: { var copy = settings; copy.origin.source = $0; return .lensBlur(copy) },
                      readMode: readsOriginImage ? .localTime : .unused),
                .init(slot: .direction, source: settings.directionMap,
                      replacing: { var copy = settings; copy.directionMap = $0; return .lensBlur(copy) },
                      readMode: settings.flow == .none ? .unused : .localTime),
            ]
            if result.ownedShapeIsUsed { result.shapeToBoundary = VideoEffectDeclaration.originShapeToBoundary(settings.origin) }
        case let .radialBlur(settings):
            result.boundaryDependsOnSpaceSize = true
            result.ownedShape = settings.origin.shape
            result.ownedShapeIsUsed = settings.origin.usesShape
            result.replacingOwnedShape = { var copy = settings; copy.origin.shape = $0; return .radialBlur(copy) }
            let readsOriginImage = settings.origin.kind == .area
            result.imageInputs = [
                .init(slot: .origin, source: settings.origin.source,
                      replacing: { var copy = settings; copy.origin.source = $0; return .radialBlur(copy) },
                      readMode: readsOriginImage ? .localTime : .unused),
            ]
            if result.ownedShapeIsUsed { result.shapeToBoundary = VideoEffectDeclaration.originShapeToBoundary(settings.origin) }
        case let .displacementMap(settings):
            result.boundaryDependsOnSpaceSize = true
            if let source = settings.source {
                result.imageInputs = [
                    .init(slot: .primary, source: EffectImageSource(source),
                          replacing: { var copy = settings; copy.source = DisplacementMapSource($0) ?? source; return .displacementMap(copy) },
                          readMode: .playback),
                ]
            }
        case let .directionalBlur(settings):
            result.imageInputs = [
                .init(slot: .direction, source: settings.directionMap,
                      replacing: { var copy = settings; copy.directionMap = $0; return .directionalBlur(copy) },
                      readMode: .localTime),
            ]
        case let .adhesion(settings):
            if case let .map(source, playback, placement) = settings.contact {
                result.imageInputs = [
                    .init(slot: .primary, source: EffectImageSource(source),
                          replacing: {
                              var copy = settings
                              copy.contact = .map(DisplacementMapSource($0) ?? source, playback: playback, placement: placement)
                              return .adhesion(copy)
                          },
                          readMode: .playback),
                ]
            }
            if case let .shape(shape, x, y, angle) = settings.contact {
                result.ownedShape = shape
                result.replacingOwnedShape = {
                    var copy = settings
                    copy.contact = .shape($0, positionX: x, positionY: y, rotationDegrees: angle)
                    return .adhesion(copy)
                }
            }
        case let .vectorFieldWarp(settings):
            result.controlPoints = ("vectorFieldWarp", settings.points.map(\.id))
            result.ownedPointScalarKeys = { effectID in
                var copy = settings
                var access = AnimatedNumberAccess(.read)
                copy.visitPointScalars(effectID: effectID, &access)
                return Set(access.values.keys)
            }
        case let .meshWarp(settings):
            result.controlPoints = ("meshWarp", settings.points.map(\.id))
            result.ownedPointScalarKeys = { effectID in
                var copy = settings
                var access = AnimatedNumberAccess(.read)
                copy.visitPointScalars(effectID: effectID, &access)
                return Set(access.values.keys)
            }
        case let .placement(settings):
            result.keepingOriginInPlace = { oldBox, box, projectSize in
                guard settings.targetObjectID == nil else { return nil }
                var copy = settings
                func basis(_ rect: CGRect) -> CGPoint {
                    let anchor = copy.anchor
                    if copy.anchorUnit == .pixels {
                        return CGPoint(x: rect.midX + anchor.x, y: rect.midY + anchor.y)
                    }
                    return CGPoint(x: rect.minX + anchor.x * rect.width, y: rect.minY + anchor.y * rect.height)
                }
                let now = basis(box)
                if oldBox.isNull {
                    copy.origin.x = now.x / projectSize.width
                    copy.origin.y = now.y / projectSize.height
                } else {
                    let before = basis(oldBox)
                    copy.origin.x += (now.x - before.x) / projectSize.width
                    copy.origin.y += (now.y - before.y) / projectSize.height
                }
                return .placement(copy)
            }
        case .clipping, .contourBoundary, .enclosure, .glow, .blur, .blendWithBackground, .mosaic, .colorAdjustment,
             .luminanceKey, .binarize, .chromaKey, .chromaticAberration, .pixelScale, .spillSuppression,
             .applyScale, .position, .randomMove, .opacity, .flip, .afterimage:
            break
        }
        return result
    }

    /// The colour part of the effects that paint with one.
    var colorContent: ColorContent? {
        get { declaration.colorContent }
        set {
            guard let newValue, let replace = declaration.replacingColorContent else { return }
            self = replace(newValue)
        }
    }
}

public extension VideoEffectSettings {
    /// Composition inputs read project references at the current frame. Files still use
    /// the owning object's local media time, and an unselected source reads the backdrop.
    var compositionImageInput: (slot: EffectImageSlot, source: EffectImageSource)? {
        fluentMaterialSource.map { (.material, $0) }
    }

    /// Rewrites the stored choice of each external image; a source left equal is not written back.
    /// The declaration is read again after each rewrite, so earlier rewrites are kept.
    mutating func mutateImageInputs(_ body: (EffectImageSlot, inout EffectImageSource) throws -> Void) rethrows {
        var index = 0
        while index < declaration.imageInputs.count {
            let input = declaration.imageInputs[index]
            var source = input.source
            try body(input.slot, &source)
            if source != input.source { self = input.replacing(source) }
            index += 1
        }
    }

    /// The file of the shape the effect owns.
    mutating func mutateOwnedShapeFile(_ body: (inout MediaRef) throws -> Void) rethrows {
        let declaration = declaration
        guard var shape = declaration.ownedShape, var file = shape.svgFile,
              let replace = declaration.replacingOwnedShape else { return }
        try body(&file)
        shape.svgFile = file
        self = replace(shape)
    }
}

public extension EffectImageSource {
    init(_ reference: RenderSourceReference?) {
        switch reference {
        case nil: self = .none
        case let .space(id)?: self = .space(id)
        case let .background(id)?: self = .background(id)
        case let .layer(spaceID, layerID)?: self = .layer(spaceID: spaceID, layerID: layerID)
        }
    }

    init(_ source: DisplacementMapSource) {
        switch source {
        case let .image(reference): self = .image(reference)
        case let .space(id): self = .space(id)
        }
    }

    /// The same choice after spaces and layers were copied under new identifiers.
    func remapped(_ mapping: [UUID: UUID], layerMapping: [UUID: UUID]) -> EffectImageSource {
        switch self {
        case let .background(id): .background(mapping[id] ?? id)
        case let .space(id): .space(id.map { mapping[$0] ?? $0 })
        case let .layer(space, layer):
            .layer(spaceID: space.map { mapping[$0] ?? $0 }, layerID: layer.map { layerMapping[$0] ?? $0 })
        case .none, .image: self
        }
    }
}

extension DisplacementMapSource {
    init?(_ source: EffectImageSource) {
        switch source {
        case let .image(reference): self = .image(reference)
        case let .space(id): self = .space(id)
        case .none, .background, .layer: return nil
        }
    }
}
