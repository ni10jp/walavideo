import AppKit
import SwiftUI
import WalavideoCore

/// 書類の上のマウスとキーの操作。座標は、拡大に関わらず書類(動画の枠のpx)のもの。
struct WalavideoDocumentInteraction {
    /// 書類の点のうち、半径 `radius` の内にある掴める印。
    var handle: (CGPoint, CGFloat) -> PathHandle?
    /// 印を掴む。動かせなければ false。
    var begin: (PathHandle) -> Bool
    /// 掴んだ印を、掴んだ位置からの移動量だけ動かす。
    var drag: (PathHandle, CGVector) -> Void
    var end: () -> Void
    /// 印のない所のクリック。半径は、クリックが線に届く距離。
    var click: (CGPoint, CGFloat) -> Void
    var remove: () -> Void
    var nudge: (CGVector) -> Void
    /// 右クリックのメニュー。位置と、印に届く距離を受ける。
    var menu: (CGPoint, CGFloat) -> NSMenu?
}

/// 標準の `NSScrollView` に、拡大(ピンチ・スマート拡大)とスクロールを任せる。
/// 書類の大きさが 100% で、最小は全体が収まる倍率、最大は `maximumMagnification`。
/// マウスの座標は、拡大していても `convert(_:from:)` で書類の座標になる。
struct WalavideoMagnifyingScrollView<Content: View>: NSViewRepresentable {
    let documentSize: CGSize
    let maximumMagnification: CGFloat
    @Binding var magnification: CGFloat
    let interaction: WalavideoDocumentInteraction
    @ViewBuilder var content: Content

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WalavideoFittingScrollView {
        let scrollView = WalavideoFittingScrollView()
        scrollView.contentView = WalavideoCenteringClipView()
        scrollView.hasHorizontalScroller = true
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.allowsMagnification = true
        scrollView.drawsBackground = false
        let document = WalavideoInteractiveDocumentView(content: AnyView(content))
        document.frame = CGRect(origin: .zero, size: documentSize)
        document.interaction = interaction
        scrollView.documentView = document
        scrollView.maximumFitted = maximumMagnification
        context.coordinator.observe(scrollView)
        return scrollView
    }

    func updateNSView(_ scrollView: WalavideoFittingScrollView, context: Context) {
        context.coordinator.magnification = $magnification
        guard let document = scrollView.documentView as? WalavideoInteractiveDocumentView else { return }
        document.interaction = interaction
        document.hosting.rootView = AnyView(content)
        if document.frame.size != documentSize {
            document.frame = CGRect(origin: .zero, size: documentSize)
            scrollView.needsLayout = true
        }
        scrollView.maximumFitted = maximumMagnification
    }

    @MainActor
    final class Coordinator {
        var magnification: Binding<CGFloat>?
        private var observation: NSKeyValueObservation?

        func observe(_ scrollView: NSScrollView) {
            observation = scrollView.observe(\.magnification, options: [.initial, .new]) { [weak self] view, _ in
                Task { @MainActor in
                    let value = view.magnification
                    if self?.magnification?.wrappedValue != value { self?.magnification?.wrappedValue = value }
                }
            }
        }
    }
}

/// 全体が収まる倍率を最小にし、ウインドウの大きさが変わっても、収めていたら収め続ける。
final class WalavideoFittingScrollView: NSScrollView {
    var maximumFitted: CGFloat = 1
    private var isFitted = true

    override func layout() {
        super.layout()
        guard let document = documentView, document.frame.width > 0, document.frame.height > 0,
              contentSize.width > 0, contentSize.height > 0 else { return }
        let fit = min(contentSize.width / document.frame.width, contentSize.height / document.frame.height)
        let wasFitted = isFitted || abs(magnification - minMagnification) < 1e-6
        let maximum = max(maximumFitted, fit)
        if maximum >= maxMagnification {
            maxMagnification = maximum
            minMagnification = fit
        } else {
            minMagnification = fit
            maxMagnification = maximum
        }
        if wasFitted && abs(magnification - fit) > 1e-9 { magnification = fit }
        isFitted = abs(magnification - fit) < 1e-6
    }

    override func magnify(with event: NSEvent) {
        super.magnify(with: event)
        isFitted = abs(magnification - minMagnification) < 1e-6
    }
}

/// 書類がビューより小さい向きでは、中央に置く。
final class WalavideoCenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposedBounds)
        guard let document = documentView else { return rect }
        if rect.width > document.frame.width { rect.origin.x = (document.frame.width - rect.width) / 2 }
        if rect.height > document.frame.height { rect.origin.y = (document.frame.height - rect.height) / 2 }
        return rect
    }
}

/// 見た目はSwiftUIが描き、マウスとキーはここで受ける。
final class WalavideoInteractiveDocumentView: NSView {
    var interaction: WalavideoDocumentInteraction?
    let hosting: NSHostingView<AnyView>
    private var press: (point: CGPoint, handle: PathHandle?, draggable: Bool)?
    private var moved = false
    private var trackingArea: NSTrackingArea?

    init(content: AnyView) {
        hosting = WalavideoPassiveHostingView(rootView: content)
        super.init(frame: .zero)
        hosting.sizingOptions = []
        hosting.autoresizingMask = [.width, .height]
        addSubview(hosting)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func resize(withOldSuperviewSize oldSize: NSSize) {
        super.resize(withOldSuperviewSize: oldSize)
    }

    override func layout() {
        super.layout()
        hosting.frame = bounds
    }

    private var magnification: CGFloat { max(enclosingScrollView?.magnification ?? 1, 0.0001) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .cursorUpdate, .activeInKeyWindow, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    override func cursorUpdate(with event: NSEvent) { updateCursor(for: event) }
    override func mouseMoved(with event: NSEvent) { updateCursor(for: event) }

    /// A mark that can be grabbed shows the open hand, and the closed hand while it moves (HIG Pointing devices).
    private func updateCursor(for event: NSEvent) {
        if press?.draggable == true { return NSCursor.closedHand.set() }
        let grabbable = interaction?.handle(convert(event.locationInWindow, from: nil), 11 / magnification) != nil
        (grabbable ? NSCursor.openHand : NSCursor.arrow).set()
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        moved = false
        if let handle = interaction?.handle(point, 11 / magnification) {
            press = (point, handle, interaction?.begin(handle) ?? false)
        } else {
            press = (point, nil, false)
        }
        updateCursor(for: event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let press else { return }
        let point = convert(event.locationInWindow, from: nil)
        let delta = CGVector(dx: point.x - press.point.x, dy: point.y - press.point.y)
        if hypot(delta.dx, delta.dy) * magnification > 3 { moved = true }
        if press.draggable, let handle = press.handle { interaction?.drag(handle, delta) }
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            press = nil
            updateCursor(for: event)
        }
        guard let press else { return }
        if press.handle != nil {
            if press.draggable { interaction?.end() }
        } else if !moved {
            interaction?.click(press.point, 12 / magnification)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        window?.makeFirstResponder(self)
        return interaction?.menu(convert(event.locationInWindow, from: nil), 11 / magnification)
    }

    override func keyDown(with event: NSEvent) {
        let step: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
        switch event.keyCode {
        case 51, 117: interaction?.remove()
        case 123: interaction?.nudge(CGVector(dx: -step, dy: 0))
        case 124: interaction?.nudge(CGVector(dx: step, dy: 0))
        case 125: interaction?.nudge(CGVector(dx: 0, dy: step))
        case 126: interaction?.nudge(CGVector(dx: 0, dy: -step))
        default: super.keyDown(with: event)
        }
    }
}

private final class WalavideoPassiveHostingView: NSHostingView<AnyView> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// 選ぶと、渡された処理を実行するメニュー項目。
final class WalavideoClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func fire() { handler() }
}
