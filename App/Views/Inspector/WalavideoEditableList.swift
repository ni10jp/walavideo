import SwiftUI

/// The bordered list an inspector or sheet uses for an ordered collection: selectable rows that
/// can be reordered by dragging, and a bar of buttons beneath. Effects and a magic layer's
/// characters share it.
struct WalavideoEditableList<Element: Identifiable, Row: View>: View where Element.ID: Hashable {
    let elements: [Element]
    @Binding var selection: Set<Element.ID>
    var onMove: ((IndexSet, Int) -> Void)? = nil
    @ViewBuilder let row: (Element) -> Row
    @Environment(\.defaultMinListRowHeight) private var defaultMinListRowHeight

    var body: some View {
        List(selection: $selection) {
            ForEach(elements) { element in
                row(element).tag(element.id)
            }
            .onMove(perform: onMove)
        }
        .listStyle(.bordered)
        .scrollContentBackground(.visible)
        .frame(maxWidth: .infinity)
        .frame(height: max(1, Double(defaultMinListRowHeight)) * 8)
    }
}

/// The bar of borderless icon buttons beneath a `WalavideoEditableList`.
struct WalavideoEditableListBar<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 4) {
            content
            Spacer()
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 3)
    }
}

/// One icon button of a `WalavideoEditableListBar`, named for VoiceOver and help.
struct WalavideoEditableListButton: View {
    let systemName: String
    let name: String
    var disabled = false
    let action: () -> Void

    var body: some View {
        Button(action: action) { Image(systemName: systemName) }
            .buttonStyle(.borderless)
            .disabled(disabled)
            .help(name)
            .accessibilityLabel(name)
    }
}
