import AppKit
import SwiftUI
import WalavideoCore

/// A popover that can be dragged away from its control and left as a resizable panel (HIG Popovers).
/// SwiftUI's `popover` cannot detach, so the control hosts an AppKit popover. Its content does not
/// inherit the presenter's environment; the caller puts back the values the content reads.
struct WalavideoDetachablePopover<Content: View>: NSViewRepresentable {
    @Binding var isPresented: Bool
    var onDetach: () -> Void = {}
    @ViewBuilder var content: Content

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ anchor: NSView, context: Context) {
        context.coordinator.update(isPresented: $isPresented, onDetach: onDetach,
                                   content: AnyView(content), anchor: anchor)
    }

    static func dismantleNSView(_ anchor: NSView, coordinator: Coordinator) {
        coordinator.dismiss()
    }

    @MainActor
    final class Coordinator: NSObject, NSPopoverDelegate, NSWindowDelegate {
        private let popover = NSPopover()
        private let host = NSHostingController(rootView: AnyView(EmptyView()))
        private let detachedHost = NSHostingController(rootView: AnyView(EmptyView()))
        private var panel: NSPanel?
        private var isPresented: Binding<Bool> = .constant(false)
        private var onDetach: () -> Void = {}

        override init() {
            super.init()
            host.sizingOptions = .preferredContentSize
            detachedHost.sizingOptions = .preferredContentSize
            popover.contentViewController = host
            popover.behavior = .transient
            popover.delegate = self
        }

        func update(isPresented: Binding<Bool>, onDetach: @escaping () -> Void, content: AnyView, anchor: NSView) {
            self.isPresented = isPresented
            self.onDetach = onDetach
            host.rootView = content
            detachedHost.rootView = content
            if !isPresented.wrappedValue {
                dismiss()
            } else if panel == nil, !popover.isShown {
                popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: anchor.isFlipped ? .maxY : .minY)
            }
        }

        func dismiss() {
            if let panel { panel.close() } else if popover.isShown { popover.close() }
        }

        func popoverShouldDetach(_ popover: NSPopover) -> Bool { true }

        /// A window returned here is left empty and the popover closes at once: the content is put
        /// into it here, and the panel, not the popover, is what stays presented from then on.
        func detachableWindow(for popover: NSPopover) -> NSWindow? {
            let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .closable, .resizable, .utilityWindow],
                                backing: .buffered, defer: true)
            panel.isReleasedWhenClosed = false
            panel.delegate = self
            panel.contentViewController = detachedHost
            panel.setContentSize(popover.contentSize)
            if let frame = host.view.window?.frame { panel.setFrameOrigin(frame.origin) } else { panel.center() }
            self.panel = panel
            onDetach()
            return panel
        }

        func popoverDidClose(_ notification: Notification) {
            guard panel == nil else { return }
            isPresented.wrappedValue = false
        }

        func windowWillClose(_ notification: Notification) {
            panel = nil
            isPresented.wrappedValue = false
        }
    }
}

/// Each request owns one modeless AppKit panel. Changing its content keeps the native window.
struct WalavideoInsightPanelHost<Content: View>: NSViewRepresentable {
    let owner: NSWindow?
    let request: WalavideoInsightPanel
    let undoManager: UndoManager?
    let onClose: () -> Void
    @ViewBuilder var content: Content

    func makeNSView(context: Context) -> NSView { NSView() }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func updateNSView(_ view: NSView, context: Context) {
        guard let owner else { return }
        context.coordinator.update(owner: owner, request: request, content: content,
                                   environment: context.environment,
                                   undoManager: undoManager, onClose: onClose)
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        coordinator.dismiss()
    }

    @MainActor
    final class Coordinator: NSObject, NSWindowDelegate {
        private struct PanelContent: View {
            let content: Content
            let environment: EnvironmentValues

            var body: some View { content.environment(\.self, environment) }
        }

        private static var panelIdentifier: NSUserInterfaceItemIdentifier {
            .init("walavideo.insight.panel")
        }
        private var panel: NSPanel?
        private var host: NSHostingController<PanelContent>?
        private var appliedMove: UUID?
        private weak var undoManager: UndoManager?
        private var onClose: (() -> Void)?

        func update(owner: NSWindow, request: WalavideoInsightPanel, content: Content,
                    environment: EnvironmentValues, undoManager: UndoManager?,
                    onClose: @escaping () -> Void) {
            self.onClose = onClose
            self.undoManager = undoManager
            let root = PanelContent(content: content, environment: environment)
            if let host {
                host.rootView = root
            } else {
                let host = NSHostingController(rootView: root)
                host.sizingOptions = .minSize
                let panel = NSPanel(contentRect: .zero,
                    styleMask: [.titled, .closable, .resizable, .utilityWindow],
                    backing: .buffered, defer: true)
                panel.title = WStrings.walavideoInsight
                panel.identifier = Self.panelIdentifier
                panel.isExcludedFromWindowsMenu = true
                panel.isReleasedWhenClosed = false
                panel.becomesKeyOnlyIfNeeded = true
                panel.delegate = self
                panel.contentViewController = host
                panel.setContentSize(request.content.panelSize)
                self.host = host
                self.panel = panel
                if let last = owner.childWindows?.last(where: { $0.identifier == Self.panelIdentifier }) {
                    let next = last.cascadeTopLeft(from: .zero)
                    _ = panel.cascadeTopLeft(from: next)
                } else {
                    position(panel, on: owner, at: .topRight)
                }
                owner.addChildWindow(panel, ordered: .above)
                panel.orderFront(nil)
            }

            if let panel, let location = request.position, appliedMove != request.moveID {
                position(panel, on: owner, at: location)
                appliedMove = request.moveID
            }
        }

        func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? { undoManager }

        private func position(_ panel: NSPanel, on owner: NSWindow, at position: WalavideoInsightPanel.Position) {
            guard let screen = owner.screen ?? NSScreen.main else { return }
            let bounds = screen.visibleFrame
            let size = panel.frame.size
            let right = max(bounds.minX, bounds.maxX - size.width)
            let top = max(bounds.minY, bounds.maxY - size.height)
            let origin: NSPoint
            switch position {
            case .topLeft: origin = NSPoint(x: bounds.minX, y: top)
            case .topRight: origin = NSPoint(x: right, y: top)
            case .bottomLeft: origin = bounds.origin
            case .bottomRight: origin = NSPoint(x: right, y: bounds.minY)
            case .center: origin = NSPoint(x: (bounds.minX + right) / 2, y: (bounds.minY + top) / 2)
            case .screen(let point):
                origin = NSPoint(
                    x: min(right, max(bounds.minX, bounds.minX + point.x)),
                    y: min(top, max(bounds.minY, top - point.y))
                )
            }
            panel.setFrameOrigin(origin)
        }

        func windowWillClose(_ notification: Notification) {
            guard let panel, notification.object as? NSWindow === panel else { return }
            panel.parent?.removeChildWindow(panel)
            self.panel = nil
            host = nil
            onClose?()
        }

        func dismiss() {
            guard let panel else { return }
            panel.delegate = nil
            panel.parent?.removeChildWindow(panel)
            panel.close()
            self.panel = nil
            host = nil
        }
    }
}

private extension WalavideoInsightPresentation {
    var panelSize: NSSize {
        switch self {
        case .numbers, .fields, .space, .object, .effect, .animation:
            NSSize(width: WalavideoInspectorLayout.idealWidth, height: EditorLayout.initialPreviewHeight)
        case .manipulation: NSSize(width: 520, height: 360)
        case .subtitle, .timeline: NSSize(width: 800, height: 360)
        case .path: NSSize(width: 760, height: 520)
        case .graph: NSSize(width: 960, height: 640)
        case .effectCatalog: NSSize(width: 470, height: 400)
        case .projectSettings: NSSize(width: 460, height: 500)
        case .layer: NSSize(width: 420, height: 380)
        case .export: NSSize(width: 640, height: 500)
        case .crop: NSSize(width: 860, height: 600)
        }
    }
}
