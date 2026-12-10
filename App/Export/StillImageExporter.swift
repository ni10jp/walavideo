import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers
import WalavideoCore

enum StillImageFormat: String, CaseIterable, Identifiable {
    case png, jpeg, heif, webp, gif
    var id: Self { self }

    var displayName: String {
        switch self {
        case .png: "PNG"
        case .jpeg: "JPEG"
        case .heif: "HEIF"
        case .webp: "WebP"
        case .gif: "GIF"
        }
    }

    var contentType: UTType {
        switch self {
        case .png: .png
        case .jpeg: .jpeg
        case .heif: .heic
        case .webp: .webP
        case .gif: .gif
        }
    }

    var pathExtension: String { self == .heif ? "heic" : rawValue }
}

enum StillImageExporter {
    /// One composed frame with AI exclusions, watermarks, and HDR HLG (PNG/HEIF) or the chosen SDR gamut.
    static func write(project sourceProject: Project, frame: Int, media: ProjectFrameRenderer.MediaResolver,
                      format: StillImageFormat, to url: URL, replacesExisting: Bool = true,
                      includesVideo: @escaping @Sendable (Object) -> Bool = { _ in true }) async throws {
        let data = try await encoded(project: sourceProject, frame: frame, media: media,
                                     format: format, includesVideo: includesVideo)
        try Task.checkCancellation()
        if replacesExisting {
            try data.write(to: url, options: .atomic)
        } else {
            let directory = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                        appropriateFor: url, create: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let temporaryURL = directory.appendingPathComponent(url.lastPathComponent)
            try data.write(to: temporaryURL)
            try Task.checkCancellation()
            try FileManager.default.moveItem(at: temporaryURL, to: url)
        }
    }

    private static func encoded(project sourceProject: Project, frame: Int, media: ProjectFrameRenderer.MediaResolver,
                                format: StillImageFormat,
                                includesVideo: @escaping @Sendable (Object) -> Bool) async throws -> Data {
        let project = try AppObjectPlacementResolver.resolvingSpaceDimensions(in: sourceProject,
            spaceID: sourceProject.rootSpaceID, frame: frame, mediaPixelSize: media.pixelSizeForMedia)
        let compositionCache = TimelineCompositionCache()
        let renderer = ProjectFrameRenderer(compositionCache: compositionCache)
        let watermark = project.aiWatermarkEvaluator(compositionOrder: compositionCache.compositionOrder,
            durationFrame: compositionCache.durationFrame)
        let placement = watermark(frame, includesVideo)
        let isHDR = project.settings.dynamicRange == .hdrHLG
        let sdrColorSpace = project.exportSettings.colorGamut.cgColorSpace
            ?? EffectFrameRasterizer.colorSpace(for: .sdr)
        if format == .webp {
            return try await renderer.webPData(project: project, frame: frame, media: media,
                colorSpace: sdrColorSpace, shouldInclude: includesVideo, watermarkPlacement: placement)
        }
        var image = try await renderer.compositionImage(project: project, frame: frame, media: media,
            shouldInclude: includesVideo, watermarkPlacement: placement)
        let bounds = CGRect(origin: .zero, size: project.rootSpace.pixelSize)
        image = image.cropped(to: bounds)
        if format == .jpeg { image = image.composited(over: CIImage(color: .black).cropped(to: bounds)).cropped(to: bounds) }
        let context = EffectFrameRasterizer.context(for: project.settings.dynamicRange)
        if isHDR, format == .png || format == .heif,
           let hdrColorSpace = CGColorSpace(name: CGColorSpace.itur_2100_HLG) {
            if format == .png {
                guard let png = context.pngRepresentation(of: image, format: .RGBA16, colorSpace: hdrColorSpace) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                return png
            }
            return try context.heif10Representation(of: image, colorSpace: hdrColorSpace)
        }
        guard let cgImage = context.createCGImage(image, from: bounds, format: .RGBA8, colorSpace: sdrColorSpace) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data, format.contentType.identifier as CFString, 1, nil) else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        return data as Data
    }
}
