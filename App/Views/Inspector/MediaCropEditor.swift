import AppKit
import AVFoundation
import CoreImage
import SwiftUI
import WalavideoCore

/// The colour part whose image or video is cropped: an object and the name of its colour part.
struct MediaCropTarget: Hashable, Identifiable, Sendable {
    let objectID: UUID
    let target: String
    var id: Self { self }
}

/// The Cockpit Mode sheet around the crop editor. Cancel leaves the colour part as it was; the
/// confirming button keeps the crop (HIG Sheets: a Done button is always paired with Cancel).
struct MediaCropSheet: View {
    let target: MediaCropTarget
    @Bindable var model: EditorModel
    var close: (() -> Void)? = nil
    @State private var crop: MediaCrop?

    var body: some View {
        if close == nil {
            editor.frame(minWidth: 720, idealWidth: 860, minHeight: 480, idealHeight: 600)
        } else {
            editor
        }
    }

    @ViewBuilder
    private var editor: some View {
        if let object = WalavideoAPI.object(target.objectID).value(in: model.project) {
            let bindings = ColorContentBindings(object: WalavideoObjectEditing(model: model, object: object).binding,
                                                target: AnimatedColorTarget(rawValue: target.target), model: model)
            VStack(spacing: 0) {
                MediaCropEditor(media: bindings.media.wrappedValue.media, objectSize: bindings.objectSize,
                                crop: Binding(get: { crop ?? bindings.media.wrappedValue.crop }, set: { crop = $0 }),
                                model: model)
                HStack {
                    Spacer()
                    Button(role: .cancel, action: closeEditor)
                    Button(role: .confirm) {
                        if let crop { bindings.media.wrappedValue.crop = crop }
                        closeEditor()
                    }
                    .keyboardShortcut(.defaultAction)
                }
                .padding(MediaCropEditor.controlInset)
                .background(.bar)
            }
        }
    }

    private func closeEditor() {
        if let close { close() } else { model.mediaCropTarget = nil }
    }
}

/// Crops an image or video for a colour part, as Photos does: the frame in the object's aspect
/// ratio over the source, the outside dimmed, corner handles, straightening, quarter turns and
/// flips. It edits only the crop it is given, so the Cockpit Mode sheet and Walavi Insight's input
/// field show the same editor.
struct MediaCropEditor: View {
    let media: MediaRef?
    let objectSize: CGSize
    @Binding var crop: MediaCrop
    let model: EditorModel
    @State private var source: CGImage?
    /// The crop as a gesture began, which the gesture changes from.
    @State private var gesture: MediaCrop?
    /// The frame while a corner is dragged; the crop follows when it is let go.
    @State private var dragFrame: CGRect?
    /// Whether a trackpad gesture is under way, for the thirds.
    @State private var interacting = false
    /// Set when a corner is let go, so that the photo moves to the new crop a moment later.
    @State private var settle: MediaCropSettle?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Room around the view's edge so that the corner handles stay reachable there, and below the
    /// frame for the floating controls.
    private static let margin: CGFloat = 24
    private static let controlsRoom: CGFloat = 122

    /// How far the floating controls sit from the editor's edges.
    static let controlInset: CGFloat = 12
    /// The height of the controls in the floating capsule, and the margin around them.
    private static let rowHeight: CGFloat = 24
    private static let rowMargin: CGFloat = 8

    var body: some View {
        // The image reaches the editor's edges and the controls float over it on Liquid Glass
        // (HIG Materials: Liquid Glass is the layer of controls above the content).
        GeometryReader { proxy in
            let layout = layout(in: proxy.size, crop: crop)
            canvas(in: proxy.size, layout: layout)
                .overlay(alignment: .bottomLeading) {
                    controls(layout: layout).padding(Self.controlInset)
                }
        }
        .task(id: media?.token) { source = await Self.preview(of: media, model: model) }
    }

    // MARK: Canvas

    /// As in Photos the frame stays where it is, as large as the view allows, and the photo moves
    /// behind it: the crop's centre is the photo's point under the frame's centre, the zoom sets
    /// how much of the photo the frame takes in, and the straightening turns the photo about the
    /// frame's centre. Nothing here follows anything else, so the view never moves by itself.
    private struct Layout {
        /// The turned source before the straightening, in points on the view.
        var image: CGRect
        var frame: CGRect
        var bounds: CGRect
        /// The source's size after its quarter turns, in pixels, and the frame's aspect ratio.
        var turned: CGSize
        var aspect: CGFloat
    }

    private func layout(in size: CGSize, crop: MediaCrop) -> Layout? {
        guard let source, objectSize.width > 0, objectSize.height > 0 else { return nil }
        let bounds = CGRect(x: Self.margin, y: Self.margin, width: size.width - 2 * Self.margin,
                            height: size.height - Self.margin - Self.controlsRoom)
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let aspect = objectSize.width / objectSize.height
        let width = min(bounds.width, bounds.height * aspect)
        let frame = CGRect(x: bounds.midX - width / 2, y: bounds.midY - width / aspect / 2,
                           width: width, height: width / aspect)
        let raw = CGSize(width: source.width, height: source.height)
        let turned = crop.quarterTurns % 2 == 0 ? raw : CGSize(width: raw.height, height: raw.width)
        let scale = frame.width / MediaTextureLayout.frameSize(sourceSize: turned, aspect: aspect, zoom: crop.zoom).width
        let image = CGRect(x: frame.midX - crop.centerX * turned.width * scale,
                           y: frame.midY - crop.centerY * turned.height * scale,
                           width: turned.width * scale, height: turned.height * scale)
        return Layout(image: image, frame: frame, bounds: bounds, turned: turned, aspect: aspect)
    }

    @ViewBuilder
    private func canvas(in size: CGSize, layout: Layout?) -> some View {
        if let source, let layout {
            ZStack {
                // The OS's scroll view pans and zooms the photo: a two-finger scroll, the pinch, the
                // wheel, the drag and the coasting are all its own (SwiftUI's ScrollView does not
                // zoom). The crop is read from it, and it is set from the crop.
                MediaCropScroller(
                    source: source, token: media?.token, crop: crop, turned: layout.turned, aspect: layout.aspect,
                    frame: layout.frame, cornerReach: Self.cornerReach, extends: crop.extensionMethod != nil,
                    // With Reduce Motion the extension stays still (HIG Accessibility: Motion).
                    animates: !reduceMotion, settle: settle, settleFrame: { dragFrame = $0 },
                    change: { centerX, centerY, zoom in
                        crop.centerX = centerX
                        crop.centerY = centerY
                        crop.zoom = zoom
                    },
                    rotate: { degrees in
                        // AppKit's rotation is counterclockwise; the straightening is clockwise.
                        crop.rotationDegrees = min(45, max(-45, crop.rotationDegrees - Double(degrees)))
                    },
                    corner: { start, location, ended in pointer(from: start, to: location, ended: ended, in: size) },
                    interacting: { interacting = $0 })
                MediaCropFrame(rect: dragFrame ?? layout.frame, showsGrid: gesture != nil || interacting)
            }
            .frame(width: size.width, height: size.height)
        } else {
            Color.clear
        }
    }

    /// Dragging a corner of the frame resizes the frame, smaller or larger, with the opposite
    /// corner held still; letting it go, the view follows a moment later, the part of the photo in
    /// the frame growing or shrinking to fill the full frame again.
    private func pointer(from startLocation: CGPoint, to location: CGPoint, ended: Bool, in size: CGSize) {
        if ended {
            endDrag(in: size)
            return
        }
        let start = gesture ?? crop
        gesture = start
        guard let begin = layout(in: size, crop: start) else { return }
        let corners = [CGPoint(x: begin.frame.minX, y: begin.frame.minY), CGPoint(x: begin.frame.maxX, y: begin.frame.minY),
                       CGPoint(x: begin.frame.maxX, y: begin.frame.maxY), CGPoint(x: begin.frame.minX, y: begin.frame.maxY)]
        // The corner under the pointer when the drag began, and the one opposite it.
        let grabbed = corners.min { hypot($0.x - startLocation.x, $0.y - startLocation.y)
            < hypot($1.x - startLocation.x, $1.y - startLocation.y) }!
        let anchor = CGPoint(x: begin.frame.midX * 2 - grabbed.x, y: begin.frame.midY * 2 - grabbed.y)
        let signX: CGFloat = grabbed.x > anchor.x ? 1 : -1, signY: CGFloat = grabbed.y > anchor.y ? 1 : -1
        let aspect = begin.frame.width / begin.frame.height
        // The frame may grow, taking in more of the photo, as far as the view's edge.
        let area = CGRect(origin: .zero, size: size).insetBy(dx: 8, dy: 8)
        let room = min(signX > 0 ? area.maxX - anchor.x : anchor.x - area.minX,
                       (signY > 0 ? area.maxY - anchor.y : anchor.y - area.minY) * aspect)
        let width = min(max(signX * (location.x - anchor.x), signY * (location.y - anchor.y) * aspect,
                            2 * Self.cornerReach), room)
        dragFrame = CGRect(x: signX > 0 ? anchor.x : anchor.x - width, y: signY > 0 ? anchor.y : anchor.y - width / aspect,
                           width: width, height: width / aspect)
    }

    private func endDrag(in size: CGSize) {
        defer { gesture = nil }
        // The crop as it is now: the photo may have been drawn back while the corner was held.
        let start = crop
        guard let rect = dragFrame, gesture != nil, let begin = layout(in: size, crop: start) else {
            dragFrame = nil
            return
        }
        // The crop that shows what the smaller frame took in, in the full frame.
        var next = start
        let shift = CGPoint(x: rect.midX - begin.frame.midX, y: rect.midY - begin.frame.midY)
            .applying(CGAffineTransform(rotationAngle: -start.rotationDegrees * .pi / 180))
        next.centerX = start.centerX + shift.x / begin.image.width
        next.centerY = start.centerY + shift.y / begin.image.height
        next.zoom = start.zoom * Double(begin.frame.width / rect.width)
        // The crop is the new one at once; the scroll view moves the photo and the frame to it a
        // moment later (at once with Reduce Motion), and clears the frame it was let go at.
        settle = MediaCropSettle(from: rect, delay: reduceMotion ? 0 : 0.25, duration: reduceMotion ? 0 : 0.4)
        crop = next
    }

    /// How close to a corner a drag starts to take the corner handle.
    private static let cornerReach: CGFloat = 16

    // MARK: Controls

    private func controls(layout: Layout?) -> some View {
        GlassEffectContainer(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                if let layout {
                    HStack(spacing: 12) {
                        frameField(WStrings.cropSizeX, \.size.width, in: layout, changesSize: true)
                        frameField(WStrings.cropSizeY, \.size.height, in: layout, changesSize: true)
                        frameField(WStrings.cropPositionX, \.origin.x, in: layout)
                        frameField(WStrings.cropPositionY, \.origin.y, in: layout)
                    }
                    .frame(height: Self.rowHeight)
                    .padding(.horizontal, Self.rowMargin + Self.rowHeight / 2)
                    .padding(.vertical, Self.rowMargin)
                    .glassEffect(.clear, in: .capsule)
                }
                orientationControls
                    .padding(Self.rowMargin)
                    .glassEffect(.clear, in: .capsule)
            }
        }
        .environment(\.colorScheme, .dark)
    }

    private var orientationControls: some View {
        HStack(spacing: 12) {
            // Each icon has a square of the controls' own height, so that the first sits on the
            // centre of the capsule's end and the icons are spaced evenly.
            Button { crop.quarterTurns = (crop.quarterTurns + 3) % 4 } label: { Image(systemName: "rotate.left") }
                .accessibilityLabel(WStrings.rotateLeft90).help(WStrings.rotateLeft90)
                .frame(width: Self.rowHeight, height: Self.rowHeight)
            Button { crop.quarterTurns = (crop.quarterTurns + 1) % 4 } label: { Image(systemName: "rotate.right") }
                .accessibilityLabel(WStrings.rotateRight90).help(WStrings.rotateRight90)
                .frame(width: Self.rowHeight, height: Self.rowHeight)
            Button { crop.flipsHorizontally.toggle() } label: {
                Image(systemName: "arrow.left.and.right.righttriangle.left.righttriangle.right")
            }
            .accessibilityLabel(WStrings.flipHorizontal).help(WStrings.flipHorizontal)
            .frame(width: Self.rowHeight, height: Self.rowHeight)
            Button { crop.flipsVertically.toggle() } label: {
                Image(systemName: "arrow.up.and.down.righttriangle.up.righttriangle.down")
            }
            .accessibilityLabel(WStrings.flipVertical).help(WStrings.flipVertical)
            .frame(width: Self.rowHeight, height: Self.rowHeight)
            // The shared numeric row: its slider, field and stepper are one control for the one value.
            WNumericRow(title: WStrings.rotation, value: $crop.rotationDegrees, suffix: "°",
                        format: .number.precision(.fractionLength(0...1)), sliderRange: -45...45,
                        minimumExclusive: Double(-45).nextDown, maximumExclusive: Double(45).nextUp, showsTitle: false)
                .frame(width: 280)
            Toggle(WStrings.expandEdges, isOn: Binding(get: { crop.extensionMethod != nil },
                                                       set: { crop.extensionMethod = $0 ? .edges : nil }))
                .toggleStyle(.switch)
                .fixedSize()
        }
        .buttonStyle(.borderless)
        .frame(height: Self.rowHeight)
    }

    private func sourceFrame(in layout: Layout, turn: CGAffineTransform) -> CGRect {
        let size = MediaTextureLayout.frameSize(sourceSize: layout.turned, aspect: layout.aspect, zoom: crop.zoom)
        let center = CGPoint(x: crop.centerX * layout.turned.width, y: crop.centerY * layout.turned.height)
            .applying(turn)
        return CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2,
                      width: size.width, height: size.height)
    }

    private func frameField(_ title: String, _ component: WritableKeyPath<CGRect, CGFloat>,
                            in layout: Layout, changesSize: Bool = false) -> some View {
        let turn = CGAffineTransform(rotationAngle: crop.rotationDegrees * .pi / 180)
        let value = Binding<Double>(
            get: { Double(sourceFrame(in: layout, turn: turn)[keyPath: component]) },
            set: { number in
                var frame = sourceFrame(in: layout, turn: turn)
                var next = crop
                if changesSize {
                    let zoom = crop.zoom * Double(frame[keyPath: component]) / number
                    next.zoom = min(MediaCropScroller.zoomRange.upperBound, max(MediaCropScroller.zoomRange.lowerBound, zoom))
                    frame.size = MediaTextureLayout.frameSize(sourceSize: layout.turned, aspect: layout.aspect, zoom: next.zoom)
                } else {
                    frame[keyPath: component] = CGFloat(number)
                }
                let center = CGPoint(x: frame.midX, y: frame.midY).applying(turn.inverted())
                guard center.x.isFinite, center.y.isFinite else { return }
                next.centerX = center.x / layout.turned.width
                next.centerY = center.y / layout.turned.height
                crop = next
            }
        )
        return HStack(spacing: 4) {
            Text(title).accessibilityHidden(true)
            WalavideoNumberField(title, value: value,
                                 format: .init(number: .number.precision(.fractionLength(0...1))),
                                 suffix: "px", requiresPositive: changesSize)
                .frame(width: 64)
        }
    }

    // MARK: Source

    /// The image, or a video's first frame, the editor shows.
    private static func preview(of media: MediaRef?, model: EditorModel) async -> CGImage? {
        guard let media, let url = model.resolvedURL(for: media) else { return nil }
        if media.kind == .video {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            return try? await generator.image(at: .zero).image
        }
        guard let image = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(image, 0, nil)
    }
}

/// How the view settles into the crop a moment after a corner of the frame is let go: the frame
/// that was dragged grows or shrinks into the full frame, and the photo moves with it, so that
/// what is in the frame stays the same on the way.
struct MediaCropSettle: Equatable {
    let id = UUID()
    /// The frame as it was let go.
    let from: CGRect
    let delay: TimeInterval
    let duration: TimeInterval
}

/// The photo and its pan and zoom, kept by the OS's own scroll view (NSScrollView), which gives the
/// two-finger scroll, the pinch about the fingers, the wheel, the coasting and the magnification
/// limits with no code of ours. The scroll view fills the editor and holds a document as large as
/// the photo can be framed; the frame is fixed, so the document point under the frame's centre is
/// the crop's centre and the magnification is the crop's zoom. The photo is a Core Animation layer
/// in that document, turned by its quarter turns, flips and straightening, with its extension as
/// layers around it, so everything moves and scales with the photo and nothing is drawn per frame.
struct MediaCropScroller: NSViewRepresentable {
    var source: CGImage
    var token: UUID?
    var crop: MediaCrop
    /// The source's size after its quarter turns, and the frame's aspect ratio.
    var turned: CGSize
    var aspect: CGFloat
    /// The fixed frame on the editor, from the top left, and how near a corner takes it.
    var frame: CGRect
    var cornerReach: CGFloat
    /// Whether the extension shows around the photo, and whether it moves.
    var extends: Bool
    var animates: Bool
    /// Set when a corner is let go: the view moves to the crop after a moment, rather than at once.
    var settle: MediaCropSettle?
    /// The frame on the way, and nil once it is back: the scroll view moves the photo by the same
    /// progress, so the two cannot part.
    var settleFrame: (CGRect?) -> Void
    /// What the scroll view shows now, as the crop's centre and zoom.
    var change: (_ centerX: Double, _ centerY: Double, _ zoom: Double) -> Void
    /// A twist, in degrees counterclockwise: scroll views do not turn their content.
    var rotate: (CGFloat) -> Void
    /// A drag from a corner of the frame: where it began, where it is, and whether it ended.
    var corner: (CGPoint, CGPoint, Bool) -> Void
    /// Whether a gesture is under way, for the thirds.
    var interacting: (Bool) -> Void

    func makeNSView(context: Context) -> ScrollView { ScrollView() }

    func updateNSView(_ view: ScrollView, context: Context) { view.show(self) }

    /// The frame's corners from the top left.
    var corners: [CGPoint] {
        [CGPoint(x: frame.minX, y: frame.minY), CGPoint(x: frame.maxX, y: frame.minY),
         CGPoint(x: frame.maxX, y: frame.maxY), CGPoint(x: frame.minX, y: frame.maxY)]
    }

    /// Where the frame and the photo are at `progress` (0 to 1, eased) on the way from the frame as
    /// it was let go (`rect`) to the full frame. The frame moves in a straight line; the photo is
    /// scaled as the frame is, about `kept`, the document point under the rect's centre, which
    /// ends under the full frame's centre, so what shows in the frame is the same at every step.
    /// `magnification` is the photo's at the start.
    static func settleStep(from rect: CGRect, to full: CGRect, kept: CGPoint, magnification: CGFloat,
                           progress t: Double) -> (frame: CGRect, magnification: CGFloat, point: CGPoint) {
        let eased = CGFloat(t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2)
        let frame = CGRect(x: rect.minX + (full.minX - rect.minX) * eased, y: rect.minY + (full.minY - rect.minY) * eased,
                           width: rect.width + (full.width - rect.width) * eased,
                           height: rect.height + (full.height - rect.height) * eased)
        let scale = magnification * frame.width / rect.width
        return (frame, scale, CGPoint(x: kept.x - (frame.midX - full.midX) / scale, y: kept.y - (frame.midY - full.midY) / scale))
    }

    /// How far out the photo can be framed, and in: the frame takes in up to this many times the
    /// photo's width, or down to this fraction of the framing at a zoom of one.
    private static let reach: CGFloat = 20
    static let zoomRange: ClosedRange<Double> = (1.0 / 50)...50
    /// How near the view's edge a corner is held to draw the photo back, and how much of its size
    /// is left after a second of it.
    private static let edge: CGFloat = 20
    private static let drawBack = 0.55

    final class ScrollView: NSScrollView {
        private var input: MediaCropScroller?
        /// The document: its size is what the photo can be framed in; it holds the photo's layers.
        private let space = Space()
        /// Above zero while the scroll view is being set, whose own changes are not the person's.
        private var applying = 0
        private var drag: (window: CGPoint, origin: CGPoint)?
        private var cornerStart: CGPoint?
        /// While a corner is held at the view's edge, the photo is drawn back about the opposite corner.
        private var pushing: Task<Void, Never>?
        private var pointer = CGPoint.zero
        private var settling: Task<Void, Never>?
        private var lastSettle: UUID?

        init() {
            super.init(frame: .zero)
            drawsBackground = false
            hasHorizontalScroller = false
            hasVerticalScroller = false
            borderType = .noBorder
            allowsMagnification = true
            usesPredominantAxisScrolling = false
            documentView = space
            contentView.postsBoundsChangedNotifications = true
            // Observers that name this object are removed with it.
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(clipChanged), name: NSView.boundsDidChangeNotification, object: contentView)
            for name in [NSScrollView.willStartLiveScrollNotification, NSScrollView.willStartLiveMagnifyNotification] {
                center.addObserver(self, selector: #selector(gestureBegan), name: name, object: self)
            }
            for name in [NSScrollView.didEndLiveScrollNotification, NSScrollView.didEndLiveMagnifyNotification] {
                center.addObserver(self, selector: #selector(gestureEnded), name: name, object: self)
            }
        }

        @objc private func clipChanged() { read() }
        @objc private func gestureBegan() { input?.interacting(true) }
        @objc private func gestureEnded() { input?.interacting(false) }

        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        /// The document, and what the crop makes of the scroll view: the magnification, and the
        /// document point under the frame's centre. The document holds the photo turned by the
        /// straightening in the view's own axes, so that scrolling needs no turning.
        private func target(_ input: MediaCropScroller) -> (document: CGSize, scale: CGFloat, magnification: CGFloat, point: CGPoint) {
            let angle = input.crop.rotationDegrees * .pi / 180
            let box = CGSize(width: abs(input.turned.width * cos(angle)) + abs(input.turned.height * sin(angle)),
                             height: abs(input.turned.width * sin(angle)) + abs(input.turned.height * cos(angle)))
            // At a zoom of one the frame takes in the largest part of the photo of its aspect ratio.
            let full = MediaTextureLayout.frameSize(sourceSize: input.turned, aspect: input.aspect, zoom: 1).width
            let document = CGSize(width: box.width * 2 * MediaCropScroller.reach, height: box.height * 2 * MediaCropScroller.reach)
            let scale = input.frame.width / full
            // The photo's centre is the document's centre.
            let offset = CGPoint(x: (input.crop.centerX - 0.5) * input.turned.width,
                                 y: (input.crop.centerY - 0.5) * input.turned.height).applying(turn)
            return (document, scale, scale * CGFloat(input.crop.zoom),
                    CGPoint(x: document.width / 2 + offset.x, y: document.height / 2 + offset.y))
        }

        private var turn: CGAffineTransform {
            CGAffineTransform(rotationAngle: (input?.crop.rotationDegrees ?? 0) * .pi / 180)
        }

        /// The scroll view shows the crop.
        func show(_ input: MediaCropScroller) {
            self.input = input
            guard input.frame.width > 0, input.turned.width > 0, input.turned.height > 0 else { return }
            let target = target(input)
            space.show(source: input.source, token: input.token, crop: input.crop, document: target.document,
                       extends: input.extends, animates: input.animates)
            if let settle = input.settle, settle.id != lastSettle {
                lastSettle = settle.id
                move(to: target, input: input, settle: settle)
            } else if settling == nil {
                apply(target, input: input)
            }
        }

        private func apply(_ target: (document: CGSize, scale: CGFloat, magnification: CGFloat, point: CGPoint), input: MediaCropScroller) {
            applying += 1
            defer { applying -= 1 }
            if space.frame.size != target.document { space.frame = CGRect(origin: .zero, size: target.document) }
            // The limits must never cross (the maximum is at least the minimum, or AppKit raises an
            // exception), so the one that is moving away from the other goes first.
            let (low, high) = (target.scale * MediaCropScroller.zoomRange.lowerBound,
                               target.scale * MediaCropScroller.zoomRange.upperBound)
            if high >= maxMagnification {
                maxMagnification = high
                minMagnification = low
            } else {
                minMagnification = low
                maxMagnification = high
            }
            place(magnification: target.magnification, point: target.point, input: input)
        }

        /// The magnification, and the document point under the frame's centre.
        private func place(magnification: CGFloat, point: CGPoint, input: MediaCropScroller) {
            if abs(self.magnification - magnification) > 1e-9 { self.magnification = magnification }
            let origin = CGPoint(x: point.x - input.frame.midX / magnification, y: point.y - input.frame.midY / magnification)
            if abs(contentView.bounds.origin.x - origin.x) > 1e-6 || abs(contentView.bounds.origin.y - origin.y) > 1e-6 {
                contentView.scroll(to: origin)
                reflectScrolledClipView(contentView)
            }
        }

        /// The view moves to the crop after a moment, easing in and out, as Photos settles the crop.
        /// The frame goes from the rect it was let go at to the full frame in a straight line, and
        /// the photo moves with it: it is scaled as the frame is, about the document point that was
        /// under the rect's centre, which ends under the frame's centre. What shows in the frame
        /// is the same at every step, so the two stay together.
        private func move(to target: (document: CGSize, scale: CGFloat, magnification: CGFloat, point: CGPoint),
                          input: MediaCropScroller, settle: MediaCropSettle) {
            let frame = input.frame, rect = settle.from
            guard settle.duration > 0, rect.width > 0 else {
                apply(target, input: input)
                input.settleFrame(nil)
                return
            }
            let start = (magnification: magnification,
                         point: CGPoint(x: contentView.bounds.origin.x + frame.midX / magnification,
                                        y: contentView.bounds.origin.y + frame.midY / magnification))
            let kept = CGPoint(x: start.point.x + (rect.midX - frame.midX) / start.magnification,
                               y: start.point.y + (rect.midY - frame.midY) / start.magnification)
            let begin = CACurrentMediaTime() + settle.delay
            settling?.cancel()
            settling = Task { @MainActor [weak self] in
                var t = 0.0
                while t < 1 {
                    try? await Task.sleep(for: .milliseconds(16))
                    guard let self, !Task.isCancelled else { return }
                    t = min(1, max(0, (CACurrentMediaTime() - begin) / settle.duration))
                    let step = MediaCropScroller.settleStep(from: rect, to: frame, kept: kept,
                                                            magnification: start.magnification, progress: t)
                    self.applying += 1
                    self.place(magnification: step.magnification, point: step.point, input: input)
                    self.applying -= 1
                    input.settleFrame(t < 1 ? step.frame : nil)
                }
                self?.settling = nil
                if let self { self.apply(target, input: input) }
            }
        }

        /// The scroll view's own layout, when its size changes, moves what it shows; the crop is
        /// the truth, so it is shown again.
        override func setFrameSize(_ newSize: NSSize) {
            applying += 1
            super.setFrameSize(newSize)
            applying -= 1
            if let input { show(input) }
        }

        override func tile() {
            applying += 1
            super.tile()
            applying -= 1
        }

        private func read() {
            guard applying == 0, settling == nil else { return }
            publish()
        }

        /// The crop that the scroll view shows now.
        private func publish() {
            guard let input, input.frame.width > 0 else { return }
            let target = target(input)
            let origin = contentView.bounds.origin
            let point = CGPoint(x: origin.x + input.frame.midX / magnification, y: origin.y + input.frame.midY / magnification)
            let offset = CGPoint(x: point.x - target.document.width / 2, y: point.y - target.document.height / 2)
                .applying(turn.inverted())
            input.change(Double(0.5 + offset.x / input.turned.width), Double(0.5 + offset.y / input.turned.height),
                         Double(magnification / target.scale))
        }

        /// As in Photos, a corner held against the view's edge makes room to go on: while it is
        /// there, the photo is drawn back, a little at a time, about the opposite corner, which
        /// stays where it is on the view. The frame stays where the pointer holds it, so the part
        /// of the photo in it grows, gradually, until the photo is as far back as it can go.
        private func pushAtTheEdge(grabbed: CGPoint, input: MediaCropScroller) {
            let frame = input.frame
            let anchor = CGPoint(x: frame.midX * 2 - grabbed.x, y: frame.midY * 2 - grabbed.y)
            let (right, down) = (grabbed.x > anchor.x, grabbed.y > anchor.y)
            pushing?.cancel()
            pushing = Task { @MainActor [weak self] in
                var last = CACurrentMediaTime()
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(16))
                    guard let self, !Task.isCancelled, let input = self.input else { return }
                    let now = CACurrentMediaTime()
                    let elapsed = now - last
                    last = now
                    let at = self.pointer
                    let touching = (right ? at.x > self.bounds.width - MediaCropScroller.edge : at.x < MediaCropScroller.edge)
                        || (down ? at.y > self.bounds.height - MediaCropScroller.edge : at.y < MediaCropScroller.edge)
                    guard touching, self.magnification > self.minMagnification * 1.001 else { continue }
                    let before = self.magnification
                    let after = max(self.minMagnification, before * CGFloat(pow(MediaCropScroller.drawBack, elapsed)))
                    // The document point under the corner that is held still stays under it.
                    let held = CGPoint(x: self.contentView.bounds.origin.x + anchor.x / before,
                                       y: self.contentView.bounds.origin.y + anchor.y / before)
                    self.applying += 1
                    self.place(magnification: after,
                               point: CGPoint(x: held.x - (anchor.x - frame.midX) / after,
                                              y: held.y - (anchor.y - frame.midY) / after), input: input)
                    self.applying -= 1
                    self.publish()
                }
            }
        }

        // MARK: Pointer and twist

        /// The pointer on the editor, from the top left. A scroll view whose document is flipped is
        /// flipped itself, so its own coordinates already run down from the top.
        private func editorPoint(_ event: NSEvent) -> CGPoint {
            let point = convert(event.locationInWindow, from: nil)
            return isFlipped ? point : CGPoint(x: point.x, y: bounds.height - point.y)
        }

        override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }

        override func mouseDown(with event: NSEvent) {
            let point = editorPoint(event)
            if let input, let grabbed = input.corners.first(where: { hypot($0.x - point.x, $0.y - point.y) <= input.cornerReach }) {
                cornerStart = point
                pointer = point
                input.corner(point, point, false)
                pushAtTheEdge(grabbed: grabbed, input: input)
            } else {
                drag = (event.locationInWindow, contentView.bounds.origin)
                input?.interacting(true)
                NSCursor.closedHand.set()
            }
        }

        /// A press and drag moves the photo, which follows the pointer.
        override func mouseDragged(with event: NSEvent) {
            if let cornerStart {
                pointer = editorPoint(event)
                input?.corner(cornerStart, pointer, false)
            } else if let drag {
                let moved = CGPoint(x: event.locationInWindow.x - drag.window.x, y: event.locationInWindow.y - drag.window.y)
                contentView.scroll(to: CGPoint(x: drag.origin.x - moved.x / magnification,
                                               y: drag.origin.y + moved.y / magnification))
                reflectScrolledClipView(contentView)
            }
        }

        override func mouseUp(with event: NSEvent) {
            if let cornerStart {
                pushing?.cancel()
                pushing = nil
                input?.corner(cornerStart, editorPoint(event), true)
                self.cornerStart = nil
            } else if drag != nil {
                drag = nil
                input?.interacting(false)
                NSCursor.openHand.set()
            }
        }

        override func rotate(with event: NSEvent) {
            input?.rotate(CGFloat(event.rotation))
            input?.interacting(!(event.phase.contains(.ended) || event.phase.contains(.cancelled)))
        }

        /// A double tap would frame the whole document; the crop has no such view.
        override func smartMagnify(with event: NSEvent) {}
    }

    /// The document: the photo's layer, turned about its centre, and around it the layers that
    /// extend its edges. Core Animation draws and scales them; nothing is rendered per frame.
    /// The extension is made once from a small, blurred, brightened copy of the photo, as Apple
    /// advises for Core Image: a small image does the blurring, and the layers stretch it.
    final class Space: NSView {
        override var isFlipped: Bool { true }

        private let group = CALayer()
        private let photo = CALayer()
        /// The edge rows and columns stretched outwards, then the four corners.
        private let edges = (0..<8).map { _ in CALayer() }
        private let clouds = (0..<3).map { _ in CALayer() }
        private var made: (token: UUID?, size: CGSize)?
        private var moving: Bool?

        init() {
            super.init(frame: .zero)
            wantsLayer = true
            layerContentsRedrawPolicy = .never
            edges.forEach { group.addSublayer($0) }
            clouds.forEach { group.addSublayer($0) }
            group.addSublayer(photo)
            layer?.addSublayer(group)
            photo.contentsGravity = .resize
            photo.minificationFilter = .trilinear
            photo.preferredDynamicRange = .high
            for layer in edges + clouds {
                layer.contentsGravity = .resize
                layer.preferredDynamicRange = .high
                // Their edges are not feathered, and they overlap, so no seam shows where they meet.
                layer.edgeAntialiasingMask = []
            }
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        func show(source: CGImage, token: UUID?, crop: MediaCrop, document: CGSize, extends: Bool, animates: Bool) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            let size = CGSize(width: source.width, height: source.height)
            if made?.token != token || made?.size != size {
                made = (token, size)
                make(from: source, size: size)
            }
            group.bounds = CGRect(origin: .zero, size: size)
            group.position = CGPoint(x: document.width / 2, y: document.height / 2)
            // The flips come first, then the quarter turns and the straightening, clockwise.
            let angle = CGFloat(crop.quarterTurns % 4) * .pi / 2 + crop.rotationDegrees * .pi / 180
            group.transform = CATransform3DMakeAffineTransform(
                CGAffineTransform(scaleX: crop.flipsHorizontally ? -1 : 1, y: crop.flipsVertically ? -1 : 1)
                    .concatenating(CGAffineTransform(rotationAngle: angle)))
            photo.frame = group.bounds
            for layer in edges + clouds { layer.isHidden = !extends }
            if moving != (extends && animates) {
                moving = extends && animates
                drift(on: extends && animates, size: size)
            }
        }

        /// The photo's contents, and the extension made from it.
        private func make(from source: CGImage, size: CGSize) {
            photo.contents = source
            let far = max(size.width, size.height) * 40
            guard let glow = Self.glow(of: source) else { return }
            // The glow has a margin of its edge colours, `pad` texels wide, around it. A row or
            // column of it reaches that far past the photo into the corners, in the corner's own
            // colour, so that where a corner layer and a row or column of the turned extension meet,
            // both are the same colour and no seam can show.
            let pad = Self.padding
            let (w, h) = (glow.width - 2 * pad, glow.height - 2 * pad)
            let unit = CGSize(width: size.width / CGFloat(w), height: size.height / CGFloat(h))
            let reach = CGSize(width: CGFloat(pad) * unit.width, height: CGFloat(pad) * unit.height)
            let frames = [CGRect(x: -reach.width, y: -far, width: size.width + 2 * reach.width, height: far + 1),
                          CGRect(x: -reach.width, y: size.height - 1, width: size.width + 2 * reach.width, height: far + 1),
                          CGRect(x: -far, y: -reach.height, width: far + 1, height: size.height + 2 * reach.height),
                          CGRect(x: size.width - 1, y: -reach.height, width: far + 1, height: size.height + 2 * reach.height),
                          CGRect(x: -far, y: -far, width: far, height: far),
                          CGRect(x: size.width, y: -far, width: far, height: far),
                          CGRect(x: size.width, y: size.height, width: far, height: far),
                          CGRect(x: -far, y: size.height, width: far, height: far)]
            for (layer, frame) in zip(edges, frames) { layer.frame = frame }
            let (full, rows, columns) = (glow.width, pad + h - 1, pad + w - 1)
            let parts = [CGRect(x: 0, y: pad, width: full, height: 1), CGRect(x: 0, y: rows, width: full, height: 1),
                         CGRect(x: pad, y: 0, width: 1, height: glow.height), CGRect(x: columns, y: 0, width: 1, height: glow.height),
                         CGRect(x: pad, y: pad, width: 1, height: 1), CGRect(x: columns, y: pad, width: 1, height: 1),
                         CGRect(x: columns, y: rows, width: 1, height: 1), CGRect(x: pad, y: rows, width: 1, height: 1)]
            for (layer, part) in zip(edges, parts) {
                // A cropped image loses its headroom tag, which is given again.
                layer.contents = glow.cropping(to: part).flatMap { CGImageCreateCopyWithContentHeadroom(2, $0) }
            }
            // Stretched, an image's last half texel blends with the clear beyond it; the rows and
            // columns leave it out, and the corners, one texel, are stretched without blending.
            let half = CGSize(width: 0.5 / CGFloat(full), height: 0.5 / CGFloat(glow.height))
            edges[0].contentsRect = CGRect(x: half.width, y: 0, width: 1 - 2 * half.width, height: 1)
            edges[1].contentsRect = edges[0].contentsRect
            edges[2].contentsRect = CGRect(x: 0, y: half.height, width: 1, height: 1 - 2 * half.height)
            edges[3].contentsRect = edges[2].contentsRect
            for corner in edges[4...] { corner.magnificationFilter = .nearest }
            let cloudSide = max(size.width, size.height) * 4
            for (index, layer) in clouds.enumerated() {
                layer.bounds = CGRect(x: 0, y: 0, width: cloudSide, height: cloudSide)
                layer.position = CGPoint(x: size.width / 2, y: size.height / 2)
                layer.contents = Self.cloud(seed: index)
            }
        }

        /// The clouds go round and fade in and out, slowly, over the photo's own coordinates, so that
        /// the light in the extension moves gently and stays with the photo. Each cloud goes round a
        /// closed path at a constant speed, never stopping or turning back, and fades up and down
        /// smoothly on its own time; three of them, none in step, make the light change shape as it
        /// goes. Core Animation runs them.
        private func drift(on: Bool, size: CGSize) {
            let reach = max(size.width, size.height)
            let centre = CGPoint(x: size.width / 2, y: size.height / 2)
            // Seconds for a round, for a fade up and down, and the path's half width and height.
            let rounds = [53.0, 67.0, 83.0], fades = [19.0, 23.0, 29.0]
            let radii = [CGSize(width: 0.35, height: 0.2), CGSize(width: 0.25, height: 0.3), CGSize(width: 0.3, height: 0.25)]
            for (index, layer) in clouds.enumerated() {
                layer.removeAllAnimations()
                layer.opacity = 0.5
                guard on else { continue }
                let path = CGPath(ellipseIn: CGRect(x: centre.x - radii[index].width * reach, y: centre.y - radii[index].height * reach,
                                                    width: 2 * radii[index].width * reach, height: 2 * radii[index].height * reach),
                                  transform: nil)
                let round = CAKeyframeAnimation(keyPath: "position")
                round.path = path
                // Constant speed along the path.
                round.calculationMode = .paced
                round.duration = rounds[index]
                // Each starts at a different place on its path.
                round.timeOffset = rounds[index] * Double(index) / 3
                let fade = CAKeyframeAnimation(keyPath: "opacity")
                fade.values = [0.0, 1.0, 0.0]
                fade.keyTimes = [0, 0.5, 1]
                fade.timingFunctions = [CAMediaTimingFunction(name: .easeInEaseOut), CAMediaTimingFunction(name: .easeInEaseOut)]
                fade.duration = fades[index]
                fade.timeOffset = fades[index] * Double(index) / 3
                for animation in [round, fade] { animation.repeatCount = .infinity }
                layer.add(round, forKey: "round")
                layer.add(fade, forKey: "fade")
            }
        }

        private static let context = CIContext()
        /// How many texels of the glow's edge colours are kept around it.
        static let padding = 4

        /// A small copy of the photo, blurred and a little brighter than it, as the light of the
        /// extension, with room above one for an HDR display.
        private static func glow(of source: CGImage) -> CGImage? {
            let image = CIImage(cgImage: source)
            let scale = min(1, 64 / max(image.extent.width, image.extent.height))
            // Core Image treats what is beyond an image as clear, which would leave the scaled
            // image's edge pixels part clear; its own edge colours are put beyond it first.
            let scaled = image.clampedToExtent()
                .applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1])
            // Whole pixels inside the scaled image.
            let area = CGRect(x: 0, y: 0, width: max(2, (image.extent.width * scale).rounded(.down)),
                              height: max(2, (image.extent.height * scale).rounded(.down)))
            let glow = scaled.cropped(to: area).clampedToExtent().applyingGaussianBlur(sigma: 1.5)
                .applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: 0.5])
            // Its edge colours go on a few texels past it.
            guard let space = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3),
                  let output = context.createCGImage(glow, from: area.insetBy(dx: -CGFloat(padding), dy: -CGFloat(padding)),
                                                     format: .RGBAh, colorSpace: space) else { return nil }
            return CGImageCreateCopyWithContentHeadroom(2, output)
        }

        /// Soft white clouds on clear: a coarse grid of random values, smoothly interpolated, with
        /// only the higher values left as faint patches. Each seed makes its own clouds.
        static func cloud(seed: Int) -> CGImage? { clouds[seed % clouds.count] }

        private static let clouds: [CGImage?] = (0..<3).map { index in
            let grid = 5, side = 128
            var state: UInt64 = 0x9E37_79B9_7F4A_7C15 &+ UInt64(index) &* 0xD1B5_4A32_D192_ED03
            let values: [Double] = (0..<grid * grid).map { _ in
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return Double(state >> 33) / Double(1 << 31)
            }
            // A smooth step, with a gentle slope at both ends, so that the patches have no corners.
            func smooth(_ t: Double) -> Double { t * t * t * (t * (t * 6 - 15) + 10) }
            var pixels = [UInt8](repeating: 0, count: side * side * 4)
            for y in 0..<side {
                for x in 0..<side {
                    let gx = Double(x) / Double(side) * Double(grid), gy = Double(y) / Double(side) * Double(grid)
                    let x0 = Int(gx) % grid, y0 = Int(gy) % grid, x1 = (x0 + 1) % grid, y1 = (y0 + 1) % grid
                    let tx = smooth(gx - gx.rounded(.down)), ty = smooth(gy - gy.rounded(.down))
                    let top = values[y0 * grid + x0] * (1 - tx) + values[y0 * grid + x1] * tx
                    let bottom = values[y1 * grid + x0] * (1 - tx) + values[y1 * grid + x1] * tx
                    let value = top * (1 - ty) + bottom * ty
                    // Premultiplied white: every channel is the alpha.
                    let alpha = UInt8(smooth(min(1, max(0, (value - 0.35) * 2))) * 0.3 * 255)
                    let offset = (y * side + x) * 4
                    pixels[offset] = alpha
                    pixels[offset + 1] = alpha
                    pixels[offset + 2] = alpha
                    pixels[offset + 3] = alpha
                }
            }
            return pixels.withUnsafeMutableBytes { buffer in
                CGContext(data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                          space: CGColorSpace(name: CGColorSpace.sRGB)!,
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
            }
        }
    }
}

/// The crop frame: the outside dimmed, a thin edge, corner handles as in Photos, and while the
/// crop is changed the thirds.
private struct MediaCropFrame: View {
    let rect: CGRect
    let showsGrid: Bool

    var body: some View {
        Canvas { context, canvasSize in
            var outside = Path(CGRect(origin: .zero, size: canvasSize))
            outside.addRect(rect)
            context.fill(outside, with: .color(.black.opacity(0.5)), style: FillStyle(eoFill: true))
            context.stroke(Path(rect), with: .color(.white), lineWidth: 1)
            if showsGrid {
                var grid = Path()
                for third in [1.0 / 3, 2.0 / 3] {
                    grid.move(to: CGPoint(x: rect.minX + third * rect.width, y: rect.minY))
                    grid.addLine(to: CGPoint(x: rect.minX + third * rect.width, y: rect.maxY))
                    grid.move(to: CGPoint(x: rect.minX, y: rect.minY + third * rect.height))
                    grid.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + third * rect.height))
                }
                context.stroke(grid, with: .color(.white.opacity(0.6)), lineWidth: 0.5)
            }
            let length = min(20, min(rect.width, rect.height) / 3)
            var corners = Path()
            for (x, y) in [(rect.minX, rect.minY), (rect.maxX, rect.minY), (rect.maxX, rect.maxY), (rect.minX, rect.maxY)] {
                let inward = CGPoint(x: x == rect.minX ? 1 : -1, y: y == rect.minY ? 1 : -1)
                corners.move(to: CGPoint(x: x + inward.x * length, y: y))
                corners.addLine(to: CGPoint(x: x, y: y))
                corners.addLine(to: CGPoint(x: x, y: y + inward.y * length))
            }
            context.stroke(corners, with: .color(.white), style: StrokeStyle(lineWidth: 4, lineCap: .square))
        }
        .allowsHitTesting(false)
    }
}

