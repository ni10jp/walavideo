import Foundation

public struct PSDLayerDestination: Equatable, Sendable {
    public var parentID: UUID?
    public var index: Int

    public init(parentID: UUID?, index: Int) {
        self.parentID = parentID
        self.index = index
    }
}

extension PSDDocument {
    /// Selected ancestors carry their descendants; only independent roots are moved.
    public func movementRoots(_ selection: Set<UUID>) -> [PSDLayerNode] {
        func collect(_ nodes: [PSDLayerNode]) -> [PSDLayerNode] {
            nodes.flatMap { selection.contains($0.id) ? [$0] : collect($0.children) }
        }
        return collect(layers)
    }

    public func location(of id: UUID) -> PSDLayerDestination? {
        func find(_ nodes: [PSDLayerNode], parent: UUID?) -> PSDLayerDestination? {
            for (index, node) in nodes.enumerated() {
                if node.id == id { return PSDLayerDestination(parentID: parent, index: index) }
                if let result = find(node.children, parent: node.id) { return result }
            }
            return nil
        }
        return find(layers, parent: nil)
    }

    public func canMove(_ selection: Set<UUID>, to destination: PSDLayerDestination) -> Bool {
        let roots = movementRoots(selection)
        guard !roots.isEmpty else { return false }
        if let parentID = destination.parentID {
            guard node(id: parentID)?.kind == .folder else { return false }
            func contains(_ nodes: [PSDLayerNode]) -> Bool {
                nodes.contains { $0.id == parentID || contains($0.children) }
            }
            if contains(roots) { return false }
        }
        let siblings = destination.parentID.flatMap { node(id: $0)?.children } ?? layers
        return (0...siblings.count).contains(destination.index)
    }

    public mutating func move(_ selection: Set<UUID>, to destination: PSDLayerDestination) {
        guard canMove(selection, to: destination) else { return }
        let roots = movementRoots(selection)
        let ids = Set(roots.map(\.id))
        let siblings = destination.parentID.flatMap { node(id: $0)?.children } ?? layers
        let index = destination.index - siblings.prefix(destination.index).filter { ids.contains($0.id) }.count
        func remove(_ nodes: inout [PSDLayerNode]) {
            nodes.removeAll { ids.contains($0.id) }
            for index in nodes.indices { remove(&nodes[index].children) }
        }
        remove(&layers)
        if let parentID = destination.parentID {
            updateNode(id: parentID) { $0.children.insert(contentsOf: roots, at: index) }
        } else {
            layers.insert(contentsOf: roots, at: index)
        }
    }
}
