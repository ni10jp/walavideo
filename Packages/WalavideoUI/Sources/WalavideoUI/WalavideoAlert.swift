import AppKit

/// Present on the owning window. A closed owner never redirects a document's panel to another document.
@MainActor
public enum WalavideoAlert {
    public static func run(_ alert: NSAlert, for window: NSWindow?) async -> NSApplication.ModalResponse {
        guard let window else { return .abort }
        return await alert.beginSheetModal(for: window)
    }

    public static func run(_ panel: NSSavePanel, for window: NSWindow?) async -> NSApplication.ModalResponse {
        guard let window else { return .abort }
        return await panel.beginSheetModal(for: window)
    }
}
