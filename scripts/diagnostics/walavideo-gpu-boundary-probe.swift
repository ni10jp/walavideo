import Foundation
import CoreGraphics
import CoreImage
import Metal

// Investigation only. This identifies varying alpha cells; it does not draw a joined outline.
let device = MTLCreateSystemDefaultDevice()!
let queue = device.makeCommandQueue()!
let context = CIContext(mtlDevice: device, options: [.workingColorSpace: NSNull()])
let library = try device.makeLibrary(source: """
#include <metal_stdlib>
using namespace metal;
kernel void walavideoBoundaryCells(texture2d<half, access::read> source [[texture(0)]],
                                  texture2d<uint, access::write> flags [[texture(1)]],
                                  device atomic_uint *statistics [[buffer(0)]],
                                  uint2 p [[thread_position_in_grid]],
                                  uint lane [[thread_index_in_simdgroup]]) {
    half4 a = half4(source.read(p).r, source.read(p + uint2(1,0)).r,
                   source.read(p + uint2(1,1)).r, source.read(p + uint2(0,1)).r);
    half low = min(min(a.x,a.y),min(a.z,a.w));
    half high = max(max(a.x,a.y),max(a.z,a.w));
    uint active = low != high;
    flags.write(uint4(active),p);
    uint total = simd_sum(active);
    uint maximum = simd_max(uint(as_type<ushort>(high)));
    if (lane == 0) {
        atomic_fetch_add_explicit(statistics,total,memory_order_relaxed);
        atomic_fetch_max_explicit(statistics + 1,maximum,memory_order_relaxed);
    }
}
""", options: nil)
let function = library.makeFunction(name: "walavideoBoundaryCells")!
let pipeline = try device.makeComputePipelineState(function: function)
let group = MTLSize(width: pipeline.threadExecutionWidth, height: 8, depth: 1)
precondition(group.width * group.height <= pipeline.maxTotalThreadsPerThreadgroup)
print("DEVICE=\(device.name) unified=\(device.hasUnifiedMemory) lanes=\(group.width)")

func input(width: Int, height: Int, opacity: CGFloat, gradient: Bool) -> CIImage {
    let bounds = CGRect(x: 0, y: 0, width: width, height: height)
    if gradient {
        return CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0),
            "inputPoint1": CIVector(x: CGFloat(width), y: 0),
            "inputColor0": CIColor(red: 1, green: 1, blue: 1, alpha: 0.1),
            "inputColor1": CIColor(red: 1, green: 1, blue: 1, alpha: 0.8),
        ])!.outputImage!.cropped(to: bounds)
    }
    return CIImage(color: CIColor(red: 1, green: 1, blue: 1, alpha: opacity))
        .cropped(to: CGRect(x: width/4, y: height/4, width: width/2, height: height/2))
        .composited(over: CIImage(color: .clear).cropped(to: bounds))
}

for (width,height) in [(256,256),(960,540),(1920,1080)] {
    let w = width * 2, h = height * 2
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float,width: w,height: h,mipmapped: false)
    descriptor.storageMode = .private
    descriptor.usage = [.shaderRead,.shaderWrite,.renderTarget]
    let source = device.makeTexture(descriptor: descriptor)!
    let flagDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Uint,width: w-1,height: h-1,mipmapped: false)
    flagDescriptor.storageMode = .private; flagDescriptor.usage = [.shaderRead,.shaderWrite]
    let flags = device.makeTexture(descriptor: flagDescriptor)!
    let statistics = device.makeBuffer(length: 8, options: .storageModeShared)!
    var counts: [String: UInt32] = [:]
    for (label,opacity,gradient) in [("empty",CGFloat(0),false),("10",0.1,false),("30",0.3,false),("80",0.8,false),("gradient",0,true)] {
        let image = input(width: width,height: height,opacity: opacity,gradient: gradient)
            .samplingLinear().transformed(by: CGAffineTransform(scaleX: 2,y: 2))
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 0,y: 0,z: 0,w: 1),
                "inputGVector": CIVector(x: 0,y: 0,z: 0,w: 0),
                "inputBVector": CIVector(x: 0,y: 0,z: 0,w: 0),
                "inputAVector": CIVector(x: 0,y: 0,z: 0,w: 0),
                "inputBiasVector": CIVector(x: 0,y: 0,z: 0,w: 1),
            ])
        for repetition in 0..<4 {
            memset(statistics.contents(),0,8)
            let command = queue.makeCommandBuffer()!
            let start = CFAbsoluteTimeGetCurrent()
            context.render(image,to: source,commandBuffer: command,bounds: CGRect(x: 0,y: 0,width: w,height: h),colorSpace: CGColorSpaceCreateDeviceRGB())
            let encoder = command.makeComputeCommandEncoder()!
            encoder.setComputePipelineState(pipeline)
            encoder.setTexture(source,index: 0);encoder.setTexture(flags,index: 1)
            encoder.setBuffer(statistics,offset: 0,index: 0)
            encoder.dispatchThreads(MTLSize(width: w-1,height: h-1,depth: 1),threadsPerThreadgroup: group)
            encoder.endEncoding()
            command.commit(); command.waitUntilCompleted()
            if let error = command.error { throw error }
            let counters = statistics.contents().assumingMemoryBound(to: UInt32.self)
            let count = counters[0]
            let maximum = Float(Float16(bitPattern: UInt16(counters[1])))
            counts[label] = count
            if label == "empty" { precondition(count == 0 && maximum == 0) }
            if !gradient { precondition(abs(maximum - Float(opacity)) < 0.001) }
            print("BOUNDARY size=\(width)x\(height) input=\(label) repeat=\(repetition) cells=\(count) maximum=\(maximum) wallMS=\((CFAbsoluteTimeGetCurrent()-start)*1000) gpuMS=\((command.gpuEndTime-command.gpuStartTime)*1000) memory=\(source.allocatedSize+flags.allocatedSize)")
        }
    }
    precondition(counts["10"] == counts["30"] && counts["30"] == counts["80"])
}
