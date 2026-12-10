import CoreImage
import Foundation
import WalavideoCore
import simd

/// Samples one image through a resolved vector field in Core Image coordinates.
enum VectorFieldWarpKernel {
    private struct Kernels: Sendable {
        let image: CIKernel
        let offset: CIKernel
    }

    private static let kernels: Result<Kernels, Error> = Result {
        guard let url = Bundle.main.url(forResource: "walavideoDisplacement", withExtension: "ci.metallib")
        else { throw CocoaError(.fileReadNoSuchFile) }
        let data = try Data(contentsOf: url)
        return try Kernels(image: CIKernel(functionName: "walavideoVectorFieldWarp", fromMetalLibraryData: data),
                           offset: CIKernel(functionName: "walavideoVectorFieldWarpOffset", fromMetalLibraryData: data))
    }

    static func apply(to drawings: [EffectDrawing], inputBounds: CGRect, extent: CGRect,
                      settings: VectorFieldWarpSettings) throws -> [EffectDrawing] {
        let reach = VectorFieldWarp.maximumTravel(points: settings.points, amount: settings.amount / 100,
                                                   maximum: settings.maximumDisplacement)
        guard reach.isFinite else { throw CocoaError(.coderInvalidValue) }
        let transmissionExtent = extent.insetBy(dx: -reach - 1, dy: -reach - 1)
        var output = try EffectDrawing.resampled(drawings, transmissionExtent: transmissionExtent) { image in
            try apply(to: image, extent: extent, settings: settings, inputBounds: inputBounds)
        }
        for index in output.indices {
            let source = drawings[index]
            output[index].bounds = source.bounds.insetBy(dx: -reach, dy: -reach)
        }
        return output
    }

    static func apply(to image: CIImage, extent: CGRect, settings: VectorFieldWarpSettings,
                      offsetField: Bool = false, plane: SpatialPlane? = nil, inputBounds: CGRect? = nil) throws -> CIImage {
        guard let count = Int32(exactly: settings.points.count),
              let iterations = Int32(exactly: settings.iterations), iterations > 0 else {
            throw CocoaError(.coderInvalidValue)
        }
        if count == 0 || settings.amount == 0 { return image.cropped(to: extent) }
        let reach = VectorFieldWarp.maximumTravel(points: settings.points, amount: settings.amount / 100,
                                                   maximum: settings.maximumDisplacement)
        guard reach.isFinite, reach <= Double(CGFloat.greatestFiniteMagnitude - 1) else {
            throw CocoaError(.coderInvalidValue)
        }
        let columns = min(settings.points.count, 1024)
        let rows = (settings.points.count + columns - 1) / columns
        var data = [Float]()
        data.reserveCapacity(rows * columns * 8)
        for point in settings.points {
            data.append(contentsOf: [Float(point.x), Float(point.y), Float(point.radial), 1,
                                     Float(point.rotation), Float(point.radius), 0, 1])
        }
        guard data.allSatisfy(\.isFinite), Float(settings.amount).isFinite,
              Float(settings.maximumDisplacement).isFinite else {
            throw CocoaError(.coderInvalidValue)
        }
        data.append(contentsOf: repeatElement(0, count: rows * columns * 8 - data.count))
        // Bitmap rows run top-down; the kernel indexes the table from the Core Image bottom edge.
        let table = CIImage(bitmapData: data.withUnsafeBytes { Data($0) }, bytesPerRow: columns * 8 * MemoryLayout<Float>.size,
                            size: CGSize(width: columns * 2, height: rows), format: .RGBAf,
                            colorSpace: nil)
            .transformed(by: CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: CGFloat(rows)))
            .samplingNearest()
        let bounds = inputBounds ?? image.extent
        let compiled = try kernels.get()
        let selected = offsetField ? compiled.offset : compiled.image
        var arguments: [Any] = [image.samplingLinear(), table, count, Int32(columns), Float(settings.amount / 100),
                                Float(settings.maximumDisplacement), iterations]
        arguments.append(CIVector(x: bounds.minX, y: bounds.minY, z: bounds.width, w: bounds.height))
        if offsetField {
            let matrix = plane?.matrix ?? matrix_identity_double4x4
            let determinant = simd_determinant(matrix)
            guard determinant.isFinite, determinant != 0 else { throw CocoaError(.coderInvalidValue) }
            arguments += SpatialSurface.rows(matrix) + SpatialSurface.rows(matrix.inverse)
        }
        guard let output = selected.apply(extent: extent, roiCallback: { index, rect in
            index == 0 ? rect.insetBy(dx: -reach - 1, dy: -reach - 1) : table.extent
        }, arguments: arguments) else {
            throw CocoaError(.coderInvalidValue)
        }
        return output
    }
}
