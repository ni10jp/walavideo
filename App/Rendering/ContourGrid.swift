import CoreImage
import Foundation
import Metal

/// A numerical grid uses Metal buffers directly, without interpreting point coordinates as colours.
enum ContourGrid {
  struct Control {
    let source: CGPoint
    let current: CGPoint
    let weight: Double
  }
  private struct Parameters {
    let origin: SIMD2<Float>
    let step: SIMD2<Float>
    let count: UInt32
    let exponent: Float
    let range: Float
    let padding: Float = 0
  }
  private struct Resources: @unchecked Sendable {
    let queue: MTLCommandQueue
    let pipeline: MTLComputePipelineState
  }
  private static let resources: Result<Resources, Error> = Result {
    guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
      throw CocoaError(.coderInvalidValue)
    }
    let library = try device.makeDefaultLibrary(bundle: .main)
    guard let function = library.makeFunction(name: "walavideoContourGrid") else {
      throw CocoaError(.coderInvalidValue)
    }
    return try Resources(
      queue: queue, pipeline: device.makeComputePipelineState(function: function))
  }
  static func make(_ controls: [Control], extent: CGRect, spacing: Double, uniformity: Double)
    throws -> (image: CIImage, range: Double)
  {
    guard let columns = Int(exactly: ceil(extent.width / max(1, spacing))),
      let rows = Int(exactly: ceil(extent.height / max(1, spacing))),
      let count = UInt32(exactly: controls.count)
    else { throw CocoaError(.coderInvalidValue) }
    let width = max(2, columns + 1)
    let height = max(2, rows + 1)
    let dx = extent.width / Double(width - 1)
    let dy = extent.height / Double(height - 1)
    var positions = [SIMD4<Float>](repeating: .zero, count: max(1, controls.count))
    var offsets = [SIMD2<Float>](repeating: .zero, count: max(1, controls.count))
    var range = 1.0
    for (i, control) in controls.enumerated() {
      let x = control.source.x - control.current.x
      let y = control.source.y - control.current.y
      range = max(range, abs(x), abs(y))
      positions[i] = SIMD4(
        Float(control.current.x), Float(control.current.y), Float(control.weight), 0)
      offsets[i] = SIMD2(Float(x), Float(y))
    }
    let resource = try resources.get()
    let device = resource.queue.device
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .rgba32Float, width: width, height: height, mipmapped: false)
    descriptor.storageMode = .private
    descriptor.usage = [.shaderRead, .shaderWrite]
    guard let texture = device.makeTexture(descriptor: descriptor),
      let command = resource.queue.makeCommandBuffer(),
      let encoder = command.makeComputeCommandEncoder(),
      let positionBuffer = device.makeBuffer(
        bytes: positions, length: positions.count * MemoryLayout<SIMD4<Float>>.stride,
        options: .storageModeShared),
      let offsetBuffer = device.makeBuffer(
        bytes: offsets, length: offsets.count * MemoryLayout<SIMD2<Float>>.stride,
        options: .storageModeShared)
    else { throw CocoaError(.coderInvalidValue) }
    var parameters = Parameters(
      origin: SIMD2(Float(extent.minX), Float(extent.minY)), step: SIMD2(Float(dx), Float(dy)),
      count: count, exponent: Float(2 - min(max(uniformity / 100, 0), 1)), range: Float(range))
    encoder.setComputePipelineState(resource.pipeline)
    encoder.setBuffer(positionBuffer, offset: 0, index: 0)
    encoder.setBuffer(offsetBuffer, offset: 0, index: 1)
    encoder.setBytes(&parameters, length: MemoryLayout<Parameters>.stride, index: 2)
    encoder.setTexture(texture, index: 0)
    let groupWidth = resource.pipeline.threadExecutionWidth
    let groupHeight = min(8, resource.pipeline.maxTotalThreadsPerThreadgroup / groupWidth)
    encoder.dispatchThreads(
      MTLSize(width: width, height: height, depth: 1),
      threadsPerThreadgroup: MTLSize(width: groupWidth, height: groupHeight, depth: 1))
    encoder.endEncoding()
    command.commit()
    command.waitUntilCompleted()
    guard command.status == .completed else {
      throw command.error ?? CocoaError(.coderInvalidValue)
    }
    guard let image = CIImage(mtlTexture: texture, options: [.colorSpace: NSNull()]) else {
      throw CocoaError(.coderInvalidValue)
    }
    return (image, range)
  }
}
