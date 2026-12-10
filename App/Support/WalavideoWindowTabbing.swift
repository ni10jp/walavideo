import AppKit
import SwiftUI

/// SwiftUI has no scene modifier for window tabbing. AppKit reads this before the window
/// is shown, so an auxiliary window keeps its own frame instead of joining a tab group.
struct WalavideoTabbingDisallowed: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { View() }
    func updateNSView(_ view: NSView, context: Context) {}

    private final class View: NSView {
        override func viewWillMove(toWindow window: NSWindow?) {
            super.viewWillMove(toWindow: window)
            window?.tabbingMode = .disallowed
        }
    }
}
