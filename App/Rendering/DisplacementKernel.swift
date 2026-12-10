import CoreImage
import Foundation
import WalavideoCore

/// Applies a resolved pattern to the current images and surface.
enum DisplacementKernel {
    enum Mapping {
        case translation(CGVector)
        case scale(coefficients: CGVector, center: CGPoint)
        case rotation(radians: Double, center: CGPoint)

        var isIdentity: Bool {
            switch self {
            case let .translation(amount), let .scale(amount, _):
                amount.dx == 0 && amount.dy == 0
            case let .rotation(radians, _):
                radians == 0
            }
        }

        /// Bound all possible map values, not just the destination corners at
        /// one angle. Include neighbouring pixels needed for interpolation.
        func sourceROI(for rect: CGRect) -> CGRect {
            switch self {
            case let .translation(amount):
                return rect.insetBy(dx: -abs(amount.dx) - 1, dy: -abs(amount.dy) - 1)
            case let .scale(coefficients, center):
                func limits(_ lower: CGFloat, _ upper: CGFloat, _ coefficient: CGFloat) -> (min: CGFloat, max: CGFloat) {
                    let a = lower * (1 - coefficient)
                    let b = lower * (1 + coefficient)
                    let c = upper * (1 - coefficient)
                    let d = upper * (1 + coefficient)
                    return (min(a, b, c, d), max(a, b, c, d))
                }
                let x = limits(rect.minX - center.x, rect.maxX - center.x, coefficients.dx)
                let y = limits(rect.minY - center.y, rect.maxY - center.y, coefficients.dy)
                return CGRect(x: center.x + x.min, y: center.y + y.min,
                              width: x.max - x.min, height: y.max - y.min)
                    .insetBy(dx: -1, dy: -1)
            case let .rotation(_, center):
                let dx = max(abs(rect.minX - center.x), abs(rect.maxX - center.x))
                let dy = max(abs(rect.minY - center.y), abs(rect.maxY - center.y))
                let radius = hypot(dx, dy) + 1
                return CGRect(x: center.x - radius, y: center.y - radius,
                              width: radius * 2, height: radius * 2)
            }
        }
    }

    private struct Kernels: Sendable {
        let translation: CIKernel
        let scale: CIKernel
        let rotation: CIKernel
    }

    // Built-in artifact failures remain errors, rather than a crash or a
    // substitute drawing. Runtime shader compilation is not used.
    private static let kernels: Result<Kernels, Error> = Result {
        guard let url = Bundle.main.url(forResource: "walavideoDisplacement", withExtension: "ci.metallib")
        else { throw CocoaError(.fileReadNoSuchFile) }
        let data = try Data(contentsOf: url)
        return try Kernels(
            translation: CIKernel(functionName: "walavideoDisplacementTranslation", fromMetalLibraryData: data),
            scale: CIKernel(functionName: "walavideoDisplacementScale", fromMetalLibraryData: data),
            rotation: CIKernel(functionName: "walavideoDisplacementRotation", fromMetalLibraryData: data)
        )
    }

    static func apply(_ settings: DisplacementMapSettings, to frame: inout EffectFrame,
                      source: CIImage) throws {
        guard !settings.isIdentity, !frame.objectBounds.isEmpty else { return }
        var map = try NumericalMapImage.prepare(source)
        let blur = DisplacementMapSettings.constrainedBlurRadius(settings.blurRadius).rounded()
        if blur > 0 {
            let padded = map.extent.insetBy(dx: -blur, dy: -blur)
            map = map.composited(over: CIImage(color: .clear).cropped(to: padded))
            // Two odd-width uniform filters match the observed triangular profile.
            for radius in [floor(blur / 2), ceil(blur / 2)] where radius > 0 {
                map = map.applyingFilter("CIBoxBlur", parameters: [kCIInputRadiusKey: radius])
            }
            map = map.cropped(to: padded)
        }
        let bounds = frame.objectBounds
        guard let transform = settings.placement.transform(source: map.extent, bounds: bounds) else { return }
        let center = CGPoint(x: bounds.midX + settings.x, y: bounds.midY - settings.y)
        map = map.transformed(by: transform)
        switch settings.method {
        case .translation:
            try apply(.translation(CGVector(dx: settings.displacementX, dy: -settings.displacementY)), to: &frame, map: map)
            if settings.displacementZ != 0 {
                try SpatialSurface.displaceDepth(by: settings.displacementZ, map: map, frame: &frame)
            }
        case .scale:
            let aspect = min(max(settings.scaleAspect, -100), 100)
            func coefficient(_ value: Double) -> Double {
                value >= 0 ? value / (100 + value) : value / 100
            }
            let coefficients = CGVector(
                dx: coefficient(settings.scaleAmount * (1 - max(aspect, 0) / 100)),
                dy: coefficient(settings.scaleAmount * (1 + min(aspect, 0) / 100)))
            try apply(.scale(coefficients: coefficients, center: center), to: &frame, map: map)
        case .rotation:
            try apply(.rotation(radians: settings.rotationAmount * .pi / 50, center: center), to: &frame, map: map)
        }
    }

    /// Preserve drawing order, blend modes, boundaries and mask identities.
    /// The caller supplies one prepared numerical map for the entire frame.
    static func apply(_ mapping: Mapping, to frame: inout EffectFrame, map: CIImage) throws {
        guard !mapping.isIdentity else { return }
        let kernels = try kernels.get()
        let kernel: CIKernel
        let parameters: [Any]
        switch mapping {
        case let .translation(amount):
            kernel = kernels.translation
            parameters = [CIVector(x: amount.dx, y: amount.dy)]
        case let .scale(coefficients, center):
            kernel = kernels.scale
            parameters = [CIVector(x: coefficients.dx, y: coefficients.dy), CIVector(cgPoint: center)]
        case let .rotation(radians, center):
            kernel = kernels.rotation
            parameters = [radians, CIVector(cgPoint: center)]
        }
        for index in frame.drawings.indices {
            try frame.drawings[index].mapImages { image in
                guard let output = kernel.apply(extent: image.extent, roiCallback: { input, rect in
                    input == 0 ? mapping.sourceROI(for: rect) : rect.insetBy(dx: -1, dy: -1)
                }, arguments: [image, map] + parameters)
                else { throw CocoaError(.coderInvalidValue) }
                return output
            }
        }
    }
}
