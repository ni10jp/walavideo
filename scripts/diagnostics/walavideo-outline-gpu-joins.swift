import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers
import WalavideoCore
@testable import walavideo

// Generated geometry only. Never opens a project or media file.
let device = MTLCreateSystemDefaultDevice()!
let queue = device.makeCommandQueue()!
let context = CIContext(mtlDevice: device, options: [.workingColorSpace: EffectFrameRasterizer.workingColorSpace,
                                                    .workingFormat: CIFormat.RGBAh, .cacheIntermediates: false])
func source(width: Int, height: Int, shape: String, opacity: CGFloat) -> CIImage {
    let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                           space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    bitmap.setFillColor(CGColor(gray: 1, alpha: opacity))
    let w = CGFloat(width), h = CGFloat(height)
    if shape == "triangle" {
        bitmap.move(to: CGPoint(x: w * 0.32, y: h * 0.25))
        bitmap.addLine(to: CGPoint(x: w * 0.5, y: h * 0.72))
        bitmap.addLine(to: CGPoint(x: w * 0.7, y: h * 0.25))
        bitmap.closePath(); bitmap.fillPath()
    } else if shape == "circle" {
        bitmap.fillEllipse(in: CGRect(x: w / 2 - h * 0.16, y: h * 0.34, width: h * 0.32, height: h * 0.32))
    } else {
        bitmap.fill(CGRect(x: w * 0.35, y: h * 0.30, width: w * 0.30, height: h * 0.40))
    }
    return CIImage(cgImage: bitmap.makeImage()!)
}

@MainActor
func run() throws {
    print("device=\(device.name) unified=\(device.hasUnifiedMemory)")
    for (width, height, strokeWidth) in [(256, 256, 16.0), (1920, 1080, 2.0), (1920, 1080, 67.5)] {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
        descriptor.storageMode = .private; descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
        let destination = device.makeTexture(descriptor: descriptor)!
        for shape in ["square", "triangle", "circle"] {
            for join in StrokeLineJoin.allCases {
                for iteration in 0..<4 {
                    let input = source(width: width, height: height, shape: shape, opacity: 0.3 + CGFloat(iteration) * 0.025)
                    var frame = EffectFrame(currentImage: input, alphaMask: input, drawingBounds: input.extent, itemBounds: input.extent)
                    let command = queue.makeCommandBuffer()!
                    let start = ProcessInfo.processInfo.systemUptime
                    EffectFrameEvaluator(colorSpace: EffectFrameRasterizer.workingColorSpace)
                        .applyOutline(.init(color: .white, width: strokeWidth, lineJoin: join), to: &frame)
                    context.render(frame.currentImage, to: destination, commandBuffer: command, bounds: input.extent,
                                   colorSpace: EffectFrameRasterizer.workingColorSpace)
                    command.commit(); command.waitUntilCompleted()
                    if let error = command.error { throw error }
                    if iteration > 0 {
                        print("\(width)x\(height),width=\(strokeWidth),\(shape),\(join),\(iteration),wall=\((ProcessInfo.processInfo.systemUptime-start)*1000),gpu=\((command.gpuEndTime-command.gpuStartTime)*1000)")
                    }
                    if width == 256 && iteration == 0 {
                        let visible = frame.currentImage.composited(over: CIImage(color: .black).cropped(to: input.extent))
                        let image = context.createCGImage(visible, from: input.extent)!
                        let path = "/tmp/walavideo-outline-joins-2026-10-13/walavideo-actual-\(shape)-\(join).png"
                        let png = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil)!
                        CGImageDestinationAddImage(png, image, nil); precondition(CGImageDestinationFinalize(png))
                    }
                }
            }
        }
    }
}
try await run()
