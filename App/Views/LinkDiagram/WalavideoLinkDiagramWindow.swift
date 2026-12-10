import GameplayKit
import SwiftUI
import WalavideoCore

/// How fields appear inside an object; nil in the inspector. A folded object shows only the
/// fields that a link reaches or leaves.
enum WalavideoLinkDiagramFields: Equatable {
    case folded
    case unfolded
}

extension EnvironmentValues {
    @Entry var walavideoLinkDiagramFields: WalavideoLinkDiagramFields? = nil
    @Entry var walavideoLinkDiagramBoard: WalavideoLinkDiagramBoard? = nil
    /// The name the object around a field shows, which the connection dialog lists its fields under.
    @Entry var walavideoLinkDiagramTitle: String = ""
}

/// Where connection points were last laid out, for dropping a link.
/// It is written from preferences and geometry callbacks and never drives drawing, so layout
/// cannot feed back into itself. Links are drawn from anchor preferences instead.
@MainActor
final class WalavideoLinkDiagramBoard {
    struct Point: Hashable {
        let port: GraphPort
        let isOutput: Bool
    }

    /// Where a point was laid out and its names as the window shows them.
    struct Placed: Equatable {
        let frame: CGRect
        let objectName: String
        let field: String
    }

    nonisolated static let coordinateSpace = "walavideo.linkDiagram"
    var ports: [Point: Placed] = [:]
}

/// The connection points now laid out, collected from the views that show them.
struct WalavideoPortPlaces: PreferenceKey {
    static let defaultValue: [WalavideoLinkDiagramBoard.Point: WalavideoLinkDiagramBoard.Placed] = [:]

    static func reduce(value: inout [WalavideoLinkDiagramBoard.Point: WalavideoLinkDiagramBoard.Placed],
                       nextValue: () -> [WalavideoLinkDiagramBoard.Point: WalavideoLinkDiagramBoard.Placed]) {
        value.merge(nextValue()) { $1 }
    }
}

/// Where connection points, objects and the objects' arrangement are, collected for drawing links.
struct WalavideoLinkAnchors: PreferenceKey {
    struct Value {
        var ports: [WalavideoLinkDiagramBoard.Point: Anchor<CGRect>] = [:]
        var objects: [UUID: Anchor<CGRect>] = [:]
        var arrangement: Anchor<CGRect>?
    }

    static let defaultValue = Value()

    static func reduce(value: inout Value, nextValue: () -> Value) {
        let next = nextValue()
        value.ports.merge(next.ports) { $1 }
        value.objects.merge(next.objects) { $1 }
        value.arrangement = next.arrangement ?? value.arrangement
    }
}

/// The link being dragged from a connection point, drawn while the drag lasts, and the points
/// it can connect to, which show it.
struct WalavideoDraggedLink: Equatable {
    var from: WalavideoLinkDiagramBoard.Point
    var location: CGPoint
    var targets: Set<WalavideoLinkDiagramBoard.Point>
}

extension EnvironmentValues {
    @Entry var walavideoDraggedLink: Binding<WalavideoDraggedLink?>? = nil
}

/// In an object, every field row has the same room for an input on the left and an output on the
/// right, so rows line up whether or not they can take a link.
struct WalavideoFieldPorts: ViewModifier {
    let field: GraphPort?
    let name: String
    @Environment(\.walavideoLinkDiagramFields) private var mode
    @Environment(\.walavideoLinkDiagramBoard) private var board
    @Environment(\.walavideoDraggedLink) private var dragged
    @Environment(EditorModel.self) private var model: EditorModel?

    func body(content: Content) -> some View {
        if let mode, let board, let dragged, let model {
            // Only value fields have connection points; other rows keep the same room.
            let field = field.flatMap { model.isGraphField($0) ? $0 : nil }
            let isLinked = field.map { model.graphSource(of: $0) != nil || model.feedsGraph($0) } ?? false
            if mode == .unfolded || isLinked {
                HStack(spacing: 6) {
                    WalavideoPort(field: field.flatMap { ObjectBoundaryComponent(rawValue: $0.key) == nil ? $0 : nil },
                        isOutput: false, name: name, board: board, dragged: dragged, model: model)
                    content.environment(\.walavideoLinkDiagramFields, nil)
                    WalavideoPort(field: field, isOutput: true, name: name, board: board, dragged: dragged, model: model)
                }
            }
        } else {
            content
        }
    }
}

/// A connection point, or the same room when the row has no field. Dragging from either end of a
/// link to the other connects them; clicking a point lists what it connects to in a dialog.
private struct WalavideoPort: View {
    let field: GraphPort?
    let isOutput: Bool
    let name: String
    let board: WalavideoLinkDiagramBoard
    let dragged: Binding<WalavideoDraggedLink?>
    let model: EditorModel
    @State private var choices: [WalavideoLinkDiagramBoard.Point]?
    @State private var frame = CGRect.zero
    @Environment(\.walavideoLinkDiagramTitle) private var diagramTitle

    var body: some View {
        let point = field.map { WalavideoLinkDiagramBoard.Point(port: $0, isOutput: isOutput) }
        // While a link is dragged, the points it can connect to take the accent colour.
        let isTarget = point.map { dragged.wrappedValue?.targets.contains($0) == true } ?? false
        let circle = Circle()
            .strokeBorder(isTarget ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            .background(Circle().fill(isTarget ? AnyShapeStyle(.tint) : AnyShapeStyle(.background)))
            .frame(width: 10, height: 10)
        if let point {
            Button { choices = targets(of: point) } label: {
                circle.contentShape(Rectangle().inset(by: -5))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isOutput ? WStrings.graphOutputName(diagramTitle, name) : WStrings.graphInputName(diagramTitle, name))
            .anchorPreference(key: WalavideoLinkAnchors.self, value: .bounds) { .init(ports: [point: $0]) }
            .simultaneousGesture(DragGesture(coordinateSpace: .named(WalavideoLinkDiagramBoard.coordinateSpace))
                .onChanged { value in
                    if dragged.wrappedValue == nil {
                        dragged.wrappedValue = WalavideoDraggedLink(from: point, location: value.location,
                                                                    targets: Set(targets(of: point)))
                    } else {
                        dragged.wrappedValue?.location = value.location
                    }
                }
                .onEnded { value in
                    let targets = dragged.wrappedValue?.targets ?? []
                    dragged.wrappedValue = nil
                    let nearby = targets.compactMap { target -> (point: WalavideoLinkDiagramBoard.Point, distance: CGFloat)? in
                        guard let frame = board.ports[target]?.frame,
                              frame.insetBy(dx: -5, dy: -5).contains(value.location) else { return nil }
                        return (target, hypot(value.location.x - frame.midX, value.location.y - frame.midY))
                    }
                    guard let target = nearby.min(by: { $0.distance < $1.distance }) else { return }
                    connect(point, target.point)
                })
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(WalavideoLinkDiagramBoard.coordinateSpace)) } action: {
                frame = $0
            }
            .preference(key: WalavideoPortPlaces.self, value: [point: .init(frame: frame, objectName: diagramTitle, field: name)])
            .sheet(isPresented: Binding(get: { choices != nil }, set: { if !$0 { choices = nil } })) {
                WalavideoConnectionDialog(choices: choices ?? [], board: board) { connect(point, $0) }
            }
        } else {
            circle.hidden()
        }
    }

    /// The points on the other side that connect, by the same check connecting makes, in the order they are laid out.
    private func targets(of point: WalavideoLinkDiagramBoard.Point) -> [WalavideoLinkDiagramBoard.Point] {
        board.ports.filter { other, _ in
            guard other.isOutput != point.isOutput else { return false }
            let (source, destination) = point.isOutput ? (point.port, other.port) : (other.port, point.port)
            var candidate = model.project
            return candidate.connectGraph(source, to: destination, in: model.editingSpaceID,
                valueAt: { model.offeredGraphValue($0, in: model.editingSpaceID, at: $1) })
        }
        .sorted { ($0.value.frame.minY, $0.value.frame.minX) < ($1.value.frame.minY, $1.value.frame.minX) }
        .map(\.key)
    }

    /// Both endpoints belong to the displayed space.
    private func connect(_ one: WalavideoLinkDiagramBoard.Point, _ other: WalavideoLinkDiagramBoard.Point) {
        let (source, destination) = one.isOutput ? (one.port, other.port) : (other.port, one.port)
        let space = model.editingSpace
        model.setGraphSource(source, of: destination, in: space.id,
                             sourceName: space.walavideoLinkOwnerName(source.owner),
                             destinationName: space.walavideoLinkOwnerName(destination.owner))
    }
}

/// The points a connection point can connect to, under the names of their objects as the window
/// shows them. Choosing one connects it; the system's cancel button closes the dialog.
private struct WalavideoConnectionDialog: View {
    let choices: [WalavideoLinkDiagramBoard.Point]
    let board: WalavideoLinkDiagramBoard
    let connect: (WalavideoLinkDiagramBoard.Point) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        // Each object in the order laid out; each field belongs to its object or space.
        let groups = choices.reduce(into: [[WalavideoLinkDiagramBoard.Point]]()) { groups, point in
            if let index = groups.firstIndex(where: {
                $0[0].port.owner == point.port.owner && board.ports[$0[0]]?.objectName == board.ports[point]?.objectName
            }) {
                groups[index].append(point)
            } else {
                groups.append([point])
            }
        }
        VStack(spacing: 16) {
            List {
                ForEach(groups, id: \.self) { points in
                    Section(board.ports[points[0]]?.objectName ?? "") {
                        ForEach(points, id: \.self) { point in
                            Button(board.ports[point]?.field ?? "") {
                                connect(point)
                                dismiss()
                            }
                        }
                    }
                }
            }
            HStack {
                Spacer()
                Button(role: .cancel) { dismiss() }
            }
        }
        .padding(20)
        .frame(minWidth: 320, minHeight: 320)
    }
}

extension Space {
    /// The displayed name of a graph endpoint.
    @MainActor func walavideoLinkOwnerName(_ owner: UUID) -> String {
        if owner == id { return name }
        return timeline.find(owner).map(WalavideoObjectDisplayName.displayName) ?? timeline.displayName(ofLayer: owner) ?? ""
    }
}

/// An object is selected by clicking it, which the system's focus ring shows. The Delete key and
/// Edit > Delete remove the selected object.
private struct WalavideoDiagramObjectSelection: ViewModifier {
    let shape: RoundedRectangle
    let delete: (() -> Void)?

    func body(content: Content) -> some View {
        content
            .contentShape(.focusEffect, shape)
            .focusable()
            .onDeleteCommand(perform: delete)
    }
}

/// Where an object is, for drawing the links that reach it.
private struct WalavideoDiagramObjectAnchor: ViewModifier {
    let ownerID: UUID

    func body(content: Content) -> some View {
        content.transformAnchorPreference(key: WalavideoLinkAnchors.self, value: .bounds) { $0.objects[ownerID] = $1 }
    }
}

/// Where an object goes in the link diagram: its layer and start on the timeline.
struct WalavideoDiagramObjectPlacement: LayoutValueKey {
    struct Value: Equatable {
        var layer: Int
        var startFrame: Int
    }

    static let defaultValue = Value(layer: 0, startFrame: 0)
}

/// The timeline's arrangement at each object's real size: layers down, time order across, with the system's
/// spacing so that objects never overlap.
struct WalavideoLinkDiagramArrangement: Layout {
    static func origins(sizes: [CGSize], placements: [WalavideoDiagramObjectPlacement.Value],
                        spacing: [ViewSpacing]) -> [CGPoint] {
        var origins = [CGPoint](repeating: .zero, count: placements.count)
        var y: CGFloat = 0
        var previousRow: ViewSpacing?
        let rows = Dictionary(grouping: placements.indices, by: { placements[$0].layer })
        for (_, indices) in rows.sorted(by: { $0.key < $1.key }) {
            let row = indices.sorted { placements[$0].startFrame < placements[$1].startFrame }
            let rowSpacing = row.reduce(into: ViewSpacing()) { $0.formUnion(spacing[$1], edges: .vertical) }
            if let previousRow { y += previousRow.distance(to: rowSpacing, along: .vertical) }
            var x: CGFloat = 0
            var previousSpacing: ViewSpacing?
            for index in row {
                if let previousSpacing { x += previousSpacing.distance(to: spacing[index], along: .horizontal) }
                origins[index] = CGPoint(x: x, y: y)
                x += sizes[index].width
                previousSpacing = spacing[index]
            }
            y += row.map { sizes[$0].height }.max() ?? 0
            previousRow = rowSpacing
        }
        return origins
    }

    private func frames(_ proposal: ProposedViewSize, _ subviews: Subviews) -> [CGRect] {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let origins = Self.origins(sizes: sizes, placements: subviews.map { $0[WalavideoDiagramObjectPlacement.self] },
                                   spacing: subviews.map { ViewSpacing().union($0.spacing) })
        return zip(origins, sizes).map { CGRect(origin: $0, size: $1) }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let union = frames(proposal, subviews).reduce(CGRect.zero) { $0.union($1) }
        return CGSize(width: union.maxX, height: union.maxY)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, frames(proposal, subviews)) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          proposal: ProposedViewSize(frame.size))
        }
    }
}

/// The link diagram shows the space being edited in the main window, in the system's scroll view.
struct WalavideoLinkDiagramWindow: View {
    @Bindable var model: EditorModel
    /// Where the window laid out its connection points.
    @State private var board = WalavideoLinkDiagramBoard()

    var body: some View {
        ScrollView([.horizontal, .vertical]) {
            WalavideoLinkDiagramCanvas(model: model)
                .environment(model)
                .environment(\.walavideoLinkDiagramBoard, board)
        }
    }
}

private struct WalavideoLinkDiagramCanvas: View {
    @Bindable var model: EditorModel
    @State private var dragged: WalavideoDraggedLink?
    @Environment(\.walavideoLinkDiagramBoard) private var board

    var body: some View {
        let space = model.editingSpace
        WalavideoLinkDiagramArrangement {
            WalavideoDiagramSpace(space: space, model: model)
                .layoutValue(key: WalavideoDiagramObjectPlacement.self, value: .init(
                    layer: space.timeline.layers.count + 1, startFrame: 0))
            ForEach(Array(space.timeline.layers.enumerated()), id: \.element.id) { layerIndex, layer in
                // Every object is shown the same way, with contents that are the inspector's sections.
                ForEach(layer.objects) { object in
                    WalavideoDiagramObject(objectID: object.id, model: model)
                        .layoutValue(key: WalavideoDiagramObjectPlacement.self, value: .init(
                            layer: layerIndex, startFrame: object.startFrame))
                }
            }
        }
        .background { WalavideoLinkDiagramCanvasBackground(model: model) }
        .environment(\.walavideoDraggedLink, $dragged)
        .onPreferenceChange(WalavideoPortPlaces.self) { places in
            MainActor.assumeIsolated { board?.ports = places }
        }
        .transformAnchorPreference(key: WalavideoLinkAnchors.self, value: .bounds) { $0.arrangement = $1 }
        .coordinateSpace(.named(WalavideoLinkDiagramBoard.coordinateSpace))
        .padding()
        // Links run through the gaps between objects, so they are drawn over the window without covering a field.
        .overlayPreferenceValue(WalavideoLinkAnchors.self) { anchors in
            GeometryReader { proxy in
                let objectFrames = anchors.objects.mapValues { proxy[$0] }
                let dragged = dragged.map { link in
                    // The drag is measured in the arrangement.
                    var link = link
                    let origin = anchors.arrangement.map { proxy[$0].origin } ?? .zero
                    link.location = CGPoint(x: link.location.x + origin.x, y: link.location.y + origin.y)
                    return link
                }
                // Links are drawn over the objects' extent and the room their curves sweep, not over the whole canvas.
                let area = objectFrames.values.reduce(dragged.map { CGRect(origin: $0.location, size: .zero) } ?? .null) { $0.union($1) }
                    .insetBy(dx: -WalavideoLinks.sweep, dy: -WalavideoLinks.sweep)
                if !area.isNull {
                    WalavideoLinks(links: space.graph.links, ports: anchors.ports.mapValues { proxy[$0] },
                                   objectFrames: objectFrames, dragged: dragged, area: area)
                        .frame(width: area.width, height: area.height)
                        .offset(x: area.minX, y: area.minY)
                }
            }
        }
    }
}

/// AppKit opens the canvas's menu and magnifies the enclosing scroll view.
struct WalavideoLinkDiagramCanvasBackground: NSViewRepresentable {
    let model: EditorModel

    func makeNSView(context: Context) -> Background { Background() }

    func updateNSView(_ view: Background, context: Context) {
        view.makeMenu = {
            // The same "Add Object" as the timeline; the new object takes its place in the timeline's arrangement.
            let menu = NSMenu()
            menu.addItem(ObjectInsertionMenuItem.addObjectMenuItem { item in
                model.insertEmptyObject(kind: item.kind, tachie: item.tachie)
            })
            return menu
        }
    }

    final class Background: NSView {
        var makeMenu: (() -> NSMenu)?
        override var isFlipped: Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            enclosingScrollView?.allowsMagnification = true
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            makeMenu?()
        }
    }
}

/// Links from outputs to inputs, in the system's secondary colour. A link leaves its point straight out of
/// its object's side, runs through the gaps between objects and enters the other object's side. All links are
/// stroked as one shape, so where they cross or share a way the translucent colour does not darken.
private struct WalavideoLinks: View {
    let links: [GraphLink]
    let ports: [WalavideoLinkDiagramBoard.Point: CGRect]
    let objectFrames: [UUID: CGRect]
    let dragged: WalavideoDraggedLink?
    /// The part of the window the canvas covers.
    let area: CGRect
    /// The room around the objects that their links' curves sweep.
    static let sweep: CGFloat = 400

    var body: some View {
        Canvas { context, _ in
            context.translateBy(x: -area.minX, y: -area.minY)
            let route = WalavideoLinkRoute(around: Array(objectFrames.values))
            var shape = Path()
            func draw(_ points: [CGPoint]) {
                shape.addPath(route.path(points))
            }
            for link in links {
                guard let start = ports[.init(port: link.source, isOutput: true)],
                      let end = ports[.init(port: link.destination, isOutput: false)] else { continue }
                draw(route.points(from: CGPoint(x: start.maxX, y: start.midY), leaving: objectFrames[link.source.owner],
                                  to: CGPoint(x: end.minX, y: end.midY), entering: objectFrames[link.destination.owner]))
            }
            if let dragged, let point = ports[dragged.from] {
                draw(dragged.from.isOutput
                     ? route.points(from: CGPoint(x: point.maxX, y: point.midY), leaving: objectFrames[dragged.from.port.owner],
                                    to: dragged.location, entering: nil)
                     : route.points(from: dragged.location, leaving: nil,
                                    to: CGPoint(x: point.minX, y: point.midY), entering: objectFrames[dragged.from.port.owner]))
            }
            context.stroke(shape, with: .style(.secondary), lineWidth: 2)
        }
        .allowsHitTesting(false)
    }
}

/// The way a link goes around objects, found by GameplayKit's obstacle graph: the shortest way that keeps
/// the widest room from every object the objects leave, drawn as one soft curve guided by its turns, as the
/// links the design lead drew by hand (docs/features/objects.md).
struct WalavideoLinkRoute {
    /// The room the turns keep from objects, widest first: where the hand-drawn links pass objects (a quarter
    /// of them farther than 62 points, half farther than 25), down to half the spacing between two objects,
    /// which runs a link along the middle of their gap.
    static let clearances: [CGFloat] = [32, 16, 4]
    private let objectFrames: [CGRect]
    private let graphs: [(clearance: CGFloat, graph: GKObstacleGraph<GKGraphNode2D>)]

    init(around objectFrames: [CGRect]) {
        self.objectFrames = objectFrames
        graphs = Self.clearances.map { clearance in
            (clearance, GKObstacleGraph(obstacles: objectFrames.map { objectFrame in
                GKPolygonObstacle(points: [CGPoint(x: objectFrame.minX, y: objectFrame.minY), CGPoint(x: objectFrame.maxX, y: objectFrame.minY),
                                           CGPoint(x: objectFrame.maxX, y: objectFrame.maxY), CGPoint(x: objectFrame.minX, y: objectFrame.maxY)]
                    .map { SIMD2<Float>(Float($0.x), Float($0.y)) })
            }, bufferRadius: Float(clearance)))
        }
    }

    /// Out of the source's right side and into the destination's left side, through the widest room there is:
    /// the connection points, the points on the objects' sides, and the turns between.
    func points(from start: CGPoint, leaving source: CGRect?, to end: CGPoint, entering destination: CGRect?) -> [CGPoint] {
        func ends(_ clearance: CGFloat) -> [CGPoint] {
            [source.map { CGPoint(x: $0.maxX + clearance, y: start.y) } ?? start,
             destination.map { CGPoint(x: $0.minX - clearance, y: end.y) } ?? end]
        }
        let way = graphs.lazy.map { clearance, graph in
            let stops = ends(clearance).map { GKGraphNode2D(point: SIMD2<Float>(Float($0.x), Float($0.y))) }
            // The ends sit on the edge of the room around their objects.
            stops.forEach { graph.connectUsingObstacles(node: $0, ignoringBufferRadiusOf: graph.obstacles) }
            defer { graph.remove(stops) }
            return graph.findPath(from: stops[0], to: stops[1]).compactMap { step in
                (step as? GKGraphNode2D).map { CGPoint(x: CGFloat($0.position.x), y: CGFloat($0.position.y)) }
            }
        }.first { !$0.isEmpty }
        // Without a way through the gaps (an end inside another object), the link goes straight between the sides.
        let sides = [source.map { CGPoint(x: $0.maxX, y: start.y) } ?? start]
            + (way ?? ends(Self.clearances[Self.clearances.count - 1]))
            + [destination.map { CGPoint(x: $0.minX, y: end.y) } ?? end]
        return [start] + sides.reduce(into: []) { points, point in
            if points.last != point { points.append(point) }
        } + [end]
    }

    /// The route as one soft curve, as the hand-drawn links: straight from a connection point to its object's
    /// side, and from there a cubic B-spline that the turns guide without passing through them, so it bends at
    /// once out of the side, rounds each turn widely and never ripples. Where the curve would touch an object,
    /// the guide nearest the touch moves out from that object, so the curve arches over it; a guide with no room
    /// to move out goes back to its turn, and then gains two guides along the turn's legs, drawn in by half
    /// each time, until the curve keeps off every object. A turn drawn in to a point is the route itself.
    func path(_ points: [CGPoint]) -> Path {
        var path = Path()
        guard points.count > 2 else { return path }
        let turns = Array(points.dropFirst().dropLast())
        var guides = turns
        var reach = [CGFloat?](repeating: nil, count: turns.count)
        var expanded = Set<Int>()
        func distance(_ point: CGPoint, _ objectFrame: CGRect) -> CGFloat {
            hypot(max(objectFrame.minX - point.x, 0, point.x - objectFrame.maxX), max(objectFrame.minY - point.y, 0, point.y - objectFrame.maxY))
        }
        func toward(_ from: CGPoint, _ to: CGPoint, _ length: CGFloat) -> CGPoint {
            let whole = hypot(to.x - from.x, to.y - from.y)
            return CGPoint(x: from.x + (to.x - from.x) * length / whole, y: from.y + (to.y - from.y) * length / whole)
        }
        path.move(to: points[0])
        path.addLine(to: turns[0])
        while true {
            // Each guide with the turn it belongs to; the ends repeat so the curve starts and ends on the sides.
            var owned = [(CGPoint, Int)]()
            for (index, guide) in guides.enumerated() {
                if let reach = reach[index] {
                    owned += [(toward(guide, turns[index - 1], reach), index), (guide, index),
                              (toward(guide, turns[index + 1], reach), index)]
                } else {
                    owned.append((guide, index))
                }
            }
            owned = [owned[0], owned[0]] + owned + [owned[owned.count - 1], owned[owned.count - 1]]
            var curves = [(CGPoint, CGPoint, CGPoint, CGPoint)]()
            var touch: (point: CGPoint, objectFrame: CGRect, owners: [Int])?
            for index in 0..<(owned.count - 3) {
                let a = owned[index].0, b = owned[index + 1].0, c = owned[index + 2].0, d = owned[index + 3].0
                let curve = (CGPoint(x: (a.x + 4 * b.x + c.x) / 6, y: (a.y + 4 * b.y + c.y) / 6),
                             CGPoint(x: (2 * b.x + c.x) / 3, y: (2 * b.y + c.y) / 3),
                             CGPoint(x: (b.x + 2 * c.x) / 3, y: (b.y + 2 * c.y) / 3),
                             CGPoint(x: (b.x + 4 * c.x + d.x) / 6, y: (b.y + 4 * c.y + d.y) / 6))
                curves.append(curve)
                guard touch == nil else { continue }
                // A Bézier segment lies inside the bounds of its four control points.
                let bounds = [curve.0, curve.1, curve.2, curve.3].reduce(CGRect.null) {
                    $0.union(CGRect(origin: $1, size: .zero))
                }.insetBy(dx: -2, dy: -2)
                let nearby = objectFrames.filter { $0.intersects(bounds) }
                guard !nearby.isEmpty else { continue }
                for step in 1..<32 {
                    let t = CGFloat(step) / 32, u = 1 - t
                    let point = CGPoint(
                        x: u * u * u * curve.0.x + 3 * u * u * t * curve.1.x + 3 * u * t * t * curve.2.x + t * t * t * curve.3.x,
                        y: u * u * u * curve.0.y + 3 * u * u * t * curve.1.y + 3 * u * t * t * curve.2.y + t * t * t * curve.3.y)
                    // The stroke's width keeps off the objects, except where the curve leaves and enters the sides.
                    guard hypot(point.x - turns[0].x, point.y - turns[0].y) > 2,
                          hypot(point.x - turns[turns.count - 1].x, point.y - turns[turns.count - 1].y) > 2,
                          let objectFrame = nearby.first(where: { $0.insetBy(dx: -2, dy: -2).contains(point) }) else { continue }
                    touch = (point, objectFrame, owned[index...(index + 3)].map(\.1))
                    break
                }
            }
            guard let touch, let index = touch.owners
                .filter({ $0 > 0 && $0 < turns.count - 1 && (reach[$0] ?? .infinity) > 1 })
                .min(by: { hypot(guides[$0].x - touch.point.x, guides[$0].y - touch.point.y)
                           < hypot(guides[$1].x - touch.point.x, guides[$1].y - touch.point.y) }) else {
                for curve in curves { path.addCurve(to: curve.3, control1: curve.1, control2: curve.2) }
                break
            }
            let guide = guides[index], objectFrame = touch.objectFrame
            let legs = (hypot(turns[index].x - turns[index - 1].x, turns[index].y - turns[index - 1].y),
                        hypot(turns[index + 1].x - turns[index].x, turns[index + 1].y - turns[index].y))
            // Out from the object's nearest point, or from its middle for a guide on it.
            let nearest = CGPoint(x: min(max(guide.x, objectFrame.minX), objectFrame.maxX), y: min(max(guide.y, objectFrame.minY), objectFrame.maxY))
            let from = nearest == guide ? CGPoint(x: objectFrame.midX, y: objectFrame.midY) : nearest
            let depth = min(touch.point.x - objectFrame.minX, objectFrame.maxX - touch.point.x,
                            touch.point.y - objectFrame.minY, objectFrame.maxY - touch.point.y) + 2
            let moved = toward(guide, CGPoint(x: 2 * guide.x - from.x, y: 2 * guide.y - from.y), max(4, depth + 4))
            // Try one outward correction per turn. Repeated pushes from opposing objects can
            // send the same guide back and forth forever. After that, only tighten this turn.
            if expanded.insert(index).inserted, from != guide,
               objectFrames.allSatisfy({ distance(moved, $0) >= Self.clearances[Self.clearances.count - 1] }),
               hypot(moved.x - turns[index].x, moved.y - turns[index].y) <= max(legs.0, legs.1) {
                guides[index] = moved
            } else {
                guides[index] = turns[index]
                reach[index] = (reach[index] ?? min(legs.0, legs.1)) / 2
            }
        }
        path.addLine(to: points[points.count - 1])
        return path
    }
}

/// Objects share timeline clips' continuous corner. An effect sits inside its object
/// by `inset`, and the object's corner radius adds that inset, so the two corners share
/// their centres and are concentric.
private enum WalavideoDiagramObjectShape {
    static let inset: CGFloat = 8
    static var effect: RoundedRectangle {
        RoundedRectangle(cornerRadius: TimelineClipInteraction.cornerRadius, style: .continuous)
    }
    static var object: RoundedRectangle {
        RoundedRectangle(cornerRadius: TimelineClipInteraction.cornerRadius + inset, style: .continuous)
    }
}

/// An object's container in its colour, as its timeline clip. Its effects follow in one column
/// inside it, each an object of its own. Every object starts folded to the fields links reach or leave.
private struct WalavideoDiagramSpace: View {
    let space: Space
    @Bindable var model: EditorModel
    @State private var isUnfolded = false

    var body: some View {
        VStack(alignment: .leading) {
            WalavideoDiagramObjectHeader(title: space.name, isUnfolded: $isUnfolded)
            SpaceDimensionProperties(spaceID: space.id, model: model)
                .environment(\.walavideoLinkDiagramFields, isUnfolded ? .unfolded : .folded)
        }
        .environment(\.walavideoLinkDiagramTitle, space.name)
        .frame(width: WalavideoInspectorLayout.idealWidth, alignment: .leading)
        .background(WalavideoDiagramObjectShape.object.fill(.background))
        .modifier(WalavideoDiagramObjectAnchor(ownerID: space.id))
        .modifier(WalavideoDiagramObjectSelection(shape: WalavideoDiagramObjectShape.object, delete: nil))
    }
}

private struct WalavideoDiagramObject: View {
    let objectID: UUID
    @Bindable var model: EditorModel
    @State private var isUnfolded = false

    var body: some View {
        if let object = WalavideoAPI.object(objectID).value(in: model.project) {
            let editing = WalavideoObjectEditing(model: model, object: object)
            let binding = editing.binding
            // A value object (a variable, a computation and the like) is its values, so it has nothing to fold.
            let foldable = !ObjectKind.valueObjectKinds.contains(object.kind)
            VStack(alignment: .leading) {
                WalavideoDiagramObjectHeader(title: WalavideoObjectDisplayName.displayName(for: object),
                                    isUnfolded: foldable ? $isUnfolded : nil)
                    .fixedSize(horizontal: false, vertical: true)
                Group {
                    if object.supportsDrawing {
                        WalavideoInspectorGroup(WStrings.general) {
                            ObjectBoundaryProperties(editing: editing, boundary: model.objectBoundary(for: object))
                        }
                    }
                    if object.supportsDrawing && object.kind != .partialEffect {
                        DrawingSection(editing: editing, model: model)
                    }
                    InspectorObjectSections(object: binding, model: model)
                }
                .environment(\.walavideoLinkDiagramFields, isUnfolded || !foldable ? .unfolded : .folded)
                ForEach(object.allEffects, id: \.id) { effect in
                    WalavideoDiagramEffect(object: binding, effectID: effect.id, model: model)
                }
            }
            .environment(\.walavideoPropertyTargetIDs, [object.id])
            .environment(\.walavideoLinkDiagramTitle, WalavideoObjectDisplayName.displayName(for: object))
            .padding(WalavideoDiagramObjectShape.inset)
            // The groups indent their rows; the object is as much wider, so the rows keep the inspector's width.
            .frame(width: WalavideoInspectorLayout.idealWidth + 2 * WalavideoNumericLayout.groupContentInset, alignment: .leading)
            // The object's colour over the window's own background, so the links behind never show through.
            .background(WalavideoDiagramObjectShape.object.fill(object.walavideoFill).background(WalavideoDiagramObjectShape.object.fill(.background)))
            .modifier(WalavideoDiagramObjectAnchor(ownerID: object.id))
            .modifier(WalavideoDiagramObjectSelection(shape: WalavideoDiagramObjectShape.object, delete: {
                model.deleteObjects([object.id])
            }))
            .contextMenu {
                WalavideoAddVariableMenu(object: object, model: model)
                Button(WStrings.delete, role: .destructive) { model.deleteObjects([object.id]) }
            }
        }
    }
}

extension GraphCalculation {
    /// The calculation's name, which its header, its menus and its undo names use.
    var displayName: String {
        kind.objectKind.displayName
    }
}

/// The connection points and numeric inputs shared by computation and random objects.
@MainActor
private struct WalavideoGraphCalculationParts {
    let calculation: GraphCalculation
    let spaceID: UUID
    let model: EditorModel
    let board: WalavideoLinkDiagramBoard?
    let dragged: Binding<WalavideoDraggedLink?>?

    @ViewBuilder
    func port(_ key: String, isOutput: Bool, name: String) -> some View {
        if let board, let dragged {
            WalavideoPort(field: GraphPort(owner: calculation.id, key: key), isOutput: isOutput,
                          name: name, board: board, dragged: dragged, model: model)
        }
    }

    func inputField(_ key: String, title: String, suffix: String = "", showsTitle: Bool = true) -> some View {
        let field = GraphPort(owner: calculation.id, key: key)
        let value = Binding<Double>(get: {
            if case let .number(value) = input(key) { return value }
            return 0
        }, set: { setInput(key, .number($0)) })
        return WNumericRow(title: title, value: value, suffix: suffix, graphField: field, showsTitle: showsTitle)
    }

    /// A row or column number of a table: a whole number from 1 (HIG Text fields: a number formatter
    /// accepts only the values the field takes).
    func cellNumberField(_ key: String, title: String) -> some View {
        let value = Binding<Int>(get: {
            if case let .number(value) = input(key) { return Int(exactly: value.rounded()) ?? 1 }
            return 1
        }, set: { setInput(key, .number(Double($0))) })
        return WNumericRow(title: title, intValue: value, minimum: 1, graphField: GraphPort(owner: calculation.id, key: key))
    }

    /// An input of the type its calculation gives it. Numbers and texts are typed in the row their fields use;
    /// a calculation keeps no colour part, table, font or media to edit, so those arrive only by their link.
    @ViewBuilder
    func valueField(_ key: String, title: String) -> some View {
        let field = GraphPort(owner: calculation.id, key: key)
        switch input(key) {
        case let .some(value) where value.type == .number || value.type == .text:
            WalavideoGraphValueRow(title: title, value: Binding(get: { input(key) ?? value }, set: { setInput(key, $0) }),
                                   field: field, model: model)
        default:
            WalavideoInspectorRow(title, field: field) {}
        }
    }

    private func input(_ key: String) -> GraphValue? {
        WalavideoAPI.object(calculation.id).value(in: model.project)?.graphCalculation?.inputs[key]
    }

    private func setInput(_ key: String, _ value: GraphValue) {
        guard var updated = WalavideoAPI.object(calculation.id).value(in: model.project)?.graphCalculation else { return }
        updated.inputs[key] = value
        model.updateGraphCalculation(updated, in: spaceID)
    }

    /// Whether the calculation can take `kind` with its links as they are, by the check an edit makes.
    func accepts(_ kind: GraphCalculationKind) -> Bool {
        var updated = calculation
        updated.setKind(kind)
        return kind == calculation.kind || (try? WalavideoAPI.prepareEdit(model.project, fields: [WalavideoAPI.graphCalculationSettings(calculation.id)]) {
            $0 = updated.settings
        }) != nil
    }

    func setKind(_ kind: GraphCalculationKind) {
        var updated = calculation
        updated.setKind(kind)
        model.updateGraphCalculation(updated, in: spaceID)
    }
}

/// A computation as Scratch shows one: its inputs, the operation in the middle, and its result.
struct WalavideoComputationContent: View {
    let calculation: GraphCalculation
    let operation: GraphOperation
    let spaceID: UUID
    @Bindable var model: EditorModel
    @Environment(\.walavideoLinkDiagramBoard) private var board
    @Environment(\.walavideoDraggedLink) private var dragged

    var body: some View {
        let parts = WalavideoGraphCalculationParts(calculation: calculation, spaceID: spaceID, model: model, board: board, dragged: dragged)
        HStack {
            VStack(alignment: .leading) {
                ForEach([(GraphOperation.inputKeys[0], WStrings.graphInput1),
                         (GraphOperation.inputKeys[1], WStrings.graphInput2)].prefix(operation.inputCount), id: \.0) { key, title in
                    HStack(spacing: 6) {
                        parts.port(key, isOutput: false, name: title)
                        parts.inputField(key, title: title)
                    }
                }
            }
            // Operations of two inputs, then those of one (HIG Menus: group related objects).
            Picker(calculation.displayName, selection: Binding(get: { operation }, set: { parts.setKind(.computation($0)) })) {
                ForEach(GraphOperation.allCases.filter { $0.inputCount == 2 }, id: \.self) { Text($0.displayName).tag($0) }
                Divider()
                ForEach(GraphOperation.allCases.filter { $0.inputCount == 1 }, id: \.self) { Text($0.displayName).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
            parts.port(GraphCalculation.resultKey, isOutput: true, name: WStrings.graphResult)
        }
    }
}

/// A random number: the centre and amplitude it varies in, a maximum and a minimum each used
/// only while switched on, and the interval it changes at. Its result is the number.
struct WalavideoRandomContent: View {
    let calculation: GraphCalculation
    let usesMaximum: Bool
    let usesMinimum: Bool
    let spaceID: UUID
    @Bindable var model: EditorModel
    @Environment(\.walavideoLinkDiagramBoard) private var board
    @Environment(\.walavideoDraggedLink) private var dragged

    var body: some View {
        let parts = WalavideoGraphCalculationParts(calculation: calculation, spaceID: spaceID, model: model, board: board, dragged: dragged)
        HStack {
            VStack(alignment: .leading) {
                row(parts, "center", WStrings.randomCenter)
                row(parts, "amplitude", WStrings.randomAmplitude)
                HStack {
                    parts.port("maximum", isOutput: false, name: WStrings.randomMaximum)
                    Toggle(WStrings.randomMaximum, isOn: Binding(get: { usesMaximum }, set: {
                        parts.setKind(.random(usesMaximum: $0, usesMinimum: usesMinimum))
                    }))
                    parts.inputField("maximum", title: WStrings.randomMaximum, showsTitle: false).disabled(!usesMaximum)
                }
                HStack {
                    parts.port("minimum", isOutput: false, name: WStrings.randomMinimum)
                    Toggle(WStrings.randomMinimum, isOn: Binding(get: { usesMinimum }, set: {
                        parts.setKind(.random(usesMaximum: usesMaximum, usesMinimum: $0))
                    }))
                    parts.inputField("minimum", title: WStrings.randomMinimum, showsTitle: false).disabled(!usesMinimum)
                }
                HStack {
                    parts.port("interval", isOutput: false, name: WStrings.randomInterval)
                    parts.inputField("interval", title: WStrings.randomInterval, suffix: WStrings.sec)
                }
            }
            parts.port(GraphCalculation.resultKey, isOutput: true, name: WStrings.graphResult)
        }
    }

    private func row(_ parts: WalavideoGraphCalculationParts, _ key: String, _ title: String) -> some View {
        HStack {
            parts.port(key, isOutput: false, name: title)
            parts.inputField(key, title: title)
        }
    }
}

/// A conditional branch as the computation shows its parts: the two compared inputs and the two it
/// gives from, the comparison in the middle, and its result. The types follow the links.
struct WalavideoBranchContent: View {
    let calculation: GraphCalculation
    let comparison: GraphComparison
    let compared: GraphValueType
    let output: GraphValueType
    let spaceID: UUID
    @Bindable var model: EditorModel
    @Environment(\.walavideoLinkDiagramBoard) private var board
    @Environment(\.walavideoDraggedLink) private var dragged

    var body: some View {
        let parts = WalavideoGraphCalculationParts(calculation: calculation, spaceID: spaceID, model: model, board: board, dragged: dragged)
        HStack {
            VStack(alignment: .leading) {
                ForEach([(GraphCalculationKind.branchComparedKeys[0], WStrings.graphInput1),
                         (GraphCalculationKind.branchComparedKeys[1], WStrings.graphInput2),
                         (GraphCalculationKind.branchMatchedKey, WStrings.branchWhenMatched),
                         (GraphCalculationKind.branchOtherwiseKey, WStrings.branchOtherwise)], id: \.0) { key, title in
                    HStack(spacing: 6) {
                        parts.port(key, isOutput: false, name: title)
                        parts.valueField(key, title: title)
                    }
                }
            }
            // A comparison its links cannot take is dimmed (HIG Menus: show when an item is unavailable).
            Picker(calculation.displayName, selection: Binding(get: { comparison }, set: { parts.setKind(kind(comparing: $0)) })) {
                ForEach(GraphComparison.allCases, id: \.self) { choice in
                    Text(choice.displayName).tag(choice).disabled(!parts.accepts(kind(comparing: choice)))
                }
            }
            .labelsHidden()
            .fixedSize()
            parts.port(GraphCalculation.resultKey, isOutput: true, name: WStrings.graphResult)
        }
    }

    /// The first compared input keeps its type where the comparison takes it, otherwise takes the
    /// comparison's first type.
    private func kind(comparing choice: GraphComparison) -> GraphCalculationKind {
        .branch(choice, compares: choice.comparableTypes.contains(compared) ? compared : choice.comparableTypes[0], gives: output)
    }
}

/// The text of a table's cell: the table, the row and column numbers from 1, and its result.
struct WalavideoTableCellContent: View {
    let calculation: GraphCalculation
    let spaceID: UUID
    @Bindable var model: EditorModel
    @Environment(\.walavideoLinkDiagramBoard) private var board
    @Environment(\.walavideoDraggedLink) private var dragged

    var body: some View {
        let parts = WalavideoGraphCalculationParts(calculation: calculation, spaceID: spaceID, model: model, board: board, dragged: dragged)
        HStack {
            VStack(alignment: .leading) {
                HStack(spacing: 6) {
                    parts.port(GraphCalculationKind.tableCellTableKey, isOutput: false, name: WStrings.tableCellTable)
                    parts.valueField(GraphCalculationKind.tableCellTableKey, title: WStrings.tableCellTable)
                }
                ForEach([(GraphCalculationKind.tableCellRowKey, WStrings.tableCellRow),
                         (GraphCalculationKind.tableCellColumnKey, WStrings.tableCellColumn)], id: \.0) { key, title in
                    HStack(spacing: 6) {
                        parts.port(key, isOutput: false, name: title)
                        parts.cellNumberField(key, title: title)
                    }
                }
            }
            parts.port(GraphCalculation.resultKey, isOutput: true, name: WStrings.graphResult)
        }
    }
}

/// One effect in its object's column, in the object's colour.
private struct WalavideoDiagramEffect: View {
    @Binding var object: Object
    let effectID: UUID
    let model: EditorModel
    @State private var isUnfolded = false

    var body: some View {
        VStack(alignment: .leading) {
            WalavideoDiagramObjectHeader(title: title, isUnfolded: $isUnfolded)
            WalavideoEffectProperties(object: $object, effectID: effectID, model: model)
                .environment(\.walavideoLinkDiagramFields, isUnfolded ? .unfolded : .folded)
        }
        .environment(\.walavideoLinkDiagramTitle, title)
        .padding(WalavideoDiagramObjectShape.inset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WalavideoDiagramObjectShape.effect.fill(object.walavideoFill))
        .modifier(WalavideoDiagramObjectSelection(shape: WalavideoDiagramObjectShape.effect) {
            model.select(object.id)
            model.selectEffects([effectID], in: object)
            model.deleteSelectedEffects()
        })
    }

    private var title: String {
        if let effect = object.allVideoEffects.first(where: { $0.id == effectID }) { return effectInspectorDisplayName(effect, in: object) }
        return object.effects.first { $0.id == effectID }?.displayName ?? ""
    }
}

/// The object's name, which also opens and folds it when it has fields to fold.
private struct WalavideoDiagramObjectHeader: View {
    let title: String
    let isUnfolded: Binding<Bool>?

    var body: some View {
        if let isUnfolded {
            // A plain button takes clicks only on what it draws; the whole label opens and folds.
            Button { isUnfolded.wrappedValue.toggle() } label: {
                Label(title, systemImage: isUnfolded.wrappedValue ? "chevron.down" : "chevron.right")
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
        } else {
            Text(title)
        }
    }
}
