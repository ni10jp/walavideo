import AppKit
import SwiftUI
import WalavideoCore

/// The same editor is hosted in the inspector, a utility panel, or an ordinary window.
struct WalavideoManipulationView: View {
    @Bindable var model: EditorModel
    var presentedTarget: WalavideoManipulationTarget? = nil
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        if let target = presentedTarget ?? model.manipulationTarget,
           let context = context(for: target) {
            // Placement links resolve inside the target's space, independently of the open timeline.
            let project = snapshot(in: context.spaceID)
            let geometry = WalavideoManipulationGeometry(project: project, source: context.source,
                effectID: target.effectID, mediaSizes: model.mediaPixelSizes)
            GeometryReader { proxy in
                let size = project.rootSpace.pixelSize
                let scale = min(proxy.size.width / size.width, proxy.size.height / size.height)
                let transform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                    tx: (proxy.size.width - size.width * scale) / 2,
                    ty: (proxy.size.height - size.height * scale) / 2)
                ZStack(alignment: .topLeading) {
                    Group {
                        if context.spaceID == model.editingSpaceID,
                           target.frame == nil || (!model.isPlaying && context.frame == model.currentFrame) {
                            WalavideoSharedPreviewImage(model: model, spaceID: context.spaceID)
                        } else {
                            ProjectPreviewImage(model: model, pixelScale: scale * displayScale,
                                frame: context.frame, spaceID: context.spaceID)
                        }
                    }
                    .frame(width: size.width * scale, height: size.height * scale)
                    .position(x: proxy.size.width / 2, y: proxy.size.height / 2)

                    WalavideoManipulationOverlay(model: model, target: target, geometry: geometry,
                        displayFrame: context.frame, transform: transform, color: Color(context.source.color))
                }
                .coordinateSpace(name: "walavideo.manipulation")
            }
            .environment(\.layoutDirection, .leftToRight)
            .clipped()
        }
    }

    private func context(for target: WalavideoManipulationTarget) -> (source: Object, spaceID: UUID, frame: Int)? {
        guard let space = WalavideoAPI.space(containingObject: target.objectID, in: model.project),
              let source = WalavideoAPI.object(target.objectID).value(in: model.project) else { return nil }
        return (source, space.id, target.frame ?? model.previewFrame(inSpaceID: space.id))
    }

    private func snapshot(in spaceID: UUID) -> Project {
        var project = model.project
        project.rootSpaceID = spaceID
        return project
    }
}

private struct WalavideoManipulationOverlay: View {
    @Bindable var model: EditorModel
    let target: WalavideoManipulationTarget
    let geometry: WalavideoManipulationGeometry
    let displayFrame: Int
    let transform: CGAffineTransform
    let color: Color
    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var trajectory: [CGPoint] = []
    @State private var drag: Drag?

    private enum Operation {
        case translation, scale(CGPoint), rotation
    }

    /// A gesture uses its initial values, so successive events never multiply earlier deltas.
    private struct Drag {
        let target: WalavideoManipulationTarget
        let point: WalavideoManipulationPoint
        let geometry: WalavideoManipulationGeometry
        let transform: CGAffineTransform
        var previousLocation: CGPoint
        var rotation: Double
    }

    private static let scaleHandles: [CGPoint] = [
        CGPoint(x: 0, y: 0), CGPoint(x: 0.5, y: 0), CGPoint(x: 1, y: 0),
        CGPoint(x: 1, y: 0.5), CGPoint(x: 1, y: 1), CGPoint(x: 0.5, y: 1),
        CGPoint(x: 0, y: 1), CGPoint(x: 0, y: 0.5)
    ]

    var body: some View {
        let points = displayedPoints()
        let selected = points.first { $0.keyframeID == model.selectedManipulationKeyframeID }
        let boundaries = model.showsAllManipulationBoundaries ? points : [selected].compactMap { $0 }
        let rotation = selected.flatMap { rotationHandle(for: $0) }
        ZStack(alignment: .topLeading) {
            Canvas { context, _ in
                var path = Path()
                if let first = trajectory.first {
                    path.move(to: first.applying(transform))
                    for point in trajectory.dropFirst() { path.addLine(to: point.applying(transform)) }
                }
                for boundary in boundaries.compactMap(\.boundary) {
                    let corners = boundary.points.map { $0.applying(transform) }
                    path.move(to: corners[0])
                    for corner in corners.dropFirst() { path.addLine(to: corner) }
                    path.closeSubpath()
                }
                if let boundary = selected?.boundary, let rotation {
                    path.move(to: boundary.point(at: CGPoint(x: 0.5, y: 0)).applying(transform))
                    path.addLine(to: rotation)
                }
                // Increase Contrast: lines two pixels wide, and handles filled so that they stand out from the picture.
                context.stroke(path, with: .color(color), lineWidth: lineWidth)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)

            if let selected, let boundary = selected.boundary {
                ForEach(Self.scaleHandles.indices, id: \.self) { index in
                    let handle = Self.scaleHandles[index]
                    square(filled: false)
                        .gesture(gesture(point: selected, operation: .scale(handle)))
                        .pointerStyle(.frameResize(position: Self.resizePosition(of: handle)))
                        .accessibilityHidden(true)
                        .position(boundary.point(at: handle).applying(transform))
                }
                if let rotation {
                    square(filled: false)
                        .gesture(gesture(point: selected, operation: .rotation))
                        .pointerStyle(drag == nil ? .grabIdle : .grabActive)
                        .accessibilityHidden(true)
                        .position(rotation)
                }
            }

            ForEach(points) { point in
                square(filled: point.keyframeID == model.selectedManipulationKeyframeID)
                    .gesture(gesture(point: point, operation: .translation))
                    .pointerStyle(drag == nil ? .grabIdle : .grabActive)
                    .accessibilityRepresentation {
                        VStack {
                            Button(pointName(point)) { model.selectedManipulationKeyframeID = point.keyframeID }
                            TextField(WStrings.axisX, value: value(.x, at: point), format: .number)
                            TextField(WStrings.axisY, value: value(.y, at: point), format: .number)
                            TextField(WStrings.rotationRate, value: value(.rotation, at: point), format: .number)
                            TextField(WStrings.scale, value: value(.scale, at: point), format: .number)
                            TextField(WStrings.scaleX, value: value(.scaleX, at: point), format: .number)
                            TextField(WStrings.scaleY, value: value(.scaleY, at: point), format: .number)
                        }
                    }
                    .position(point.anchor.applying(transform))
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(WStrings.manipulationView)
        // Reuse the evaluated curve when only playback or viewport size changes.
        .task(id: geometry) {
            do {
                let points = try await geometry.trajectory()
                if !Task.isCancelled { trajectory = points }
            } catch is CancellationError {
                // A newer edit or disappearance cancels the obsolete curve.
            } catch { model.presentError(error) }
        }
        .onChange(of: target) { _, _ in finishDrag() }
        .onDisappear { finishDrag() }
    }

    /// The standard resize pointer for the side or corner a scale handle sits on.
    private static func resizePosition(of handle: CGPoint) -> FrameResizePosition {
        switch (handle.x, handle.y) {
        case (0, 0): .topLeading
        case (1, 0): .topTrailing
        case (1, 1): .bottomTrailing
        case (0, 1): .bottomLeading
        case (_, 0): .top
        case (_, 1): .bottom
        case (0, _): .leading
        default: .trailing
        }
    }

    private var lineWidth: CGFloat { contrast == .increased ? 2 : 1 }

    private func square(filled: Bool) -> some View {
        Rectangle()
            .fill(filled ? AnyShapeStyle(color) : (contrast == .increased ? AnyShapeStyle(.background) : AnyShapeStyle(.clear)))
            .overlay { Rectangle().strokeBorder(color, lineWidth: lineWidth) }
            .frame(width: 8, height: 8)
            // The square is drawn 8 pt; the area that takes a press is 20 pt (HIG Pointing devices).
            .padding(6)
            .contentShape(Rectangle())
    }

    private func rotationHandle(for point: WalavideoManipulationPoint) -> CGPoint? {
        guard let boundary = point.boundary else { return nil }
        let left = boundary.points[0].applying(transform)
        let right = boundary.points[1].applying(transform)
        let top = boundary.point(at: CGPoint(x: 0.5, y: 0)).applying(transform)
        let center = boundary.point(at: CGPoint(x: 0.5, y: 0.5)).applying(transform)
        let dx = right.x - left.x, dy = right.y - left.y
        let length = hypot(dx, dy)
        guard length > 0 else { return nil }
        let direction: CGFloat = dy * (top.x - center.x) - dx * (top.y - center.y) >= 0 ? 1 : -1
        return CGPoint(x: top.x + direction * dy / length * 24,
            y: top.y - direction * dx / length * 24)
    }

    private func displayedPoints() -> [WalavideoManipulationPoint] {
        do { return try geometry.points(displayFrame: displayFrame) }
        catch { Task { model.presentError(error) }; return [] }
    }

    private func pointName(_ point: WalavideoManipulationPoint) -> String {
        guard let timeline = geometry.source.animationTimeline,
              let keyframe = timeline.keyframes.first(where: { $0.id == point.keyframeID }) else {
            return point.localFrame.formatted()
        }
        return timeline.pointName(keyframe)
    }

    private func value(_ component: WalavideoManipulationComponent, at point: WalavideoManipulationPoint) -> Binding<Double> {
        Binding(get: { point.settings[keyPath: component.keyPath] }, set: { value in
            model.selectedManipulationKeyframeID = point.keyframeID
            model.editManipulation(target: target, keyframeID: point.keyframeID, values: [component: value])
        })
    }

    private func gesture(point: WalavideoManipulationPoint, operation: Operation) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named("walavideo.manipulation"))
            .onChanged { event in updateDrag(event, point: point, operation: operation) }
            .onEnded { event in
                updateDrag(event, point: point, operation: operation)
                finishDrag()
            }
    }

    private func updateDrag(_ event: DragGesture.Value, point: WalavideoManipulationPoint, operation: Operation) {
        guard transform.a > 0 else { return }
        var current: Drag
        if let drag {
            current = drag
        } else {
            model.selectedManipulationKeyframeID = point.keyframeID
            model.beginEditGesture()
            current = Drag(target: target, point: point, geometry: geometry, transform: transform,
                previousLocation: event.startLocation, rotation: point.settings.rotationDegrees)
            drag = current
        }
        let delta = CGSize(width: event.translation.width / current.transform.a,
            height: event.translation.height / current.transform.d)
        let values: [WalavideoManipulationComponent: Double]
        do {
        switch operation {
        case .translation:
            values = try current.geometry.translationValues(from: current.point, canvasDelta: delta)
        case let .scale(handle):
            values = try current.geometry.scaleValues(from: current.point, handle: handle, canvasDelta: delta)
        case .rotation:
            let inverse = current.transform.inverted()
            let change = current.geometry.rotationValues(from: current.point,
                start: current.previousLocation.applying(inverse), end: event.location.applying(inverse))
            guard let rotation = change[.rotation] else { return }
            current.rotation += rotation - current.point.settings.rotationDegrees
            current.previousLocation = event.location
            values = [.rotation: current.rotation]
        }
        } catch { model.presentError(error); finishDrag(); return }
        drag = current
        model.editManipulation(target: current.target, keyframeID: current.point.keyframeID, values: values)
    }

    private func finishDrag() {
        guard drag != nil else { return }
        drag = nil
        model.endEditGesture(actionName: WStrings.edit)
    }
}

struct WalavideoManipulationCommands: Commands {
    let showsCockpitMode: Bool

    var body: some Commands {
        CommandGroup(after: .toolbar) {
            WindowVisibilityToggle(windowID: WalavideoWindowID.manipulationView)
                .disabled(!showsCockpitMode)
        }
    }
}
