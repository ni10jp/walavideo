import CoreGraphics
import CoreImage
import Foundation
import WalavideoCore

/// Resolved visual input only: material rendering never inspects an object, layer or effect list.
/// The SDR blend coefficients are calibrated against the Windows DWM captures from 2026-11-09.
enum FluentMaterial {
    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let linearP3 = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!

    static func render(_ source: CIImage, isAcrylic: Bool, settings: FluentMaterialSettings) -> CIImage {
        if isAcrylic { return acrylic(source, appearance: settings.appearance) }
        return mica(source, appearance: settings.appearance, emphasizesTint: settings.emphasizesTint)
    }

    static func mica(_ source: CIImage, appearance: FluentMaterialAppearance, emphasizesTint: Bool) -> CIImage {
        let dark = appearance == .dark
        let tint = emphasizesTint ? (dark ? 10.0 : 218.0) : (dark ? 32.0 : 243.0)
        let tintOpacity = dark ? (emphasizesTint ? 0.0 : 0.8) : 0.5
        // The common Gaussian fit to all four Windows Mica colour-edge captures is approximately 118 px.
        return surface(source, tint: tint / 255, luminosityOpacity: 1, tintOpacity: tintOpacity, sigma: 118)
    }

    static func acrylic(_ source: CIImage, appearance: FluentMaterialAppearance) -> CIImage {
        surface(source, tint: (appearance == .dark ? 84.0 : 211.0) / 255,
                luminosityOpacity: 0.64, tintOpacity: 0, sigma: 30)
    }

    private static func surface(_ source: CIImage, tint: Double, luminosityOpacity: Double,
                                tintOpacity: Double, sigma: Double) -> CIImage {
        let bounds = source.extent
        // Windows' material graph blends encoded sRGB, independently of the video's working space.
        guard let encoded = source.matchedFromWorkingSpace(to: sRGB) else {
            preconditionFailure("sRGB is an RGB color space.")
        }
        let opaque = encoded.composited(over: color(tint, alpha: 1)).cropped(to: bounds)
        let blurred = opaque.clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: bounds)
        let luminous = color(tint, alpha: luminosityOpacity).applyingFilter("CILuminosityBlendMode", parameters: [
            kCIInputBackgroundImageKey: blurred,
        ])
        let tinted = color(tint, alpha: tintOpacity).applyingFilter("CIColorBlendMode", parameters: [
            kCIInputBackgroundImageKey: luminous,
        ]).cropped(to: bounds)
        guard let result = tinted.matchedToWorkingSpace(from: sRGB) else {
            preconditionFailure("sRGB is an RGB color space.")
        }
        return result
    }

    /// The constants in the encoded intermediate graph are numbers in the context's working space;
    /// the final explicit color match interprets those numbers as sRGB.
    private static func color(_ value: Double, alpha: Double) -> CIImage {
        guard let color = CIColor(red: value, green: value, blue: value, alpha: alpha, colorSpace: linearP3) else {
            preconditionFailure("Linear Display P3 is an RGB color space.")
        }
        return CIImage(color: color)
    }
}
