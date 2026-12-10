import Foundation

/// Per-object settings. Layer record indices survive reopening the same PSD.
public struct TachiePlayback: Codable, Equatable, Sendable {
    public var visibility: [Int: Bool] = [:]
    public var sensitivity: Double = 40
    public var monitorLayer: Int?
    public var blinkInterval: Double = 5
    public var randomBlink: Bool = true
    /// Shows the matching flip variants and mirrors the composed material.
    public var flipHorizontal: Bool = false
    public var flipVertical: Bool = false

    public init() {}

    public func applying(to source: PSDDocument) -> PSDDocument {
        var result = source
        func apply(_ nodes: inout [PSDLayerNode]) {
            for i in nodes.indices {
                if let index = nodes[i].sourceIndex, let visible = visibility[index] {
                    nodes[i].isVisible = visible
                }
                apply(&nodes[i].children)
            }
        }
        apply(&result.layers)
        PSDDocument.normalizeVisibility(in: &result.layers)
        return result
    }

    public mutating func capture(_ document: PSDDocument) {
        func collect(_ nodes: [PSDLayerNode]) -> [(Int, Bool)] {
            nodes.flatMap { node in
                (node.sourceIndex.map { [($0, node.isVisible)] } ?? [])
                + collect(node.children)
            }
        }
        visibility = Dictionary(uniqueKeysWithValues: collect(document.layers))
    }

    /// Add once when loading a playback asset. Negative record keys persist virtual choices
    /// without colliding with PSD records or storing a second automatic/manual state.
    /// Linked flip variants mirror their originals in `PSDPreviewLayers` and are left out.
    public static func addingAnimationChoices(to source: PSDDocument, name: String) -> PSDDocument {
        var result = source
        func insert(_ nodes: inout [PSDLayerNode]) {
            let siblings = nodes
            for i in nodes.indices where PSDPreviewLayers.original(for: siblings[i], in: siblings) == nil {
                insert(&nodes[i].children)
                if TachieControlName.parse(nodes[i].name, isFolder: nodes[i].kind == .folder).animation != nil {
                    nodes[i].children.insert(PSDLayerNode(name: "*" + name, isVisible: true, kind: .automatic,
                        sourceIndex: nodes[i].sourceIndex.map { -($0 + 1) }), at: 0)
                }
            }
        }
        insert(&result.layers)
        PSDDocument.normalizeVisibility(in: &result.layers)
        return result
    }

    public static func animate(_ source: PSDDocument, mouth: Double, eyes: Double) -> PSDDocument {
        var result = source
        func apply(_ nodes: inout [PSDLayerNode]) {
            for i in nodes.indices {
                if nodes[i].children.contains(where: { $0.kind == .automatic && $0.isVisible }),
                   let animation = TachieControlName.parse(nodes[i].name, isFolder: nodes[i].kind == .folder).animation {
                    let candidates = nodes[i].children.indices.filter {
                        nodes[i].children[$0].kind != .automatic && TachieControlName.parse(nodes[i].children[$0].name,
                            isFolder: nodes[i].children[$0].kind == .folder).displayMode == .exclusive
                    }
                    if !candidates.isEmpty {
                        let openness = min(1, max(0, animation == .lip ? mouth : eyes))
                        let selected = min(candidates.count - 1, Int((1 - openness) * Double(candidates.count)))
                        for (position, index) in candidates.enumerated() {
                            nodes[i].children[index].isVisible = position == selected
                        }
                    }
                }
                apply(&nodes[i].children)
            }
            nodes.removeAll { $0.kind == .automatic }
        }
        apply(&result.layers)
        return result
    }
}
