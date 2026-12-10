import SwiftUI

/// The open documents, by `EditorModel.documentID`. A window that belongs to a document is opened
/// with that id, because a window's value must be `Codable`; the window finds the model here.
@MainActor
enum OpenDocuments {
    private final class Entry {
        weak var model: EditorModel?
        init(_ model: EditorModel) { self.model = model }
    }

    private static var entries: [UUID: Entry] = [:]

    static func register(_ model: EditorModel) {
        entries[model.documentID] = Entry(model)
    }

    static func model(for id: UUID) -> EditorModel? {
        entries[id]?.model
    }

    static var models: [EditorModel] {
        entries.values.compactMap(\.model)
    }
}

private struct EditorModelFocusedKey: FocusedValueKey {
    typealias Value = EditorModel
}

extension FocusedValues {
    /// The document of the window in front, for the menus and the utility windows.
    var editorModel: EditorModel? {
        get { self[EditorModelFocusedKey.self] }
        set { self[EditorModelFocusedKey.self] = newValue }
    }
}

/// The content of a window that belongs to a document. It shows nothing and closes when the
/// document it names is gone, and it makes the document the one the menus act on.
struct DocumentWindowContent<Content: View>: View {
    let documentID: UUID?
    @ViewBuilder var content: (EditorModel) -> Content
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if let model = documentID.flatMap(OpenDocuments.model(for:)), model.isDocumentWindowOpen {
            content(model)
                .environment(model)
                .focusedSceneValue(\.editorModel, model)
        } else {
            Color.clear.onAppear { dismiss() }
        }
    }
}
