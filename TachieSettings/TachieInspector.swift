import SwiftUI
import WalavideoCore
import WalavideoUI

struct TachieInspector: View {
    @Bindable var model: TachieSettingsModel
    @FocusState private var isNameFocused: Bool

    var body: some View {
        Form {
            LabeledContent(WStrings.name) {
                TextField("", text: Binding(
                    get: { Set(model.selectedNodes.map(\.name)).count == 1 ? model.primaryNode?.name ?? "" : "" },
                    set: { model.setRawName($0) }
                ))
                .labelsHidden()
                .accessibilityLabel(WStrings.name)
                .disabled(model.selection.count != 1)
                .focused($isNameFocused)
                .onChange(of: isNameFocused) { _, focused in
                    if !focused { model.endTextEdit() }
                }
            }
            TachieDisplayModePicker(model: model)
    
            // One Form row, like a numeric row with Stop Animation below its value.
            VStack {
                LabeledContent(WStrings.cooperationDisplay) {
                    Button(model.cooperationTitle) { model.isCooperationSheetPresented = true }
                }
                if model.selectionHasCooperationGroup {
                    Button(WStrings.clearCooperationGroup) { model.setCooperationGroup(nil) }
                        .buttonSizing(.flexible)
                }
            }
            .sheet(isPresented: $model.isCooperationSheetPresented) {
                TachieCooperationSheet(model: model)
            }
            .disabled(model.selectedNodes.isEmpty || containsFlip || model.selectedNodes.contains { parsed($0).displayMode == .forced })
    
            TachiePropertyPicker(WStrings.animation, sources: model.selectedNodes.map { node in
                Binding(get: { parsed(node).animation }, set: { model.setAnimation($0) })
            }) {
                Text(WStrings.none).tag(TachieAnimationKind?.none)
                Text(WStrings.lipSync).tag(TachieAnimationKind?.some(.lip))
                Text(WStrings.blink).tag(TachieAnimationKind?.some(.blink))
            }
            .disabled(model.selectedNodes.isEmpty || model.selectedNodes.contains { $0.kind != .folder } || containsFlip)
    
            // A linked variant leads to its original or drops the link; otherwise it can be linked.
            VStack {
                if model.selection.count == 1, let node = model.primaryNode, let original = model.flipOriginal(of: node) {
                    Button(WStrings.openValue(parsed(original).displayName)) { model.reveal(original.id) }
                        .buttonSizing(.flexible)
                    Button(WStrings.clearFlipLink) { model.clearFlipLink() }
                        .buttonSizing(.flexible)
                } else {
                    Button(WStrings.setAsFlipVariant) { model.isFlipSheetPresented = true }
                        .buttonSizing(.flexible)
                }
            }
            .disabled(model.selection.count != 1)
            .sheet(isPresented: $model.isFlipSheetPresented) {
                if let node = model.primaryNode { TachieFlipSheet(model: model, node: node) }
            }
        }
        .formStyle(.grouped)
    }

    private var containsFlip: Bool { model.selectedNodes.contains { parsed($0).flipDirection != nil } }
    private func parsed(_ node: PSDLayerNode) -> TachieControlName {
        TachieControlName.parse(node.name, isFolder: node.kind == .folder)
    }
}

/// Links the selected item to an original in its folder: which flip shows it, and whether
/// it replaces or overlays the original. Radio buttons, as the HIG advises for a few exclusive choices.
private struct TachieFlipSheet: View {
    @Bindable var model: TachieSettingsModel
    let node: PSDLayerNode
    @Environment(\.dismiss) private var dismiss
    @State private var target: UUID?
    @State private var direction = TachieFlipDirection.horizontal
    @State private var overlays = false

    var body: some View {
        let candidates = model.flipCandidates(for: node)
        VStack(spacing: 0) {
            List(candidates, selection: $target) { candidate in
                Label {
                    Text(TachieControlName.parse(candidate.name, isFolder: candidate.kind == .folder).displayName)
                } icon: {
                    if candidate.kind == .folder {
                        Image(systemName: TachieControlName.parse(candidate.name, isFolder: true).folderSymbolName)
                    } else {
                        TachieThumbnail(image: candidate.sourceIndex.flatMap { model.compositor?.images[$0] }
                            .map { NSImage(cgImage: $0, size: .zero) })
                    }
                }
                .tag(candidate.id)
            }
            Form {
                Picker(WStrings.flipCondition, selection: $direction) {
                    ForEach(TachieFlipDirection.allCases, id: \.self) { Text($0.accessibilityName).tag($0) }
                }
                .pickerStyle(.radioGroup)
                Picker(WStrings.flipMethod, selection: $overlays) {
                    Text(WStrings.replaceLinkTarget).tag(false)
                    Text(WStrings.overlayLinkTarget).tag(true)
                }
                .pickerStyle(.radioGroup)
            }
            // The columns style puts each radio button on its own row, label first.
            // It is placed at the leading edge to line up with the list above.
            .formStyle(.columns)
            .fixedSize()
            .frame(maxWidth: .infinity, alignment: .leading)
            .scenePadding()
        }
        // The system places a sheet's cancel and confirm buttons.
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(role: .cancel) { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(role: .confirm) {
                    if let original = candidates.first(where: { $0.id == target }) {
                        model.linkFlip(to: original, direction: direction, overlays: overlays)
                    }
                    dismiss()
                }
                .disabled(target == nil)
            }
        }
        .frame(minWidth: 470, idealWidth: 470, minHeight: 400, idealHeight: 400)
        // A list inside can grow when people enlarge the sheet; it opens at the former form size.
        .presentationSizing(.fitted)
    }
}

/// The inspector and the Edit menu set the same display mode on the selected items.
struct TachieDisplayModePicker: View {
    let model: TachieSettingsModel?
    var showsShortcuts = false

    var body: some View {
        // Flip variants follow their originals and are left out of a mixed selection.
        let nodes = (model?.selectedNodes ?? []).filter {
            TachieControlName.parse($0.name, isFolder: $0.kind == .folder).flipDirection == nil
        }
        TachiePropertyPicker(WStrings.displayMethod, sources: nodes.map { node in
            Binding(get: { TachieControlName.parse(node.name, isFolder: node.kind == .folder).displayMode },
                    set: { model?.setDisplayMode($0) })
        }) {
            Text(WStrings.selectionDisplay).tag(TachieDisplayMode.selection)
                .keyboardShortcut(showsShortcuts ? KeyboardShortcut("1") : nil)
            Text(WStrings.exclusiveDisplay).tag(TachieDisplayMode.exclusive)
                .keyboardShortcut(showsShortcuts ? KeyboardShortcut("2") : nil)
            Text(WStrings.forcedDisplay).tag(TachieDisplayMode.forced)
                .keyboardShortcut(showsShortcuts ? KeyboardShortcut("3") : nil)
        }
        .disabled(nodes.isEmpty)
    }
}

/// Chooses the cooperation group like the effect catalog: categories, search, and creation.
/// Groups and categories live in layer names, so a new one is listed only while this sheet
/// is open, until an item uses it.
private struct TachieCooperationSheet: View {
    @Bindable var model: TachieSettingsModel
    @Environment(\.dismiss) private var dismiss
    private enum Sidebar: Hashable {
        case all
        case category(String)
    }
    @State private var sidebar = Sidebar.all
    @State private var search = ""
    @State private var addedCategories: [String] = []
    @State private var addedGroups: [String] = []
    @State private var renamedGroups: [String: String] = [:]
    @State private var isNamingCategory = false
    @State private var categoryName = ""

    private var categories: [String] {
        Set(addedCategories + availableGroups.compactMap(TachieControlName.cooperationCategory(of:)))
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private var category: String? {
        if case let .category(name) = sidebar { name } else { nil }
    }

    private var availableGroups: [String] {
        model.cooperationGroups.map { renamedGroups[$0] ?? $0 } + addedGroups
    }

    private var groups: [String] {
        Set(availableGroups).sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }.filter { group in
            (category == nil || TachieControlName.cooperationCategory(of: group) == category)
                && (search.isEmpty || group.localizedStandardContains(search))
        }
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $sidebar) {
                sidebarRow(WStrings.all, category: nil).tag(Sidebar.all)
                ForEach(categories, id: \.self) { name in
                    sidebarRow(name, category: name).tag(Sidebar.category(name))
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                HStack {
                    Button(WStrings.newCategory, systemImage: "plus") {
                        categoryName = ""
                        isNamingCategory = true
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help(WStrings.newCategory)
                    Spacer()
                }
                .padding()
            }
        } detail: {
            List {
                ForEach(groups, id: \.self) { group in
                    // A Button would take the mouse down that starts a drag, so the row
                    // is a tap target with the button trait, like the layer tree rows.
                    Text(group)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(.rect)
                        .onTapGesture { choose(group) }
                        .accessibilityAddTraits(.isButton)
                        .accessibilityAction { choose(group) }
                        .draggable(group)
                        .contextMenu {
                            if TachieControlName.cooperationCategory(of: group) != nil {
                                Button(WStrings.removeFromCategory) { move([group], to: nil) }
                            }
                        }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                HStack {
                    Button(WStrings.addGroup, systemImage: "plus") { model.isGroupPopoverPresented = true }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .help(WStrings.addGroup)
                        .popover(isPresented: $model.isGroupPopoverPresented) {
                            GroupCreationPopover(model: model) { name in
                                addedGroups.append(category.map { $0 + "/" + name } ?? name)
                                TachieOperationLog.record("groupCreated", editor: model, ["name": addedGroups.last ?? ""])
                            }
                        }
                    Spacer()
                    Button(WStrings.cancel, role: .cancel) { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
                .padding()
            }
        }
        .searchable(text: $search, placement: .sidebar)
        .frame(minWidth: 470, idealWidth: 470, minHeight: 400, idealHeight: 400)
        // A list inside can grow when people enlarge the sheet; it opens at the former form size.
        .presentationSizing(.fitted)
        .alert(WStrings.name, isPresented: $isNamingCategory) {
            TextField("", text: $categoryName)
                .accessibilityLabel(WStrings.name)
            Button(role: .confirm) {
                addedCategories.append(categoryName)
                sidebar = .category(categoryName)
                TachieOperationLog.record("categoryCreated", editor: model, ["name": categoryName])
            }
            .disabled(categoryName.isEmpty)
            Button(role: .cancel) {}
        }
    }

    private func sidebarRow(_ title: String, category: String?) -> some View {
        Text(title)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
            .dropDestination(for: String.self) { dropped, _ in move(dropped, to: category) }
    }

    private func choose(_ group: String) {
        model.setCooperationGroup(group, renamedGroups: renamedGroups)
        dismiss()
    }

    /// Renames the group in the layers that use it and in the groups made in this sheet.
    @discardableResult
    private func move(_ groups: [String], to category: String?) -> Bool {
        for group in groups {
            let renamed = TachieControlName.cooperationGroup(group, inCategory: category)
            for original in model.cooperationGroups where (renamedGroups[original] ?? original) == group {
                renamedGroups[original] = renamed
            }
            addedGroups = addedGroups.map {
                $0 == group ? TachieControlName.cooperationGroup(group, inCategory: category) : $0
            }
        }
        return !groups.isEmpty
    }
}

private struct GroupCreationPopover: View {
    @Bindable var model: TachieSettingsModel
    let create: (String) -> Void

    private func submit() {
        guard !model.newGroupName.isEmpty else { return }
        create(model.newGroupName)
        model.newGroupName = ""
        model.isGroupPopoverPresented = false
    }

    var body: some View {
        Form {
            TextField(WStrings.newGroupName, text: $model.newGroupName)
                .onSubmit {
                    submit()
                }
            HStack {
                Button(WStrings.cancel, role: .cancel) {
                    model.newGroupName = ""
                    model.isGroupPopoverPresented = false
                }
                Spacer()
                Button(WStrings.createGroup, action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.newGroupName.isEmpty)
            }
        }
        .formStyle(.columns)
        .padding()
        .fixedSize()
    }
}
