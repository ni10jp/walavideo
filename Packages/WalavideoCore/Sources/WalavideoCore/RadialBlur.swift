import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

public enum RadialBlurCenterUnit: String, Codable, Sendable, CaseIterable, Hashable {
    case percentage, pixels
}

public struct RadialBlurSettings: Codable, Sendable, Equatable, Hashable {
    public var intensity: Double = 20
    public var origin = BlurOrigin()
    public var centerX: Double { get { origin.centerX } set { origin.centerX = newValue } }
    public var centerY: Double { get { origin.centerY } set { origin.centerY = newValue } }
    public var centerUnit: RadialBlurCenterUnit { get { origin.centerUnit } set { origin.centerUnit = newValue } }
    public var fixesDrawingBounds: Bool = false

    public init() {}

    public var sampling: BlurSampling {
        BlurSampling(radius: 0, flow: .radial, flowAmount: intensity, flowUnit: .percentage,
            angleDegrees: 0, distribution: .uniform, distance: 200, curve: .linear,
            origin: origin, directionMap: .none, fixesDrawingBounds: fixesDrawingBounds, extendsEdges: false)
    }

    public func apply(to image: CIImage, boundaryRect: CGRect, boundaryTransform: CGAffineTransform,
                      yAxisPointsDown: Bool) -> CIImage {
        withFilter(boundaryRect: boundaryRect, boundaryTransform: boundaryTransform,
                   yAxisPointsDown: yAxisPointsDown) { $0(image) }
    }

    public func withFilter<Result>(boundaryRect: CGRect, boundaryTransform: CGAffineTransform,
                                   yAxisPointsDown: Bool, _ use: ((CIImage) -> CIImage) -> Result) -> Result {
        let x = centerUnit == .percentage ? (centerX / 100 - 0.5) * boundaryRect.width : centerX
        let y = centerUnit == .percentage ? (centerY / 100 - 0.5) * boundaryRect.height : centerY
        let center = CGPoint(x: boundaryRect.midX + x, y: boundaryRect.midY + (yAxisPointsDown ? y : -y))
            .applying(boundaryTransform)
        let filter = CIFilter.zoomBlur()
        filter.setValue(intensity, forKey: kCIInputAmountKey)
        filter.center = center
        return use { image in
            filter.inputImage = image
            guard let output = filter.outputImage else {
                preconditionFailure("Configured zoom blur filter must produce an image.")
            }
            return output
        }
    }
}

public enum RadialBlurParameter: String, CaseIterable, Sendable {
    case intensity, centerX, centerY

    public var keyPath: WritableKeyPath<RadialBlurSettings, Double> {
        switch self {
        case .intensity: \.intensity
        case .centerX: \.centerX
        case .centerY: \.centerY
        }
    }

    public func animationKey(_ id: UUID) -> String {
        switch self {
        case .centerX: BlurOriginParameter.centerX.animationKey(id)
        case .centerY: BlurOriginParameter.centerY.animationKey(id)
        case .intensity: EffectAnimationKey.prefix(id) + "radialBlur." + rawValue
        }
    }
}

public extension Object {
    mutating func convertRadialBlurCenterUnit(_ destination: RadialBlurCenterUnit,
                                              effectID: UUID, boundarySize: CGSize) {
        convertBlurOriginUnit(destination, effectID: effectID, boundarySize: boundarySize)
    }
}
