import AppKit
import UniformTypeIdentifiers

@MainActor
enum TachieExportPanel {
    static func panel(model: TachieSettingsModel) -> NSSavePanel {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png, UTType(importedAs: "com.adobe.photoshop-image")]
        panel.showsContentTypes = true
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = model.url?.deletingPathExtension().lastPathComponent ?? ""
        return panel
    }

    static func present(for window: NSWindow, model: TachieSettingsModel) async {
        let panel = Self.panel(model: model)
        let response = await panel.beginSheetModal(for: window)
        panel.orderOut(nil)
        guard response == .OK, let destination = panel.url else { return }
        do {
            if panel.currentContentType == .png {
                try await model.exportPNG(to: destination)
            } else {
                try await model.exportPSD(to: destination)
            }
        } catch { model.error = error }
    }
}
