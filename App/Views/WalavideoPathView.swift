import SwiftUI
import WalavideoCore

/// The separate window that edits the points of the selected line.
struct WalavideoPathView: View {
    @Bindable var model: EditorModel
    var presentedTarget: ShapeEditAddress? = nil

    var body: some View {
        if let target = presentedTarget ?? model.pathViewTarget,let object=WalavideoAPI.object(target.objectID).value(in: model.project),
           let shape=target.shape(in:object),shape.kind == .path {
            // 動かしている点は、再生位置での形を見せる。編集は保存されている値へ書く。
            let shown = target.shape(in:model.evaluatedObject(object)) ?? shape
            HSplitView {
                WalavideoPathCanvas(model: model, object: object, target:target, shape: shown, animatedHandles: target.animatedHandles(in:object))
                    .frame(minWidth: 200, minHeight: 200)
                WalavideoPathPoints(model: model, target: target, shape: shape, shown: shown)
                    .frame(minWidth: 320)
            }
            .environment(model)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(WStrings.pathView)
        }
    }
}

private extension ShapeSpec {
    /// 選んでいる点。選びがなければ、または消えていれば、最初の点。
    func selectedHandle(_ handle: PathHandle?) -> PathHandle? {
        if let handle, subpaths.anchor(at: handle.address) != nil { return handle }
        return subpaths.addresses.first.map { PathHandle(address: $0, role: .anchor) }
    }

    func selectedAddress(_ handle: PathHandle?) -> PathAddress? { selectedHandle(handle)?.address }
}

extension PathPointKind {
    /// 点の種類を表すカスタムシンボル(`WalavideoSymbols.xcassets`)。
    var symbolName: String {
        switch self {
        case .line: "walavideo.point.straight"
        case .mirrored: "walavideo.point.mirrored"
        case .aligned: "walavideo.point.aligned"
        case .independent: "walavideo.point.independent"
        }
    }
}

/// The object's space, the placement of the line in it, and the preview frame being shown.
private struct WalavideoPathStageGeometry {
    let spaceID: UUID
    let projectSize: CGSize
    /// 線の座標(左上が箱の左上)から、プロジェクトの座標へ。
    let pathToProject: CGAffineTransform
}

/// 動画の枠と合成プレビューの上で、線の点を動かす。拡大とスクロールは標準のスクロールビューに任せる。
private struct WalavideoPathCanvas: View {
    @Bindable var model: EditorModel
    let object: Object
    let target:ShapeEditAddress
    /// 再生位置での形。
    let shape: ShapeSpec
    /// 値にアニメーションがあり、ここでは動かせない点。
    let animatedHandles: Set<PathHandle>
    /// 書類(動画の枠)の大きさを100%とした、いまの拡大率。
    @State private var magnification: CGFloat = 1
    @State private var drag: Drag?

    /// A gesture keeps its first values, so the view does not rescale while a point is dragged.
    private struct Drag {
        let handle: PathHandle
        let origin: PathPoint
        let pathToProject: CGAffineTransform
    }

    private var stage: WalavideoPathStageGeometry? {
        do { return try resolvedStage() }
        catch is BoundaryRenderRequest { return nil }
        catch { Task { model.presentError(error) }; return nil }
    }

    private func resolvedStage() throws -> WalavideoPathStageGeometry? {
        guard let space = WalavideoAPI.space(containingObject: object.id, in: model.project) else { return nil }
        var project = model.project
        project.rootSpaceID = space.id
        let frame = model.previewFrame(inSpaceID: space.id)
        project = try AppObjectPlacementResolver.resolvingSpaceDimensions(in: project,
            spaceID: space.id, frame: frame, mediaPixelSize: { model.mediaPixelSizes[$0.token] },
            boundaryMeasurements: model.boundaryMeasurements(in: space.id))
        let resolver = AppObjectPlacementResolver(project: project, frame: frame,
                                                mediaPixelSize: { model.mediaPixelSizes[$0.token] },
            boundaryMeasurements: model.boundaryMeasurements(in: space.id))
        let references = try resolver.placementBoundaries(of: model.evaluatedObject(object))
        let enclosures = try resolver.enclosureBoundaries(of: model.evaluatedObject(object))
        let box = shape.geometryBox
        // 点がなければ、線の座標をそのまま枠の座標とする。
        let local:CGAffineTransform
        switch target {
        case .object:
            let evaluated = resolver.evaluated(object)
            let toBox = box.isNull ? CGAffineTransform.identity
                : CGAffineTransform(translationX: -box.minX, y: -box.minY)
            var geometry = VideoEffectGeometry(bounds: resolver.effectBaseBounds(of: evaluated), yAxisPointsDown: true)
            let measurements = try model.boundaryMeasurements(for: evaluated.id, effects: evaluated.imageVideoEffects,
                frame: frame, spaceID: space.id)
            local = toBox.concatenating(geometry.applyEnabled(evaluated.imageVideoEffects,
                projectSize: project.rootSpace.pixelSize, placementBoundaries: references, contourMeasurements: measurements,
                enclosureBoundaries: enclosures))
        case let .effect(_,id):
            let evaluated=model.evaluatedObject(object)
            guard let geometry = model.effectBoundaryGeometry(objectID: object.id, effectID: id, atFrame: frame),
                  let toBoundary = evaluated.videoEffects.first(where: { $0.id == id })?.settings.declaration.shapeToBoundary
            else { return nil }
            local = toBoundary(geometry, project.rootSpace.pixelSize, box)
        }
        let placement=try resolver.resolve(object)
        let output:CGAffineTransform = switch target {case .object:placement.objectBoundaryTransform;case .effect:placement.drawingTransform}
        let pathToProject=local.concatenating(output)
        return WalavideoPathStageGeometry(spaceID: space.id, projectSize: project.rootSpace.pixelSize,
                                          pathToProject: pathToProject)
    }

    var body: some View {
        if let stage {
            // 最大は実寸(100%)。プレビューは、その倍率の大きさで描き直す。
            WalavideoMagnifyingScrollView(documentSize: stage.projectSize, maximumMagnification: 1,
                                          magnification: $magnification, interaction: interaction(stage)) {
                WalavideoPathStage(model: model, object: object, shape: shape, animatedHandles: animatedHandles,
                                   stage: stage, pathToProject: drag?.pathToProject ?? stage.pathToProject,
                                   magnification: magnification)
                    .environment(model)
            }
            .onDisappear { finishDrag() }
        }
    }

    private func interaction(_ stage: WalavideoPathStageGeometry) -> WalavideoDocumentInteraction {
        let pathToProject = drag?.pathToProject ?? stage.pathToProject
        return WalavideoDocumentInteraction(
            handle: { point, radius in nearestHandle(to: point, within: radius, pathToProject: pathToProject) },
            begin: { handle in
                model.selectedPathHandle = handle
                guard !animatedHandles.contains(handle),
                      let origin = shape.subpaths.handles.first(where: { $0.handle == handle })?.point else { return false }
                model.beginEditGesture()
                drag = Drag(handle: handle, origin: origin, pathToProject: stage.pathToProject)
                return true
            },
            drag: { handle, delta in
                guard let drag, abs(drag.pathToProject.a * drag.pathToProject.d - drag.pathToProject.b * drag.pathToProject.c) > 0 else { return }
                let inverse = drag.pathToProject.inverted()
                let moved = PathPoint(x: drag.origin.x + inverse.a * delta.dx + inverse.c * delta.dy,
                                      y: drag.origin.y + inverse.b * delta.dx + inverse.d * delta.dy)
                model.editPathSubpaths(target: target) { $0.move(handle, to: moved) }
            },
            end: { finishDrag() },
            click: { point, reach in
                addPoint(at: point, reach: reach, pathToProject: pathToProject)
            },
            remove: { removeSelected() },
            nudge: { delta in nudge(delta) },
            menu: { point, radius in contextMenu(at: point, radius: radius, stage: stage, pathToProject: pathToProject) }
        )
    }

    private func nearestHandle(to point: CGPoint, within radius: CGFloat, pathToProject: CGAffineTransform) -> PathHandle? {
        shape.subpaths.handles
            .map { entry -> (PathHandle, CGFloat) in
                let place = CGPoint(x: entry.point.x, y: entry.point.y).applying(pathToProject)
                return (entry.handle, hypot(place.x - point.x, place.y - point.y))
            }
            .filter { $0.1 <= radius }
            .min { $0.1 < $1.1 }?.0
    }

    /// 点の上では点の種類と削除、どこでもクリックと同じ位置への追加。
    private func contextMenu(at point: CGPoint, radius: CGFloat, stage: WalavideoPathStageGeometry,
                             pathToProject: CGAffineTransform) -> NSMenu {
        let menu = NSMenu()
        let handle = nearestHandle(to: point, within: radius, pathToProject: pathToProject)
        if let handle {
            model.selectedPathHandle = handle
            let address = handle.address
            if let kind = shape.subpaths.kind(at: address) {
                let kinds = NSMenu()
                for candidate in PathPointKind.allCases {
                    let entry = WalavideoClosureMenuItem(title: candidate.displayName) {
                        model.editPathSubpaths(target: target) { _ = $0.convert(at: address, to: candidate) }
                    }
                    entry.image = NSImage(named: candidate.symbolName)
                    entry.preferredImageVisibility = .visible
                    entry.state = candidate == kind ? .on : .off
                    kinds.addItem(entry)
                }
                let parent = NSMenuItem(title: WStrings.pointType, action: nil, keyEquivalent: "")
                parent.submenu = kinds
                menu.addItem(parent)
            }
        }
        menu.addItem(WalavideoClosureMenuItem(title: WStrings.addPath) {
            addPoint(at: point, reach: radius, pathToProject: pathToProject)
        })
        // The destructive item goes last (HIG Context menus).
        if let handle {
            let address = handle.address
            menu.addItem(.separator())
            menu.addItem(WalavideoClosureMenuItem(title: WStrings.deletePath) {
                model.editPathSubpaths(target: target) { _ = $0.removeAnchor(at: address) }
                model.selectedPathHandle = PathHandle(
                    address: PathAddress(subpath: address.subpath, index: max(address.index - 1, 0)), role: .anchor)
            })
        }
        return menu
    }

    private func finishDrag() {
        guard drag != nil else { return }
        drag = nil
        model.endEditGesture(actionName: WStrings.edit)
    }

    /// クリックが線に届いていれば、その位置で線を分けて点を足す。届いていなければ、最後の線の終わりに足す。
    private func addPoint(at point: CGPoint, reach: CGFloat, pathToProject: CGAffineTransform) {
        guard abs(pathToProject.a * pathToProject.d - pathToProject.b * pathToProject.c) > 0 else { return }
        var transform = pathToProject
        let local = point.applying(pathToProject.inverted())
        var inserted: PathAddress?
        if let path = shape.pathGeometry.copy(using: &transform),
           path.copy(strokingWithWidth: reach * 2, lineCap: .round, lineJoin: .round,
                     miterLimit: 1).contains(point) {
            model.editPathSubpaths(target: target) {
                inserted = $0.insertAnchor(near: PathPoint(x: point.x, y: point.y), transform: pathToProject)
            }
        }
        if inserted == nil {
            model.editPathSubpaths(target: target) { inserted = $0.appendAnchor(PathAnchor(x: local.x, y: local.y)) }
        }
        if let inserted { model.selectedPathHandle = PathHandle(address: inserted, role: .anchor) }
    }

    private func removeSelected() {
        guard let address = shape.selectedAddress(model.selectedPathHandle) else { return }
        model.editPathSubpaths(target: target) { _ = $0.removeAnchor(at: address) }
        model.selectedPathHandle = PathHandle(
            address: PathAddress(subpath: address.subpath, index: max(address.index - 1, 0)), role: .anchor)
    }

    /// 矢印キーで、選んだ点を書類の向きに動かす。
    private func nudge(_ delta: CGVector) {
        guard let stage, let handle = shape.selectedHandle(model.selectedPathHandle), !animatedHandles.contains(handle),
              let current = shape.subpaths.handles.first(where: { $0.handle == handle })?.point else { return }
        let inverse = stage.pathToProject.inverted()
        let moved = PathPoint(x: current.x + inverse.a * delta.dx + inverse.c * delta.dy,
                              y: current.y + inverse.b * delta.dx + inverse.d * delta.dy)
        model.editPathSubpaths(target: target) { $0.move(handle, to: moved) }
    }
}

/// スクロールビューの書類の見た目。座標は動画の枠のpx。マウスとキーは書類のビューが受ける。
private struct WalavideoPathStage: View {
    @Bindable var model: EditorModel
    let object: Object
    let shape: ShapeSpec
    let animatedHandles: Set<PathHandle>
    let stage: WalavideoPathStageGeometry
    let pathToProject: CGAffineTransform
    let magnification: CGFloat
    @Environment(\.displayScale) private var displayScale

    /// 1画面pxにあたる書類の長さ。印と線の太さを、拡大しても同じ大きさに保つ。
    private var unit: CGFloat { 1 / (magnification * displayScale) }

    var body: some View {
        ZStack(alignment: .topLeading) {
            ProjectPreviewImage(model: model, pixelScale: magnification * displayScale,
                                frame: model.previewFrame(inSpaceID: stage.spaceID), spaceID: stage.spaceID)
                .frame(width: stage.projectSize.width, height: stage.projectSize.height)
            overlay(pathToProject)
            ForEach(shape.subpaths.handles, id: \.handle) { entry in
                marker(entry.handle)
                    .accessibilityHidden(true)
                    .position(CGPoint(x: entry.point.x, y: entry.point.y).applying(pathToProject))
            }
        }
        .frame(width: stage.projectSize.width, height: stage.projectSize.height, alignment: .topLeading)
    }

    private func overlay(_ pathToProject: CGAffineTransform) -> some View {
        let color = Color(object.color)
        return Canvas { context, _ in
            let box = shape.geometryBox
            if !box.isNull {
                // 線の置かれた場所の、オブジェクトの境界。
                context.stroke(Path(box).applying(pathToProject), with: .color(color), lineWidth: unit)
            }
            context.stroke(Path(shape.pathGeometry).applying(pathToProject), with: .color(color), lineWidth: unit)
            var lines = Path()
            for line in shape.subpaths.controlLines {
                lines.move(to: CGPoint(x: line.control.x, y: line.control.y).applying(pathToProject))
                lines.addLine(to: CGPoint(x: line.anchor.x, y: line.anchor.y).applying(pathToProject))
            }
            context.stroke(lines, with: .color(color), lineWidth: unit)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// 掴む範囲は、見える印より広くとる。
    private static let target: CGFloat = 22

    private func marker(_ handle: PathHandle) -> some View {
        let selected = shape.selectedHandle(model.selectedPathHandle) == handle
        let color = Color(object.color)
        return Group {
            switch handle.role {
            case .anchor:
                Rectangle()
                    .fill(selected ? color : Color(nsColor: .windowBackgroundColor))
                    .overlay { Rectangle().strokeBorder(color, lineWidth: 1.5 / displayScale) }
                    .frame(width: 8, height: 8)
            case .handleIn, .handleOut:
                Circle()
                    .fill(selected ? color : Color(nsColor: .windowBackgroundColor))
                    .overlay { Circle().strokeBorder(color, lineWidth: 1.5 / displayScale) }
                    .frame(width: 8, height: 8)
            }
        }
        .opacity(animatedHandles.contains(handle) ? 0.4 : 1)
        .frame(width: Self.target, height: Self.target)
        .contentShape(Rectangle())
        .scaleEffect(1 / magnification)
    }
}

private struct WalavideoPathPoints: View {
    @Bindable var model: EditorModel
    let target:ShapeEditAddress
    private var objectID:UUID {target.objectID}
    private var usesStroke: Bool { WalavideoAPI.object(objectID).value(in: model.project).map { target.usesPathStroke(in: $0) } ?? false }
    let shape: ShapeSpec
    /// 再生位置での形。表の表示に使う。
    let shown: ShapeSpec

    private struct Row: Identifiable {
        let id: PathAddress
        let anchor: PathAnchor
    }

    private var rows: [Row] {
        shown.subpaths.addresses.compactMap { address in
            shown.subpaths.anchor(at: address).map { Row(id: address, anchor: $0) }
        }
    }

    private static let coordinate = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0...2))

    private var selectedAddress: PathAddress? { shape.selectedAddress(model.selectedPathHandle) }

    var body: some View {
        VSplitView {
            VStack(spacing: 0) {
                pointTable
                WalavideoEditableListBar {
                    WalavideoEditableListButton(systemName: "plus", name: WStrings.addPath) { model.addPathPoint() }
                }
            }
            fields
        }
    }

    private var fields: some View {
        Group {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let address = selectedAddress {
                        WalavideoInspectorGroup(WStrings.pathData) { pointFields(address) }
                    }
                    if usesStroke { WalavideoInspectorGroup(WStrings.strokeStyle) { strokeFields } }
                }
                .padding()
            }
            .frame(minHeight: 160)
        }
    }

    private var pointTable: some View {
            Table(rows, selection: Binding(
                get: { selectedAddress },
                set: { address in model.selectedPathHandle = address.map { PathHandle(address: $0, role: .anchor) } }
            )) {
                TableColumn(WStrings.coordinateX) { row in Text(row.anchor.x, format: Self.coordinate) }
                    .width(min: 40, ideal: 52)
                TableColumn(WStrings.coordinateY) { row in Text(row.anchor.y, format: Self.coordinate) }
                    .width(min: 40, ideal: 52)
                TableColumn(WStrings.cornerRadius) { row in Text(row.anchor.cornerRadius, format: Self.coordinate) }
                    .width(min: 40, ideal: 44)
                TableColumn(WStrings.legacyCorners) { row in
                    if row.anchor.legacyCorner {
                        Image(systemName: "checkmark").accessibilityLabel(WStrings.legacyCorners)
                    }
                }.width(min: 56, ideal: 64)
                TableColumn("") { row in
                    Button {
                        model.editPathSubpaths(target: target) { $0.removeAnchor(at: row.id) }
                        model.selectedPathHandle = PathHandle(
                            address: PathAddress(subpath: row.id.subpath, index: max(row.id.index - 1, 0)), role: .anchor)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(WStrings.deletePath)
                }.width(28)
            }
            .alternatingRowBackgrounds(.disabled)
            .frame(minHeight: 96, idealHeight: 160)
    }

    // MARK: 点

    @ViewBuilder
    private func pointFields(_ address: PathAddress) -> some View {
        let anchor = shape.subpaths.anchor(at: address)
        WalavideoNumericGroup {
            pointRow(WStrings.coordinateX, address, .x)
            pointRow(WStrings.coordinateY, address, .y)
            if let kind = shape.subpaths.kind(at: address) {
                WEnumPicker(title: WStrings.pointType, selection: Binding(
                    get: { kind },
                    set: { newKind in
                        model.editPathSubpaths(target: target) { $0.convert(at: address, to: newKind) }
                        model.selectedPathHandle = PathHandle(address: address, role: .anchor)
                    }
                ), symbol: { $0.symbolName })
            }
            // 前側は出る側、後ろ側は入る側。ない側の欄は出さない。
            if anchor?.handleOut != nil {
                pointRow(WStrings.controlPointFrontX, address, .handleOutX)
                pointRow(WStrings.controlPointFrontY, address, .handleOutY)
            }
            if anchor?.handleIn != nil {
                pointRow(WStrings.controlPointBackX, address, .handleInX)
                pointRow(WStrings.controlPointBackY, address, .handleInY)
            }
            pointRow(WStrings.cornerRadius, address, .cornerRadius)
            WalavideoInspectorToggle(WStrings.legacyCorners, isOn: legacyBinding(address))
            if usesStroke {
                pointRow(WStrings.leftWidth, address, .leftWidth, percent: true)
                pointRow(WStrings.rightWidth, address, .rightWidth, percent: true)
                pointRow(WStrings.opacity, address, .opacity, percent: true, maximum: 1)
            }
        }
    }

    /// 点の1つの値の欄。保存は倍率(100%が1)で、欄には%で見せる。
    @ViewBuilder
    private func pointRow(_ title: String, _ address: PathAddress, _ property: PathPointProperty,
                          percent: Bool = false, maximum: Double = .infinity) -> some View {
        let scale = percent ? 100.0 : 1
        let stored = Binding<Double>(
            get: { shape.subpaths.anchor(at: address)?.value(property) ?? 0 },
            set: { value in
                model.editPathSubpaths(target: target) {
                    _ = $0.editAnchor(at: address) { $0.setValue(percent ? min(max(value, 0), maximum) : value, property) }
                }
            }
        )
        if let id = shape.subpaths.anchor(at: address)?.id {
            WNumericRow(
                title: title,
                value: Binding(get: { stored.wrappedValue * scale }, set: { stored.wrappedValue = $0 / scale }),
                suffix: percent ? "%" : "", animatable: true, format: .number.precision(.fractionLength(0...2)),
                animation: WObjectAnimationBinding(objectID: objectID, propertyKey: target.animationKey(property.key(id)), fallback: stored,
                                                 displayValue: { $0 * scale }, storageValue: { $0 / scale }))
        }
    }

    private func legacyBinding(_ address: PathAddress) -> Binding<Bool> {
        Binding(
            get: { shape.subpaths.anchor(at: address)?.legacyCorner ?? false },
            set: { value in model.editPathSubpaths(target: target) { _ = $0.editAnchor(at: address) { $0.legacyCorner = value } } }
        )
    }

    // MARK: 線のスタイル

    @ViewBuilder
    private var strokeFields: some View {
        WalavideoNumericGroup {
            strokeNumber(WStrings.strokeWidth,\.width,.strokeWidth)
            WEnumPicker(title:WStrings.strokeBody,selection:strokeBinding(\.body))
            if shape.stroke.body == .dashed {
                strokeNumber(WStrings.dashLength,\.dashLength,.dashLength)
                strokeNumber(WStrings.dashGap,\.dashGap,.dashGap)
                strokeNumber(WStrings.startPosition,\.dashOffset,.dashOffset)
            }
            WEnumPicker(title:WStrings.lineCap,selection:strokeBinding(\.lineCap))
            WEnumPicker(title:WStrings.cornerShape,selection:strokeBinding(\.lineJoin))
            WNumericRow(title:WStrings.miterLimitAngle,value:strokeBinding(\.miterLimitAngleDegrees),suffix:"°",sliderRange:0.1...179.9)
                .disabled(shape.stroke.lineJoin != .miter)
            strokeNumber(WStrings.trimStart,\.trimStart,.trimStart,suffix:"%",range:0...100)
            strokeNumber(WStrings.trimEnd,\.trimEnd,.trimEnd,suffix:"%",range:0...100)
            strokeNumber(WStrings.trimOffset,\.trimOffset,.trimOffset,suffix:"%",range:-100...100)
        }
    }

    private func strokeNumber(_ title:String,_ path:WritableKeyPath<WalavideoCore.StrokeStyle,Double>,_ property:AnimatedProperty,
                              suffix:String="px",range:ClosedRange<Double>?=nil) -> some View {
        let value=strokeBinding(path)
        return WNumericRow(title:title,value:value,suffix:suffix,animatable:true,
            animation:WObjectAnimationBinding(objectID:objectID,propertyKey:target.animationKey(property.rawValue),fallback:value,displayValue:{$0},storageValue:{$0}),sliderRange:range)
    }

    private func strokeBinding<Value>(_ keyPath: WritableKeyPath<WalavideoCore.StrokeStyle, Value>) -> Binding<Value> {
        Binding(
            get: { shape.stroke[keyPath: keyPath] },
            set: { value in model.editPathStroke(target: target) { $0[keyPath: keyPath] = value } }
        )
    }
}

struct WalavideoPathViewCommands: Commands {
    let showsCockpitMode: Bool
    @FocusedValue(\.editorModel) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(after: .toolbar) {
            Button(WStrings.pathView) {
                guard let model else { return }
                openWindow(id: WalavideoWindowID.pathView, value: model.documentID)
            }
            .disabled(!showsCockpitMode || model == nil)
        }
    }
}
