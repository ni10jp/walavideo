import CoreImage
import Foundation
import WalavideoCore

/// Processes current drawings without reading their origin or another effect.
enum ChromaticAberrationKernel {
    private struct Mapping {
        let scale: CGFloat
        let x: CGFloat
        let y: CGFloat

        init(channel: ChromaticAberrationChannel, center: CGPoint) throws {
            guard channel.x.isFinite, channel.y.isFinite,
                  channel.scalePercent.isFinite, channel.scalePercent > 0 else {
                throw CocoaError(.coderInvalidValue)
            }
            scale = 100 / channel.scalePercent
            x = center.x * (1 - scale) - channel.x * scale
            y = center.y * (1 - scale) + channel.y * scale
            guard Float(scale).isFinite, Float(scale) > 0, Float(x).isFinite, Float(y).isFinite else {
                throw CocoaError(.coderInvalidValue)
            }
        }

        var vector: CIVector { CIVector(x: scale, y: x, z: y) }

        func sourceROI(_ rect: CGRect) -> CGRect {
            CGRect(x: rect.minX * scale + x, y: rect.minY * scale + y,
                   width: rect.width * scale, height: rect.height * scale)
        }
    }

    private static let kernel: Result<CIKernel, Error> = Result {
        guard let url = Bundle.main.url(forResource: "walavideoChromaticAberration", withExtension: "ci.metallib")
        else { throw CocoaError(.fileReadNoSuchFile) }
        return try CIKernel(functionName: "walavideoChromaticAberration", fromMetalLibraryData: Data(contentsOf: url))
    }

    static func apply(_ settings: ChromaticAberrationSettings, to frame: inout EffectFrame) throws {
        guard settings.centerX.isFinite, settings.centerY.isFinite else { throw CocoaError(.coderInvalidValue) }
        let identity = ChromaticAberrationChannel()
        if settings.red == identity && settings.green == identity && settings.blue == identity { return }
        guard frame.drawings.contains(where: { !$0.image.extent.isEmpty }) else { return }
        let boundary = frame.geometry.objectBoundary
        let normalized: CGPoint
        switch settings.centerUnit {
        case .percentage:
            normalized = CGPoint(x: settings.centerX / 100, y: 1 - settings.centerY / 100)
        case .pixels:
            let width = hypot(boundary.points[1].x - boundary.points[0].x, boundary.points[1].y - boundary.points[0].y)
            let height = hypot(boundary.points[3].x - boundary.points[0].x, boundary.points[3].y - boundary.points[0].y)
            guard width > 0, height > 0 else { throw CocoaError(.coderInvalidValue) }
            normalized = CGPoint(x: 0.5 + settings.centerX / width, y: 0.5 - settings.centerY / height)
        }
        let center = boundary.point(at: normalized)
        let red = try Mapping(channel: settings.red, center: center)
        let green = try Mapping(channel: settings.green, center: center)
        let blue = try Mapping(channel: settings.blue, center: center)
        let kernel = try kernel.get()
        for index in frame.drawings.indices where !frame.drawings[index].image.extent.isEmpty {
            let image = frame.drawings[index].image.samplingLinear()
            guard let output = kernel.apply(extent: frame.extent, roiCallback: { _, rect in
                rect.union(red.sourceROI(rect)).union(green.sourceROI(rect)).union(blue.sourceROI(rect))
                    .insetBy(dx: -1, dy: -1)
            }, arguments: [image, red.vector, green.vector, blue.vector]) else {
                throw CocoaError(.coderInvalidValue)
            }
            frame.drawings[index].image = output
            frame.drawings[index].scalableImage = nil
        }
    }
}
