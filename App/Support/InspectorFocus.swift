import AppKit
import SwiftUI

/// インスペクタ／カラーピッカー内の数値・コード欄フォーカス解除。
@MainActor
enum InspectorFocus {
    static func resign() {
        NSApp.keyWindow?.makeFirstResponder(nil)
    }
}

/// One panel observes the native responder, including fields focused before typing.
struct WalavideoInspectorFocusMonitor: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak view] event in
            guard let window = view?.window, event.window === window,
                  let editor = window.firstResponder as? NSTextView else { return event }
            // AppKit makes the edited text field its field editor's delegate.
            let input = editor.delegate as? NSView ?? editor
            guard !input.bounds.contains(input.convert(event.locationInWindow, from: nil)) else { return event }
            window.makeFirstResponder(nil)
            return event
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator() }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        if let monitor = coordinator.monitor {
            NSEvent.removeMonitor(monitor)
            coordinator.monitor = nil
        }
    }

    @MainActor
    final class Coordinator {
        var monitor: Any?
    }
}
