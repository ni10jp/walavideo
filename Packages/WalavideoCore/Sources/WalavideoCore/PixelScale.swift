import CoreGraphics
import Foundation

public struct PixelScaleSettings: Codable, Sendable, Equatable, Hashable {
    public var width: Double = 1024
    public var height: Double = 1024
    public var fit: PixelScaleFit = .fill
    public var anchor: CGPoint = CGPoint(x: 0.5, y: 0.5)
    public var clipsOverflow: Bool = true

    public init() {}
}

public enum PixelScaleParameter: String, CaseIterable, Sendable {
    case width, height

    public var keyPath: WritableKeyPath<PixelScaleSettings, Double> {
        switch self {
        case .width: \.width
        case .height: \.height
        }
    }

    public func animationKey(_ id: UUID) -> String {
        EffectAnimationKey.prefix(id) + "pixelScale." + rawValue
    }
}

public enum PixelScaleFit: String, Codable, Sendable, CaseIterable, Hashable {
    case fill, fit, width, height, stretch

    /// Scale factors for the incoming size and the requested size in pixels.
    public func scale(source: CGSize, target: CGSize) -> CGSize? {
        guard source.width.isFinite, source.height.isFinite,
              target.width.isFinite, target.height.isFinite,
              source.width > 0, source.height > 0,
              target.width > 0, target.height > 0 else { return nil }
        let x = target.width / source.width
        let y = target.height / source.height
        guard x.isFinite, y.isFinite else { return nil }
        switch self {
        case .fill: return CGSize(width: max(x, y), height: max(x, y))
        case .fit: return CGSize(width: min(x, y), height: min(x, y))
        case .width: return CGSize(width: x, height: x)
        case .height: return CGSize(width: y, height: y)
        case .stretch: return CGSize(width: x, height: y)
        }
    }
}
