import AppKit
import SwiftUI
import WalavideoCore

struct WalavideoLinkPath: Equatable {
    var owners: [UUID]

    init(in space: Space, source: GraphPort?) {
        owners = [space.id]
        guard let source else { return }
        if space.timeline.findLayer(source.owner) != nil {
            owners.append(source.owner)
        } else if let layer = space.timeline.directLayer(containingObjectID: source.owner) {
            owners += [layer.id, source.owner]
            if let effect = EffectAnimationKey.referencedEffectID(in: source.key) { owners.append(effect) }
        }
    }

    mutating func select(_ id: UUID, at level: Int) {
        owners = Array(owners.prefix(level)) + [id]
    }
}

struct WalavideoLinkColumns: View {
    let model: EditorModel
    let space: Space
    let target: EditorModel.LinkTarget
    @State private var path: WalavideoLinkPath

    init(model: EditorModel, space: Space, target: EditorModel.LinkTarget) {
        self.model = model
        self.space = space
        self.target = target
        _path = State(initialValue: WalavideoLinkPath(in: space, source: space.graph.source(of: target.field)))
    }

    private static let minimumColumnWidth = NSBrowser().minColumnWidth
    private static let minimumSplitWidth: CGFloat = {
        let split = NSSplitView()
        split.dividerStyle = .thin
        return 5 * minimumColumnWidth + 4 * split.dividerThickness
    }()

    private struct Row<ID: Hashable>: Identifiable {
        let id: ID
        let name: String
    }

    private func owner(at level: Int) -> UUID? { path.owners.dropFirst(level).first }

    private func ownerTable(_ rows: [Row<UUID>], level: Int) -> some View {
        Table(rows, selection: Binding(get: { owner(at: level) }, set: { id in
            if let id { path.select(id, at: level) }
        })) {
            TableColumn("") { row in
                Text(row.name)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
                    .simultaneousGesture(TapGesture().onEnded { path.select(row.id, at: level) })
            }
            .width(min: 0, ideal: 0)
        }
    }

    private var outputs: [Row<GraphPort>] {
        guard let selected = path.owners.last else { return [] }
        return WalavideoAPI.linkSources(of: selected, in: space, for: target.field).compactMap { port -> Row<GraphPort>? in
            // Offered by the same check connecting makes, as the link diagram offers its points.
            var candidate = model.project
            guard candidate.connectGraph(port, to: target.field, in: space.id,
                                         valueAt: { model.offeredGraphValue($0, in: space.id, at: $1) }),
                  let name = WalavideoAPI.linkSourceName(of: port, in: space) else { return nil }
            return Row(id: port, name: name)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        let layer = owner(at: 1).flatMap(space.timeline.findLayer)
        let object = owner(at: 2).flatMap { id in layer?.objects.first { $0.id == id } }
        GeometryReader { viewport in
            ScrollView(.horizontal) {
                HSplitView {
                    ownerTable([Row(id: space.id, name: space.name)], level: 0)
                        .frame(minWidth: Self.minimumColumnWidth)
                    ownerTable(space.timeline.layers.enumerated().map { Row(id: $1.id, name: $1.displayName(number: $0 + 1)) }, level: 1)
                        .frame(minWidth: Self.minimumColumnWidth)
                    ownerTable((layer?.objects ?? []).map { Row(id: $0.id, name: WalavideoObjectDisplayName.displayName(for: $0)) }, level: 2)
                        .frame(minWidth: Self.minimumColumnWidth)
                    ownerTable((object?.allEffects ?? []).map { Row(id: $0.id, name: $0.displayName) }, level: 3)
                        .frame(minWidth: Self.minimumColumnWidth)
                    Table(outputs, selection: Binding(get: { space.graph.source(of: target.field) }, set: { source in
                        guard let source, source != space.graph.source(of: target.field) else { return }
                        model.setGraphSource(source, of: target.field, in: space.id,
                            sourceName: space.walavideoLinkOwnerName(source.owner), destinationName: target.title)
                    })) {
                        TableColumn("") { row in Text(row.name) }
                            .width(min: 0, ideal: 0)
                    }
                    .frame(minWidth: Self.minimumColumnWidth)
                }
                .frame(width: max(viewport.size.width, Self.minimumSplitWidth))
            }
        }
        .tableColumnHeaders(.hidden)
        .alternatingRowBackgrounds(.disabled)
        .lineLimit(1)
        .truncationMode(.tail)
        .scrollBounceBehavior(.basedOnSize, axes: [.horizontal, .vertical])
    }
}
