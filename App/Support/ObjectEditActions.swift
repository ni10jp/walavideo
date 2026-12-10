import AppKit
import SwiftUI

/// Cut, copy, paste and select all for the timeline's objects and effects go through the standard
/// Edit menu, whose keys the system resolves for every keyboard layout. The responder is put in the
/// window's responder chain after the focused view, so a text field keeps editing its text and any
/// other focus reaches the objects. Selecting the objects left or right of the playhead has no
/// menu object, so its keys are still read here. The preview's native player view plays and pauses
/// with the space key only while it has keyboard focus; the same key reaches the player from any
/// other focus through the same chain.
struct ObjectEditActions: NSViewRepresentable {
    /// The argument is true while the timeline has keyboard focus.
    var onCut: (Bool) -> Bool
    var onCopy: (Bool) -> Bool
    var onPaste: () -> Bool
    var onSelectAll: () -> Bool
    var canCutOrCopy: (Bool) -> Bool
    var canPaste: () -> Bool
    var canSelectAll: () -> Bool
    var onSelectSide: (Bool, Bool) -> Bool
    var onTogglePlayback: () -> Bool
    var onWindowAttach: (ObjectEditActionsNSView) -> Void

    func makeNSView(context: Context) -> ObjectEditActionsNSView {
        let view = ObjectEditActionsNSView()
        update(view)
        return view
    }

    func updateNSView(_ nsView: ObjectEditActionsNSView, context: Context) {
        update(nsView)
    }

    private func update(_ view: ObjectEditActionsNSView) {
        view.responder.onCut = onCut
        view.responder.onCopy = onCopy
        view.responder.onPaste = onPaste
        view.responder.onSelectAll = onSelectAll
        view.responder.canCutOrCopy = canCutOrCopy
        view.responder.canPaste = canPaste
        view.responder.canSelectAll = canSelectAll
        view.responder.onTogglePlayback = onTogglePlayback
        view.onSelectSide = onSelectSide
        view.onWindowAttach = onWindowAttach
    }

    static func dismantleNSView(_ nsView: ObjectEditActionsNSView, coordinator: ()) {
        nsView.teardown()
    }
}

final class ObjectEditResponder: NSResponder, NSUserInterfaceValidations {
    weak var window: NSWindow?
    var onCut: ((Bool) -> Bool)?
    var onCopy: ((Bool) -> Bool)?
    var onPaste: (() -> Bool)?
    var onSelectAll: (() -> Bool)?
    var canCutOrCopy: ((Bool) -> Bool)?
    var canPaste: (() -> Bool)?
    var canSelectAll: (() -> Bool)?
    var onTogglePlayback: (() -> Bool)?

    /// Reached only by a key no focused view used, so a text field keeps its spaces.
    override func keyDown(with event: NSEvent) {
        guard event.keyCode == 49, !event.isARepeat,
              event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
              onTogglePlayback?() == true else { return super.keyDown(with: event) }
    }

    /// A timeline click focuses its document view; copy and cut then target objects, not effects.
    private var timelineFocused: Bool { window?.firstResponder is TimelineScrollDocumentView }

    @objc func cut(_ sender: Any?) { _ = onCut?(timelineFocused) }
    @objc func copy(_ sender: Any?) { _ = onCopy?(timelineFocused) }
    @objc func paste(_ sender: Any?) { _ = onPaste?() }
    @objc override func selectAll(_ sender: Any?) { _ = onSelectAll?() }

    func validateUserInterfaceItem(_ object: any NSValidatedUserInterfaceItem) -> Bool {
        switch object.action {
        case #selector(cut(_:)), #selector(copy(_:)): canCutOrCopy?(timelineFocused) ?? false
        case #selector(paste(_:)): canPaste?() ?? false
        case #selector(selectAll(_:)): canSelectAll?() ?? false
        default: true
        }
    }
}

final class ObjectEditActionsNSView: NSView {
    let responder = ObjectEditResponder()
    var onSelectSide: ((Bool, Bool) -> Bool)?
    var onWindowAttach: ((ObjectEditActionsNSView) -> Void)?
    private var monitor: Any?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard responder.window == nil, let window else { return }
        responder.window = window
        responder.nextResponder = window.nextResponder
        window.nextResponder = responder
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window,
                  let toRight = Self.selectSide(for: event, firstResponder: event.window?.firstResponder)
            else { return event }
            return self.onSelectSide?(toRight, event.modifierFlags.contains(.option)) == true ? nil : event
        }
        onWindowAttach?(self)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window { teardown() }
        super.viewWillMove(toWindow: newWindow)
    }

    func teardown() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
        // SwiftUI can install a replacement before dismantling this view.
        var predecessor: NSResponder? = responder.window
        while let previous = predecessor, let next = previous.nextResponder {
            if next === responder {
                previous.nextResponder = responder.nextResponder
                break
            }
            predecessor = next
        }
        responder.nextResponder = nil
        responder.window = nil
    }

    /// Command-Shift-Left and -Right, with Option for the selected layers only. Arrow keys do not
    /// depend on the keyboard layout. True is right, false is left.
    static func selectSide(for event: NSEvent, firstResponder: NSResponder?) -> Bool? {
        guard event.type == .keyDown, !event.isARepeat,
              !isEditingText(firstResponder),
              event.modifierFlags.intersection([.command, .option, .control, .shift]).subtracting(.option) == [.command, .shift]
        else { return nil }
        switch event.keyCode {
        case 123: return false
        case 124: return true
        default: return nil
        }
    }

    private static func isEditingText(_ responder: NSResponder?) -> Bool {
        if responder is NSTextView || responder is NSTextField { return true }
        guard let responder else { return false }
        let name = String(describing: type(of: responder))
        return name.contains("TextInput") || name.contains("NSText")
    }
}
