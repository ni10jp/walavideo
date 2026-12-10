import Foundation

/// Resolves display variants on a copy; preview changes never edit PSD layer records.
public enum PSDPreviewLayers {
    public static func original(for node: PSDLayerNode, in siblings: [PSDLayerNode]) -> PSDLayerNode? {
        let control = TachieControlName.parse(node.name, isFolder: node.kind == .folder)
        guard control.flipDirection != nil else { return nil }
        return siblings.first {
            $0.kind != .automatic && $0.name == control.displayName && TachieControlName.parse($0.name, isFolder: $0.kind == .folder).flipDirection == nil
        }
    }

    public static func resolve(_ nodes: [PSDLayerNode], direction: TachieFlipDirection?) -> [PSDLayerNode] {
        let controls = nodes.map { TachieControlName.parse($0.name, isFolder: $0.kind == .folder) }
        var result = nodes
        for index in result.indices where controls[index].displayMode == .forced {
            result[index].isVisible = true
        }
        for index in result.indices {
            result[index].children = resolve(result[index].children, direction: direction)
        }
        var replacements: [Int: Int] = [:]
        for index in nodes.indices where controls[index].flipDirection != nil {
            guard let source = original(for: nodes[index], in: nodes),
                  let original = nodes.firstIndex(where: { $0.id == source.id }) else { continue }
            result[index].isVisible = false
            if controls[index].flipDirection == direction, replacements[original] == nil {
                replacements[original] = index
            }
        }
        for (original, variant) in replacements {
            result[variant].isVisible = result[original].isVisible
            result[variant].children = inheritingVisibility(result[variant].children, from: result[original].children)
            if !controls[variant].overlaysOriginal { result[original].isVisible = false }
        }
        return result
    }

    private static func inheritingVisibility(_ nodes: [PSDLayerNode], from originals: [PSDLayerNode]) -> [PSDLayerNode] {
        nodes.map { node in
            var copy = node
            let name = TachieControlName.parse(node.name, isFolder: node.kind == .folder).displayName
            if let original = originals.first(where: {
                TachieControlName.parse($0.name, isFolder: $0.kind == .folder).displayName == name
            }) {
                let control = TachieControlName.parse(original.name, isFolder: original.kind == .folder)
                copy.isVisible = original.isVisible || control.displayMode == .forced
                copy.children = inheritingVisibility(copy.children, from: original.children)
            }
            return copy
        }
    }
}
