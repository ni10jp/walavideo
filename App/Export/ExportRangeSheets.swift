import AVKit
import SwiftUI
import WalavideoCore

/// AVPlayerView の標準シークバー・トリミングと、フレーム番号の欄を同期させる。
private struct ExportPlayerView: NSViewRepresentable {
    let player: AVPlayer
    let fps: Double
    let trims: Bool
    /// トリミングの開始・終了フレーム(終了を含む)。
    var range: ClosedRange<Int>
    var onRange: (ClosedRange<Int>) -> Void = { _ in }
    var frame: Int = 0
    var onFrame: (Int) -> Void = { _ in }

    @MainActor final class Coordinator: NSObject {
        var parent: ExportPlayerView
        var item: AVPlayerItem?
        var timeObserver: Any?
        var observations: [NSKeyValueObservation] = []
        init(_ parent: ExportPlayerView) { self.parent = parent }

        func frame(_ time: CMTime) -> Int? { Int(exactly: (time.seconds * parent.fps).rounded()) }

        func readRange() {
            guard let item,
                  let firstFrame = frame(item.reversePlaybackEndTime),
                  let endExclusive = frame(item.forwardPlaybackEndTime) else { return }
            let start = max(0, firstFrame)
            guard endExclusive > start else { return }
            let range = start...(endExclusive - 1)
            if range != parent.range { parent.onRange(range) }
        }

        func beginTrimming(_ view: AVPlayerView) {
            guard view.canBeginTrimming else { return }
            view.beginTrimming { [weak self, weak view] _ in
                Task { @MainActor in
                    guard let self, let view else { return }
                    self.readRange()
                    self.beginTrimming(view)
                }
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .inline
        let coordinator = context.coordinator
        if trims, let item = player.currentItem {
            coordinator.item = item
            coordinator.observations = [
                item.observe(\.forwardPlaybackEndTime) { _, _ in Task { @MainActor in coordinator.readRange() } },
                item.observe(\.reversePlaybackEndTime) { _, _ in Task { @MainActor in coordinator.readRange() } },
            ]
            Task { @MainActor in coordinator.beginTrimming(view) }
        } else {
            let interval = CMTime(seconds: 1 / fps, preferredTimescale: 60_000)
            coordinator.timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) {
                [weak coordinator] time in
                MainActor.assumeIsolated {
                    guard let coordinator, let current = coordinator.frame(time) else { return }
                    if current != coordinator.parent.frame { coordinator.parent.onFrame(current) }
                }
            }
        }
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        context.coordinator.parent = self
        if trims {
            guard let item = player.currentItem else { return }
            let start = CMTime(seconds: Double(range.lowerBound) / fps, preferredTimescale: 60_000)
            let end = CMTime(seconds: Double(range.upperBound + 1) / fps, preferredTimescale: 60_000)
            if item.reversePlaybackEndTime != start { item.reversePlaybackEndTime = start }
            if item.forwardPlaybackEndTime != end { item.forwardPlaybackEndTime = end }
        } else if context.coordinator.frame(player.currentTime()) != frame {
            player.seek(to: CMTime(seconds: Double(frame) / fps, preferredTimescale: 60_000),
                        toleranceBefore: .zero, toleranceAfter: .zero)
        }
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: Coordinator) {
        if let observer = coordinator.timeObserver { view.player?.removeTimeObserver(observer) }
        coordinator.observations = []
        view.player?.pause()
    }
}

/// 書き出し範囲を選ぶシートの共通部分。プレビューは小さな合成動画で、書き出しにはプロジェクトを使う。
private struct ExportRangeSheet<Fields: View>: View {
    @Bindable var model: EditorModel
    let trims: Bool
    @Binding var range: ClosedRange<Int>
    @Binding var frame: Int
    let close: (() -> Void)?
    let confirm: () -> Void
    @ViewBuilder let fields: Fields
    @State private var player: AVPlayer?
    @State private var previewURL: URL?

    private var fps: Double { max(1, model.project.settings.frameRate) }

    var body: some View {
        Group {
            if close == nil { content.frame(width: 640) }
            else { content }
        }
        .task {
            do {
                let url = try await model.writeExportPreview()
                if Task.isCancelled {
                    try FileManager.default.removeItem(at: url)
                    return
                }
                previewURL = url
                player = AVPlayer(url: url)
            } catch is CancellationError {
                return
            } catch {
                model.presentError(error)
            }
        }
        .onDisappear {
            if let previewURL { try? FileManager.default.removeItem(at: previewURL) }
        }
        .background(WalavideoInspectorFocusMonitor().frame(width: 0, height: 0))
    }

    private var content: some View {
        VStack(spacing: 0) {
            Group {
                if let player {
                    ExportPlayerView(player: player, fps: fps, trims: trims, range: range,
                                     onRange: { range = $0 }, frame: frame, onFrame: { frame = $0 })
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(minHeight: 320)

            Form {
                WalavideoNumericGroup { fields }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)

            Divider()
            HStack {
                Spacer()
                Button(WStrings.cancel, role: .cancel, action: closeEditor)
                    .keyboardShortcut(.cancelAction)
                Button(WStrings.export) {
                    InspectorFocus.resign()
                    closeEditor()
                    confirm()
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding()
        }
    }

    private func closeEditor() {
        if let close { close() } else { model.exportSheet = nil }
    }
}

struct PartialExportSheet: View {
    @Bindable var model: EditorModel
    let close: (() -> Void)?
    @State private var range: ClosedRange<Int>
    @State private var unusedFrame = 0

    init(model: EditorModel, close: (() -> Void)? = nil) {
        self.model = model
        self.close = close
        _range = State(initialValue: 0...max(0, model.project.timeline.durationFrame - 1))
    }

    private var last: Int { max(0, model.project.timeline.durationFrame - 1) }

    var body: some View {
        ExportRangeSheet(model: model, trims: true, range: $range, frame: $unusedFrame, close: close, confirm: {
            let range = range
            Task { await model.exportPartialMovie(frames: range) }
        }) {
            WNumericRow(title: WStrings.startFrame, intValue: Binding(
                get: { range.lowerBound },
                set: { range = min($0, last)...max(range.upperBound, min($0, last)) }))
            WNumericRow(title: WStrings.endFrame, intValue: Binding(
                get: { range.upperBound },
                set: { range = min(range.lowerBound, min($0, last))...min($0, last) }))
        }
    }
}

struct StillExportSheet: View {
    @Bindable var model: EditorModel
    let close: (() -> Void)?
    @State private var frame: Int
    @State private var format = StillImageFormat.png
    @State private var unusedRange = 0...0

    init(model: EditorModel, close: (() -> Void)? = nil) {
        self.model = model
        self.close = close
        _frame = State(initialValue: min(max(0, model.currentFrame), max(0, model.project.timeline.durationFrame - 1)))
    }

    private var last: Int { max(0, model.project.timeline.durationFrame - 1) }

    var body: some View {
        ExportRangeSheet(model: model, trims: false, range: $unusedRange, frame: $frame, close: close, confirm: {
            let frame = frame, format = format
            Task { await model.exportStillImage(frame: frame, format: format) }
        }) {
            WNumericRow(title: WStrings.exportFrame, intValue: Binding(
                get: { frame }, set: { frame = min($0, last) }))
            WalavideoInspectorRow(WStrings.fileFormat) {
                Picker(WStrings.fileFormat, selection: $format) {
                    ForEach(StillImageFormat.allCases) { Text($0.displayName).tag($0) }
                }
                .labelsHidden()
            }
        }
    }
}
