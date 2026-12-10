import Foundation
import CoreGraphics
import CoreImage
import Metal

// Investigation only. This compacts varying alpha cells and dispatches their validation on the GPU. It does not draw a joined outline.
let device = MTLCreateSystemDefaultDevice()!
let queue = device.makeCommandQueue()!
let context = CIContext(mtlDevice: device, options: [.workingColorSpace: NSNull()])
let library = try device.makeLibrary(source: """
#include <metal_stdlib>
using namespace metal;
kernel void walavideoBoundaryCells(texture2d<half, access::read> source [[texture(0)]],
                                  device uint *indices [[buffer(1)]],
                                  device atomic_uint *statistics [[buffer(0)]],
                                  uint2 p [[thread_position_in_grid]],
                                  uint lane [[thread_index_in_simdgroup]]) {
    half4 a = half4(source.read(p).r, source.read(p + uint2(1,0)).r,
                   source.read(p + uint2(1,1)).r, source.read(p + uint2(0,1)).r);
    half low = min(min(a.x,a.y),min(a.z,a.w));
    half high = max(max(a.x,a.y),max(a.z,a.w));
    uint active = low != high;
    uint prefix = simd_prefix_exclusive_sum(active);
    uint total = simd_sum(active);
    uint base = 0;
    uint maximum = simd_max(uint(as_type<ushort>(high)));
    if (lane == 0) {
        base = atomic_fetch_add_explicit(statistics,total,memory_order_relaxed);
        atomic_fetch_max_explicit(statistics + 1,maximum,memory_order_relaxed);
    }
    base = simd_broadcast_first(base);
    if (active) {
        uint index = p.y * (source.get_width()-1) + p.x;
        indices[base+prefix] = index;
        atomic_fetch_xor_explicit(statistics+4,index,memory_order_relaxed);
    }
}
kernel void walavideoDispatchArguments(device const uint *statistics [[buffer(0)]],
                                      device uint *arguments [[buffer(1)]],
                                      constant uint &groupSize [[buffer(2)]]) {
    arguments[0] = (statistics[0]+groupSize-1)/groupSize;
    arguments[1] = 1; arguments[2] = 1;
}
kernel void walavideoValidateCells(texture2d<half, access::read> source [[texture(0)]],
                                  device const uint *indices [[buffer(1)]],
                                  device atomic_uint *statistics [[buffer(0)]],
                                  uint id [[thread_position_in_grid]]) {
    uint count = atomic_load_explicit(statistics,memory_order_relaxed);
    if (id >= count) return;
    uint index = indices[id];
    uint width = source.get_width()-1, height = source.get_height()-1;
    if (index >= width*height) {
        atomic_fetch_add_explicit(statistics+2,1,memory_order_relaxed); return;
    }
    uint2 p = uint2(index%width,index/width);
    half4 a = half4(source.read(p).r,source.read(p+uint2(1,0)).r,
                   source.read(p+uint2(1,1)).r,source.read(p+uint2(0,1)).r);
    if (min(min(a.x,a.y),min(a.z,a.w)) == max(max(a.x,a.y),max(a.z,a.w)))
        atomic_fetch_add_explicit(statistics+2,1,memory_order_relaxed);
    atomic_fetch_add_explicit(statistics+3,1,memory_order_relaxed);
    atomic_fetch_xor_explicit(statistics+5,index,memory_order_relaxed);
}
""", options: nil)
let function = library.makeFunction(name: "walavideoBoundaryCells")!
let pipeline = try device.makeComputePipelineState(function: function)
let argumentsPipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "walavideoDispatchArguments")!)
let validationPipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "walavideoValidateCells")!)
let validationGroup = MTLSize(width: validationPipeline.threadExecutionWidth,height: 1,depth: 1)
var validationSize = UInt32(validationGroup.width)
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
    let indices = device.makeBuffer(length: (w-1)*(h-1)*4,options: .storageModePrivate)!
    let indirect = device.makeBuffer(length: 12,options: .storageModePrivate)!
    let statistics = device.makeBuffer(length: 24, options: .storageModeShared)!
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
            memset(statistics.contents(),0,24)
            let command = queue.makeCommandBuffer()!
            let start = CFAbsoluteTimeGetCurrent()
            context.render(image,to: source,commandBuffer: command,bounds: CGRect(x: 0,y: 0,width: w,height: h),colorSpace: CGColorSpaceCreateDeviceRGB())
            let encoder = command.makeComputeCommandEncoder()!
            encoder.setComputePipelineState(pipeline)
            encoder.setTexture(source,index: 0);encoder.setBuffer(indices,offset: 0,index: 1)
            encoder.setBuffer(statistics,offset: 0,index: 0)
            encoder.dispatchThreads(MTLSize(width: w-1,height: h-1,depth: 1),threadsPerThreadgroup: group)
            encoder.memoryBarrier(scope: .buffers)
            encoder.setComputePipelineState(argumentsPipeline)
            encoder.setBuffer(indirect,offset: 0,index: 1)
            encoder.setBytes(&validationSize,length: 4,index: 2)
            encoder.dispatchThreads(MTLSize(width: 1,height: 1,depth: 1),threadsPerThreadgroup: MTLSize(width: 1,height: 1,depth: 1))
            encoder.memoryBarrier(scope: .buffers)
            encoder.setComputePipelineState(validationPipeline)
            encoder.setBuffer(indices,offset: 0,index: 1)
            encoder.dispatchThreadgroups(indirectBuffer: indirect,indirectBufferOffset: 0,threadsPerThreadgroup: validationGroup)
            encoder.endEncoding()
            command.commit(); command.waitUntilCompleted()
            if let error = command.error { throw error }
            let counters = statistics.contents().assumingMemoryBound(to: UInt32.self)
            let count = counters[0]
            let maximum = Float(Float16(bitPattern: UInt16(counters[1])))
            precondition(counters[2] == 0 && counters[3] == count && counters[4] == counters[5])
            counts[label] = count
            if label == "empty" { precondition(count == 0 && maximum == 0) }
            if !gradient { precondition(abs(maximum - Float(opacity)) < 0.001) }
            print("COMPACT size=\(width)x\(height) input=\(label) repeat=\(repetition) cells=\(count) maximum=\(maximum) wallMS=\((CFAbsoluteTimeGetCurrent()-start)*1000) gpuMS=\((command.gpuEndTime-command.gpuStartTime)*1000) memory=\(source.allocatedSize+indices.allocatedSize) bad=\(counters[2]) processed=\(counters[3]) hashEqual=\(counters[4] == counters[5])")
        }
    }
    precondition(counts["10"] == counts["30"] && counts["30"] == counts["80"])
}
