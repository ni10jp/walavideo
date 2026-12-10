import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers
import WalavideoCore

/// The Foundation progress of the read in progress. Work that reports its own progress
/// makes this current while it runs, so its progress becomes part of the sheet's.
public enum FileReadProgress {
    @TaskLocal public static var current: Progress?

    public static func reporting<T>(_ work: () throws -> T) rethrows -> T {
        guard let current else { return try work() }
        current.becomeCurrent(withPendingUnitCount: current.totalUnitCount)
        defer { current.resignCurrent() }
        return try work()
    }
}

@MainActor @Observable
public final class FileLoadingProgress {
    public enum Kind {
        case tachie, text, media(MediaKind)

        public var name: String {
            switch self {
            case .tachie: WStrings.tachieMaterial
            case .text: WStrings.text
            case .media(.image): WStrings.image
            case .media(.video): WStrings.video
            case .media(.audio): WStrings.audio
            case .media(.vectorImage): WStrings.vectorImage
            }
        }

        public static func media(_ kind: MediaKind, url: URL) -> Self {
            ["psd", "psb"].contains(url.pathExtension.lowercased()) ? .tachie : .media(kind)
        }
    }

    public struct File {
        let id = UUID()
        public let url: URL
        public let kind: Kind
        let cancel: @Sendable () -> Void
    }

    public init() {}

    public private(set) var files: [File] = []
    /// The completed share of the reads since the sheet appeared. A read whose work reports
    /// progress fills its share as it goes; any other read fills it when it finishes.
    public private(set) var fraction: Double = 0
    @ObservationIgnored private var overall = Progress()
    @ObservationIgnored private var observation: NSKeyValueObservation?

    /// Reads that people started: opening a project or tachie file and adding or replacing media.
    /// Each runs in its own task so the sheet's Cancel can stop it; a cancelled read throws
    /// `CancellationError`, and its caller leaves things as they were.
    public func read<T: Sendable>(url: URL, kind: Kind,
                           operation: @escaping @MainActor () async throws -> T) async throws -> T {
        if files.isEmpty {
            overall = Progress(totalUnitCount: 0)
            fraction = 0
            observation = overall.observe(\.fractionCompleted) { [weak self] progress, _ in
                let fraction = progress.fractionCompleted
                Task { @MainActor in self?.fraction = fraction }
            }
        }
        overall.totalUnitCount += 1
        let item = Progress(totalUnitCount: 1, parent: overall, pendingUnitCount: 1)
        let task = Task { @MainActor in
            try await FileReadProgress.$current.withValue(item) { try await operation() }
        }
        let file = File(url: url, kind: kind, cancel: task.cancel)
        files.append(file)
        defer {
            files.removeAll { $0.id == file.id }
            item.completedUnitCount = item.totalUnitCount
        }
        let value = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
        if task.isCancelled { throw CancellationError() }
        return value
    }

    public func cancel() {
        for file in files { file.cancel() }
    }
}

public struct FileLoadingProgressPanel: NSViewRepresentable {
    let progress: FileLoadingProgress
    let owner: NSWindow?

    public init(progress: FileLoadingProgress, owner: NSWindow?) {
        self.progress = progress
        self.owner = owner
    }

    public func makeNSView(context: Context) -> NSView { NSView() }
    public func makeCoordinator() -> Coordinator { Coordinator() }

    public func updateNSView(_ view: NSView, context: Context) {
        guard let owner, let file = progress.files.first else {
            context.coordinator.dismiss()
            return
        }
        context.coordinator.present(progress, owner: owner, title: WStrings.fileLoadingTitle(file.kind.name))
    }

    public static func dismantleNSView(_ view: NSView, coordinator: Coordinator) { coordinator.dismiss() }

    @MainActor
    public final class Coordinator {
        private var panel: NSPanel?

        func present(_ progress: FileLoadingProgress, owner: NSWindow, title: String) {
            if let panel {
                panel.title = title
                return
            }
            let host = NSHostingController(rootView: PanelContent(progress: progress))
            let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .utilityWindow],
                                backing: .buffered, defer: true)
            panel.title = title
            panel.isReleasedWhenClosed = false
            panel.isExcludedFromWindowsMenu = true
            panel.becomesKeyOnlyIfNeeded = true
            panel.contentViewController = host
            panel.setContentSize(host.view.fittingSize)
            let frame = owner.frame
            panel.setFrameOrigin(.init(x: frame.midX - panel.frame.width / 2,
                                       y: frame.midY - panel.frame.height / 2))
            owner.addChildWindow(panel, ordered: .above)
            panel.orderFront(nil)
            self.panel = panel
        }

        func dismiss() {
            guard let panel else { return }
            panel.parent?.removeChildWindow(panel)
            panel.close()
            self.panel = nil
        }
    }
}

private struct PanelContent: View {
    let progress: FileLoadingProgress

    var body: some View {
        VStack(alignment: .leading) {
            if let file = progress.files.first {
                Text(verbatim: file.url.lastPathComponent)
                    .help(file.url.path)
                ProgressView(value: progress.fraction)
            }
            HStack {
                Spacer()
                Button(role: .cancel) { progress.cancel() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .scenePadding()
        .frame(idealWidth: 420)
    }
}
