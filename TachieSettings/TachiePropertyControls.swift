import SwiftUI

/// SwiftUI's multi-source controls require a nonempty collection.
/// With no selection, use a disabled single-value control without selecting an option.
struct TachiePropertyPicker<Value: Hashable, Content: View>: View {
    let title: String
    let sources: [Binding<Value>]
    let content: () -> Content

    init(_ title: String, sources: [Binding<Value>],
         @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.sources = sources
        self.content = content
    }

    var body: some View {
        if sources.isEmpty {
            Picker(title, selection: Binding<Value?>.constant(nil), content: content)
                .disabled(true)
        } else {
            Picker(title, sources: sources, selection: \.self, content: content)
        }
    }
}

struct TachiePropertyToggle: View {
    let title: String
    let sources: [Binding<Bool>]

    init(_ title: String, sources: [Binding<Bool>]) {
        self.title = title
        self.sources = sources
    }

    var body: some View {
        if sources.isEmpty {
            Toggle(title, isOn: .constant(false)).disabled(true)
        } else {
            Toggle(title, sources: sources, isOn: \.self)
        }
    }
}
