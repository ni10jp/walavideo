import AppKit
import SwiftUI
import WalavideoCore

/// The tools are separate apps inside Walavi.app. The app menu lists each one by its icon and name.
enum WalavideoTool {
    /// The app's file name is its display name, which Xcode makes from PRODUCT_NAME.
    static let tachieSettingsURL = Bundle.main.bundleURL.appending(path: "Contents/Helpers/立ち絵設定.app")
}

struct ToolCommands: Commands {
    var body: some Commands {
        CommandGroup(before: .systemServices) {
            Menu(WStrings.tools) { ToolMenuItem(url: WalavideoTool.tachieSettingsURL) }
        }
    }
}

private struct ToolMenuItem: View {
    let url: URL

    var body: some View {
        Button {
            Task {
                do {
                    try await NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
                } catch {
                    NSApplication.shared.presentError(error)
                }
            }
        } label: {
            Label { Text(Bundle(url: url)?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "") } icon: { Image(nsImage: icon) }
        }
    }

    /// Menu items show an icon at the size of the menu text.
    private var icon: NSImage {
        let appIcon = NSWorkspace.shared.icon(forFile: url.path)
        return NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
            appIcon.draw(in: rect)
            return true
        }
    }
}
