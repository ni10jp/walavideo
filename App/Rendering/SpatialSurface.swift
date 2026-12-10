import Accelerate
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import simd
import WalavideoCore

/// Spatial offsets from the current plane, sampled in the current image coordinates. Image effects retain this field;
/// geometric effects transform both its domain and its positions at their own stage.
final class SpatialSurface: @unchecked Sendable, Equatable {
    static func == (lhs: SpatialSurface, rhs: SpatialSurface) -> Bool { lhs === rhs }
    let offsets: CIImage
    init(_ offsets: CIImage) { self.offsets = offsets }

    fileprivate static let library: Result<Data, Error> = Result {
        guard let url = Bundle.main.url(forResource: "walavideoSpatial.ci", withExtension: "metallib")
        else { throw CocoaError(.fileReadNoSuchFile) }
        return try Data(contentsOf: url)
    }
    private static let transformKernel = Result { try CIKernel(functionName: "walavideoSurfaceTransform", fromMetalLibraryData: library.get(), outputPixelFormat: .RGBAf) }
    private static let depthKernel = Result { try CIKernel(functionName: "walavideoDisplaceDepth", fromMetalLibraryData: library.get(), outputPixelFormat: .RGBAf) }
    static func rows(_ matrix: simd_double4x4) -> [CIVector] {
        let m = matrix.transpose
        return [m.columns.0, m.columns.1, m.columns.2].map { CIVector(x: $0.x, y: $0.y, z: $0.z, w: $0.w) }
    }
    func transformed(image: CGAffineTransform, spatial: simd_double4x4, extent: CGRect) throws -> SpatialSurface {
        let inverse = image.inverted()
        let args: [Any] = [offsets.clampedToExtent()] + Self.rows(spatial) + Array(Self.rows(SpatialGeometry.affine(inverse)).prefix(2))
        guard let result = try Self.transformKernel.get().apply(extent: extent,
            roiCallback: { _, rect in rect.applying(inverse).insetBy(dx: -1, dy: -1) }, arguments: args)
        else { throw CocoaError(.coderInvalidValue) }
        return SpatialSurface(result)
    }
    static func displaceDepth(by amount: Double, map: CIImage, frame: inout EffectFrame) throws {
        let prior = frame.spatialSurface?.offsets ?? CIImage.empty()
        guard let offsets = try depthKernel.get().apply(extent: frame.extent,
            roiCallback: { _, rect in rect }, arguments: [prior, map, amount])
        else { throw CocoaError(.coderInvalidValue) }
        frame.spatialSurface = SpatialSurface(offsets)
    }

}

/// The blue channel carries distance from the current plane in local spatial coordinates.
enum SurfaceDistanceField {
    private static let kernel = Result { try CIKernel(functionName: "walavideoSurfaceDistance", fromMetalLibraryData: SpatialSurface.library.get(), outputPixelFormat: .RGBAf) }

    static func image(for frame: EffectFrame) throws -> CIImage? {
        guard let surface = frame.spatialSurface else { return nil }
        let plane = frame.spatialPlane.matrix
        let determinant = simd_determinant(plane)
        guard determinant.isFinite, determinant != 0 else { throw CocoaError(.coderInvalidValue) }
        guard let image = try kernel.get().apply(extent: frame.extent, roiCallback: { _, rect in rect },
            arguments: [surface.offsets, SpatialSurface.rows(plane.inverse)[2]])
        else { throw CocoaError(.coderInvalidValue) }
        return image
    }
}

/// Visibility of a surface from a direction, retaining every overlapping contribution.
enum SurfaceShadow {
    struct Projection {
        let position: CIImage
        let view: simd_double4x4
        let layers: [SpatialMesh.Contribution]
        let front: CIImage
        let back: CIImage
    }
    private static let coordinates = Result { try CIKernel(functionName: "walavideoShadowCoordinates", fromMetalLibraryData: SpatialSurface.library.get(), outputPixelFormat: .RGBAf) }
    private static let translate = Result { try CIColorKernel(functionName: "walavideoShadowTranslate", fromMetalLibraryData: SpatialSurface.library.get(), outputPixelFormat: .RGBAf) }
    private static let transmission = Result { try CIKernel(functionName: "walavideoShadowTransmission", fromMetalLibraryData: SpatialSurface.library.get(), outputPixelFormat: .RGBAf) }
    private static let receiver = Result { try CIColorKernel(functionName: "walavideoShadowReceiver", fromMetalLibraryData: SpatialSurface.library.get(), outputPixelFormat: .RGBAf) }
    private static let context = CIContext(options: [.workingColorSpace: NSNull(), .workingFormat: CIFormat.RGBAf])

    static func visibility(surface: SpatialSurface, plane: SpatialPlane, front: CIImage, back: CIImage,
                           direction: SIMD3<Double>, extent: CGRect) throws -> CIImage {
        let projection = try prepare(surface: surface, plane: plane, front: front, back: back,
                                     direction: direction, extent: extent)
        return try visibility(projection: projection, position: projection.position, sameSurface: true, opacity: 1)
    }

    static func prepare(surface: SpatialSurface, plane: SpatialPlane, front: CIImage, back: CIImage,
                        direction: SIMD3<Double>, extent: CGRect) throws -> Projection {
        let length = simd_length(direction)
        guard length.isFinite, length > 0 else { throw CocoaError(.coderInvalidValue) }
        let z = direction / length
        let axis = abs(z.z) < 0.9 ? SIMD3<Double>(0, 0, 1) : SIMD3<Double>(0, 1, 0)
        let x = simd_normalize(simd_cross(axis, z))
        let y = simd_cross(z, x)
        func vector(_ v: SIMD3<Double>) -> CIVector { CIVector(x: v.x, y: v.y, z: v.z) }
        let arguments: [Any] = [surface.offsets] + SpatialSurface.rows(plane.matrix) + [vector(x), vector(y), vector(z)]
        guard let coordinates = try coordinates.get().apply(extent: extent, roiCallback: { _, rect in rect }, arguments: arguments)
        else { throw CocoaError(.coderInvalidValue) }
        let reduction = CIFilter.areaMinMax()
        reduction.inputImage = coordinates
        reduction.extent = extent
        guard let reduced = reduction.outputImage else { throw CocoaError(.coderInvalidValue) }
        var extrema = [Float](repeating: 0, count: 8)
        context.render(reduced, toBitmap: &extrema, rowBytes: 32, bounds: reduced.extent, format: .RGBAf, colorSpace: nil)
        let minimum = Array(extrema[0..<4]), maximum = Array(extrema[4..<8])
        guard minimum.prefix(3).allSatisfy(\.isFinite), maximum.prefix(3).allSatisfy(\.isFinite) else {
            throw CocoaError(.coderInvalidValue)
        }
        let padding = 2.0
        let shift = SIMD3<Double>(padding - Double(minimum[0]), padding - Double(minimum[1]), 1 - Double(minimum[2]))
        let size = CGSize(width: ceil(Double(maximum[0] - minimum[0]) + 2 * padding),
                          height: ceil(Double(maximum[1] - minimum[1]) + 2 * padding))
        let view = simd_double4x4(rows: [SIMD4(x.x, x.y, x.z, shift.x), SIMD4(y.x, y.y, y.z, shift.y),
                                       SIMD4(z.x, z.y, z.z, shift.z), SIMD4(0, 0, 0, 1)])
        guard let position = try translate.get().apply(extent: extent, arguments: [coordinates, vector(shift)])
        else { throw CocoaError(.coderInvalidValue) }
        let coverage = front.composited(over: back)
        let layers = try SpatialMesh.contributions(surface: surface, plane: plane, placement: matrix_identity_double4x4,
            view: view, near: 0, coverage: coverage, domain: extent, size: size)
        return Projection(position: position, view: view, layers: layers, front: front, back: back)
    }

    static func receiverPosition(_ world: CIImage, projection: Projection, fromWorld: simd_double4x4) throws -> CIImage {
        guard let position = try receiver.get().apply(extent: world.extent,
            arguments: [world] + SpatialSurface.rows(projection.view * fromWorld))
        else { throw CocoaError(.coderInvalidValue) }
        return position
    }

    static func visibility(projection: Projection, position: CIImage, sameSurface: Bool, opacity: Double) throws -> CIImage {
        var result = CIImage(color: .white).cropped(to: position.extent)
        for layer in projection.layers {
            guard let next = try transmission.get().apply(extent: position.extent, roiCallback: { index, rect in
                switch index {
                case 2: layer.mapping.extent
                case 3: layer.facing.extent
                case 4: projection.front.extent
                case 5: projection.back.extent
                default: rect
                }
            }, arguments: [result, position, layer.mapping.samplingLinear(), layer.facing,
                           projection.front, projection.back, opacity, Int32(sameSurface ? 1 : 0)])
            else { throw CocoaError(.coderInvalidValue) }
            result = next
        }
        return result
    }


}

/// Distance weighting shared by spatial effects, applied to each drawing at the current stage.
enum SurfaceOpacity {
    private static let kernel = Result { try CIKernel(functionName: "walavideoSurfaceOpacity", fromMetalLibraryData: SpatialSurface.library.get(), outputPixelFormat: .RGBAf) }

    static func apply(strengthPercent: Double, curve: MotionCurve, startDistance: Double, endDistance: Double,
                      frame: inout EffectFrame) throws {
        guard strengthPercent != 0, let distance = try SurfaceDistanceField.image(for: frame) else { return }
        guard startDistance.isFinite, endDistance.isFinite, endDistance > startDistance else { throw CocoaError(.coderInvalidValue) }
        let table = NumericalMapImage.table(for: curve, intervals: 1024)
        for index in frame.drawings.indices {
            try frame.drawings[index].mapImages { image in
                guard let output = try kernel.get().apply(extent: image.extent, roiCallback: { input, rect in
                    input == 2 ? table.extent : rect
                }, arguments: [image, distance, table, startDistance, endDistance, strengthPercent])
                else { throw CocoaError(.coderInvalidValue) }
                return output
            }
        }
    }
}

/// Apply the same lens sampling to each drawing using its current surface distance.
enum SurfaceLensBlur {
    static func apply(_ settings: SurfaceDistanceBlur, frame: inout EffectFrame) throws {
        guard settings.isEnabled else { return }
        guard settings.strengthPercent.isFinite else { throw CocoaError(.coderInvalidValue) }
        guard settings.strengthPercent > 0 else { return }
        let radius = settings.maximumRadius
        guard settings.startDistance.isFinite, settings.maximumDistance.isFinite,
              settings.maximumDistance > settings.startDistance, radius.isFinite else { throw CocoaError(.coderInvalidValue) }
        guard radius > 0, let distance = try SurfaceDistanceField.image(for: frame) else { return }
        let extent = frame.extent
        for index in frame.drawings.indices {
            try frame.drawings[index].mapImages { image in
                try LensBlurKernel.applyResolvedDistance(to: image, field: distance, radius: radius,
                    start: settings.startDistance, span: settings.maximumDistance - settings.startDistance,
                    curve: settings.curve, extent: extent)
            }
            frame.drawings[index].bounds = frame.drawings[index].bounds.insetBy(dx: -radius, dy: -radius)
        }
    }
}

enum AdhesionSurface {
    enum Side: Int32 {
        case negative = -1
        case positive = 1
    }

    private static let brightnessKernel = Result { try CIColorKernel(functionName: "walavideoAdhesionBrightness", fromMetalLibraryData: SpatialSurface.library.get(), outputPixelFormat: .RGBAf) }
    private static let seedKernel = Result { try CIKernel(functionName: "walavideoAdhesionSeed", fromMetalLibraryData: SpatialSurface.library.get(), outputPixelFormat: .RGBAf) }
    private static let surfaceKernel = Result { try CIKernel(functionName: "walavideoAdhesionSurface", fromMetalLibraryData: SpatialSurface.library.get(), outputPixelFormat: .RGBAf) }

    private static func distanceLimit(for bounds: CGRect) -> Double {
        max(1, hypot(bounds.width, bounds.height))
    }

    static func apply(_ settings: AdhesionEffectSettings, resolvedMap: CIImage?, projectSize: CGSize,
                      frame: inout EffectFrame) throws {
        if frame.spatialSurface == nil && (settings.amountPercent >= 100 || settings.strength == 0) { return }
        let map: CIImage
        switch settings.contact {
        case let .shape(shape, x, y, angle):
            let size = ObjectPlacement.shapeSize(shape, projectSize: projectSize)
            let bounds = frame.objectBounds
            let rect = CGRect(x: bounds.midX + x - size.width / 2, y: bounds.midY - y - size.height / 2,
                              width: size.width, height: size.height)
            let transform = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: rect.minY + rect.maxY)
                .concatenating(CGAffineTransform(translationX: -rect.midX, y: -rect.midY))
                .concatenating(CGAffineTransform(rotationAngle: -angle * .pi / 180))
                .concatenating(CGAffineTransform(translationX: rect.midX, y: rect.midY))
            let reach = distanceLimit(for: bounds)
            let contactExtent = rect.applying(transform).insetBy(dx: -1, dy: -1).integral
                .intersection(frame.extent.insetBy(dx: -reach, dy: -reach))
            guard let mask = ShapePathBuilder.mask(for: shape, in: rect, transform: transform,
                                                   extent: frame.extent.union(contactExtent),
                                                   colorSpace: EffectFrameRasterizer.workingColorSpace)
            else { throw CocoaError(.coderInvalidValue) }
            map = mask
        case let .map(_, _, placement):
            guard let resolvedMap,
                  let transform = placement.transform(source: resolvedMap.extent, bounds: frame.objectBounds)
            else { throw CocoaError(.fileReadUnknown) }
            map = resolvedMap.transformed(by: transform)
        }
        try apply(progressPercent: settings.amountPercent, side: settings.side == .front ? .negative : .positive,
                  separation: settings.strength, map: map, frame: &frame)
        try SurfaceOpacity.apply(strengthPercent: settings.opacity.strengthPercent, curve: settings.opacity.curve,
                                 startDistance: settings.opacity.startDistance, endDistance: settings.opacity.endDistance, frame: &frame)
        try SurfaceLensBlur.apply(settings.lensBlur, frame: &frame)
    }

    static func apply(progressPercent: Double, side: Side, separation: Double, map: CIImage,
                      frame: inout EffectFrame) throws {
        let plane = frame.spatialPlane.matrix
        let determinant = simd_determinant(plane)
        guard determinant.isFinite, determinant != 0 else { throw CocoaError(.coderInvalidValue) }
        let extent = frame.extent
        let distanceLimit = distanceLimit(for: frame.objectBounds)
        // A contact outside the drawing can still affect points up to one object diagonal away.
        let contactExtent = extent.union(map.extent.integral.intersection(extent.insetBy(dx: -distanceLimit, dy: -distanceLimit)))
        let numerical = try NumericalMapImage.prepare(map)
        guard let brightness = try brightnessKernel.get().apply(extent: contactExtent, arguments: [numerical])
        else { throw CocoaError(.coderInvalidValue) }
        let maximum = brightness.applyingFilter("CIAreaMaximum", parameters: [kCIInputExtentKey: CIVector(cgRect: contactExtent)])
        guard let seed = try seedKernel.get().apply(extent: contactExtent, roiCallback: { index, rect in
            index == 1 ? maximum.extent : rect
        }, arguments: [brightness, maximum]) else { throw CocoaError(.coderInvalidValue) }
        let reach = hypot(contactExtent.width, contactExtent.height)
        let distanceScale = reach / distanceLimit
        let fineReach = min(reach, 1000)
        func distance(_ input: CIImage, maximum: Double) throws -> CIImage {
            let filter = CIFilter.signedDistanceGradientFromRedMask()
            filter.inputImage = input
            filter.maximumDistance = Float(maximum)
            guard let result = filter.outputImage else { throw CocoaError(.coderInvalidValue) }
            return result
        }
        let fine = try distance(seed, maximum: fineReach)
        let scale = min(1, 1000 / reach)
        let coarse: CIImage
        if scale < 1 {
            let scaledSeed = seed.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: 0.5 / scale])
                .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            coarse = try distance(scaledSeed, maximum: reach * scale)
                .transformed(by: CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
        } else {
            coarse = fine
        }
        let hasPriorSurface = frame.spatialSurface != nil
        let prior = frame.spatialSurface?.offsets ?? CIImage.empty()
        let arguments: [Any] = [prior, brightness, maximum, fine, coarse, fineReach / reach, distanceScale,
                                progressPercent, side.rawValue, separation] + SpatialSurface.rows(plane) + SpatialSurface.rows(plane.inverse)
        guard let offsets = try surfaceKernel.get().apply(extent: extent, roiCallback: { index, rect in
            if index == 2 { return maximum.extent }
            guard hasPriorSurface else { return rect }
            return switch index {
            case 1: brightness.extent
            case 3: fine.extent
            case 4: coarse.extent
            default: rect
            }
        }, arguments: arguments) else { throw CocoaError(.coderInvalidValue) }
        let drawing = frame.drawings.reduce(CGRect.null) { $0.union($1.bounds) }
        let bounds = frame.objectBounds.union(drawing).integral.intersection(extent)
        let bent = progressPercent < 100 && separation != 0
            ? try SurfaceAreaCorrection.apply(to: offsets, plane: plane, bounds: bounds) : offsets
        frame.spatialSurface = SpatialSurface(bent)
    }
}

/// Fits a surface to the proposed bend by minimizing the change in area of its material triangles.
private enum SurfaceAreaCorrection {
    private static let context = CIContext(options: [
        .workingColorSpace: NSNull(), .workingFormat: CIFormat.RGBAf, .cacheIntermediates: false
    ])
    private static let kernel = Result {
        try CIKernel(functionName: "walavideoApplySurfaceAreaCorrection",
                     fromMetalLibraryData: SpatialSurface.library.get(), outputPixelFormat: .RGBAf)
    }

    static func apply(to offsets: CIImage, plane: simd_double4x4, bounds: CGRect) throws -> CIImage {
        guard !bounds.isEmpty else { return offsets }
        let columns = Int(min(33, max(2, ceil(bounds.width / 2) + 1)))
        let rows = Int(min(33, max(2, ceil(bounds.height / 2) + 1)))
        let span = SIMD2(Double(max(1, bounds.width - 1)), Double(max(1, bounds.height - 1)))
        let step = span / SIMD2(Double(columns - 1), Double(rows - 1))
        let origin = SIMD2(Double(bounds.midX), Double(bounds.midY)) - 0.5 * span
        // The Core Image destination samples at pixel centres. Place a vertex at each centre.
        let sampleTransform = CGAffineTransform(a: 1 / step.x, b: 0, c: 0, d: 1 / step.y,
            tx: 0.5 - origin.x / step.x, ty: 0.5 - origin.y / step.y)
        let rowBytes = columns * MemoryLayout<SIMD4<Float>>.stride
        var samples = [SIMD4<Float>](repeating: .zero, count: columns * rows)
        try samples.withUnsafeMutableBytes { buffer in
            guard let address = buffer.baseAddress else { throw CocoaError(.coderInvalidValue) }
            let destination = CIRenderDestination(bitmapData: address, width: columns, height: rows,
                                                  bytesPerRow: rowBytes, format: .RGBAf)
            destination.colorSpace = nil
            destination.alphaMode = .none
            destination.isClamped = false
            destination.isFlipped = false
            let image = offsets.cropped(to: bounds).clampedToExtent().transformed(by: sampleTransform)
            let task = try context.startTask(toRender: image, from: CGRect(x: 0, y: 0, width: columns, height: rows),
                                             to: destination, at: .zero)
            _ = try task.waitUntilCompleted()
        }
        let xAxis = plane.columns.0, yAxis = plane.columns.1
        let normal = simd_normalize(simd_cross(SIMD3(xAxis.x, xAxis.y, xAxis.z),
                                              SIMD3(yAxis.x, yAxis.y, yAxis.z)))
        var reference: [SIMD3<Double>] = []
        var heights: [Double] = []
        for (index, value) in samples.enumerated() {
            let p = origin + step * SIMD2(Double(index % columns), Double(index / columns))
            let offset = SIMD3(Double(value.x), Double(value.y), Double(value.z))
            let point = plane * SIMD4(p.x, p.y, 0, 1)
            let original = SIMD3(point.x, point.y, point.z)
            let height = simd_dot(offset, normal)
            reference.append(original + offset - height * normal)
            heights.append(height)
        }
        var faces: [SIMD3<Int>] = []
        for y in 0..<(rows - 1) {
            for x in 0..<(columns - 1) {
                let i = y * columns + x
                faces.append(SIMD3(i, i + 1, i + columns))
                faces.append(SIMD3(i + 1, i + columns + 1, i + columns))
            }
        }
        let positions = try fit(reference: reference, heights: heights, normal: normal, faces: faces)
        let corrections = zip(positions, reference).map { point, flat in
            let delta = point - flat
            return SIMD4(Float(delta.x), Float(delta.y), Float(delta.z), 1)
        }
        let correctionImage = CIImage(bitmapData: corrections.withUnsafeBytes { bytes in
            // CIImage bitmap data starts with the top row.
            var result = Data(capacity: rowBytes * rows)
            for y in (0..<rows).reversed() {
                result.append(contentsOf: bytes[y * rowBytes..<(y + 1) * rowBytes])
            }
            return result
        }, bytesPerRow: rowBytes, size: CGSize(width: columns, height: rows), format: .RGBAf, colorSpace: nil)
            .samplingNearest().clampedToExtent()
        let normalVector = CIVector(x: normal.x, y: normal.y, z: normal.z)
        guard let result = try kernel.get().apply(extent: offsets.extent,
            roiCallback: { index, rect in index == 0 ? rect : rect.applying(sampleTransform).insetBy(dx: -1, dy: -1) },
            arguments: [offsets, correctionImage, normalVector, CIVector(x: origin.x, y: origin.y, z: step.x, w: step.y)])
        else { throw CocoaError(.coderInvalidValue) }
        return result
    }

    /// Linearizes the three-dimensional area constraints and applies the minimum weighted correction.
    private static func fit(reference: [SIMD3<Double>], heights: [Double],
                            normal: SIMD3<Double>, faces: [SIMD3<Int>]) throws -> [SIMD3<Double>] {
        let flatFaces = faces.map { v in
            simd_cross(reference[v.y] - reference[v.x], reference[v.z] - reference[v.x])
        }
        let areas = flatFaces.map { simd_length($0) }
        let movable = heights.map { abs($0) > 1e-8 }
        var gradients = [SIMD3<Double>](repeating: .zero, count: reference.count)
        var weights = [Double](repeating: 0, count: reference.count)
        var maximumSlope = 0.0
        for i in faces.indices where areas[i] > 0 {
            let v = faces[i]
            let ab = reference[v.y] - reference[v.x], ac = reference[v.z] - reference[v.x]
            let n = flatFaces[i] / areas[i]
            let gradient = (heights[v.y] - heights[v.x]) * simd_cross(ac, n)
                + (heights[v.z] - heights[v.x]) * simd_cross(n, ab)
            gradients[v.x] += gradient
            gradients[v.y] += gradient
            gradients[v.z] += gradient
            weights[v.x] += areas[i]
            weights[v.y] += areas[i]
            weights[v.z] += areas[i]
            maximumSlope = max(maximumSlope, simd_length(gradient) / areas[i])
        }
        // The proposed height gradient is a slope. On the material, a rise is
        // measured using the edge's length and the sine of that slope's angle.
        let liftScale = 1 / hypot(1, maximumSlope)
        var positions = reference.indices.map { reference[$0] + liftScale * heights[$0] * normal }
        let shrink = reference.indices.map { i -> SIMD3<Double> in
            guard weights[i] > 0 else { return .zero }
            let gradient = gradients[i] / weights[i]
            // For a straight bend, contract by the cosine of the bend angle.
            return -heights[i] * liftScale * liftScale / (1 + liftScale) * gradient
        }
        func areaError(_ nodes: [SIMD3<Double>]) -> Double {
            var error = 0.0
            for i in faces.indices where areas[i] > 0 {
                let v = faces[i]
                let cross = simd_cross(nodes[v.y] - nodes[v.x], nodes[v.z] - nodes[v.x])
                guard simd_dot(cross, flatFaces[i]) > 0 else { return .infinity }
                let difference = 1 - simd_length(cross) / areas[i]
                error += difference * difference
            }
            return error
        }
        var contracted = zip(positions, shrink).map(+)
        // Restore positive projected area locally at sharp contact boundaries. The
        // signed-area gradients are tangent to the plane and leave the lift unchanged.
        for _ in 0..<16 {
            var adjusted = false
            for i in faces.indices where areas[i] > 0 {
                let v = faces[i]
                let ab = contracted[v.y] - contracted[v.x], ac = contracted[v.z] - contracted[v.x]
                let normal = flatFaces[i] / areas[i]
                let signedArea = simd_dot(simd_cross(ab, ac), normal)
                let minimum = areas[i] * 0.01
                guard signedArea < minimum else { continue }
                let b = simd_cross(ac, normal), c = simd_cross(normal, ab)
                let da = movable[v.x] ? -b - c : .zero
                let db = movable[v.y] ? b : .zero
                let dc = movable[v.z] ? c : .zero
                let norm = simd_length_squared(da) + simd_length_squared(db) + simd_length_squared(dc)
                guard norm > 0 else { continue }
                let step = (minimum - signedArea) / norm
                contracted[v.x] += step * da
                contracted[v.y] += step * db
                contracted[v.z] += step * dc
                adjusted = true
            }
            guard adjusted else { break }
        }
        if areaError(contracted) < areaError(positions) { positions = contracted }
        func weight(_ v: SIMD3<Double>) -> SIMD3<Double> {
            // Prefer changing the projected shape while retaining the requested lift.
            v - 0.9 * simd_dot(v, normal) * normal
        }
        for _ in 0..<6 {
            try Task.checkCancellation()
            var incidence = [[(Int32, SIMD3<Double>)]](repeating: [], count: positions.count)
            var errors = [Double](repeating: 0, count: faces.count)
            for i in faces.indices where areas[i] > 0 {
                let v = faces[i], rest = areas[i]
                let ab = positions[v.y] - positions[v.x], ac = positions[v.z] - positions[v.x]
                let cross = simd_cross(ab, ac)
                let length = simd_length(cross)
                guard length > 0 else { continue }
                let unit = cross / (length * rest)
                let b = simd_cross(ac, unit), c = simd_cross(unit, ab)
                let row = Int32(i)
                if movable[v.x] { incidence[v.x].append((row, -b - c)) }
                if movable[v.y] { incidence[v.y].append((row, b)) }
                if movable[v.z] { incidence[v.z].append((row, c)) }
                errors[i] = 1 - length / rest
            }
            guard errors.contains(where: { abs($0) > 1e-3 }) else { break }
            // The area constraints share a coefficient only where faces share a vertex.
            // Build the lower triangle of J W Jᵀ by accumulating each vertex's contributions.
            var rows: [Int32] = []
            var columns: [Int32] = []
            var values: [Double] = []
            var diagonal = [Double](repeating: 0, count: faces.count)
            for entries in incidence {
                for (i, (row, gradient)) in entries.enumerated() {
                    let weighted = weight(gradient)
                    diagonal[Int(row)] += simd_dot(gradient, weighted)
                    for (column, neighbor) in entries.prefix(i) {
                        rows.append(row)
                        columns.append(column)
                        values.append(simd_dot(neighbor, weighted))
                    }
                }
            }
            let regularization = (diagonal.max() ?? 0) * 1e-4
            guard regularization > 0 else { break }
            for (i, value) in diagonal.enumerated() {
                rows.append(Int32(i))
                columns.append(Int32(i))
                values.append(value + regularization)
            }
            let count = Int32(faces.count)
            var attributes = SparseAttributes_t()
            attributes.kind = SparseSymmetric
            attributes.triangle = SparseLowerTriangle
            let matrix = SparseConvertFromCoordinate(count, count, values.count, 1, attributes, rows, columns, values)
            defer { SparseCleanup(matrix) }
            let options = SparseSymbolicFactorOptions(control: SparseDefaultControl, orderMethod: SparseOrderDefault,
                order: nil, ignoreRowsAndColumns: nil, malloc: { malloc($0) }, free: { Darwin.free($0) },
                reportError: { message in NSLog("%s", message) })
            let numerical = SparseNumericFactorOptions(control: SparseDefaultControl, scalingMethod: SparseScalingDefault,
                scaling: nil, pivotTolerance: 0.01, zeroTolerance: 1e-4 * Double.ulpOfOne)
            let factor = SparseFactor(SparseFactorizationCholesky, matrix, options, numerical)
            defer { SparseCleanup(factor) }
            guard factor.status == SparseStatusOK else { throw CocoaError(.coderInvalidValue) }
            let previousError = errors.reduce(0) { $0 + $1 * $1 }
            try errors.withUnsafeMutableBufferPointer { buffer in
                guard let address = buffer.baseAddress else { throw CocoaError(.coderInvalidValue) }
                SparseSolve(factor, DenseVector_Double(count: count, data: address))
            }
            let step = incidence.map { entries in
                weight(entries.reduce(SIMD3<Double>.zero) { result, entry in
                    result + errors[Int(entry.0)] * entry.1
                })
            }
            var accepted = false
            for power in 0..<10 {
                let fraction = pow(0.5, Double(power))
                let trial = positions.indices.map { i in
                    let node = positions[i] + fraction * step[i]
                    let height = simd_dot(node - reference[i], normal)
                    return heights[i] * height < 0 ? node - height * normal : node
                }
                if areaError(trial) < previousError {
                    positions = trial
                    accepted = true
                    break
                }
            }
            guard accepted else { break }
        }
        return positions
    }
}

enum FoldSurface {
    enum Side: Int32 {
        case negative = -1
        case both = 0
        case positive = 1
    }

    private static let kernel = Result { try CIKernel(functionName: "walavideoFoldSurface", fromMetalLibraryData: SpatialSurface.library.get(), outputPixelFormat: .RGBAf) }

    static func apply(_ settings: FoldEffectSettings, resolvedBack: CIImage?, frame: inout EffectFrame) throws {
        let bounds = frame.objectBounds
        let coverage = frame.currentAlphaMask
        var front = frame.drawings.filter { $0.face != .back }
        for index in front.indices { front[index].face = .front }
        var back: [EffectDrawing]
        var maskBack = false
        let backInput = frame.drawings.filter { $0.face != .front }
        if backInput.isEmpty {
            back = []
        } else {
            switch settings.backContent {
            case .same, .mirrored:
                back = backInput
            case .color, .space:
                guard let resolvedBack else { throw CocoaError(.fileReadUnknown) }
                let image = resolvedBack
                back = [EffectDrawing(image: image, alphaMask: image, bounds: frame.drawingBounds)]
                maskBack = true
            }
        }
        let scale = settings.backSizePercent / 100
        var transform = CGAffineTransform(translationX: -bounds.midX, y: -bounds.midY)
        if case .mirrored = settings.backContent {
            transform = transform.concatenating(CGAffineTransform(scaleX: -1, y: 1))
        }
        transform = transform.concatenating(CGAffineTransform(scaleX: scale, y: scale))
            .concatenating(CGAffineTransform(translationX: bounds.midX + settings.backPositionX,
                                             y: bounds.midY - settings.backPositionY))
        if transform != .identity {
            back = EffectDrawing.transformed(back, by: transform, extent: frame.extent)
            maskBack = true
        }
        if maskBack {
            for index in back.indices {
                back[index].mapImages { image in
                    image.applyingFilter("CISourceInCompositing", parameters: [
                        kCIInputBackgroundImageKey: coverage,
                    ]).cropped(to: frame.extent)
                }
            }
        }
        let brightness = settings.backBrightnessPercent / 100
        for index in back.indices {
            back[index].face = .back
            back[index].image = ScalableImage.adjustingBrightness(back[index].image, amount: brightness)
            back[index].scalableImage = back[index].scalableImage?.applyingBrightness(brightness)
        }
        frame.drawings = front + back
        let side: Side = switch settings.side {
        case .right: .positive
        case .left: .negative
        case .both: .both
        }
        let crease = CGPoint(x: bounds.midX + settings.creaseX, y: bounds.midY - settings.creaseY)
        try apply(amountPercent: settings.amountPercent, side: side, crease: crease,
                  angleRadians: -settings.creaseAngleDegrees * .pi / 180 - .pi / 2, curvatureWidth: settings.curvatureWidth,
                  depthScale: settings.perspective, frame: &frame)
        try SurfaceOpacity.apply(strengthPercent: settings.opacity.strengthPercent, curve: settings.opacity.curve,
                                 startDistance: settings.opacity.startDistance, endDistance: settings.opacity.endDistance, frame: &frame)
        try SurfaceLensBlur.apply(settings.lensBlur, frame: &frame)
    }

    static func apply(amountPercent: Double, side: Side, crease: CGPoint, angleRadians: Double,
                      curvatureWidth: Double, depthScale: Double, frame: inout EffectFrame) throws {
        guard amountPercent != 0 else { return }
        let plane = frame.spatialPlane.matrix
        let determinant = simd_determinant(plane)
        guard determinant.isFinite, determinant != 0 else { throw CocoaError(.coderInvalidValue) }
        let normal = CIVector(x: -sin(angleRadians), y: cos(angleRadians))
        let prior = frame.spatialSurface?.offsets ?? CIImage.empty()
        let arguments: [Any] = [prior, CIVector(cgPoint: crease), normal, amountPercent,
                                side.rawValue, max(0, curvatureWidth), max(0, depthScale)] + SpatialSurface.rows(plane) + SpatialSurface.rows(plane.inverse)
        guard let offsets = try kernel.get().apply(extent: frame.extent,
            roiCallback: { _, rect in rect }, arguments: arguments)
        else { throw CocoaError(.coderInvalidValue) }
        frame.spatialSurface = SpatialSurface(offsets)
    }
}
