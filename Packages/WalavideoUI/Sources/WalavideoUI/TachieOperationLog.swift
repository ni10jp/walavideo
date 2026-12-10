import AppKit
import WalavideoCore

/// Diagnostic record of tachie editing for the 2026-10-14 workflow analysis. Debug builds only.
/// Layer and folder names and structure only: no pixels, thumbnails, previews or file locations.
@MainActor
public enum TachieOperationLog {
    #if DEBUG
    private static let start = Date()
    public static let url: URL? = {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        let folder = base.appendingPathComponent("walavideo-tachie-operation-log", isDirectory: true)
        let stamp = ISO8601DateFormatter().string(from: start).replacingOccurrences(of: ":", with: "-")
        return folder.appendingPathComponent("walavideo-tachie-operations-\(stamp).jsonl")
    }()
    private static let file: FileHandle? = {
        guard let url else { return nil }
        // A diagnostic that cannot be written never interrupts editing.
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        return try? FileHandle(forWritingTo: url)
    }()
    #endif

    public static func record(_ event: String, editor: AnyObject, _ fields: @autoclosure () -> [String: Any] = [:]) {
        #if DEBUG
        var line = fields()
        line["event"] = event
        line["t"] = (Date().timeIntervalSince(start) * 1000).rounded() / 1000
        line["time"] = ISO8601DateFormatter().string(from: Date())
        line["editor"] = String(UInt(bitPattern: ObjectIdentifier(editor).hashValue) % 1_000_000, radix: 36)
        if let input = NSApp.currentEvent { line["input"] = describe(input) }
        guard let data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]) else { return }
        file?.write(data + Data("\n".utf8))
        #endif
    }

    /// How the operation was invoked, without any typed characters.
    private static func describe(_ event: NSEvent) -> String {
        let kind = switch event.type {
        case .keyDown, .keyUp: "key"
        case .leftMouseDown, .leftMouseUp, .leftMouseDragged: "click"
        case .rightMouseDown, .rightMouseUp: "rightClick"
        default: "other"
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let modifiers = [(NSEvent.ModifierFlags.control, "control"), (.option, "option"), (.shift, "shift"), (.command, "command")]
            .filter { flags.contains($0.0) }.map(\.1)
        return ([kind] + modifiers).joined(separator: "+")
    }

    private static func short(_ id: UUID) -> String { String(id.uuidString.prefix(8)) }

    private struct Entry {
        let node: PSDLayerNode
        let parent: UUID?
        let depth: Int
    }

    private static func entries(_ layers: [PSDLayerNode]) -> [Entry] {
        var result: [Entry] = []
        func walk(_ nodes: [PSDLayerNode], parent: UUID?, depth: Int) {
            for node in nodes {
                result.append(Entry(node: node, parent: parent, depth: depth))
                walk(node.children, parent: node.id, depth: depth + 1)
            }
        }
        walk(layers, parent: nil, depth: 0)
        return result
    }

    public static func tree(_ layers: [PSDLayerNode]) -> [[String: Any]] {
        entries(layers).map { entry in
            ["id": short(entry.node.id), "parent": entry.parent.map(short) ?? "", "depth": entry.depth,
             "name": entry.node.name, "kind": "\(entry.node.kind)", "visible": entry.node.isVisible]
        }
    }

    public static func names(_ ids: Set<UUID>, in layers: [PSDLayerNode]) -> [String] {
        entries(layers).filter { ids.contains($0.node.id) }.map(\.node.name)
    }

    /// Renames, visibility changes, moves between folders, reordering, additions and removals.
    public static func diff(_ before: [PSDLayerNode], _ after: [PSDLayerNode]) -> [String: Any] {
        let oldEntries = entries(before), newEntries = entries(after)
        let old = Dictionary(uniqueKeysWithValues: oldEntries.map { ($0.node.id, $0) })
        let new = Dictionary(uniqueKeysWithValues: newEntries.map { ($0.node.id, $0) })
        var result: [String: Any] = [:]
        var renamed: [[String: Any]] = [], visibility: [[String: Any]] = [], moved: [[String: Any]] = []
        for entry in newEntries {
            guard let previous = old[entry.node.id] else { continue }
            let id = short(entry.node.id)
            if previous.node.name != entry.node.name {
                renamed.append(["id": id, "from": previous.node.name, "to": entry.node.name])
            }
            if previous.node.isVisible != entry.node.isVisible {
                visibility.append(["id": id, "name": entry.node.name, "visible": entry.node.isVisible])
            }
            if previous.parent != entry.parent {
                moved.append(["id": id, "name": entry.node.name,
                              "from": previous.parent.map { old[$0]?.node.name ?? short($0) } ?? "",
                              "to": entry.parent.map { new[$0]?.node.name ?? short($0) } ?? ""])
            }
        }
        // Sibling order among items that stayed under the same parent.
        var reordered: [[String: Any]] = []
        func siblingOrder(_ entries: [Entry], presentIn other: [UUID: Entry]) -> [UUID?: [UUID]] {
            let retained = entries.filter { entry in
                guard let counterpart = other[entry.node.id] else { return false }
                return entry.parent == counterpart.parent
            }
            return Dictionary(grouping: retained, by: \.parent).mapValues { $0.map(\.node.id) }
        }
        let previousOrder = siblingOrder(oldEntries, presentIn: new)
        for (parent, current) in siblingOrder(newEntries, presentIn: old) {
            let previous = previousOrder[parent] ?? []
            if previous != current {
                reordered.append(["parent": parent.map { new[$0]?.node.name ?? short($0) } ?? "",
                                  "from": previous.compactMap { old[$0]?.node.name },
                                  "to": current.compactMap { new[$0]?.node.name }])
            }
        }
        let added = newEntries.filter { old[$0.node.id] == nil }
            .map { ["id": short($0.node.id), "name": $0.node.name, "kind": "\($0.node.kind)"] }
        let removed = oldEntries.filter { new[$0.node.id] == nil }
            .map { ["id": short($0.node.id), "name": $0.node.name, "kind": "\($0.node.kind)"] }
        for (key, value) in [("renamed", renamed), ("visibility", visibility), ("moved", moved),
                             ("reordered", reordered), ("added", added), ("removed", removed)] where !value.isEmpty {
            result[key] = value
        }
        return result
    }
}
