import AppKit
import SwiftUI
import WalavideoCore

/// Row geometry flows directly into drawing; it does not invalidate the row list's State.
public struct TachieTreeAnchors {
    public var rows: [UUID: Anchor<CGRect>] = [:]
    public var controls: [UUID: Anchor<CGRect>] = [:]
    public init(rows: [UUID: Anchor<CGRect>] = [:], controls: [UUID: Anchor<CGRect>] = [:]) {
        self.rows = rows
        self.controls = controls
    }
}

public struct TachieTreeAnchorsPreference: PreferenceKey {
    public static var defaultValue: TachieTreeAnchors { TachieTreeAnchors() }
    public static func reduce(value: inout TachieTreeAnchors, nextValue: () -> TachieTreeAnchors) {
        let next = nextValue()
        value.rows.merge(next.rows, uniquingKeysWith: { _, new in new })
        value.controls.merge(next.controls, uniquingKeysWith: { _, new in new })
    }
}

extension View {
    public func tachieRowFrame(_ id: UUID) -> some View {
        transformAnchorPreference(key: TachieTreeAnchorsPreference.self, value: .bounds) { anchors, bounds in
            anchors.rows[id] = bounds
        }
    }
}

/// A line below each folder, under its visibility control, through the rows inside it.
/// Rows a lazy stack has not created yet are outside the visible area, so the line
/// spans the created rows. A folder shown with all its parents uses the accent color.
public struct TachieFolderGuides: View {
    let entries: [(node: PSDLayerNode, depth: Int)]
    let rowFrames: [UUID: CGRect]
    let controlCenters: [UUID: CGFloat]

    public init(entries: [(node: PSDLayerNode, depth: Int)], rowFrames: [UUID: CGRect], controlCenters: [UUID: CGFloat]) {
        self.entries = entries
        self.rowFrames = rowFrames
        self.controlCenters = controlCenters
    }

    public var body: some View {
        let paths = paths()
        ZStack {
            paths.hidden.stroke(.separator, lineWidth: 1)
            paths.shown.stroke(Color.accentColor, lineWidth: 1)
        }
        .allowsHitTesting(false)
    }

    func paths() -> (shown: Path, hidden: Path) {
        let offset = entries.lazy.compactMap { entry in
            controlCenters[entry.node.id].map { $0 - CGFloat(entry.depth) * TachieLayerRowContent.indentation }
        }.first
        guard let offset else { return (Path(), Path()) }
        var shown = Path(), hidden = Path()
        var folders: [(x: CGFloat, shown: Bool, top: CGFloat?, bottom: CGFloat?)] = []
        func closeFolder() {
            let folder = folders.removeLast()
            guard let top = folder.top, let bottom = folder.bottom else { return }
            var line = Path()
            line.move(to: CGPoint(x: folder.x, y: top))
            line.addLine(to: CGPoint(x: folder.x, y: bottom))
            if folder.shown { shown.addPath(line) } else { hidden.addPath(line) }
        }
        for entry in entries {
            while folders.count > entry.depth { closeFolder() }
            if let frame = rowFrames[entry.node.id] {
                // Only measured descendants extend their open ancestors; do not scan each
                // folder's full descendant list or allocate an array for every row.
                for index in folders.indices {
                    folders[index].top = folders[index].top ?? frame.minY
                    folders[index].bottom = max(folders[index].bottom ?? frame.maxY, frame.maxY)
                }
            }
            if entry.node.kind == .folder {
                folders.append((
                    x: controlCenters[entry.node.id] ?? CGFloat(entry.depth) * TachieLayerRowContent.indentation + offset,
                    shown: entry.node.isVisible && folders.last?.shown != false,
                    top: rowFrames[entry.node.id]?.maxY, bottom: nil
                ))
            }
        }
        while !folders.isEmpty { closeFolder() }
        return (shown, hidden)
    }
}
