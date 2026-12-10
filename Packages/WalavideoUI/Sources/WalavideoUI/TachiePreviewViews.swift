import AppKit
import SwiftUI
import WalavideoCore

public struct Checkerboard: View {
    public static let side: CGFloat = 10
    private static let tile = Image(nsImage: NSImage(size: CGSize(width: 2 * side, height: 2 * side),
                                                    flipped: true) { bounds in
        NSColor.white.setFill()
        let side = bounds.width / 2
        NSRect(x: 0, y: 0, width: side, height: side).fill()
        NSRect(x: side, y: side, width: side, height: side).fill()
        return true
    })
    /// Distance the pattern has moved toward the bottom right.
    var phase: CGFloat

    public init(phase: CGFloat = 0) { self.phase = phase }

    public var body: some View {
        Rectangle().fill(.secondary.opacity(0.14)).mask {
            Canvas { context, size in
                let shift = phase.truncatingRemainder(dividingBy: Self.side * 2)
                context.fill(Path(CGRect(origin: .zero, size: size)),
                             with: .tiledImage(Self.tile, origin: CGPoint(x: shift, y: shift)))
            }
        }
        .background(.background)
    }
}

public struct TachiePreviewFlipControls: View {
    @Binding var horizontal: Bool
    @Binding var vertical: Bool

    public init(horizontal: Binding<Bool>, vertical: Binding<Bool>) {
        _horizontal = horizontal
        _vertical = vertical
    }

    public var body: some View {
        Group {
            Toggle(isOn: $horizontal) {
                Label(WStrings.previewFlipHorizontal, systemImage: "arrow.left.arrow.right")
            }
            Toggle(isOn: $vertical) {
                Label(WStrings.previewFlipVertical, systemImage: "arrow.up.arrow.down")
            }
        }
        .toggleStyle(.button)
        .labelStyle(.iconOnly)
    }
}

/// The centre previews' background keeps moving toward the bottom right, one square a second.
/// It stays still while Reduce Motion is on.
public struct MovingCheckerboard: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init() {}

    public var body: some View {
        TimelineView(.animation(paused: reduceMotion)) { context in
            Checkerboard(phase: context.date.timeIntervalSinceReferenceDate * Checkerboard.side)
        }
    }
}

/// Lets the View menu's Zoom In and Zoom Out reach the preview of the active window.
@MainActor
public final class TachiePreviewZoom {
    fileprivate weak var scrollView: NSScrollView?

    public init() {}

    /// Each step doubles or halves the scale around the centre of the visible part;
    /// the scroll view keeps it between its limits.
    public func zoom(by factor: CGFloat) {
        guard let scrollView else { return }
        let clip = scrollView.contentView
        scrollView.setMagnification(scrollView.magnification * factor,
                                    centeredAt: NSPoint(x: clip.bounds.midX, y: clip.bounds.midY))
    }
}

extension FocusedValues {
    @Entry public var tachiePreviewZoom: TachiePreviewZoom?
}

/// AppKit's scroll view magnifies the image with a pinch between its limits and scrolls it;
/// dragging moves the visible part. The background behind it stays in place.
public struct TachieZoomableImage: NSViewRepresentable {
    let image: NSImage?
    let zoom: TachiePreviewZoom

    public init(image: NSImage?, zoom: TachiePreviewZoom) {
        self.image = image
        self.zoom = zoom
    }

    public func makeNSView(context: Context) -> NSScrollView {
        let scrollView = ScrollView()
        zoom.scrollView = scrollView
        scrollView.drawsBackground = false
        scrollView.hasHorizontalScroller = true
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.allowsMagnification = true
        // The whole image fits at the lower limit.
        scrollView.minMagnification = 1
        scrollView.maxMagnification = 32
        scrollView.contentView.drawsBackground = false
        scrollView.documentView = DocumentView()
        return scrollView
    }

    public func updateNSView(_ scrollView: NSScrollView, context: Context) {
        (scrollView.documentView as? DocumentView)?.imageView.image = image
    }

    /// At the lower limit the document is exactly the visible area, also after a resize.
    final class ScrollView: NSScrollView {
        override func tile() {
            super.tile()
            documentView?.setFrameSize(contentView.frame.size)
        }
    }

    final class DocumentView: NSView {
        let imageView = NSImageView()

        /// A click makes the preview the first responder, so the scroll view's arrow and page keys reach it.
        override var acceptsFirstResponder: Bool { true }

        override init(frame: NSRect) {
            super.init(frame: frame)
            imageView.imageScaling = .scaleProportionallyUpOrDown
            addSubview(imageView)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func setFrameSize(_ size: NSSize) {
            super.setFrameSize(size)
            imageView.frame = bounds.insetBy(dx: 16, dy: 16)
        }

        /// The open hand shows that dragging moves the view; the closed hand shows it while dragging.
        override func resetCursorRects() {
            addCursorRect(visibleRect, cursor: .openHand)
        }

        override func mouseDown(with event: NSEvent) {
            NSCursor.closedHand.push()
        }

        override func mouseUp(with event: NSEvent) {
            NSCursor.pop()
        }

        override func mouseDragged(with event: NSEvent) {
            guard let magnification = enclosingScrollView?.magnification else { return }
            scroll(by: NSSize(width: -event.deltaX / magnification, height: event.deltaY / magnification))
        }

        /// The system's key bindings turn arrow, page, Home and End keys into these commands.
        override func keyDown(with event: NSEvent) {
            interpretKeyEvents([event])
        }

        override func moveUp(_ sender: Any?) { scrollLine(dx: 0, dy: 1) }
        override func moveDown(_ sender: Any?) { scrollLine(dx: 0, dy: -1) }
        override func moveLeft(_ sender: Any?) { scrollLine(dx: -1, dy: 0) }
        override func moveRight(_ sender: Any?) { scrollLine(dx: 1, dy: 0) }
        override func scrollPageUp(_ sender: Any?) { scrollPage(1) }
        override func scrollPageDown(_ sender: Any?) { scrollPage(-1) }
        override func scrollToBeginningOfDocument(_ sender: Any?) { scroll(by: NSSize(width: 0, height: bounds.height)) }
        override func scrollToEndOfDocument(_ sender: Any?) { scroll(by: NSSize(width: 0, height: -bounds.height)) }

        private func scrollLine(dx: CGFloat, dy: CGFloat) {
            guard let scrollView = enclosingScrollView else { return }
            scroll(by: NSSize(width: dx * scrollView.horizontalLineScroll / scrollView.magnification,
                              height: dy * scrollView.verticalLineScroll / scrollView.magnification))
        }

        /// A page keeps the scroll view's page overlap in view.
        private func scrollPage(_ direction: CGFloat) {
            guard let scrollView = enclosingScrollView else { return }
            let height = scrollView.contentView.bounds.height - scrollView.verticalPageScroll / scrollView.magnification
            scroll(by: NSSize(width: 0, height: direction * height))
        }

        /// Moves the visible part by a distance in document points, within the document.
        private func scroll(by distance: NSSize) {
            guard let scrollView = enclosingScrollView else { return }
            let clip = scrollView.contentView
            var bounds = clip.bounds
            bounds.origin.x += distance.width
            bounds.origin.y += distance.height
            clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
            scrollView.reflectScrolledClipView(clip)
        }
    }
}
