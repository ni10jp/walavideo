import AppKit
import SwiftUI
import WalavideoCore

/// Shared native row controls; callers supply the same PSD visibility operation.
public struct TachieLayerRowContent: View {
    /// Rows inside a folder are indented by this much per level in every layer tree.
    public static let indentation: CGFloat = 32

    let node: PSDLayerNode
    let image: NSImage?
    let flipDirection: TachieFlipDirection?
    let toggle: () -> Void

    public init(node: PSDLayerNode, image: NSImage?, flipDirection: TachieFlipDirection?, toggle: @escaping () -> Void) {
        self.node = node
        self.image = image
        self.flipDirection = flipDirection
        self.toggle = toggle
    }

    private var control: TachieControlName {
        TachieControlName.parse(node.name, isFolder: node.kind == .folder)
    }
    /// Names a forced-display row's button by what pressing it does to this layer or folder.
    var forcedDisplayName: String {
        switch (node.kind == .folder, node.isVisible) {
        case (true, true): WStrings.hideForcedFolder
        case (true, false): WStrings.showForcedFolder
        case (false, true): WStrings.hideForcedLayer
        case (false, false): WStrings.showForcedLayer
        }
    }
    @ViewBuilder private var visibilityControl: some View {
        // The icons of items that cannot be switched still show their parents when clicked.
        if let direction = flipDirection {
            Button(action: toggle) {
                Image(systemName: direction.symbolName)
                    .frame(width: 16)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(direction.accessibilityName)
        } else {
            switch control.displayMode {
            case .selection:
                Toggle(node.isVisible ? WStrings.hideValue(control.displayName) : WStrings.showValue(control.displayName), isOn: Binding(
                    get: { node.isVisible },
                    set: { _ in toggle() }
                ))
                .toggleStyle(.checkbox)
                .labelsHidden()
                .fixedSize()
            case .exclusive:
                TachieRadioButton(isOn: node.isVisible, name: control.displayName) {
                    toggle()
                }
                .fixedSize()
            case .forced:
                Button(action: toggle) {
                    Image(systemName: "lock.fill")
                        .frame(width: 16)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(forcedDisplayName)
                .help(forcedDisplayName)
            }
        }
    }

    public var body: some View {
        HStack(spacing: 8) {
            visibilityControl
                .anchorPreference(key: TachieTreeAnchorsPreference.self, value: .bounds) {
                    TachieTreeAnchors(controls: [node.id: $0])
                }
            if node.kind == .folder {
                Image(systemName: control.folderSymbolName)
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
            } else if node.kind == .pixel {
                TachieThumbnail(image: image)
                    .frame(width: 24, height: 24)
            }
            Text(control.displayName)
                .fixedSize()
            Spacer(minLength: 0)
        }
        .frame(minHeight: 24)
    }
}

/// Only changes that affect row widths invalidate the measurement, not visibility or selection.
public struct TachieLayerWidthInput: Equatable {
    let name: String
    let kind: PSDLayerKind
    let depth: Int
    let flipDirection: TachieFlipDirection?

    public init(_ entry: (node: PSDLayerNode, depth: Int), flipDirection: TachieFlipDirection? = nil) {
        name = entry.node.name
        kind = entry.node.kind
        depth = entry.depth
        self.flipDirection = flipDirection
    }
}

extension TachieLayerRowContent {
    /// A lazy stack cannot find its widest off-screen row. Measure with one reusable native host
    /// when the row names or hierarchy change; scrolling creates only the visible row controls.
    public static func treeWidth(entries: [(node: PSDLayerNode, depth: Int)],
                          flipDirection: (PSDLayerNode) -> TachieFlipDirection?) -> CGFloat {
        func row(_ entry: (node: PSDLayerNode, depth: Int)) -> some View {
            TachieLayerRowContent(node: entry.node, image: nil,
                                 flipDirection: flipDirection(entry.node), toggle: {})
                .padding(.vertical, 5).padding(.horizontal, 8)
                .padding(.leading, CGFloat(entry.depth) * indentation)
                .padding(.horizontal)
        }
        guard let first = entries.first else { return 0 }
        let host = NSHostingView(rootView: row(first))
        var width: CGFloat = 0
        for entry in entries {
            host.rootView = row(entry)
            width = max(width, host.fittingSize.width)
        }
        return width
    }
}

/// A square that takes its size from the caller or, in a Label, from the list's icon slot.
public struct TachieThumbnail: View {
    let image: NSImage?

    public init(image: NSImage?) { self.image = image }

    public var body: some View {
        Checkerboard()
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image { Image(nsImage: image).resizable().scaledToFit() }
            }
            .clipShape(.rect(cornerRadius: 3))
    }
}

private struct TachieRadioButton: NSViewRepresentable {
    let isOn: Bool
    let name: String
    let action: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(isOn: isOn, action: action) }
    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(radioButtonWithTitle: "", target: context.coordinator, action: #selector(Coordinator.select(_:)))
        return button
    }
    func updateNSView(_ button: NSButton, context: Context) {
        button.state = isOn ? .on : .off
        button.setAccessibilityLabel(name)
        context.coordinator.isOn = isOn
        context.coordinator.action = action
    }
    @MainActor final class Coordinator: NSObject {
        var isOn: Bool
        var action: () -> Void
        init(isOn: Bool, action: @escaping () -> Void) {
            self.isOn = isOn
            self.action = action
        }
        /// A click advances the button's own state. SwiftUI updates it only when the
        /// document changes, so show the document's state until then.
        @objc func select(_ sender: NSButton) {
            sender.state = isOn ? .on : .off
            action()
        }
    }
}

extension PSDLayerNode {
    /// Both layer trees search the name they show, as people search their own text.
    public func matchesTreeSearch(_ text: String) -> Bool {
        TachieControlName.parse(name, isFolder: kind == .folder).displayName.localizedStandardContains(text)
    }
}

extension TachieControlName {
    /// A lip-sync or blink folder shows what it animates instead of a plain folder.
    public var folderSymbolName: String {
        switch animation {
        case .lip: "mouth.fill"
        case .blink: "eye.fill"
        case nil: "folder.fill"
        }
    }
}

extension TachieFlipDirection {
    public var symbolName: String {
        switch self {
        case .horizontal: "arrow.left.arrow.right"
        case .vertical: "arrow.up.arrow.down"
        case .both: "arrow.up.and.down.and.arrow.left.and.right"
        }
    }
    public var accessibilityName: String {
        switch self {
        case .horizontal: WStrings.horizontalFlip
        case .vertical: WStrings.verticalFlip
        case .both: WStrings.bothFlip
        }
    }
}
