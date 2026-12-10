import AppKit
import SwiftUI
import WalavideoCore

/// 区間のカスタムカーブだけを編集する独立ウィンドウ。
struct MotionEditorWindow: View {
    private enum DragTarget: Equatable {
        case anchor(UUID)
        case incoming(UUID)
        case outgoing(UUID)
    }

    let target: MotionEditorTarget
    @Bindable var model: EditorModel

    @Environment(\.dismiss) private var dismiss
    @State private var selectedPointID: UUID?
    @State private var zoom: CGFloat = 1
    @State private var pan: CGSize = .zero
    @State private var magnificationStart: CGFloat?
    @State private var dragTarget: DragTarget?
    private var curveTarget: WalavideoAPI.Field<MotionCurve> {
        WalavideoAPI.motionCurve(in: target.objectID, propertyKey: target.propertyKey, from: target.fromKeyframeID)
    }

    private var targetExists: Bool { curveTarget.value(in: model.project) != nil }
    private var curve: MotionCurve { curveTarget.value(in: model.project) ?? .linear }

    var body: some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            let plotRect = CGRect(
                x: (proxy.size.width - side) / 2,
                y: (proxy.size.height - side) / 2,
                width: side,
                height: side
            )
            ZStack {
                MotionScrollMonitor { delta in
                    pan.width += delta.width
                    pan.height += delta.height
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .allowsHitTesting(false)

                Canvas { context, _ in
                    drawCurve(context: &context, plotRect: plotRect)
                }
                .accessibilityRepresentation { accessibleCurve }

                Rectangle()
                    .fill(.clear)
                    .contentShape(Rectangle())
                    .gesture(pointDrag(in: plotRect))
                    .simultaneousGesture(
                        SpatialTapGesture(count: 1).onEnded { tap in
                            selectOrInsert(at: tap.location, in: plotRect)
                        }
                    )
                    .simultaneousGesture(
                        SpatialTapGesture(count: 2).onEnded { tap in
                            deletePoint(at: tap.location, in: plotRect)
                        }
                    )
                    .simultaneousGesture(
                        MagnifyGesture().onChanged { value in
                            if magnificationStart == nil { magnificationStart = zoom }
                            zoom = min(max((magnificationStart ?? zoom) * value.magnification, 0.25), 16)
                        }
                        .onEnded { _ in magnificationStart = nil }
                    )
                    .contextMenu {
                        if let selectedPointID, curve.points.contains(where: { $0.id == selectedPointID }) {
                            Button(WStrings.independent) { setSelectedHandleMode(.independent) }
                            Button(WStrings.smooth) { setSelectedHandleMode(.smooth) }
                            Button(WStrings.symmetric) { setSelectedHandleMode(.symmetric) }
                        }
                    }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onDeleteCommand {
            guard NSEvent.modifierFlags.contains(.command),
                  !EditorModel.isEditingTextInput else { return }
            deleteTargetObjects()
        }
        .onKeyPress(.deleteForward, phases: .down) { press in
            guard press.modifiers == .command,
                  !EditorModel.isEditingTextInput else { return .ignored }
            deleteTargetObjects()
            return .handled
        }
        .focusedSceneValue(
            \.objectDeletionTarget,
            ObjectDeletionTarget(objectID: target.objectID)
        )
        .task(id: targetExists) {
            if !targetExists { dismiss() }
        }
        .onDisappear(perform: endPointDrag)
    }

    private var accessibleCurve: some View {
        VStack {
            ForEach(curve.points) { point in
              if let index = curve.points.firstIndex(where: { $0.id == point.id }) {
                Button(WStrings.controlPointNumber((index + 1).formatted())) {
                    selectedPointID = point.id
                }
                .accessibilityAddTraits(selectedPointID == point.id ? .isSelected : [])
                if selectedPointID == point.id {
                    TextField(WStrings.curvePositionX, value: coordinate(point.id, current: point.anchor, part: DragTarget.anchor, axis: \.x), format: .number)
                        .accessibilityLabel(WStrings.curvePositionX)
                        .disabled(index == 0 || index == curve.points.count - 1)
                    TextField(WStrings.curvePositionY, value: coordinate(point.id, current: point.anchor, part: DragTarget.anchor, axis: \.y), format: .number)
                        .accessibilityLabel(WStrings.curvePositionY)
                        .disabled(index == 0 || index == curve.points.count - 1)
                    if let handle = point.incomingHandle {
                        Section(WStrings.curveIncomingHandle) {
                            TextField(WStrings.curvePositionX, value: coordinate(point.id, current: handle, part: DragTarget.incoming, axis: \.x), format: .number)
                                .accessibilityLabel(WStrings.curvePositionX)
                            TextField(WStrings.curvePositionY, value: coordinate(point.id, current: handle, part: DragTarget.incoming, axis: \.y), format: .number)
                                .accessibilityLabel(WStrings.curvePositionY)
                        }
                    }
                    if let handle = point.outgoingHandle {
                        Section(WStrings.curveOutgoingHandle) {
                            TextField(WStrings.curvePositionX, value: coordinate(point.id, current: handle, part: DragTarget.outgoing, axis: \.x), format: .number)
                                .accessibilityLabel(WStrings.curvePositionX)
                            TextField(WStrings.curvePositionY, value: coordinate(point.id, current: handle, part: DragTarget.outgoing, axis: \.y), format: .number)
                                .accessibilityLabel(WStrings.curvePositionY)
                        }
                    }
                    Picker(WStrings.motionCurve, selection: Binding(get: { point.handleMode }, set: { setSelectedHandleMode($0) })) {
                        Text(WStrings.independent).tag(MotionHandleMode.independent)
                        Text(WStrings.smooth).tag(MotionHandleMode.smooth)
                        Text(WStrings.symmetric).tag(MotionHandleMode.symmetric)
                    }
                    if index + 1 < curve.points.count {
                        Button(WStrings.addControlPoint) {
                            let x = (point.anchor.x + curve.points[index + 1].anchor.x) / 2
                            insertPoint(at: MotionCoordinate(x: x, y: curve.value(at: x)))
                        }
                    }
                    if index > 0 && index + 1 < curve.points.count {
                        Button(WStrings.deleteControlPoint, role: .destructive) { deletePoint(id: point.id) }
                    }
                }
              }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(WStrings.motionCurve)
    }

    private func coordinate(_ id: UUID, current: MotionCoordinate, part: (UUID) -> DragTarget,
                            axis: WritableKeyPath<MotionCoordinate, Double>) -> Binding<Double> {
        let target = part(id)
        return Binding(get: { current[keyPath: axis] }, set: { value in
            guard value.isFinite, let point = curve.points.first(where: { $0.id == id }) else { return }
            updateCurve(actionName: WStrings.editMotionCurve) { curve in
                switch target {
                case .anchor:
                    var coordinate = point.anchor
                    coordinate[keyPath: axis] = value
                    moveAnchor(id, to: coordinate, in: &curve)
                case .incoming:
                    guard var coordinate = point.incomingHandle else { return }
                    coordinate[keyPath: axis] = value
                    moveHandle(id, incoming: true, to: coordinate, independently: false, in: &curve)
                case .outgoing:
                    guard var coordinate = point.outgoingHandle else { return }
                    coordinate[keyPath: axis] = value
                    moveHandle(id, incoming: false, to: coordinate, independently: false, in: &curve)
                }
            }
        })
    }

    private func drawCurve(context: inout GraphicsContext, plotRect: CGRect) {
        let points = curve.points
        guard points.count >= 2 else { return }
        var path = Path()
        path.move(to: screen(points[0].anchor, in: plotRect))
        for index in 0..<(points.count - 1) {
            let from = points[index]
            let to = points[index + 1]
            path.addCurve(
                to: screen(to.anchor, in: plotRect),
                control1: screen(from.outgoingHandle ?? from.anchor, in: plotRect),
                control2: screen(to.incomingHandle ?? to.anchor, in: plotRect)
            )
        }
        context.stroke(path, with: .color(.accentColor), lineWidth: 2)

        if let selectedPointID,
           let selected = points.first(where: { $0.id == selectedPointID }) {
            var handles = Path()
            let anchor = screen(selected.anchor, in: plotRect)
            if let incoming = selected.incomingHandle {
                let point = screen(incoming, in: plotRect)
                handles.move(to: anchor); handles.addLine(to: point)
                context.fill(Path(ellipseIn: CGRect(x: point.x - 3, y: point.y - 3, width: 6, height: 6)), with: .color(.secondary))
            }
            if let outgoing = selected.outgoingHandle {
                let point = screen(outgoing, in: plotRect)
                handles.move(to: anchor); handles.addLine(to: point)
                context.fill(Path(ellipseIn: CGRect(x: point.x - 3, y: point.y - 3, width: 6, height: 6)), with: .color(.secondary))
            }
            context.stroke(handles, with: .color(.secondary), lineWidth: 1)
        }

        for point in points {
            let center = screen(point.anchor, in: plotRect)
            let rect = CGRect(x: center.x - 4, y: center.y - 4, width: 8, height: 8)
            context.fill(Path(ellipseIn: rect), with: .color(point.id == selectedPointID ? .accentColor : .primary))
        }
    }

    private func pointDrag(in plotRect: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 1)
            .onChanged { value in
                if dragTarget == nil {
                    dragTarget = nearestDragTarget(to: value.startLocation, in: plotRect)
                    if dragTarget != nil { model.beginEditGesture() }
                    switch dragTarget {
                    case let .anchor(id), let .incoming(id), let .outgoing(id):
                        selectedPointID = id
                    case nil:
                        break
                    }
                }
                guard let dragTarget else { return }
                updateCurve(actionName: WStrings.editMotionCurve) { curve in
                    switch dragTarget {
                    case let .anchor(id):
                        moveAnchor(id, to: normalized(value.location, in: plotRect), in: &curve)
                    case let .incoming(id):
                        moveHandle(
                            id,
                            incoming: true,
                            to: normalized(value.location, in: plotRect),
                            independently: NSEvent.modifierFlags.contains(.option),
                            in: &curve
                        )
                    case let .outgoing(id):
                        moveHandle(
                            id,
                            incoming: false,
                            to: normalized(value.location, in: plotRect),
                            independently: NSEvent.modifierFlags.contains(.option),
                            in: &curve
                        )
                    }
                }
            }
            .onEnded { _ in
                endPointDrag()
            }
    }

    private func endPointDrag() {
        if dragTarget != nil { model.endEditGesture(actionName: WStrings.editMotionCurve) }
        dragTarget = nil
    }

    private func selectOrInsert(at location: CGPoint, in plotRect: CGRect) {
        if let nearest = nearestPoint(to: location, in: plotRect, maximumDistance: 10) {
            selectedPointID = nearest.id
            return
        }
        let coordinate = normalized(location, in: plotRect)
        insertPoint(at: coordinate)
    }

    private func insertPoint(at coordinate: MotionCoordinate) {
        guard let first = curve.points.first,
              let last = curve.points.last,
              coordinate.x > first.anchor.x,
              coordinate.x < last.anchor.x else { return }
        updateCurve(actionName: WStrings.addAnchor) { curve in
            let insertion = curve.points.firstIndex(where: { $0.anchor.x > coordinate.x })
                ?? curve.points.endIndex
            let left = curve.points[max(0, insertion - 1)].anchor
            let right = curve.points[min(curve.points.count - 1, insertion)].anchor
            let span = max(0, right.x - left.x) / 3
            let point = MotionCurvePoint(
                anchor: coordinate,
                incomingHandle: MotionCoordinate(x: coordinate.x - span, y: coordinate.y),
                outgoingHandle: MotionCoordinate(x: coordinate.x + span, y: coordinate.y),
                handleMode: .smooth
            )
            curve.points.insert(point, at: insertion)
            selectedPointID = point.id
        }
    }

    private func deletePoint(at location: CGPoint, in plotRect: CGRect) {
        guard let point = nearestPoint(to: location, in: plotRect, maximumDistance: 10) else { return }
        deletePoint(id: point.id)
    }

    private func deletePoint(id: UUID) {
        updateCurve(actionName: WStrings.deleteAnchor) { curve in
            guard let index = curve.points.firstIndex(where: { $0.id == id }),
                  index > 0, index < curve.points.count - 1 else { return }
            curve.points.remove(at: index)
            if selectedPointID == id { selectedPointID = nil }
        }
    }

    private func nearestPoint(to location: CGPoint, in plotRect: CGRect, maximumDistance: CGFloat) -> MotionCurvePoint? {
        curve.points.min { lhs, rhs in
            distance(screen(lhs.anchor, in: plotRect), location)
                < distance(screen(rhs.anchor, in: plotRect), location)
        }.flatMap { distance(screen($0.anchor, in: plotRect), location) <= maximumDistance ? $0 : nil }
    }

    private func setSelectedHandleMode(_ mode: MotionHandleMode) {
        guard let selectedPointID else { return }
        updateCurve(actionName: WStrings.changeHandleMode) { curve in
            guard let index = curve.points.firstIndex(where: { $0.id == selectedPointID }) else { return }
            ensureHandles(at: index, in: &curve)
            curve.points[index].handleMode = mode
            guard mode != .independent,
                  let outgoing = curve.points[index].outgoingHandle else { return }
            moveHandle(
                selectedPointID,
                incoming: false,
                to: outgoing,
                independently: false,
                in: &curve
            )
        }
    }

    private func nearestDragTarget(to location: CGPoint, in plotRect: CGRect) -> DragTarget? {
        if let selectedPointID,
           let point = curve.points.first(where: { $0.id == selectedPointID }) {
            if let incoming = point.incomingHandle,
               distance(screen(incoming, in: plotRect), location) <= 12 {
                return .incoming(selectedPointID)
            }
            if let outgoing = point.outgoingHandle,
               distance(screen(outgoing, in: plotRect), location) <= 12 {
                return .outgoing(selectedPointID)
            }
        }
        guard let point = nearestPoint(to: location, in: plotRect, maximumDistance: 12) else {
            return nil
        }
        return .anchor(point.id)
    }

    private func moveAnchor(_ id: UUID, to proposed: MotionCoordinate, in curve: inout MotionCurve) {
        guard let index = curve.points.firstIndex(where: { $0.id == id }),
              index > 0, index < curve.points.count - 1 else { return }
        let old = curve.points[index].anchor
        let lower = curve.points[index - 1].anchor.x
        let upper = curve.points[index + 1].anchor.x
        let next = MotionCoordinate(x: min(max(proposed.x, lower), upper), y: proposed.y)
        let dx = next.x - old.x
        let dy = next.y - old.y
        curve.points[index].anchor = next
        if var incoming = curve.points[index].incomingHandle {
            incoming.x += dx
            incoming.y += dy
            curve.points[index].incomingHandle = incoming
        }
        if var outgoing = curve.points[index].outgoingHandle {
            outgoing.x += dx
            outgoing.y += dy
            curve.points[index].outgoingHandle = outgoing
        }
    }

    private func moveHandle(
        _ id: UUID,
        incoming: Bool,
        to proposed: MotionCoordinate,
        independently: Bool,
        in curve: inout MotionCurve
    ) {
        guard let index = curve.points.firstIndex(where: { $0.id == id }) else { return }
        let anchor = curve.points[index].anchor
        let lowerX = index > 0 ? curve.points[index - 1].anchor.x : anchor.x
        let upperX = index < curve.points.count - 1 ? curve.points[index + 1].anchor.x : anchor.x
        let coordinate = MotionCoordinate(
            x: incoming ? min(max(proposed.x, lowerX), anchor.x) : min(max(proposed.x, anchor.x), upperX),
            y: proposed.y
        )
        if incoming {
            curve.points[index].incomingHandle = coordinate
        } else {
            curve.points[index].outgoingHandle = coordinate
        }

        let mode = independently ? MotionHandleMode.independent : curve.points[index].handleMode
        guard mode != .independent else { return }
        let vx = coordinate.x - anchor.x
        let vy = coordinate.y - anchor.y
        let length = hypot(vx, vy)
        guard length > 1e-12 else {
            let opposite = MotionCoordinate(x: anchor.x, y: anchor.y)
            if incoming { curve.points[index].outgoingHandle = opposite }
            else { curve.points[index].incomingHandle = opposite }
            return
        }
        let existingOpposite = incoming
            ? curve.points[index].outgoingHandle
            : curve.points[index].incomingHandle
        let oppositeLength: Double
        if mode == .symmetric {
            oppositeLength = length
        } else if let existingOpposite {
            oppositeLength = hypot(existingOpposite.x - anchor.x, existingOpposite.y - anchor.y)
        } else {
            oppositeLength = length
        }
        var opposite = MotionCoordinate(
            x: anchor.x - vx / length * oppositeLength,
            y: anchor.y - vy / length * oppositeLength
        )
        if incoming {
            opposite.x = min(max(opposite.x, anchor.x), upperX)
            curve.points[index].outgoingHandle = opposite
        } else {
            opposite.x = min(max(opposite.x, lowerX), anchor.x)
            curve.points[index].incomingHandle = opposite
        }
    }

    private func ensureHandles(at index: Int, in curve: inout MotionCurve) {
        let anchor = curve.points[index].anchor
        if index > 0, curve.points[index].incomingHandle == nil {
            let previous = curve.points[index - 1].anchor
            curve.points[index].incomingHandle = MotionCoordinate(
                x: anchor.x - (anchor.x - previous.x) / 3,
                y: anchor.y - (anchor.y - previous.y) / 3
            )
        }
        if index < curve.points.count - 1, curve.points[index].outgoingHandle == nil {
            let next = curve.points[index + 1].anchor
            curve.points[index].outgoingHandle = MotionCoordinate(
                x: anchor.x + (next.x - anchor.x) / 3,
                y: anchor.y + (next.y - anchor.y) / 3
            )
        }
    }

    private func updateCurve(actionName: String, _ body: (inout MotionCurve) -> Void) {
        model.edit([curveTarget], actionName: actionName, body)
    }

    private func deleteTargetObjects() {
        if model.deleteObjects([target.objectID]) { dismiss() }
    }

    private func screen(_ point: MotionCoordinate, in rect: CGRect) -> CGPoint {
        CGPoint(
            x: rect.midX + (CGFloat(point.x) - 0.5) * rect.width * zoom + pan.width,
            y: rect.midY - (CGFloat(point.y) - 0.5) * rect.height * zoom + pan.height
        )
    }

    private func normalized(_ point: CGPoint, in rect: CGRect) -> MotionCoordinate {
        MotionCoordinate(
            x: Double((point.x - rect.midX - pan.width) / (rect.width * zoom) + 0.5),
            y: Double(0.5 - (point.y - rect.midY - pan.height) / (rect.height * zoom))
        )
    }

    private func distance(_ lhs: CGPoint, _ rhs: CGPoint) -> CGFloat {
        hypot(lhs.x - rhs.x, lhs.y - rhs.y)
    }
}

/// トラックパッドの二本指スクロールを、プロットのパンに変換する。
private struct MotionScrollMonitor: NSViewRepresentable {
    var onScroll: (CGSize) -> Void

    func makeNSView(context: Context) -> View {
        let view = View()
        view.onScroll = onScroll
        return view
    }

    func updateNSView(_ view: View, context: Context) {
        view.onScroll = onScroll
    }

    final class View: NSView {
        var onScroll: (CGSize) -> Void = { _ in }
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { removeMonitor() }
            else { installMonitor() }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        private func installMonitor() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, event.window === window else { return event }
                let point = convert(event.locationInWindow, from: nil)
                guard bounds.contains(point) else { return event }
                onScroll(CGSize(width: event.scrollingDeltaX, height: event.scrollingDeltaY))
                return nil
            }
        }

        private func removeMonitor() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        deinit {
            MainActor.assumeIsolated { removeMonitor() }
        }
    }
}
