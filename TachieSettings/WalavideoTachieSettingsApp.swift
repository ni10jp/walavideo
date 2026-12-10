import AppKit
import SwiftUI

/// 立ち絵設定のアプリのエントリポイント。表示名はInfo.plistの`CFBundleName`（PRODUCT_NAME）。
/// 内部識別子は walavideo → docs/manifest/naming.md
@main
struct WalavideoTachieSettingsApp: App {
    var body: some Scene {
        // Opening, Open Recent and the window of a file belong to the document system. The file that
        // was opened is never written, so the new, save, rename and move commands are left out.
        DocumentGroup(viewer: { model in
            TachieSettingsWindow(model: model)
                .frame(minWidth: 840, minHeight: 520)
        }, makeReadableDocument: { _, _ in
            TachieSettingsModel()
        })
        .defaultSize(width: 1180, height: 760)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(replacing: .saveItem) {
                Button(role: .close) { NSApp.keyWindow?.performClose(nil) }
                    .keyboardShortcut("w")
            }
            TachieCommands()
            InspectorCommands()
        }
    }
}
