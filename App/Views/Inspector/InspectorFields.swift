import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WalavideoCore

// MARK: - 表示名プロトコル(純正 Picker 用)

protocol DisplayNamed {
    var displayName: String { get }
}
extension ShapeKind: DisplayNamed {}
extension SizeSpec: DisplayNamed {}
extension StrokePosition: DisplayNamed {}
extension StrokeLineJoin: DisplayNamed {}
extension PathPointKind: DisplayNamed {}
extension StrokeLineCap: DisplayNamed {}
extension StrokeBody: DisplayNamed {}
extension WalavideoCore.BlendMode: DisplayNamed {}
extension MediaTailMode: DisplayNamed {}
extension FillKind: DisplayNamed {}
extension ColorPatternKind: DisplayNamed {}
extension ShadowKind: DisplayNamed {}
extension NoiseKind: DisplayNamed {}
extension FillGradientShape: DisplayNamed {}
extension FillGradientUnit: DisplayNamed {}
extension FillGradientRepeat: DisplayNamed {}
extension FillGradientColorSpace: DisplayNamed {}
extension MediaRepetition: DisplayNamed {}

/// The disclosure is presentation state only; controls retain their existing bindings.
struct WalavideoInspectorGroup<Content: View>: View {
    let title: String
    /// A group that can be turned off shows its switch beside the title and its rows only while on.
    var isOn: Binding<Bool>? = nil
    @ViewBuilder var content: Content
    @State private var isExpanded = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(_ title: String, isOn: Binding<Bool>? = nil, initiallyExpanded: Bool = true, @ViewBuilder content: () -> Content) {
        self.title = title
        self.isOn = isOn
        self.content = content()
        _isExpanded = State(initialValue: initiallyExpanded)
    }

    @Environment(\.walavideoLinkDiagramFields) private var diagramFields

    var body: some View {
        // A folded object in the link diagram lists only the fields links reach or leave, without the groups around them.
        if diagramFields == .folded {
            VStack(alignment: .leading, spacing: 16) { content }
        } else {
            grouped
        }
    }

    private var grouped: some View {
        VStack(alignment: .leading, spacing: 16) {
            DisclosureGroup(isExpanded: $isExpanded.animation(reduceMotion ? nil : .default)) {
                if isOn?.wrappedValue ?? true {
                    // Editing must not change the lazy stack's estimated height above the visible row.
                    VStack(alignment: .leading, spacing: 16) { content }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 8)
                    .padding(.horizontal, WalavideoNumericLayout.groupContentInset)
                }
            } label: {
                HStack {
                    Text(title)
                    if let isOn {
                        Spacer()
                        Toggle(title, isOn: isOn)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.mini)
                            .padding(.trailing)
                    }
                }
            }
            Divider()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

enum WalavideoInspectorLayout {
    /// The inspector column's widths, which an object of the link diagram shares.
    static let minWidth: CGFloat = 270
    static let idealWidth: CGFloat = 340
}

/// Explicit native stack layout for properties outside a Form.
struct WalavideoInspectorRow<Content: View>: View {
    let title: String
    var field: GraphPort? = nil
    @ViewBuilder var content: Content

    init(_ title: String, field: GraphPort? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.field = field
        self.content = content()
    }

    @Environment(EditorModel.self) private var model: EditorModel?
    @Environment(\.walavideoPropertyTargetIDs) private var targetIDs

    var body: some View {
        Group {
            if let field, let model, (targetIDs ?? [field.owner]) == [field.owner], let source = model.graphSource(of: field) {
                WalavideoLinkedField(title: title, field: field, source: source)
            } else {
                HStack(alignment: .firstTextBaseline) {
                    Text(title)
                        .modifier(WalavideoFieldMenu(field: field, name: title))
                    Spacer()
                    if let field, let model, (targetIDs ?? [field.owner]) == [field.owner], model.receivesLink(field) {
                        WalavideoLinkButton(field: field, title: title, model: model)
                    }
                    content
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
        .modifier(WalavideoFieldPorts(field: field, name: title))
    }
}

struct WalavideoLinkButton: View {
    let field: GraphPort
    let title: String
    let model: EditorModel
    @Environment(\.openWindow) private var openWindow

    @Environment(\.walavideoCanChooseLinkSource) private var canChooseLinkSource

    var body: some View {
        if canChooseLinkSource {
            Button(WStrings.fieldLinks, systemImage: "link.badge.plus") {
                if let space = WalavideoAPI.space(containingGraphOwner: field.owner, in: model.project) {
                    model.linkTarget = .init(spaceID: space.id, field: field, title: title)
                    openWindow(id: WalavideoWindowID.fieldLinks)
                }
            }
            .buttonStyle(.borderless)
            .labelStyle(.iconOnly)
            .controlSize(.small)
            .buttonSizing(.fitted)
        }
    }
}

struct WalavideoLinkedField: View {
    let title: String
    let field: GraphPort
    let source: GraphPort
    var showsTitle = true
    @Environment(EditorModel.self) private var model

    var body: some View {
        if let space = WalavideoAPI.space(containingGraphOwner: field.owner, in: model.project) {
            let origin = WalavideoAPI.object(source.owner).value(in: model.project)
            GroupBox {
                VStack(alignment: .leading) {
                    if let value = model.evaluatedGraphValue(source, in: space.id) {
                        if case let .number(number) = value {
                            WNumericRow(title: title, value: .constant(number), showsTitle: showsTitle,
                                        linkedField: field)
                        } else {
                            WalavideoGraphValueRow(title: title, value: .constant(value), model: model, showsTitle: showsTitle)
                                .disabled(true)
                        }
                    }
                    HStack {
                        // Only an object has an inspector to show.
                        if let origin {
                            Button(WalavideoObjectDisplayName.displayName(for: origin)) { model.select(origin.id) }
                                .buttonSizing(.flexible)
                        }
                        Button {
                            model.setGraphSource(nil, of: field, in: space.id,
                                                 sourceName: origin.map(WalavideoObjectDisplayName.displayName) ?? "",
                                                 destinationName: title)
                        } label: {
                            Text(Image(systemName: "xmark"))
                        }
                        .accessibilityLabel(WStrings.disconnectGraph)
                    }
                }
                .frame(maxWidth: .infinity)
                // The rows inside show the link's value as in the inspector, not as fields of an object in the link diagram.
                .environment(\.walavideoLinkDiagramFields, nil)
            }
        }
    }
}

/// A field's own menu, on its name. Adding a variable there makes the variable feed the field.
/// Without one object's field (several targets, or no connection point) the name has no menu.
struct WalavideoFieldMenu: ViewModifier {
    let field: GraphPort?
    let name: String
    /// Rows also appear outside an editor, such as in settings; there no field is given.
    @Environment(EditorModel.self) private var model: EditorModel?
    @Environment(\.walavideoPropertyTargetIDs) private var targetIDs

    func body(content: Content) -> some View {
        // A context menu hides what does not apply (HIG Context menus): a field that already
        // takes a link keeps its one source.
        // An empty variable has no value yet to make a variable from.
        if let field, let model, (targetIDs ?? [field.owner]) == [field.owner],
           let space = WalavideoAPI.space(containingObject: field.owner, in: model.project),
           WalavideoAPI.graphSource(of: field, in: model.project) == nil,
           WalavideoAPI.object(field.owner).value(in: model.project)?.graphValues[field.key] != nil {
            // "Add Object" > "Variable" as in the add-object menu; the variable starts as the field's value.
            content.contextMenu {
                Menu(WStrings.addObject) {
                    Button(ObjectKind.variable.displayName) {
                        model.makeVariable(from: field, in: space.id, name: name)
                    }
                }
            }
        } else {
            content
        }
    }
}

/// A single on/off setting uses the system checkbox and its own label.
struct WalavideoInspectorToggle: View {
    let title: String
    let values: [Binding<Bool>]

    init(_ title: String, isOn: Binding<Bool>) {
        self.title = title
        values = [isOn]
    }

    /// One checkbox for several values: the standard mixed state where they differ.
    init(_ title: String, sources: [Binding<Bool>]) {
        self.title = title
        values = sources
    }

    var body: some View {
        Toggle(title, sources: values, isOn: \.self)
            .toggleStyle(.checkbox)
            .frame(maxWidth: .infinity, alignment: .leading)
            .modifier(WalavideoFieldPorts(field: nil, name: title))
    }
}

// MARK: - 再利用フィールド

/// SwiftUI の配置規則に検索欄を移動させず、置いた場所に留める AppKit 純正検索欄。
struct WSearchField: NSViewRepresentable {
    @Binding var text: String
    let prompt: String

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = prompt
        field.sendsSearchStringImmediately = true
        field.sendsWholeSearchString = false
        field.controlSize = .regular
        field.target = context.coordinator
        field.action = #selector(Coordinator.searchChanged(_:))
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.parent = self
        field.placeholderString = prompt
        if field.stringValue != text {
            field.stringValue = text
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        var parent: WSearchField

        init(_ parent: WSearchField) {
            self.parent = parent
        }

        @objc func searchChanged(_ sender: NSSearchField) {
            parent.text = sender.stringValue
        }
    }
}

struct WLabeledText: View {
    let title: String
    @Binding var text: String
    var field: GraphPort? = nil

    var body: some View {
        WCommittedText(title: title, value: text, field: field) { text = $0 }
    }
}

/// 確定時だけ値を渡す標準 TextField。追記型の記録に、入力途中の文字列を残さない。
struct WCommittedText: View {
    let title: String
    let value: String
    let contributedText: String
    var field: GraphPort? = nil
    let onCommit: (String) -> Void
    @State private var draft: String
    @State private var commit: ((String) -> Void)?
    @FocusState private var isFocused: Bool

    init(title: String, value: String, contributedText: String = "", field: GraphPort? = nil,
         onCommit: @escaping (String) -> Void) {
        self.title = title
        self.value = value
        self.contributedText = contributedText
        self.field = field
        self.onCommit = onCommit
        _draft = State(initialValue: value)
    }

    var body: some View {
        WalavideoInspectorRow(title, field: field) {
            VStack(alignment: .leading) {
                TextField("", text: $draft)
                    .accessibilityLabel(title)
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.leading)
                    .focused($isFocused)
                    .onChange(of: value) { _, latest in
                        if !isFocused { draft = latest }
                    }
                    .onChange(of: isFocused) { _, focused in
                        if focused {
                            draft = value
                            commit = onCommit
                        } else {
                            finishEditing()
                        }
                    }
                    .onSubmit { isFocused = false }
                    .onDisappear { finishEditing() }
                    .onExitCommand {
                        guard isFocused else { return }
                        commit = nil
                        draft = value
                        isFocused = false
                    }
                if !contributedText.isEmpty {
                    Text((draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : "---\n\n") + contributedText)
                        .textSelection(.enabled)
                }
            }
        }
    }
    private func finishEditing() {
        let action = commit
        commit = nil
        action?(draft)
    }

}

struct WChoicePicker<Value: Hashable, Content: View>: View {
    let title: String
    @Binding var selection: Value
    @ViewBuilder var content: Content

    var body: some View {
        WalavideoInspectorRow(title) {
            Picker(title, selection: $selection) { content }.labelsHidden()
        }
    }
}

struct WEnumPicker<T: DisplayNamed & CaseIterable & Hashable>: View where T.AllCases: RandomAccessCollection {
    let title: String
    @Binding var selection: T
    /// 項目に添えるシンボルの名前。なければ文字だけ。
    var symbol: (T) -> String? = { _ in nil }
    var body: some View {
        WChoicePicker(title: title, selection: $selection) {
            ForEach(Array(T.allCases), id: \.self) { option in
                if let name = symbol(option) {
                    Label(option.displayName, image: name).tag(option)
                } else {
                    Text(option.displayName).tag(option)
                }
            }
        }
    }
}

/// アンカー(3x3 プリセット)を選ぶポップオーバー付きボタン。
struct WAnchorButton: View {
    let title: String
    @Binding var anchor: CGPoint
    var details: AnyView? = nil
    @State private var show = false

    private static let cells: [(x: CGFloat, y: CGFloat, id: String, label: String)] = [
        (0, 0, "0-0", WStrings.topLeft), (0.5, 0, "0.5-0", WStrings.top), (1, 0, "1-0", WStrings.topRight),
        (0, 0.5, "0-0.5", WStrings.left), (0.5, 0.5, "0.5-0.5", WStrings.centre), (1, 0.5, "1-0.5", WStrings.right),
        (0, 1, "0-1", WStrings.bottomLeft), (0.5, 1, "0.5-1", WStrings.bottom), (1, 1, "1-1", WStrings.bottomRight),
    ]

    var body: some View {
        WalavideoInspectorRow(title) {
            Button { show.toggle() } label: {
                Text(anchorLabel)
            }
            .popover(isPresented: $show) {
                VStack {
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(28), spacing: 6), count: 3), spacing: 6) {
                    ForEach(Self.cells, id: \.id) { cell in
                        let selected = abs(anchor.x - cell.x) < 1e-6 && abs(anchor.y - cell.y) < 1e-6
                        Button {
                            anchor = CGPoint(x: cell.x, y: cell.y)
                            show = false
                        } label: {
                            Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                        }
                        .buttonStyle(.borderless)
                        .frame(width: 28, height: 28)
                        .accessibilityLabel(cell.label)
                    }
                }
                .environment(\.layoutDirection, .leftToRight)
                if let details { details }
                }
                .padding()
            }
        }
    }

    private var anchorLabel: String {
        Self.cells.first {
            abs(anchor.x - $0.x) < 1e-6 && abs(anchor.y - $0.y) < 1e-6
        }?.label ?? WStrings.custom
    }
}

enum WalavideoObjectDisplayName {
    /// 名前 → 図形種類 → 立ち絵 → 種別の一般名。
    static func displayName(for object: Object) -> String {
        let trimmed = object.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        if object.kind == .shape, let kind = object.shape?.kind {
            return kind.displayName
        }
        if object.tachie != nil { return WStrings.tachieMaterial }
        return object.kind.displayName
    }
}

struct WalavideoMediaImporter: ViewModifier {
    @Binding var isPresented: Bool
    let allowedContentTypes: [UTType]
    let onSelect: (URL) -> Void
    let onFailure: (Error) -> Void
    var onCancellation: () -> Void = {}

    func body(content: Content) -> some View {
        content.fileImporter(isPresented: $isPresented, allowedContentTypes: allowedContentTypes,
                             allowsMultipleSelection: false, onCompletion: { result in
            switch result {
            case .success(let urls):
                if let url = urls.first { onSelect(url) } else { onCancellation() }
            case .failure(let error): onFailure(error)
            }
        }, onCancellation: onCancellation)
    }
}

struct WMediaFileField: View {
    let title: String
    /// The object that takes the file by default. A caller that handles the file itself passes none.
    let objectID: UUID?
    let media: MediaRef?
    let model: EditorModel
    let allowedContentTypes: [UTType]
    /// The connection point when the file is a value field, as a colour part's image or video.
    var field: GraphPort? = nil
    var onSelect: ((URL) -> Void)? = nil
    @State private var importing = false

    var body: some View {
        WalavideoInspectorRow(title, field: field) {
            HStack(spacing: 8) {
                Text(media?.displayName ?? WStrings.notSelected)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Button { importing = true } label: {
                    Image(systemName: "folder")
                }
                .accessibilityLabel(ApprovedUIStrings.chooseFile)
                .help(ApprovedUIStrings.chooseFile)
            }
        }
        .modifier(WalavideoMediaImporter(isPresented: $importing, allowedContentTypes: allowedContentTypes, onSelect: { url in
            if let onSelect {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                onSelect(url)
            } else if let objectID {
                do {
                    try model.setMedia(objectID: objectID, url: url, isCurrent: { model.isDocumentWindowOpen })
                } catch { model.presentError(error) }
            }
        }, onFailure: { model.presentError($0) }))
    }
}
