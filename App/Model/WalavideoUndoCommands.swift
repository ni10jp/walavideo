import AppKit
import SwiftUI

/// A SwiftUI WindowGroup has its own undo manager even when it edits an open document.
struct WalavideoUndoCommands: Commands {
    var body: some Commands {
        CommandGroup(replacing: .undoRedo) { WalavideoUndoMenuItems() }
    }
}

private struct WalavideoUndoMenuItems: View {
    @FocusedValue(\.editorModel) private var model
    private static let emptyHistory = UndoManager()

    private func history() -> UndoManager? {
        let window = NSApp.keyWindow
        if let field = window?.firstResponder as? NSTextView, let manager = field.undoManager,
           manager.canUndo || manager.canRedo { return manager }
        return model?.undoManager ?? window?.undoManager
    }

    var body: some View {
        // The menu describes the current document revision and its history.
        let _ = model?.project
        let _ = model?.fileUndoHistoryRevision
        let manager = history()
        Button(manager?.undoMenuItemTitle ?? Self.emptyHistory.undoMenuItemTitle) {
            performUndo(false, using: manager)
        }
        .keyboardShortcut("z", modifiers: .command)
        .disabled(manager?.canUndo != true)
        Button(manager?.redoMenuItemTitle ?? Self.emptyHistory.redoMenuItemTitle) {
            performUndo(true, using: manager)
        }
        .keyboardShortcut("z", modifiers: [.command, .shift])
        .disabled(manager?.canRedo != true)
    }

    private func performUndo(_ isRedo: Bool, using manager: UndoManager?) {
        guard let manager else { return }
        if let model, manager === model.undoManager {
            model.performUndo(isRedo)
        } else if let document = OpenDocuments.models.first(where: { $0.undoManager === manager }) {
            document.performUndo(isRedo)
        } else if isRedo {
            manager.redo()
        } else {
            manager.undo()
        }
    }
}
