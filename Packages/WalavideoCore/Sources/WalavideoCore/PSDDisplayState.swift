import Foundation

/// The manual display operation of a PSD's tree, shared by the tachie settings app and the
/// tachie layers window of the editor.
extension PSDDocument {
    /// Except for hiding a shown selection object, a click shows each hidden parent folder,
    /// from the outermost one, by the same operation as clicking that folder. A forced object
    /// or a linked flip variant changes nothing else; only its parents are shown.
    public mutating func toggleVisibility(_ id: UUID) {
        guard let target = node(id: id) else { return }
        let mode = TachieControlName.parse(target.name, isFolder: target.kind == .folder).displayMode
        if linkedFlipDirection(of: target) != nil || mode != .selection || !target.isVisible {
            var ancestors: [UUID] = []
            var parent = location(of: id)?.parentID
            while let current = parent {
                ancestors.insert(current, at: 0)
                parent = location(of: current)?.parentID
            }
            for ancestor in ancestors where node(id: ancestor)?.isVisible == false {
                click(ancestor)
            }
        }
        click(id)
    }

    /// Groups are told apart by name and display mode. A shown member turns its group on
    /// by the same operation as clicking it; a selection group's on-operation shows every member.
    public mutating func showCooperationGroup(_ group: String) {
        func members(_ nodes: [PSDLayerNode], mode: TachieDisplayMode) -> [PSDLayerNode] {
            nodes.flatMap { node -> [PSDLayerNode] in
                let control = TachieControlName.parse(node.name, isFolder: node.kind == .folder)
                let own = control.cooperationGroup == group && control.displayMode == mode ? [node] : []
                return own + members(node.children, mode: mode)
            }
        }
        if members(layers, mode: .selection).contains(where: \.isVisible) {
            Self.setCooperationVisibility(group, visible: true, in: &layers)
        }
        if let shown = members(layers, mode: .exclusive).first(where: \.isVisible) {
            click(shown.id)
        }
    }

    /// A variant linked to its original follows the original; it is not switched by hand.
    public func linkedFlipDirection(of node: PSDLayerNode) -> TachieFlipDirection? {
        guard let direction = TachieControlName.parse(node.name, isFolder: node.kind == .folder).flipDirection,
              let location = location(of: node.id) else { return nil }
        let siblings = location.parentID.flatMap { self.node(id: $0)?.children } ?? layers
        guard PSDPreviewLayers.original(for: node, in: siblings) != nil else { return nil }
        return direction
    }

    private mutating func click(_ id: UUID) {
        guard let node = node(id: id), linkedFlipDirection(of: node) == nil else { return }
        let control = TachieControlName.parse(node.name, isFolder: node.kind == .folder)
        switch control.displayMode {
        case .forced: return
        case .exclusive:
            let deselectedGroups = Self.selectExclusive(id, group: control.cooperationGroup, in: &layers)
            Self.deselectExclusiveGroups(deselectedGroups, in: &layers)
        case .selection:
            if let group = control.cooperationGroup {
                Self.setCooperationVisibility(group, visible: !node.isVisible, in: &layers)
            } else {
                updateNode(id: id) { $0.isVisible.toggle() }
            }
        }
    }

    private static func selectExclusive(_ id: UUID, group: String?, in nodes: inout [PSDLayerNode]) -> Set<String> {
        let controls = nodes.map { TachieControlName.parse($0.name, isFolder: $0.kind == .folder) }
        let exclusive = nodes.indices.filter { controls[$0].displayMode == .exclusive }
        var deselectedGroups = Set<String>()
        if let selected = exclusive.first(where: {
            group == nil ? nodes[$0].id == id : controls[$0].cooperationGroup == group
        }) {
            for index in exclusive {
                if nodes[index].isVisible, let oldGroup = controls[index].cooperationGroup, oldGroup != group {
                    deselectedGroups.insert(oldGroup)
                }
                nodes[index].isVisible = index == selected
            }
        }
        for index in nodes.indices {
            deselectedGroups.formUnion(selectExclusive(id, group: group, in: &nodes[index].children))
        }
        return deselectedGroups
    }

    private static func deselectExclusiveGroups(_ groups: Set<String>, in nodes: inout [PSDLayerNode]) {
        let controls = nodes.map { TachieControlName.parse($0.name, isFolder: $0.kind == .folder) }
        let exclusive = nodes.indices.filter { controls[$0].displayMode == .exclusive }
        if exclusive.contains(where: {
            nodes[$0].isVisible && controls[$0].cooperationGroup.map(groups.contains) == true
        }), let replacement = exclusive.first(where: { controls[$0].cooperationGroup == nil }) {
            for index in exclusive { nodes[index].isVisible = index == replacement }
        }
        // A retained selection is not another on-operation. Replacements have no group.
        for index in nodes.indices { deselectExclusiveGroups(groups, in: &nodes[index].children) }
    }

    private static func setCooperationVisibility(
        _ group: String,
        visible: Bool,
        in nodes: inout [PSDLayerNode]
    ) {
        for index in nodes.indices {
            let control = TachieControlName.parse(nodes[index].name, isFolder: nodes[index].kind == .folder)
            if control.displayMode == .selection, control.cooperationGroup == group {
                nodes[index].isVisible = visible
            }
            setCooperationVisibility(group, visible: visible, in: &nodes[index].children)
        }
    }
}
