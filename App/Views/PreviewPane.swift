import AppKit
import AVFoundation
import MediaToolbox
import AVKit
import SwiftUI
import WalavideoCore

/// プレビュー本体。
///
/// - 再生: 純正 [`AVPlayerView`](https://developer.apple.com/documentation/avkit/avplayerview) `.floating`
/// - 合成: 公式の [`contentOverlayView`](https://developer.apple.com/documentation/avkit/avplayerview/contentoverlayview)（映像とコントロールの間）
struct PreviewPane: View {
    @Bindable var model: EditorModel
    /// 素材ドロップを受けるのは文書ウィンドウのプレビューだけ。
    var mediaDropTargeted: Binding<Bool>? = nil

    var body: some View {
        PreviewAVPlayerView(model: model, mediaDropTargeted: mediaDropTargeted)
            .onAppear { model.ensureTimelineClock() }
    }
}

/// プロジェクト画素座標系での合成キャンバス(背面 → 前面)。
struct ProjectCanvas: View {
    let model: EditorModel
    let previewScale: CGFloat
    let displayScale: CGFloat

    var body: some View {
        let _ = model.genAIStateRefresh
        ZStack {
            ProjectPreviewImage(model: model, pixelScale: previewScale * displayScale)

            PreviewSelectionBoundaryOverlay(
                model: model,
                lineWidth: 1 / max(previewScale * displayScale, 0.001)
            )
        }
        .environment(\.layoutDirection, .leftToRight)
    }
}

/// `contentOverlayView` 用。親サイズへアスペクトフィット。
private struct OverlayProjectCanvas: View {
    let model: EditorModel
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        if let space = model.evaluatedSpace(model.editingSpaceID, at: model.currentFrame) {
            let width = CGFloat(space.width)
            let height = CGFloat(space.height)
            ZStack {
                GeometryReader { geo in
                    let scale = min(geo.size.width / max(width, 1), geo.size.height / max(height, 1))
                    ProjectCanvas(
                        model: model,
                        previewScale: scale,
                        displayScale: displayScale
                    )
                        .frame(width: width, height: height)
                        .clipped()
                        .scaleEffect(scale)
                        .frame(width: geo.size.width, height: geo.size.height)
                }
                if model.isWaitingForAudio {
                    Color.black
                    ProgressView()
                        .colorScheme(.dark)
                }
            }
            .allowsHitTesting(false)
        }
    }
}

/// プレビュー専用の選択境界。描画・書き出し・ヒットテストへ参加しない。
private struct PreviewSelectionBoundaryOverlay: View {
    let model: EditorModel
    let lineWidth: CGFloat
    @State private var presented: ProjectPreviewFrame?
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let selectedIDs = Set(model.selectedObjectIDs)
        let frame = presented.flatMap { $0.request.spaceID == model.editingSpaceID ? $0 : nil }
        let outlines = frame.map { frame in
            frame.objectBoundaries.compactMap { item -> CGPath? in
                guard selectedIDs.contains(item.objectID) else { return nil }
                return try? item.boundary.spatial.projectedOutline(in: frame.spaceSize,
                    camera: item.camera, followsRotation: item.boundary.followsRotation)
            }
        } ?? []
        Canvas { context, size in
            guard let frame else { return }
            var transform = CGAffineTransform(scaleX: size.width / frame.spaceSize.width,
                                               y: size.height / frame.spaceSize.height)
            let width = contrast == .increased ? lineWidth * 2 : lineWidth
            for outline in outlines {
                guard let scaled = outline.copy(using: &transform) else { continue }
                let path = Path(scaled)
                context.stroke(path, with: .color(.black), lineWidth: width * 3)
                context.stroke(path, with: .color(.white), lineWidth: width)
            }
        }
        .onReceive(model.previewSurface) { presented = $0 }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - Timeline clock

/// タイムライン尺の黒味動画。floating コントロールは [`videoBounds`](https://developer.apple.com/documentation/avkit/avplayerview/videobounds) 基準。
enum TimelineClockItem {
    private static let baseDurationSeconds: Double = 1

    struct Configuration: Equatable {
        let durationSeconds: Double
        let width: Int
        let height: Int
        let hasAudio: Bool
    }

    struct Prepared {
        let configuration: Configuration
        fileprivate let composition: AVComposition
        fileprivate let audioTrack: AVCompositionTrack?

        @MainActor
        func playerItem(audioTap: MTAudioProcessingTap?) -> AVPlayerItem {
            let object = AVPlayerItem(asset: composition)
            if let audioTrack, let audioTap {
                let input = AVMutableAudioMixInputParameters(track: audioTrack)
                input.audioTapProcessor = audioTap
                input.audioTimePitchAlgorithm = .spectral
                let mix = AVMutableAudioMix()
                mix.inputParameters = [input]
                object.audioMix = mix
            }
            return object
        }
    }

    static func make(durationSeconds: Double, width: Int, height: Int) async throws -> AVPlayerItem {
        let seconds = max(0.05, durationSeconds)
        let (w, h) = evenProxySize(width: width, height: height, maxSide: 1280)
        let baseURL = try await baseVideo(width: w, height: h)
        return try await compose(baseURL: baseURL, durationSeconds: seconds)
    }

    /// The black video clock and a silent 48 kHz stereo track as long as the timeline.
    /// The track carries the tap that supplies the shared PCM tree's audio at the player's own time.
    @MainActor
    static func make(durationSeconds: Double, width: Int, height: Int,
                     audioTap: MTAudioProcessingTap?) async throws -> AVPlayerItem {
        let prepared = try await prepare(.init(durationSeconds: durationSeconds, width: width, height: height,
                                                hasAudio: audioTap != nil))
        return prepared.playerItem(audioTap: audioTap)
    }

    @MainActor
    static func prepare(_ configuration: Configuration) async throws -> Prepared {
        let seconds = max(0.05, configuration.durationSeconds)
        let (w, h) = evenProxySize(width: configuration.width, height: configuration.height, maxSide: 1280)
        let baseURL = try await baseVideo(width: w, height: h)
        let asset = AVURLAsset(url: baseURL)
        guard let source = try await asset.loadTracks(withMediaType: .video).first else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let baseDuration = try await asset.load(.duration)
        let target = CMTime(seconds: seconds, preferredTimescale: 600)
        let composition = AVMutableComposition()
        guard let videoTrack = composition.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else { throw CocoaError(.fileWriteUnknown) }
        let range = CMTimeRange(start: .zero, duration: baseDuration)
        try videoTrack.insertTimeRange(range, of: source, at: .zero)
        videoTrack.scaleTimeRange(range, toDuration: target)
        guard configuration.hasAudio else {
            return Prepared(configuration: configuration, composition: composition, audioTrack: nil)
        }
        let silence = AVURLAsset(url: try await silentAudio())
        guard let silentTrack = try await silence.loadTracks(withMediaType: .audio).first,
              let audioTrack = composition.addMutableTrack(withMediaType: .audio,
                                                           preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw CocoaError(.fileReadCorruptFile) }
        // Repeated real samples, not scaled time: the tap's times stay the timeline's.
        let piece = try await silence.load(.duration)
        var position = CMTime.zero
        while position < target {
            let length = min(piece, target - position)
            try audioTrack.insertTimeRange(CMTimeRange(start: .zero, duration: length), of: silentTrack, at: position)
            position = position + length
        }
        return Prepared(configuration: configuration, composition: composition, audioTrack: audioTrack)
    }

    @MainActor private static var silentAudioFile: Task<URL, Error>?

    /// Ten seconds of 48 kHz Float32 stereo silence, written once per launch.
    @MainActor private static func silentAudio() async throws -> URL {
        if let task = silentAudioFile { return try await task.value }
        let task = Task.detached(priority: .userInitiated) {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("walavideo-clock-silence-\(UUID()).caf")
            let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
            let frames: AVAudioFrameCount = 480_000
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
                throw CocoaError(.fileWriteUnknown)
            }
            buffer.frameLength = frames
            for channel in 0..<2 { buffer.floatChannelData![channel].update(repeating: 0, count: Int(frames)) }
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
            return url
        }
        silentAudioFile = task
        do { return try await task.value }
        catch {
            silentAudioFile = nil
            throw error
        }
    }

    private static func evenProxySize(width: Int, height: Int, maxSide: Int) -> (Int, Int) {
        var w = max(2, width)
        var h = max(2, height)
        let long = max(w, h)
        if long > maxSide {
            let scale = Double(maxSide) / Double(long)
            w = max(2, Int((Double(w) * scale).rounded()))
            h = max(2, Int((Double(h) * scale).rounded()))
        }
        if w % 2 != 0 { w += 1 }
        if h % 2 != 0 { h += 1 }
        return (w, h)
    }

    /// 書き出しタイミングトラック兼用の黒味ベースを返す。
    static func ensureBlackBase(width: Int, height: Int) async throws -> URL {
        let (w, h) = evenProxySize(width: width, height: height, maxSide: 4096)
        return try await baseVideo(width: w, height: h)
    }

    @MainActor private static var baseVideos: [String: Task<URL, Error>] = [:]

    @MainActor private static func baseVideo(width: Int, height: Int) async throws -> URL {
        let key = "\(width)x\(height)"
        if let task = baseVideos[key] { return try await task.value }
        let task = Task.detached(priority: .userInitiated) {
            try await writeBlackBase(width: width, height: height)
        }
        baseVideos[key] = task
        do { return try await task.value }
        catch {
            baseVideos[key] = nil
            throw error
        }
    }

    private static func writeBlackBase(width: Int, height: Int) async throws -> URL {
        let name = "walavideo-clock-base-\(width)x\(height)-\(UUID()).mp4"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ])
        let attrs = CVPixelBufferCreationAttributes(
            pixelFormatType: CVPixelFormatType(rawValue: kCVPixelFormatType_32BGRA),
            size: CVImageSize(width: width, height: height),
            compatibility: [.cgBitmapContext, .metalTexture]
        )
        let receiver = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: attrs)
        try writer.start()
        defer {
            if writer.status != .completed {
                writer.cancelWriting()
                try? FileManager.default.removeItem(at: url)
            }
        }
        writer.startSession(atSourceTime: .zero)

        var buffer = try CVMutablePixelBuffer(attrs)
        buffer.accessUnsafeMutableRawPlaneBytes { planes in
            for plane in planes { plane.bytes.initializeMemory(as: UInt8.self, repeating: 0) }
        }
        let readOnly = CVReadOnlyPixelBuffer(buffer)
        try await receiver.append(readOnly, with: .zero)
        receiver.finish()
        let end = CMTime(seconds: baseDurationSeconds, preferredTimescale: 600)
        writer.endSession(atSourceTime: end)
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw writer.error ?? CocoaError(.fileWriteUnknown)
        }
        return url
    }

    private static func compose(baseURL: URL, durationSeconds: Double) async throws -> AVPlayerItem {
        let asset = AVURLAsset(url: baseURL)
        let srcTracks = try await asset.loadTracks(withMediaType: .video)
        guard let srcTrack = srcTracks.first else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let baseDuration = try await asset.load(.duration)
        let target = CMTime(seconds: durationSeconds, preferredTimescale: 600)

        let composition = AVMutableComposition()
        guard let compTrack = composition.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }

        let range = CMTimeRange(start: .zero, duration: baseDuration)
        try compTrack.insertTimeRange(range, of: srcTrack, at: .zero)
        compTrack.scaleTimeRange(range, toDuration: target)
        return await MainActor.run {
            AVPlayerItem(asset: composition)
        }
    }
}

// MARK: - AVPlayerView

/// 純正 floating コントロール + `contentOverlayView` に合成。
private struct PreviewAVPlayerView: NSViewRepresentable {
    @Bindable var model: EditorModel
    var mediaDropTargeted: Binding<Bool>?

    private func configureDrop(_ view: PreviewPlayerNSView) {
        view.mediaDrop.configure(
            view,
            onTargetedChange: mediaDropTargeted.map { binding in { binding.wrappedValue = $0 } },
            onDrop: mediaDropTargeted == nil ? nil : { [model] urls in model.insertMedia(urls: urls) }
        )
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model)
    }

    func makeNSView(context: Context) -> PreviewPlayerNSView {
        let view = PreviewPlayerNSView(frame: .zero)
        view.controlsStyle = .floating
        view.videoGravity = .resizeAspect
        view.showsFrameSteppingButtons = true
        view.showsFullScreenToggleButton = false
        view.showsSharingServiceButton = false
        view.allowsPictureInPicturePlayback = false
        view.updatesNowPlayingInfoCenter = false
        view.allowsVideoFrameAnalysis = false
        view.focusRingType = .none
        view.player = model.timelinePlayer
        configureDrop(view)

        let hosting = NSHostingView(rootView: OverlayProjectCanvas(model: model))
        hosting.translatesAutoresizingMaskIntoConstraints = false
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor
        if let overlay = view.contentOverlayView {
            overlay.wantsLayer = true
            overlay.layer?.backgroundColor = NSColor.clear.cgColor
            overlay.addSubview(hosting)
            NSLayoutConstraint.activate([
                hosting.leadingAnchor.constraint(equalTo: overlay.leadingAnchor),
                hosting.trailingAnchor.constraint(equalTo: overlay.trailingAnchor),
                hosting.topAnchor.constraint(equalTo: overlay.topAnchor),
                hosting.bottomAnchor.constraint(equalTo: overlay.bottomAnchor),
            ])
        }
        context.coordinator.hostingView = hosting
        context.coordinator.playerView = view
        context.coordinator.attachObservers()
        return view
    }

    func updateNSView(_ view: PreviewPlayerNSView, context: Context) {
        configureDrop(view)
        // The hosted canvas already observes this model. Replace its root only
        // when the player view is given a different editor, not on every edit.
        guard context.coordinator.model !== model else { return }
        context.coordinator.detachObservers()
        view.player = model.timelinePlayer
        context.coordinator.model = model
        context.coordinator.playerView = view
        context.coordinator.hostingView?.rootView = OverlayProjectCanvas(model: model)
        context.coordinator.attachObservers()
    }

    static func dismantleNSView(_ nsView: PreviewPlayerNSView, coordinator: Coordinator) {
        coordinator.detachObservers()
    }

    @MainActor
    final class Coordinator {
        var model: EditorModel
        weak var playerView: PreviewPlayerNSView?
        var hostingView: NSHostingView<OverlayProjectCanvas>?
        private var timeObserver: Any?
        private var endObserver: NSObjectProtocol?
        private var jumpObserver: NSObjectProtocol?
        private var statusObservation: NSKeyValueObservation?
        private var rateObservation: NSKeyValueObservation?

        init(model: EditorModel) {
            self.model = model
        }

        func attachObservers() {
            let player = model.timelinePlayer
            let fps = max(1.0, model.project.settings.frameRate)
            let interval = CMTime(seconds: 1.0 / fps, preferredTimescale: 600)
            timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.model.checkTimelineAudioProcessing()
                    self.applyPlayerTime(self.model.timelinePlayer.currentTime())
                }
            }
            statusObservation = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.refreshPlaybackState()
                }
            }
            rateObservation = player.observe(\.rate, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in self?.refreshPlaybackState() }
            }
            jumpObserver = NotificationCenter.default.addObserver(
                forName: AVPlayerItem.timeJumpedNotification, object: nil, queue: .main
            ) { [weak self] note in
                let object = note.object as? AVPlayerItem
                Task { @MainActor in
                    guard let self, object === self.model.timelinePlayer.currentItem else { return }
                    self.applyPlayerTime(self.model.timelinePlayer.currentTime())
                }
            }
            endObserver = NotificationCenter.default.addObserver(
                forName: AVPlayerItem.didPlayToEndTimeNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                let endedItem = note.object as? AVPlayerItem
                Task { @MainActor in
                    guard let self, let endedItem,
                          endedItem === self.model.timelinePlayer.currentItem,
                          !self.model.isSeekingTimelinePlayer,
                          self.model.timelinePlayer.currentTime() >= endedItem.duration
                    else { return }
                    self.model.timelinePlayer.pause()
                    // 実尺外の空白に置いた編集位置を、時計の終端通知で巻き戻さない。
                    guard self.model.currentFrame <= self.model.lastFrame else { return }
                    self.model.setPlayhead(frame: self.model.lastFrame)
                }
            }
        }

        func detachObservers() {
            if let timeObserver {
                model.timelinePlayer.removeTimeObserver(timeObserver)
            }
            timeObserver = nil
            statusObservation?.invalidate()
            statusObservation = nil
            rateObservation?.invalidate()
            rateObservation = nil
            if let jumpObserver { NotificationCenter.default.removeObserver(jumpObserver) }
            jumpObserver = nil
            if let endObserver {
                NotificationCenter.default.removeObserver(endObserver)
            }
            endObserver = nil
        }

        private func applyPlayerTime(_ time: CMTime) {
            guard model.timelinePlayer.currentItem != nil, !model.isSeekingTimelinePlayer else { return }
            // 停止中はタイムラインで選んだ実尺外の編集位置をAVPlayerへ従属させない。
            guard model.currentFrame <= model.lastFrame
                    || model.timelinePlayer.timeControlStatus == .playing
            else { return }
            let seconds = CMTimeGetSeconds(time)
            guard seconds.isFinite else { return }
            let fps = max(1.0, model.project.settings.frameRate)
            let frame = Int((seconds * fps).rounded())
            let clamped = TimelineMath.clampFrame(frame, max: model.lastFrame)
            if model.currentFrame != clamped {
                model.currentFrame = clamped
            }
        }

        private func refreshPlaybackState() {
            let player = model.timelinePlayer
            model.invalidatePreview()
            // Use the player's position at the transition, not a queued UI tick.
            applyPlayerTime(player.currentTime())
            model.isPlaying = player.timeControlStatus == .playing
        }
    }
}

final class PreviewPlayerNSView: AVPlayerView {
    let mediaDrop = MediaFileDropTarget()

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { mediaDrop.update(sender) }
    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { mediaDrop.update(sender) }
    override func draggingExited(_ sender: (any NSDraggingInfo)?) { mediaDrop.clear() }
    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool { mediaDrop.prepare(sender) }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool { mediaDrop.perform(sender) }
    override func concludeDragOperation(_ sender: (any NSDraggingInfo)?) { mediaDrop.clear() }
    override func draggingEnded(_ sender: any NSDraggingInfo) { mediaDrop.clear() }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        // レターボックス余白を黒にしない（ウィンドウ背景に合わせる）。
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        clipsToBounds = true
        focusRingType = .none
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        // 時計用黒味動画は隠すが、再生コントロールは生かす。
        hideClockVideoLayers(in: layer)
        contentOverlayView?.layer?.backgroundColor = NSColor.clear.cgColor
    }

    private func hideClockVideoLayers(in layer: CALayer?) {
        guard let layer else { return }
        if layer is AVPlayerLayer {
            layer.isHidden = true
            layer.opacity = 0
            layer.backgroundColor = NSColor.clear.cgColor
        }
        layer.sublayers?.forEach { hideClockVideoLayers(in: $0) }
    }
}
