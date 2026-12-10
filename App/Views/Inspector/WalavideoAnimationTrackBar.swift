import AppKit
import SwiftUI
import WalavideoCore

/// Click or drag to seek; Option-click adds an internal object point, and Option-drag on one moves it by its UUID.
struct WalavideoAnimationTrackBar: View {
    @Bindable var model: EditorModel
    let object: Object
    @State private var selectedPointID: UUID?

    private var spacing: Binding<WalavideoAnimationSpacingRequest?> {
        Binding(get: {
            model.animationSpacingRequest?.objectID == object.id ? model.animationSpacingRequest : nil
        }, set: { model.animationSpacingRequest = $0 })
    }

    var body: some View {
        WalavideoAnimationTrackSurface(model: model, object: object)
            .accessibilityRepresentation { accessiblePoints }
            .frame(height: NSFont.systemFontSize * 1.5)
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .popover(item: spacing, attachmentAnchor: .point(UnitPoint(
                x: (spacing.wrappedValue?.clickedFrame ?? 0) / Double(max(1, object.durationFrame)), y: 0.5))) { request in
                WalavideoAnimationSpacingEditor(model: model, request: request)
            }
            .onChange(of: object.id) { _, _ in
                model.animationSpacingRequest = nil
                selectedPointID = nil
            }
            .onDisappear { model.animationSpacingRequest = nil }
            .onChange(of: object.animationTimeline?.keyframes.map(\.id)) { _, ids in
                if let request = spacing.wrappedValue, ids?.contains(request.fromPointID) != true { model.animationSpacingRequest = nil }
            }
            .padding()
    }

    private var accessiblePoints: some View {
        let points = object.animationTimeline?.keyframes ?? []
        return VStack {
            Slider(value: Binding(get: {
                Double(min(max(model.currentFrame - object.startFrame, 0), object.durationFrame))
            }, set: { value in
                model.setPlayhead(frame: object.startFrame + Int(value.rounded()))
            }), in: 0...Double(max(1, object.durationFrame)), step: 1) {
                Text(WStrings.animationTrackBar)
            }
            ForEach(points.dropFirst().dropLast()) { point in
                if let index = points.firstIndex(where: { $0.id == point.id }) {
                    Button(WStrings.keyframeNumber(index.formatted())) {
                        selectedPointID = point.id
                        model.setPlayhead(frame: object.startFrame + point.frame)
                    }
                    .accessibilityAddTraits(selectedPointID == point.id ? .isSelected : [])
                    .accessibilityValue(point.frame.formatted())
                    .accessibilityAdjustableAction { direction in
                        let delta = direction == .increment ? 1 : -1
                        let (frame, overflow) = point.frame.addingReportingOverflow(delta)
                        guard !overflow else { return }
                        selectedPointID = point.id
                        pointFrame(point).wrappedValue = frame
                    }
                    if selectedPointID == point.id {
                        TextField(WStrings.position, value: pointFrame(point), format: .number)
                            .accessibilityLabel(WStrings.position)
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(WStrings.animationTrackBar)
        .accessibilityAction(named: WStrings.addIntermediatePoint) {
            model.addIntermediatePoint(objectID: object.id, localFrame: model.currentFrame - object.startFrame)
        }
        .accessibilityAction(named: WStrings.deleteIntermediatePoint) {
            let local = points.first(where: { $0.id == selectedPointID })?.frame ?? (model.currentFrame - object.startFrame)
            model.deleteNearestIntermediatePoint(objectID: object.id, localFrame: local)
        }
        .accessibilityAction(named: WStrings.changeKeyframeSpacingMenuItem) {
            let local = Double(points.first(where: { $0.id == selectedPointID })?.frame ?? (model.currentFrame - object.startFrame))
            model.presentKeyframeSpacing(objectID: object.id, localFrame: local)
        }
    }

    private func pointFrame(_ point: ObjectKeyframe) -> Binding<Int> {
        Binding(get: { point.frame }, set: { frame in
            model.moveIntermediatePoint(objectID: object.id, pointID: point.id, localFrame: frame)
            if let moved = WalavideoAPI.object(object.id).value(in: model.project)?.animationTimeline?.keyframes
                .first(where: { $0.id == point.id }) {
                model.setPlayhead(frame: object.startFrame + moved.frame)
            }
        })
    }
}

private struct WalavideoAnimationTrackSurface: NSViewRepresentable {
    let model: EditorModel
    let object: Object

    func makeNSView(context: Context) -> Surface { Surface() }

    func updateNSView(_ view: Surface, context: Context) {
        view.needsDisplay = true
        view.points = object.animationTimeline?.keyframes ?? []
        view.durationFrame = max(1, object.durationFrame)
        view.framePosition = model.currentFrame - object.startFrame
        var color = object.color.forTimelineDisplay
        color.alpha = 1
        view.color = NSColor(Color(color))
        view.setAccessibilityLabel(WStrings.animationTrackBar)
        view.setAccessibilityValue(view.framePosition.formatted())
        view.addPoint = { frame in model.addIntermediatePoint(objectID: object.id, localFrame: frame) }
        view.deletePoint = { frame in model.deleteNearestIntermediatePoint(objectID: object.id, localFrame: frame) }
        view.spacing = { frame in model.presentKeyframeSpacing(objectID: object.id, localFrame: frame) }
        view.seek = { frame in model.setPlayhead(frame: object.startFrame + frame) }
        view.movePoint = { id, frame in
            model.moveIntermediatePoint(objectID: object.id, pointID: id, localFrame: frame)
        }
        view.beginPointDrag = { model.beginEditGesture() }
        view.endPointDrag = { model.endEditGesture(actionName: WStrings.moveKeyframes) }
    }

    final class Surface: NSView {
        var points: [ObjectKeyframe] = []
        var durationFrame = 1
        private var frames: [Int] { points.isEmpty ? [0, durationFrame] : points.map(\.frame) }
        var framePosition = 0
        var color = NSColor.controlAccentColor
        var addPoint: ((Int) -> Void)?
        var deletePoint: ((Int) -> Void)?
        var spacing: ((Double) -> Void)?
        var seek: ((Int) -> Void)?
        var movePoint: ((UUID, Int) -> Void)?
        var beginPointDrag: (() -> Void)?
        var endPointDrag: (() -> Void)?
        private enum Drag {
            case playhead
            case point(UUID, offset: Double)
        }
        private var drag: Drag?
        private var contextFrame: Double = 0
        override var isFlipped: Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }

        override func draw(_ dirtyRect: NSRect) {
            let points = frames
            let duration = Double(durationFrame)
            func x(_ frame: Int) -> CGFloat { bounds.width * Double(frame) / duration }
            NSColor.disabledControlTextColor.setFill()
            bounds.fill()
            let upper = points.dropFirst().firstIndex { $0 > framePosition } ?? points.count - 1
            let left = points[upper - 1]
            let right = points[upper]
            color.setFill()
            NSRect(x: x(left), y: 0, width: x(right) - x(left), height: bounds.height).fill()
            for frame in points.dropFirst().dropLast() {
                let marker = NSBezierPath()
                marker.move(to: NSPoint(x: x(frame), y: 0))
                marker.line(to: NSPoint(x: x(frame), y: bounds.height))
                NSColor.labelColor.setStroke()
                marker.lineWidth = frame == left || frame == right ? 2 : 1
                marker.stroke()
            }
            if framePosition >= 0 && Double(framePosition) <= duration {
                let playhead = NSBezierPath()
                playhead.move(to: NSPoint(x: x(framePosition), y: 0))
                playhead.line(to: NSPoint(x: x(framePosition), y: bounds.height))
                NSColor.controlAccentColor.setStroke()
                playhead.lineWidth = 2
                playhead.stroke()
            }
        }

        private func frame(at event: NSEvent) -> Double {
            frame(at: convert(event.locationInWindow, from: nil))
        }

        private func frame(at location: NSPoint) -> Double {
            return min(max(location.x / max(1, bounds.width), 0), 1) * Double(durationFrame)
        }

        override func mouseDown(with event: NSEvent) {
            let clickedFrame = frame(at: event)
            if event.modifierFlags.contains(.option) {
                guard let point = points.dropFirst().dropLast().min(by: {
                    abs(Double($0.frame) - clickedFrame) < abs(Double($1.frame) - clickedFrame)
                }), abs(Double(point.frame) - clickedFrame) * bounds.width / Double(durationFrame)
                    <= bounds.height / 4 else {
                    addPoint?(Int(clickedFrame.rounded()))
                    return
                }
                drag = .point(point.id, offset: clickedFrame - Double(point.frame))
                beginPointDrag?()
            } else {
                drag = .playhead
                seek?(Int(clickedFrame.rounded()))
            }
        }

        override func mouseDragged(with event: NSEvent) {
            switch drag {
            case .playhead: seek?(Int(frame(at: event).rounded()))
            case let .point(id, offset): movePoint?(id, Int((frame(at: event) - offset).rounded()))
            case nil: break
            }
        }

        override func mouseUp(with event: NSEvent) {
            mouseDragged(with: event)
            if case .point = drag { endPointDrag?() }
            drag = nil
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            makeContextMenu(at: frame(at: event))
        }

        private func makeContextMenu(at framePosition: Double) -> NSMenu {
            contextFrame = framePosition
            let points = frames
            let menu = NSMenu()
            menu.autoenablesItems = false
            func command(_ title: String, _ selector: Selector) {
                let object = NSMenuItem(title: title, action: selector, keyEquivalent: "")
                object.target = self
                menu.addItem(object)
            }
            let frame = Int(contextFrame.rounded())
            if frame > 0 && frame < (points.last ?? 1) && !points.contains(frame) {
                command(WStrings.addIntermediatePoint, #selector(add))
            }
            if points.count > 2 {
                command(WStrings.changeKeyframeSpacingMenuItem, #selector(changeSpacing))
                // The destructive item goes last (HIG Context menus).
                menu.addItem(.separator())
                command(WStrings.deleteIntermediatePoint, #selector(delete))
            }
            return menu
        }

        @objc private func add() { addPoint?(Int(contextFrame.rounded())) }
        @objc private func delete() { deletePoint?(Int(contextFrame.rounded())) }
        @objc private func changeSpacing() { spacing?(contextFrame) }
    }
}

struct WalavideoAnimationSpacingEditor: View {
    let model: EditorModel
    let request: WalavideoAnimationSpacingRequest
    @State private var alignment = ObjectKeyframeSpacingAlignment.earlier
    @State private var usesFrames = false

    private var gap: Int {
        guard let timeline = WalavideoAPI.object(request.objectID).value(in: model.project)?.animationTimeline,
              let index = timeline.keyframes.firstIndex(where: { $0.id == request.fromPointID }),
              index + 1 < timeline.keyframes.count else { return request.initialFrames }
        return timeline.keyframes[index + 1].frame - timeline.keyframes[index].frame
    }

    private var value: Binding<Double> {
        Binding(get: { usesFrames ? Double(gap) : Double(gap) / model.project.settings.frameRate }, set: { value in
            let frames = usesFrames ? value : value * model.project.settings.frameRate
            guard let integer = Int(exactly: frames.rounded()) else { return }
            model.edit([WalavideoAPI.objectAnimation(request.objectID)]) { timeline in
                timeline?.setSpacing(from: request.fromPointID, frames: integer,
                    alignment: alignment, clickedFrame: request.clickedFrame, clickedFraction: request.clickedFraction)
            }
        })
    }

    var body: some View {
        VStack {
            Picker(WStrings.changeKeyframeSpacing, selection: $alignment) {
                Text(WStrings.alignEarlierPoint).tag(ObjectKeyframeSpacingAlignment.earlier)
                Text(WStrings.alignLaterPoint).tag(ObjectKeyframeSpacingAlignment.later)
                Text(WStrings.alignIntervalCenter).tag(ObjectKeyframeSpacingAlignment.center)
                Text(WStrings.alignClickedPosition).tag(ObjectKeyframeSpacingAlignment.clickedPosition)
            }
            .pickerStyle(.menu)
            .labelsHidden()
            Picker(WStrings.changeKeyframeSpacing, selection: $usesFrames) {
                Text(WStrings.seconds).tag(false)
                Text(WStrings.frames).tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            WNumericRow(title: usesFrames ? WStrings.frames : WStrings.seconds, value: value,
                undoActionName: WStrings.changeKeyframeSpacing)
        }
        .padding()
        .environment(model)
    }
}
