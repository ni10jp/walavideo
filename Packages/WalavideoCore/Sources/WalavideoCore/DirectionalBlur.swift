import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

public struct DirectionalBlurSettings: Codable, Sendable, Equatable, Hashable {
    public var directionMap: EffectImageSource = .none

    public var intensity: Double
    public var angleDegrees: Double
    public var fixesDrawingBounds: Bool

    public init(intensity: Double = 20, angleDegrees: Double = 50, fixesDrawingBounds: Bool = false) {
        self.intensity = intensity
        self.angleDegrees = angleDegrees
        self.fixesDrawingBounds = fixesDrawingBounds
    }

    public func apply(to image: CIImage, yAxisPointsDown: Bool) -> CIImage {
        withFilter(yAxisPointsDown: yAxisPointsDown) { $0(image) }
    }

    public func withFilter<Result>(yAxisPointsDown: Bool, _ use: ((CIImage) -> CIImage) -> Result) -> Result {
        let filter = CIFilter.motionBlur()
        filter.setValue(intensity, forKey: kCIInputRadiusKey)
        filter.setValue((yAxisPointsDown ? angleDegrees : -angleDegrees) * .pi / 180,
                        forKey: kCIInputAngleKey)
        return use { image in
            filter.inputImage = image
            guard let output = filter.outputImage else {
                preconditionFailure("Configured motion blur filter must produce an image.")
            }
            return output
        }
    }
}

public enum DirectionalBlurParameter: String, CaseIterable, Sendable {
    case intensity, angleDegrees

    public var keyPath: WritableKeyPath<DirectionalBlurSettings, Double> {
        switch self {
        case .intensity: \.intensity
        case .angleDegrees: \.angleDegrees
        }
    }

    public func animationKey(_ id: UUID) -> String {
        EffectAnimationKey.prefix(id) + "directionalBlur." + rawValue
    }
}
