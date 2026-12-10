import CoreImage
import Foundation
import Metal
import simd
import WalavideoCore

/// Rasterize a surface into image-coordinate/depth data, then let the common image compositor
/// sample every paint, mask and backdrop field through that same mapping.
enum SpatialMesh {
    struct Contribution {
        let mapping: CIImage
        let facing: CIImage
    }
    private struct Parameters {
        var plane: simd_float4x4
        var placement: simd_float4x4
        var view: simd_float4x4
        var domain: SIMD4<Float>
        var canvas: SIMD2<Float>
        var grid: SIMD2<UInt32>
        var near: Float
    }
    private struct Resources: @unchecked Sendable {
        let queue: MTLCommandQueue
        let context: CIContext
        let pipeline: MTLRenderPipelineState
        let depth: MTLDepthStencilState
    }
    private struct RasterInput {
        let offsets: MTLTexture
        let coverage: MTLTexture
        let width: Int
        let height: Int
        let vertices: Int
        var parameters: Parameters
    }
    private static let resources: Result<Resources, Error> = Result {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { throw CocoaError(.coderInvalidValue) }
        let library = try device.makeDefaultLibrary(bundle: .main)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "walavideoSpatialVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "walavideoSpatialFragment")
        descriptor.colorAttachments[0].pixelFormat = .rgba32Float
        descriptor.depthAttachmentPixelFormat = .depth32Float
        let depth = MTLDepthStencilDescriptor()
        depth.isDepthWriteEnabled = true; depth.depthCompareFunction = .lessEqual
        guard let state = device.makeDepthStencilState(descriptor: depth) else { throw CocoaError(.coderInvalidValue) }
        return try Resources(queue: queue, context: CIContext(mtlCommandQueue: queue,
            options: [.workingFormat: CIFormat.RGBAf, .workingColorSpace: EffectFrameRasterizer.workingColorSpace,
                      .cacheIntermediates: false]),
            pipeline: device.makeRenderPipelineState(descriptor: descriptor), depth: state)
    }
    private static let contributionPipeline: Result<MTLRenderPipelineState, Error> = Result {
        let device = try resources.get().queue.device
        guard device.supportsFamily(.apple4) else { throw CocoaError(.coderInvalidValue) }
        let library = try device.makeDefaultLibrary(bundle: .main)
        guard let vertex = library.makeFunction(name: "walavideoSpatialVertex"),
              let fragment = library.makeFunction(name: "walavideoSpatialOrdered")
        else { throw CocoaError(.coderInvalidValue) }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        descriptor.colorAttachments[0].pixelFormat = .rgba32Float
        descriptor.colorAttachments[1].pixelFormat = .r32Uint
        descriptor.colorAttachments[2].pixelFormat = .rgba8Unorm
        return try device.makeRenderPipelineState(descriptor: descriptor)
    }
    private static func texture(_ format: MTLPixelFormat, width: Int, height: Int,
                                usage: MTLTextureUsage, device: MTLDevice) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = usage
        guard let texture = device.makeTexture(descriptor: descriptor) else { throw CocoaError(.coderInvalidValue) }
        return texture
    }

    private static func rasterInput(surface: SpatialSurface, plane: SpatialPlane, placement: simd_double4x4,
                                    view: simd_double4x4, near: Double, coverage: CIImage, domain: CGRect, size: CGSize,
                                    resources r: Resources) throws -> RasterInput {
        let device = r.queue.device
        guard let width = Int(exactly: ceil(domain.width)), let height = Int(exactly: ceil(domain.height)),
              let canvasW = Int(exactly: ceil(size.width)), let canvasH = Int(exactly: ceil(size.height)),
              width > 0, height > 0, canvasW > 0, canvasH > 0 else { throw CocoaError(.coderInvalidValue) }
        let offsets = try texture(.rgba32Float, width: width, height: height, usage: [.shaderRead, .shaderWrite, .renderTarget], device: device)
        let alpha = try texture(.rgba32Float, width: width, height: height, usage: [.shaderRead, .shaderWrite, .renderTarget], device: device)
        let shift = CGAffineTransform(translationX: -domain.minX, y: -domain.minY)
        for (image,texture) in [(surface.offsets,offsets),(coverage,alpha)] {
            let destination = CIRenderDestination(mtlTexture:texture,commandBuffer:nil)
            destination.colorSpace = nil; destination.isClamped = false; destination.alphaMode = texture === alpha ? .premultiplied : .none
            let task = try r.context.startTask(toRender:image.transformed(by:shift),from:CGRect(x:0,y:0,width:width,height:height),to:destination,at:.zero)
            _ = try task.waitUntilCompleted()
        }
        let columns = max(1, Int(ceil(domain.width / 2))), rows = max(1, Int(ceil(domain.height / 2)))
        let (cells, cellsOverflow) = columns.multipliedReportingOverflow(by: rows)
        let (vertices, verticesOverflow) = cells.multipliedReportingOverflow(by: 6)
        guard !cellsOverflow, !verticesOverflow, vertices <= Int(UInt32.max),
              let gridX = UInt32(exactly: columns), let gridY = UInt32(exactly: rows)
        else { throw CocoaError(.coderInvalidValue) }
        func floatMatrix(_ m: simd_double4x4) -> simd_float4x4 {
            func vector(_ v: SIMD4<Double>) -> SIMD4<Float> { SIMD4(Float(v.x),Float(v.y),Float(v.z),Float(v.w)) }
            return simd_float4x4(columns:(vector(m.columns.0),vector(m.columns.1),vector(m.columns.2),vector(m.columns.3)))
        }
        let parameters = Parameters(plane: floatMatrix(plane.matrix), placement: floatMatrix(placement),
            view: floatMatrix(view),
            domain: SIMD4(Float(domain.minX), Float(domain.minY), Float(domain.width), Float(domain.height)),
            canvas: SIMD2(Float(size.width), Float(size.height)), grid: SIMD2(gridX, gridY), near: Float(near))
        return RasterInput(offsets: offsets, coverage: alpha, width: canvasW, height: canvasH,
                           vertices: vertices, parameters: parameters)
    }

    static func mapping(surface: SpatialSurface, plane: SpatialPlane, placement: simd_double4x4,
                        camera: CameraSettings?, coverage: CIImage, domain: CGRect, size: CGSize) throws -> CIImage {
        let r = try resources.get(), device = r.queue.device
        let view = try SpatialView(origin: SpatialGeometry.point(plane.origin, applying: placement), size: size, camera: camera)
        let input = try rasterInput(surface: surface, plane: plane, placement: placement, view: view.worldToScreen,
                                    near: view.nearDistance,
                                    coverage: coverage, domain: domain, size: size, resources: r)
        let output = try texture(.rgba32Float, width: input.width, height: input.height, usage: [.renderTarget, .shaderRead], device: device)
        let depth = try texture(.depth32Float, width: input.width, height: input.height, usage: [.renderTarget], device: device)
        guard let command = r.queue.makeCommandBuffer() else { throw CocoaError(.coderInvalidValue) }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0,0,0,0)
        pass.colorAttachments[0].texture = output; pass.colorAttachments[0].loadAction = .clear; pass.colorAttachments[0].storeAction = .store
        pass.depthAttachment.texture = depth; pass.depthAttachment.loadAction = .clear; pass.depthAttachment.clearDepth = 1
        var parameters = input.parameters
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { throw CocoaError(.coderInvalidValue) }
        encoder.setRenderPipelineState(r.pipeline); encoder.setDepthStencilState(r.depth); encoder.setCullMode(.none)
        encoder.setVertexBytes(&parameters, length: MemoryLayout<Parameters>.stride, index: 0)
        encoder.setVertexTexture(input.offsets, index: 0); encoder.setFragmentTexture(input.coverage, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: input.vertices)
        encoder.endEncoding(); command.commit(); command.waitUntilCompleted()
        guard command.status == .completed else { throw command.error ?? CocoaError(.coderInvalidValue) }
        guard let image = CIImage(mtlTexture: output, options: [.colorSpace: NSNull()]) else { throw CocoaError(.coderInvalidValue) }
        // Metal viewport Y points down; the view's screen coordinates point up like Core Image.
        return image.transformed(by: CGAffineTransform(a: 1,b: 0,c: 0,d: -1,tx: 0,ty: size.height))
    }

    /// Every covered contribution, nearest first; equal depths are ordered by primitive number.
    static func contributions(surface: SpatialSurface, plane: SpatialPlane, placement: simd_double4x4,
                                     camera: CameraSettings?, coverage: CIImage, domain: CGRect, size: CGSize) throws -> [Contribution] {
        let view = try SpatialView(origin: SpatialGeometry.point(plane.origin, applying: placement), size: size, camera: camera)
        return try contributions(surface: surface, plane: plane, placement: placement, view: view.worldToScreen,
                                 near: view.nearDistance, coverage: coverage, domain: domain, size: size)
    }

    /// `view` maps world points to homogeneous XY and a positive, increasing depth in Z.
    static func contributions(surface: SpatialSurface, plane: SpatialPlane, placement: simd_double4x4,
                              view: simd_double4x4, near: Double, coverage: CIImage, domain: CGRect,
                              size: CGSize) throws -> [Contribution] {
        let r = try resources.get(), device = r.queue.device
        let pipeline = try contributionPipeline.get()
        let input = try rasterInput(surface: surface, plane: plane, placement: placement, view: view, near: near,
                                    coverage: coverage, domain: domain, size: size, resources: r)
        var previous = try texture(.rgba32Float, width: 1, height: 1, usage: [.shaderRead, .renderTarget], device: device)
        var previousPrimitive = try texture(.r32Uint, width: 1, height: 1, usage: [.shaderRead, .renderTarget], device: device)
        guard let found = device.makeBuffer(length: MemoryLayout<UInt32>.stride, options: .storageModeShared)
        else { throw CocoaError(.coderInvalidValue) }
        let flip = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: size.height)
        var result: [Contribution] = []
        var initial: UInt32 = 1
        while true {
            let mapping = try texture(.rgba32Float, width: input.width, height: input.height, usage: [.renderTarget, .shaderRead], device: device)
            let primitive = try texture(.r32Uint, width: input.width, height: input.height, usage: [.renderTarget, .shaderRead], device: device)
            let facing = try texture(.rgba8Unorm, width: input.width, height: input.height, usage: [.renderTarget, .shaderRead], device: device)
            guard let command = r.queue.makeCommandBuffer(), let blit = command.makeBlitCommandEncoder()
            else { throw CocoaError(.coderInvalidValue) }
            blit.fill(buffer: found, range: 0..<MemoryLayout<UInt32>.stride, value: 0)
            blit.endEncoding()
            if initial != 0 {
                let clear = MTLRenderPassDescriptor()
                clear.colorAttachments[0].texture = previous
                clear.colorAttachments[1].texture = previousPrimitive
                for index in 0..<2 {
                    clear.colorAttachments[index].loadAction = .clear
                    clear.colorAttachments[index].storeAction = .store
                    clear.colorAttachments[index].clearColor = MTLClearColorMake(0, 0, 0, 0)
                }
                guard let encoder = command.makeRenderCommandEncoder(descriptor: clear) else { throw CocoaError(.coderInvalidValue) }
                encoder.endEncoding()
            }
            let pass = MTLRenderPassDescriptor()
            for (index, texture) in [mapping, primitive, facing].enumerated() {
                pass.colorAttachments[index].texture = texture
                pass.colorAttachments[index].loadAction = .clear
                pass.colorAttachments[index].storeAction = .store
                pass.colorAttachments[index].clearColor = MTLClearColorMake(0, 0, 0, 0)
            }
            guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { throw CocoaError(.coderInvalidValue) }
            encoder.setRenderPipelineState(pipeline)
            encoder.setCullMode(.none)
            encoder.setFrontFacing(.clockwise)
            var parameters = input.parameters
            encoder.setVertexBytes(&parameters, length: MemoryLayout<Parameters>.stride, index: 0)
            encoder.setVertexTexture(input.offsets, index: 0)
            encoder.setFragmentTexture(input.coverage, index: 0)
            encoder.setFragmentTexture(previous, index: 1)
            encoder.setFragmentTexture(previousPrimitive, index: 2)
            encoder.setFragmentBuffer(found, offset: 0, index: 0)
            encoder.setFragmentBytes(&initial, length: MemoryLayout<UInt32>.stride, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: input.vertices)
            encoder.endEncoding()
            command.commit()
            command.waitUntilCompleted()
            guard command.status == .completed else { throw command.error ?? CocoaError(.coderInvalidValue) }
            if found.contents().load(as: UInt32.self) == 0 { break }
            guard let image = CIImage(mtlTexture: mapping, options: [.colorSpace: NSNull()]),
                  let face = CIImage(mtlTexture: facing, options: [.colorSpace: NSNull()])
            else { throw CocoaError(.coderInvalidValue) }
            result.append(Contribution(mapping: image.transformed(by: flip), facing: face.transformed(by: flip)))
            previous = mapping
            previousPrimitive = primitive
            initial = 0
        }
        return result
    }
}
