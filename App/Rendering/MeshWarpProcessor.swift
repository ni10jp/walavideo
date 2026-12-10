import CoreImage
import Metal
import Synchronization
import WalavideoCore
import simd

/// Rasterizes the tessellated mesh into a Core Image render target.
final class MeshWarpProcessor: CIImageProcessorKernel {
    override class var synchronizeInputs: Bool { false }
    override class var outputFormat: CIFormat { .RGBAf }
    override class func formatForInput(at index: Int32) -> CIFormat { .RGBAf }

    private struct Vertex {
        var position: SIMD2<Float>
        var source: SIMD2<Float>
    }
    private struct Regions {
        var input: SIMD4<Float>
        var output: SIMD4<Float>
    }
    fileprivate struct Grid {
        var bounds: SIMD4<Float>
        var cells: SIMD2<UInt32>
    }
    struct Mapping {
        fileprivate let positions: Data
        fileprivate let grid: Grid

        init(settings: MeshWarpSettings, bounds: CGRect, triangles: [MeshWarp.Vertex]) {
            let count = MeshWarp.subdivisions(cellWidth: bounds.width / Double(settings.columns - 1),
                cellHeight: bounds.height / Double(settings.rows - 1), columns: settings.columns,
                rows: settings.rows, smoothness: settings.smoothness)
            let width = (settings.columns - 1) * count, height = (settings.rows - 1) * count
            var positions = [SIMD2<Float>](repeating: .zero, count: (width + 1) * (height + 1))
            for vertex in triangles {
                let x = Int(((vertex.source.x - bounds.minX) / bounds.width * Double(width)).rounded())
                let y = Int(((vertex.source.y - bounds.minY) / bounds.height * Double(height)).rounded())
                positions[y * (width + 1) + x] = SIMD2(Float(vertex.position.x), Float(vertex.position.y))
            }
            self.positions = positions.withUnsafeBytes { Data($0) }
            grid = Grid(bounds: SIMD4(Float(bounds.minX), Float(bounds.minY), Float(bounds.width), Float(bounds.height)),
                        cells: SIMD2(UInt32(width), UInt32(height)))
        }
    }
    private struct PipelineKey: Hashable { let device: UInt64; let offset: Bool }
    private static let pipelines = Mutex<[PipelineKey: any MTLRenderPipelineState]>([:])

    static func apply(to drawings: [EffectDrawing], triangles: [MeshWarp.Vertex],
                      extent: CGRect, inputExtent: CGRect, sourceDomain: CGRect? = nil) throws -> [EffectDrawing] {
        let fullBounds = MeshWarp.bounds(of: triangles)
        var output = try EffectDrawing.resampled(drawings, transmissionExtent: inputExtent.insetBy(dx: -1, dy: -1)) {
            try apply(to: $0, triangles: triangles, extent: extent)
        }
        for index in output.indices {
            if let sourceDomain, drawings[index].bounds.contains(sourceDomain) {
                output[index].bounds = fullBounds
            } else {
                output[index].bounds = MeshWarp.bounds(of: triangles, restrictedTo: drawings[index].bounds)
            }
        }
        return output
    }

    static func apply(to image: CIImage, triangles: [MeshWarp.Vertex], extent: CGRect,
                      mapping: Mapping? = nil, plane: SpatialPlane? = nil) throws -> CIImage {
        let vertices = triangles.map { Vertex(position: SIMD2(Float($0.position.x), Float($0.position.y)),
                                              source: SIMD2(Float($0.source.x), Float($0.source.y))) }
        var arguments: [String: Any] = [
            "vertices": vertices.withUnsafeBytes { Data($0) },
            "inputExtent": CIVector(cgRect: image.extent),
        ]
        if let mapping {
            var grid = mapping.grid
            arguments["grid"] = withUnsafeBytes(of: &grid) { Data($0) }
            arguments["positions"] = mapping.positions
            let matrix = plane?.matrix ?? matrix_identity_double4x4
            let determinant = simd_determinant(matrix)
            guard determinant.isFinite, determinant != 0 else { throw CocoaError(.coderInvalidValue) }
            func floatMatrix(_ m: simd_double4x4) -> simd_float4x4 {
                simd_float4x4(columns: (SIMD4<Float>(m.columns.0), SIMD4<Float>(m.columns.1),
                                        SIMD4<Float>(m.columns.2), SIMD4<Float>(m.columns.3)))
            }
            var forward = floatMatrix(matrix), inverse = floatMatrix(matrix.inverse)
            arguments["plane"] = withUnsafeBytes(of: &forward) { Data($0) }
            arguments["inversePlane"] = withUnsafeBytes(of: &inverse) { Data($0) }
        }
        return try apply(tiledExtent: [CIVector(cgRect: extent)], inputs: [image], arguments: arguments)
    }

    override class func roi(forInput input: Int32, arguments: [String: Any]?, outputRect: CGRect) -> CGRect {
        (arguments?["inputExtent"] as! CIVector).cgRectValue
    }

    override class func process(with inputs: [any CIImageProcessorInput]?, arguments: [String: Any]?,
                                output: any CIImageProcessorOutput) throws {
        guard let input = inputs?.first, let source = input.metalTexture,
              let destination = output.metalTexture, let command = output.metalCommandBuffer,
              let data = arguments?["vertices"] as? Data,
              data.count % MemoryLayout<Vertex>.stride == 0 else { throw CocoaError(.coderInvalidValue) }
        let device = command.device
        let grid = arguments?["grid"] as? Data
        let positions = arguments?["positions"] as? Data
        let key = PipelineKey(device: device.registryID, offset: grid != nil)
        let pipeline = try pipelines.withLock { cache in
            if let existing = cache[key] { return existing }
            let library = try device.makeDefaultLibrary(bundle: .main)
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: "walavideoWarpMeshVertex")
            descriptor.fragmentFunction = library.makeFunction(name: grid == nil ? "walavideoWarpMeshFragment" : "walavideoWarpMeshOffset")
            let attachment = descriptor.colorAttachments[0]!
            attachment.pixelFormat = destination.pixelFormat
            attachment.isBlendingEnabled = true
            attachment.sourceRGBBlendFactor = .one
            attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
            attachment.sourceAlphaBlendFactor = .one
            attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            let value = try device.makeRenderPipelineState(descriptor: descriptor)
            cache[key] = value
            return value
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = destination
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { throw CocoaError(.coderInvalidValue) }
        if !data.isEmpty {
            guard let buffer = data.withUnsafeBytes({ bytes in
                bytes.baseAddress.flatMap { device.makeBuffer(bytes: $0, length: bytes.count, options: .storageModeShared) }
            }) else { encoder.endEncoding(); throw CocoaError(.coderInvalidValue) }
            if !command.retainedReferences { command.addCompletedHandler { _ in withExtendedLifetime(buffer) {} } }
            func vector(_ r: CGRect) -> SIMD4<Float> { SIMD4(Float(r.minX), Float(r.minY), Float(r.width), Float(r.height)) }
            var regions = Regions(input: vector(input.region), output: vector(output.region))
            encoder.setRenderPipelineState(pipeline)
            encoder.setVertexBuffer(buffer, offset: 0, index: 0)
            encoder.setVertexBytes(&regions, length: MemoryLayout<Regions>.stride, index: 1)
            encoder.setFragmentTexture(source, index: 0)
            if let grid, let positions {
                guard let positionBuffer = positions.withUnsafeBytes({ bytes in
                    bytes.baseAddress.flatMap { device.makeBuffer(bytes: $0, length: bytes.count, options: .storageModeShared) }
                }) else { encoder.endEncoding(); throw CocoaError(.coderInvalidValue) }
                if !command.retainedReferences { command.addCompletedHandler { _ in withExtendedLifetime(positionBuffer) {} } }
                encoder.setFragmentBuffer(positionBuffer, offset: 0, index: 0)
                grid.withUnsafeBytes { encoder.setFragmentBytes($0.baseAddress!, length: $0.count, index: 1) }
                guard let plane = arguments?["plane"] as? Data, let inverse = arguments?["inversePlane"] as? Data else {
                    encoder.endEncoding(); throw CocoaError(.coderInvalidValue)
                }
                plane.withUnsafeBytes { encoder.setFragmentBytes($0.baseAddress!, length: $0.count, index: 2) }
                inverse.withUnsafeBytes { encoder.setFragmentBytes($0.baseAddress!, length: $0.count, index: 3) }
            }
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: data.count / MemoryLayout<Vertex>.stride)
        }
        encoder.endEncoding()
    }
}
