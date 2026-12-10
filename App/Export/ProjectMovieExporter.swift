import AVFoundation
import CoreImage
import CoreVideo
import Foundation
import VideoToolbox
import WalavideoCore

/// 共有フレーム描画器 → Writer Receiver の一方向パイプライン。
/// 旧 Video Composition／Reader callback／Writer callback API は使わない。
final class ProjectMovieExporter: @unchecked Sendable {
    struct Progress: Sendable {
        enum Stage: Equatable, Sendable {
            case preparingMedia, preparingAudio, compositing, finalizing, saving, completed
        }
        struct Audio: Sendable {
            var completedSeconds: Double = 0
            var totalSeconds: Double
            var isFinished = false
        }
        var stage: Stage
        var completedFrames = 0
        var totalFrames: Int
        var audio: Audio?
        var framesPerSecond: Double?
        let settings: VideoSettings
        let width: Int
        let height: Int
        let startedAt: Date

        init(project: Project, stage: Stage, startedAt: Date = .now, frameCount: Int? = nil) {
            self.stage = stage
            totalFrames = frameCount ?? max(1, project.timeline.durationFrame)
            settings = project.settings
            width = project.rootSpace.width
            height = project.rootSpace.height
            self.startedAt = startedAt
        }

        var isVideoActive: Bool { stage == .compositing && completedFrames < totalFrames }
        var isAudioActive: Bool { stage == .compositing && audio?.isFinished == false }
        var fractionCompleted: Double? {
            switch stage {
            case .compositing: Double(completedFrames) / Double(totalFrames)
            case .completed: 1
            default: nil
            }
        }
    }

    private let cancelBox = CancelBox()

    func cancel() { cancelBox.value = true }

    /// Create a temporary video of the composed frames for AVPlayerView's native trimming UI.
    static func writeSelectionPreview(project sourceProject: Project, media: ProjectFrameRenderer.MediaResolver,
                                      to url: URL) async throws {
        let project = try AppObjectPlacementResolver.resolvingSpaceDimensions(in: sourceProject,
            spaceID: sourceProject.rootSpaceID, frame: 0, mediaPixelSize: media.pixelSizeForMedia)
        // A small proxy is enough to choose positions and keeps long projects quick to prepare.
        let scale = min(1, 960 / CGFloat(project.rootSpace.width))
        let width = max(2, Int(CGFloat(project.rootSpace.width) * scale / 2) * 2)
        let height = max(2, Int(CGFloat(project.rootSpace.height) * scale / 2) * 2)
        let fps = max(1, project.settings.frameRate)
        let count = max(1, project.timeline.durationFrame)
        let isHDR = project.settings.dynamicRange == .hdrHLG
        let pixelFormat = isHDR ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_32BGRA
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video,
            outputSettings: videoOutputSettings(width: width, height: height, fps: fps, isHDR: isHDR,
                settings: ExportSettings().normalized(dynamicRange: project.settings.dynamicRange)))
        var attributes = CVPixelBufferCreationAttributes(pixelFormatType: CVPixelFormatType(rawValue: pixelFormat),
            size: CVImageSize(width: width, height: height),
            compatibility: isHDR ? [.metalTexture] : [.cgImage, .cgBitmapContext, .metalTexture])
        attributes.backing = .ioSurface
        let receiver = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: attributes)
        do {
            try writer.start()
            writer.startSession(atSourceTime: .zero)
            guard let pool = receiver.pixelBufferPool else { throw CocoaError(.fileWriteUnknown) }
            let renderer = ProjectFrameRenderer(cachesExportReferences: true)
            let contexts = (0..<EffectFrameRasterizer.concurrentVideoDraws).map { _ in
                EffectFrameRasterizer.makeVideoContext(name: "walavideo selection preview")
            }
            try await renderFrames(count: count, project: project, pool: pool, contexts: contexts,
                preservesAlpha: false, scale: scale, composition: { frame in
                    try await renderer.compositionImage(project: project, frame: frame, media: media)
                }, append: { readOnly, frame in
                    let time = CMTime(seconds: Double(frame) / fps, preferredTimescale: 60_000)
                    while try !receiver.appendImmediately(readOnly, with: time) {
                        try await Task.sleep(for: .milliseconds(1))
                    }
                })
            receiver.finish()
            writer.endSession(atSourceTime: CMTime(seconds: Double(count) / fps, preferredTimescale: 60_000))
            await writer.finishWriting()
            guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        } catch {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    func export(
        project sourceProject: Project,
        media: ProjectFrameRenderer.MediaResolver,
        mediaURLForAudio: @escaping @Sendable (MediaRef) async throws -> URL?,
        destinationURL: URL,
        replacesExisting: Bool = false,
        frames: Range<Int>? = nil,
        startedAt: Date = .now,
        includesVideo: @escaping @Sendable (Object) -> Bool = { _ in true },
        includesAudio: @escaping @Sendable (Object) -> Bool = { _ in true },
        storeSeparations: @MainActor @Sendable ([WalavideoAPI.CompletedAudioSeparation]) -> Void = { _ in },
        progress: @escaping @MainActor @Sendable (Progress) async -> Void
    ) async throws {
        let project = try AppObjectPlacementResolver.resolvingSpaceDimensions(in: sourceProject,
            spaceID: sourceProject.rootSpaceID, frame: frames?.lowerBound ?? 0, mediaPixelSize: media.pixelSizeForMedia)
        cancelBox.value = false
        let width = project.rootSpace.width
        let height = project.rootSpace.height
        let fps = max(1, project.settings.frameRate)
        let range = frames ?? 0..<max(1, project.timeline.durationFrame)
        let frameCount = range.count
        let isHDR = project.settings.dynamicRange == .hdrHLG
        let output = project.exportSettings.normalized(dynamicRange: project.settings.dynamicRange)
        let pixelFormat = isHDR
            ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            : kCVPixelFormatType_32BGRA

        let reporter = await WalavideoExportProgressReporter(
            status: Progress(project: project, stage: .preparingAudio, startedAt: startedAt, frameCount: frameCount),
            notify: progress
        )
        await reporter.setStage(.preparingAudio)
        try Task.checkCancellation()
        if cancelBox.value { throw CancellationError() }
        let audio = try await ExportCompositionBuilder.projectAudio(
            project: project,
            output: project.audioOutput,
            mediaURL: { reference in
                guard let url = try await mediaURLForAudio(reference) else {
                    throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: reference.displayName])
                }
                return url
            },
            shouldInclude: includesAudio,
            mediaPixelSize: media.pixelSizeForMedia
        )
        try Task.checkCancellation()
        if cancelBox.value { throw CancellationError() }
        if let audio, !audio.separations.isEmpty { await storeSeparations(audio.separations) }
        let temporaryDirectory = try FileManager.default.url(
            for: .itemReplacementDirectory, in: .userDomainMask,
            appropriateFor: destinationURL, create: true
        )
        let tempURL = temporaryDirectory.appendingPathComponent("export.\(output.fileFormat.pathExtension)")
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

        let writer = try AVAssetWriter(outputURL: tempURL, fileType: output.fileFormat == .mov ? .mov : .mp4)
        writer.shouldOptimizeForNetworkUse = true
        let videoInput = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: Self.videoOutputSettings(
                width: width,
                height: height,
                fps: fps,
                isHDR: isHDR,
                settings: output
            )
        )
        var attributes = CVPixelBufferCreationAttributes(
            pixelFormatType: CVPixelFormatType(rawValue: pixelFormat),
            size: CVImageSize(width: width, height: height),
            compatibility: isHDR ? [.metalTexture] : [.cgImage, .cgBitmapContext, .metalTexture]
        )
        attributes.backing = .ioSurface
        let videoReceiver = writer.inputPixelBufferReceiver(
            for: videoInput,
            pixelBufferAttributes: attributes
        )

        // 48 kHz frames of the exported range; audio ending before the range leaves the file silent.
        let firstAudioFrame = Int64((Double(range.lowerBound) * 48_000 / fps).rounded())
        let audioPipeline = try audio.flatMap { audio -> AudioWriterPipeline? in
            let frames = min(audio.frameCount, Int64((Double(range.upperBound) * 48_000 / fps).rounded()))
                - firstAudioFrame
            guard frames > 0 else { return nil }
            let plan = try audio.plan(at: firstAudioFrame)
            var settings: [String: Any] = [AVSampleRateKey: output.audioSampleRate,
                                           AVNumberOfChannelsKey: plan.format.channelCount]
            if project.audioOutput == .ambisonics {
                settings[AVSampleRateKey] = 48_000
                settings[AVFormatIDKey] = kAudioFormatAPAC
                settings[AVChannelLayoutKey] = plan.format.settings[AVChannelLayoutKey]
            } else {
                switch output.audioCodec {
                case .aac:
                    settings[AVFormatIDKey] = kAudioFormatMPEG4AAC
                    settings[AVEncoderBitRateKey] = output.audioBitRateKbps * 1000
                    settings[AVEncoderAudioQualityKey] = AVAudioQuality.max.rawValue
                case .alac:
                    settings[AVFormatIDKey] = kAudioFormatAppleLossless
                    settings[AVEncoderBitDepthHintKey] = 24
                case .pcm:
                    settings[AVFormatIDKey] = kAudioFormatLinearPCM
                    settings[AVLinearPCMBitDepthKey] = 24
                    settings[AVLinearPCMIsFloatKey] = false
                    settings[AVLinearPCMIsBigEndianKey] = false
                    settings[AVLinearPCMIsNonInterleaved] = false
                }
            }
            return try AudioWriterPipeline.make(writer: writer, plan: plan, frameCount: frames,
                startFrame: firstAudioFrame, outputSettings: settings, processingErrors: audio.processingErrors)
        }

        try writer.start()
        writer.startSession(atSourceTime: .zero)
        guard let pool = videoReceiver.pixelBufferPool else {
            writer.cancelWriting()
            throw CocoaError(.fileWriteUnknown)
        }
        let video = VideoWriterInput(receiver: videoReceiver, pool: pool)
        await reporter.startProcessing(audioSeconds: audioPipeline?.durationSeconds)
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                if let audioPipeline {
                    group.addTask {
                        try await audioPipeline.appendAll { seconds, finished in
                            await reporter.updateAudio(seconds: seconds, finished: finished)
                        }
                    }
                }
                group.addTask { [cancelBox] in
                    var lastProgressUpdate = ContinuousClock.now
                    var rateStart = lastProgressUpdate
                    var rateStartFrame = 0
                    var framesPerSecond: Double?

                    let compositionCache = TimelineCompositionCache()
                    let renderer = ProjectFrameRenderer(cachesExportReferences: true, compositionCache: compositionCache)
                    let contexts = (0..<EffectFrameRasterizer.concurrentVideoDraws).map { _ in
                        EffectFrameRasterizer.makeVideoContext(name: "walavideo movie export")
                    }
                    let watermark = project.aiWatermarkEvaluator(compositionOrder: compositionCache.compositionOrder,
                        durationFrame: compositionCache.durationFrame)
                    let outputColorSpace = isHDR ? nil : output.colorGamut.cgColorSpace
                    try await Self.renderFrames(count: frameCount, project: project, pool: video.pool,
                        contexts: contexts, preservesAlpha: output.preservesAlpha, colorSpace: outputColorSpace,
                        composition: { offset in
                            if cancelBox.value { throw CancellationError() }
                            let frame = range.lowerBound + offset
                            return try await renderer.compositionImage(project: project, frame: frame, media: media,
                                shouldInclude: includesVideo, watermarkPlacement: watermark(frame, includesVideo))
                        }, append: { readOnly, offset in
                            if cancelBox.value { throw CancellationError() }
                            let time = CMTime(seconds: Double(offset) / fps, preferredTimescale: 60_000)
                            // The async append can stay suspended after its input becomes ready again,
                            // so retry the immediate append until the input accepts the frame.
                            while try !video.receiver.appendImmediately(readOnly, with: time) {
                                if cancelBox.value { throw CancellationError() }
                                try await Task.sleep(for: .milliseconds(1))
                            }
                            let complete = offset + 1
                            let now = ContinuousClock.now
                            let rateDuration = rateStart.duration(to: now)
                            if rateDuration >= .seconds(1) || complete == frameCount {
                                let parts = rateDuration.components
                                let seconds = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
                                if seconds > 0 { framesPerSecond = Double(complete - rateStartFrame) / seconds }
                                rateStart = now
                                rateStartFrame = complete
                            }
                            if complete == frameCount || lastProgressUpdate.duration(to: now) >= .milliseconds(100) {
                                await reporter.updateVideo(frames: complete, framesPerSecond: framesPerSecond)
                                lastProgressUpdate = now
                            }
                        })
                    video.receiver.finish()
                }
                // An input failure must end the sibling task: the writer can otherwise
                // keep it waiting for samples from an input that will never finish.
                while try await group.next() != nil {}
            }
        } catch {
            writer.cancelWriting()
            throw error
        }

        writer.endSession(atSourceTime: CMTime(
            seconds: Double(frameCount) / fps,
            preferredTimescale: 60_000
        ))
        await reporter.setStage(.finalizing)
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw writer.error ?? CocoaError(.fileWriteUnknown)
        }
        try Task.checkCancellation()
        if cancelBox.value { throw CancellationError() }

        await reporter.setStage(.saving)
        try Task.checkCancellation()
        if cancelBox.value { throw CancellationError() }
        if replacesExisting {
            _ = try FileManager.default.replaceItemAt(destinationURL, withItemAt: tempURL)
        } else {
            try FileManager.default.moveItem(at: tempURL, to: destinationURL)
        }
        await reporter.setStage(.completed)
    }

    /// Only the video task appends to the receiver. Its Sendable pool supplies each draw a separate buffer.
    private struct VideoWriterInput: @unchecked Sendable {
        let receiver: AVAssetWriterInput.PixelBufferReceiver
        let pool: CVMutablePixelBuffer.Pool
    }

    private static func renderFrames(count frameCount: Int, project: Project, pool: CVMutablePixelBuffer.Pool,
        contexts: [CIContext], preservesAlpha: Bool, colorSpace: CGColorSpace? = nil, scale: CGFloat = 1,
        composition: (Int) async throws -> CIImage, append: (CVReadOnlyPixelBuffer, Int) async throws -> Void
    ) async throws {
        func composed(_ offset: Int) async throws -> CIImage {
            try Task.checkCancellation()
            let image = try await composition(offset)
            guard image.extent.size == project.rootSpace.pixelSize else { throw CocoaError(.fileWriteUnknown) }
            return image
        }
        @Sendable func draw(_ image: CIImage, context: CIContext) throws -> CVReadOnlyPixelBuffer {
            try Task.checkCancellation()
            let mutable = try pool.makeMutablePixelBuffer()
            let output = preservesAlpha ? image : image.composited(over: CIImage(color: .black).cropped(to: image.extent))
            mutable.withUnsafeBuffer { buffer in
                ProjectFrameRenderer.renderCompositionImage(output, project: project, into: buffer,
                    colorSpace: colorSpace, scale: scale, context: context)
                if project.settings.dynamicRange == .hdrHLG {
                    CVBufferSetAttachments(buffer, [
                        kCVImageBufferColorPrimariesKey: kCVImageBufferColorPrimaries_ITU_R_2020,
                        kCVImageBufferTransferFunctionKey: kCVImageBufferTransferFunction_ITU_R_2100_HLG,
                        kCVImageBufferYCbCrMatrixKey: kCVImageBufferYCbCrMatrix_ITU_R_2020,
                    ] as CFDictionary, .shouldPropagate)
                }
            }
            return CVReadOnlyPixelBuffer(mutable)
        }

        // Keep the decoder and effect caches ordered: frames are composed one after another. Their immutable
        // graphs are drawn concurrently, one per context, and appended in order. The window holds at most one
        // frame per context, so the draw started that many draws earlier has been appended and its context is free.
        var window: [(image: CIImage, buffer: Task<CVReadOnlyPixelBuffer, Error>)] = []
        var previous: (image: CIImage, buffer: Task<CVReadOnlyPixelBuffer, Error>)?
        var appended = 0
        var draws = 0
        do {
            for offset in 0..<frameCount {
                let image = try await composed(offset)
                if window.count == contexts.count {
                    try await append(window.removeFirst().buffer.value, appended)
                    appended += 1
                }
                // An unchanged screen returns the same graph; its pixels are drawn once.
                let entry: (image: CIImage, buffer: Task<CVReadOnlyPixelBuffer, Error>)
                if let previous, previous.image === image {
                    entry = previous
                } else {
                    let context = contexts[draws % contexts.count]
                    draws += 1
                    entry = (image, Task { try draw(image, context: context) })
                }
                window.append(entry)
                previous = entry
            }
            while !window.isEmpty {
                try await append(window.removeFirst().buffer.value, appended)
                appended += 1
            }
        } catch {
            for entry in window { entry.buffer.cancel() }
            throw error
        }
    }

    static func videoOutputSettings(
        width: Int,
        height: Int,
        fps: Double,
        isHDR: Bool,
        settings: ExportSettings
    ) -> [String: Any] {
        var compression: [String: Any] = [AVVideoExpectedSourceFrameRateKey: fps]
        if settings.videoCodec.hasBitRate {
            // Automatic keeps the 30 fps budget per frame when exporting faster video.
            compression[AVVideoAverageBitRateKey] = settings.videoBitRateMbps.map { $0 * 1_000_000 }
                ?? Double(max(8_000_000, width * height * (isHDR ? 8 : 5))) * max(1, fps / 30)
            compression[AVVideoProfileLevelKey] = switch (settings.videoCodec, isHDR) {
            case (.h264, _): AVVideoProfileLevelH264HighAutoLevel
            case (_, true): kVTProfileLevel_HEVC_Main10_AutoLevel as String
            default: kVTProfileLevel_HEVC_Main_AutoLevel as String
            }
        }
        let color: [String: Any]
        if isHDR {
            color = [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_2100_HLG,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020,
            ]
        } else {
            switch settings.colorGamut {
            case .rec709:
                color = [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                         AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                         AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]
            case .displayP3:
                color = [AVVideoColorPrimariesKey: AVVideoColorPrimaries_P3_D65,
                         AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                         AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]
            case .rec2020:
                color = [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                         AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                         AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020]
            }
        }
        let codec: AVVideoCodecType = switch settings.videoCodec {
        case .h264: .h264
        case .hevc: settings.preservesAlpha ? .hevcWithAlpha : .hevc
        case .proRes422: .proRes422
        case .proRes4444: .proRes4444
        }
        var result: [String: Any] = [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: color,
        ]
        result[AVVideoCompressionPropertiesKey] = compression
        return result
    }
}

/// 二つの実処理からの実績を一つのスナップショットへ反映する。
@MainActor
private final class WalavideoExportProgressReporter {
    private var status: ProjectMovieExporter.Progress
    private let notify: @MainActor @Sendable (ProjectMovieExporter.Progress) async -> Void
    private var lastNotification = ContinuousClock.now

    init(status: ProjectMovieExporter.Progress,
         notify: @escaping @MainActor @Sendable (ProjectMovieExporter.Progress) async -> Void) {
        self.status = status
        self.notify = notify
    }

    func setStage(_ stage: ProjectMovieExporter.Progress.Stage) async {
        status.stage = stage
        await publish(force: true)
    }

    func startProcessing(audioSeconds: Double?) async {
        status.stage = .compositing
        status.audio = audioSeconds.map { .init(totalSeconds: $0) }
        await publish(force: true)
    }

    func updateVideo(frames: Int, framesPerSecond: Double?) async {
        status.completedFrames = frames
        status.framesPerSecond = framesPerSecond
        await publish(force: frames == status.totalFrames)
    }

    func updateAudio(seconds: Double, finished: Bool) async {
        guard var audio = status.audio else { return }
        audio.completedSeconds = min(audio.totalSeconds, max(audio.completedSeconds, seconds))
        audio.isFinished = finished
        status.audio = audio
        await publish(force: finished)
    }

    private func publish(force: Bool) async {
        let now = ContinuousClock.now
        guard force || lastNotification.duration(to: now) >= .milliseconds(100) else { return }
        lastNotification = now
        await notify(status)
    }
}

private final class CancelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false
    var value: Bool {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
