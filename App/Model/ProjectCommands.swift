import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WalavideoCore
import WalavideoUI

struct EditorCommandScope: Hashable {
    var canSelectAllInSelectedLayers: Bool
    var isTextInputFocused: Bool = false
}

/// 独立ウインドウが、通常のタイムライン選択とは別に削除対象を持つための
/// 純正メニューコマンド用コンテキスト。
struct ObjectDeletionTarget: Hashable {
    var objectID: UUID
}

private struct EditorCommandScopeFocusedKey: FocusedValueKey {
    typealias Value = EditorCommandScope
}

private struct ObjectDeletionTargetFocusedKey: FocusedValueKey {
    typealias Value = ObjectDeletionTarget
}

extension FocusedValues {
    var editorCommandScope: EditorCommandScope? {
        get { self[EditorCommandScopeFocusedKey.self] }
        set { self[EditorCommandScopeFocusedKey.self] = newValue }
    }

    var objectDeletionTarget: ObjectDeletionTarget? {
        get { self[ObjectDeletionTargetFocusedKey.self] }
        set { self[ObjectDeletionTargetFocusedKey.self] = newValue }
    }
}

/// The menus of the project. New, Open, Open Recent, Save and the rest of the File menu come from the
/// document system. Menu content is a view so that it follows the focused document.
struct ProjectCommands: Commands {
    let showsCockpitMode: Bool

    var body: some Commands {
        CommandMenu(WStrings.project) { ProjectMenuItems(showsCockpitMode: showsCockpitMode) }

        CommandGroup(after: .pasteboard) {
            SelectAllInSelectedLayersMenuItem()
            AddTextPartCustomizationMenuItem()
            WalavideoSendPromptMenuItem(showsCockpitMode: showsCockpitMode)
        }
        CommandMenu(WStrings.timeline) { TimelineMenuItems(showsCockpitMode: showsCockpitMode) }
    }
}

private struct WalavideoSendPromptMenuItem: View {
    let showsCockpitMode: Bool
    @FocusedValue(\.editorModel) private var model

    var body: some View {
        Button(WStrings.sendPrompt) {
            guard let model else { return }
            Task {
                do { try await model.insight.send(model.insight.draft, in: model) }
                catch is CancellationError {}
                catch { model.presentError(error) }
            }
        }
        .keyboardShortcut(.return, modifiers: .command)
        .disabled(showsCockpitMode || model?.insight.canSendDraft != true ||
            model?.documentWindow?.attachedSheet != nil)
    }
}

private struct AddTextPartCustomizationMenuItem: View {
    @FocusedValue(\.walavideoAddTextPartCustomizationAction) private var add

    var body: some View {
        Button(WStrings.addTextPartCustomizationFromSelection) { add?() }
            .disabled(add == nil)
    }
}

private struct SelectAllInSelectedLayersMenuItem: View {
    @FocusedValue(\.editorModel) private var model
    @FocusedValue(\.editorCommandScope) private var commandScope

    var body: some View {
        Button(WStrings.selectAllInSelectedLayers) {
            guard !EditorModel.isEditingTextInput else { return }
            model?.selectAllObjects(selectedLayersOnly: true)
        }
        .keyboardShortcut("a", modifiers: [.option, .command])
        .disabled(commandScope?.canSelectAllInSelectedLayers != true)
    }
}

private struct ProjectMenuItems: View {
    let showsCockpitMode: Bool
    @FocusedValue(\.editorModel) private var model

    var body: some View {
        Button(WStrings.magicLayerMenuItem) {
            guard let model else { return }
            let spaceID = model.editingSpaceID
            Task {
                guard let id = await WalavideoFolderActions.chooseMagicFolder(in: spaceID, model: model) else { return }
                WalavideoFolderActions.showNewMagicLayerSettings(id, in: spaceID, model: model)
            }
        }
        .keyboardShortcut("l", modifiers: [.command, .shift])
        .disabled(!showsCockpitMode || model == nil)
        Button(WStrings.createSpace) {
            guard let model else { return }
            var number = model.project.spaces.count + 1
            while model.project.spaces.contains(where: { $0.name == WStrings.spaceValue(number.formatted()) }) { number += 1 }
            model.createSpace(name: WStrings.spaceValue(number.formatted()))
        }
            .disabled(!showsCockpitMode || model == nil)
        Button(WStrings.deleteSpace) { model?.deleteEditingSpace() }
            .disabled(!showsCockpitMode || model?.canDeleteEditingSpace != true)
        Button(WStrings.projectSettings) {
            model?.isProjectSettingsPresented = true
        }
        .keyboardShortcut(",", modifiers: [.command, .shift])
        .disabled(model == nil)
    }
}

extension ObjectInsertionMenuItem {
    /// The "Add Object" submenu the timeline and the link diagram share; `insert` places the chosen kind.
    @MainActor static func addObjectMenuItem(insert: @escaping (ObjectInsertionMenuItem) -> Void) -> NSMenuItem {
        let addObject = NSMenuItem(title: WStrings.addObject, action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        for (index, section) in sections.enumerated() {
            if index > 0 { submenu.addItem(.separator()) }
            for item in section {
                submenu.addItem(WalavideoClosureMenuItem(title: item.title) { insert(item) })
            }
        }
        addObject.submenu = submenu
        return addObject
    }
}

struct ObjectInsertionMenuItem: Identifiable {
    let kind: ObjectKind
    let title: String
    let shortcut: KeyboardShortcut?
    private let addsTachie: Bool

    var id: ObjectKind? { addsTachie ? nil : kind }
    var tachie: TachiePlayback? { addsTachie ? TachiePlayback() : nil }

    init(_ kind: ObjectKind, title: String? = nil, key: KeyEquivalent? = nil,
         modifiers: EventModifiers = .option, addsTachie: Bool = false) {
        self.kind = kind
        self.title = title ?? kind.displayName
        self.shortcut = key.map { KeyboardShortcut($0, modifiers: modifiers) }
        self.addsTachie = addsTachie
    }

    static var sections: [[Self]] {
        let reference: [Self] = [.init(.spaceReference, key: "r")]
        let mediaAndControls: [Self] = [
            .init(.text, title: WStrings.text, key: "t"),
            .init(.shape, key: "s"),
            .init(.image, key: "i"),
            .init(.vectorImage, key: "i", modifiers: [.option, .shift]),
            .init(.image, title: WStrings.tachieMaterial, key: "a", addsTachie: true),
            .init(.video, key: "v"),
            .init(.audio, title: WStrings.audio),
            .init(.partialEffect, key: "f"),
            .init(.screenCopy, key: "b"),
            .init(.camera),
            .init(.parallelLight)
        ]
        let values = ObjectKind.valueObjectKinds.map { Self($0) }
        let sound: [Self] = [.init(.soundEffect, key: "e")]
        let existingKinds = Set((reference + mediaAndControls + values + sound).map(\.kind))
        let creatable = WalavideoAPI.objectKinds
        let remaining = creatable.filter { !existingKinds.contains($0) }.map { Self($0) }
        return [reference, mediaAndControls + remaining, values, sound]
            .map { $0.filter { creatable.contains($0.kind) } }
            .filter { !$0.isEmpty }
    }
}

private struct TimelineMenuItems: View {
    let showsCockpitMode: Bool
    @AppStorage(WalavideoPreferenceKey.multipleResizeMode) private var multipleResizeMode = MultipleResizeMode.frame.rawValue
    @AppStorage(WalavideoPreferenceKey.splitSelectionSide) private var splitSelectionSide = SplitSelectionSide.right.rawValue
    @AppStorage(WalavideoPreferenceKey.showAllKeyframes) private var showAllKeyframes = false
    @FocusedValue(\.editorModel) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        Group {
            Picker(WStrings.resizeMultipleObjects, selection: $multipleResizeMode) {
                ForEach(MultipleResizeMode.allCases) { Text($0.displayName).tag($0.rawValue) }
            }
            Picker(WStrings.selectionAfterSplit, selection: $splitSelectionSide) {
                ForEach(SplitSelectionSide.allCases) { Text($0.displayName).tag($0.rawValue) }
            }
            Toggle(WStrings.showAllKeyframes, isOn: $showAllKeyframes)
            Divider()
            // One object that names what it does now (HIG Menus: toggled objects).
            if let model, model.isPreviewDetached {
                Button(WStrings.integratePreview) { dismissWindow(id: WalavideoWindowID.preview, value: model.documentID) }
            } else {
                Button(WStrings.detachPreview) {
                    guard let model else { return }
                    openWindow(id: WalavideoWindowID.preview, value: model.documentID)
                }
                .disabled(model == nil)
            }
        }
        .disabled(!showsCockpitMode || model == nil)
    }
}

struct ObjectCommands: Commands {
    let showsCockpitMode: Bool

    var body: some Commands {
        CommandMenu(WStrings.object) { ObjectMenuItems(showsCockpitMode: showsCockpitMode) }
    }
}

private struct ObjectMenuItems: View {
    let showsCockpitMode: Bool
    @FocusedValue(\.editorModel) private var model
    @Environment(\.openWindow) private var openWindow
    @FocusedValue(\.editorCommandScope) private var commandScope
    @FocusedValue(\.objectDeletionTarget) private var objectDeletionTarget
    @FocusedValue(\.walavideoBoldAction) private var bold

    private var hasTimelineCommandContext: Bool {
        commandScope != nil
    }

    private var canDeleteObjects: Bool {
        guard let model else { return false }
        if let objectDeletionTarget {
            return WalavideoAPI.object(objectDeletionTarget.objectID, in: model.editingSpaceID, project: model.project) != nil
        }
        return commandScope != nil && !model.selectedObjectIDs.isEmpty
    }

    private var canInsertObjects: Bool {
        showsCockpitMode && hasTimelineCommandContext && !EditorModel.isEditingTextInput
    }

    private var canSplit: Bool {
        hasTimelineCommandContext && bold == nil && !EditorModel.isEditingTextInput
            && model?.canSplitSelectedObjectAtPlayhead() == true
    }

    var body: some View {
        Group {
            Button(WStrings.editSubtitle) {
                openWindow(id: WalavideoWindowID.subtitlePanel)
            }
            .disabled(model?.selectedObject.map { $0.kind == .audio || $0.kind == .video } != true)
            Button(ApprovedUIStrings.split) {
                guard canSplit else { return }
                model?.splitSelectedObjectsAtPlayhead(
                    deleteConfiguredSide: false
                )
            }
            .keyboardShortcut("b", modifiers: .command)
            .disabled(!canSplit)

            Button(ApprovedUIStrings.splitAndDelete) {
                guard canSplit else { return }
                model?.splitSelectedObjectsAtPlayhead(
                    deleteConfiguredSide: true
                )
            }
            .keyboardShortcut("b", modifiers: [.command, .shift])
            .disabled(!canSplit)

            Divider()

            Menu(WStrings.addObject) {
                let sections = ObjectInsertionMenuItem.sections
                ForEach(sections.indices, id: \.self) { index in
                    if index > 0 { Divider() }
                    ForEach(sections[index]) { item in
                        Button(item.title) {
                            model?.insertEmptyObject(kind: item.kind, tachie: item.tachie)
                        }
                        .keyboardShortcut(item.shortcut)
                    }
                }
            }
            .disabled(!canInsertObjects)

            Divider()

            // Also in the clip's context menu (HIG Context menus: its objects are in the menu bar too).
            Button(WStrings.createProxy) {
                guard let model, let object = proxyTarget else { return }
                model.createProxy(for: object)
            }
            .disabled(proxyTarget == nil)

            Divider()

            Button(WStrings.addIntermediatePoint) {
                guard let model, let object = pointTarget else { return }
                model.addIntermediatePoint(objectID: object.id, localFrame: model.currentFrame - object.startFrame)
            }
            .disabled(!canAddPoint)
            Button(WStrings.deleteIntermediatePoint) {
                guard let model, let object = pointTarget else { return }
                model.deleteNearestIntermediatePoint(objectID: object.id, localFrame: model.currentFrame - object.startFrame)
            }
            .disabled(!canEditExistingPoints)
            Button(WStrings.changeKeyframeSpacingMenuItem) {
                guard let model, let object = pointTarget else { return }
                model.presentKeyframeSpacing(objectID: object.id, localFrame: Double(model.currentFrame - object.startFrame))
            }
            .disabled(!canEditExistingPoints)

            Divider()

            Button(WStrings.deleteObjects, action: deleteObjects)
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(!canDeleteObjects)
        }
        .disabled(!showsCockpitMode)
    }

    private var pointTarget: Object? {
        model.flatMap { model in
            model.selectedObjectID.flatMap { WalavideoAPI.object($0).value(in: model.project) }
        }
    }

    /// The selected video that has no proxy yet.
    private var proxyTarget: Object? {
        guard let model, hasTimelineCommandContext, let object = pointTarget,
              object.media?.kind == .video, !model.hasProxy(for: object) else { return nil }
        return object
    }

    private var canAddPoint: Bool {
        guard let model, hasTimelineCommandContext, let object = pointTarget else { return false }
        let frame = model.currentFrame - object.startFrame
        return frame > 0 && frame < object.durationFrame
            && object.animationTimeline?.keyframes.contains(where: { $0.frame == frame }) != true
    }

    private var canEditExistingPoints: Bool {
        hasTimelineCommandContext && (pointTarget?.animationTimeline?.keyframes.count ?? 2) > 2
    }

    private func deleteObjects() {
        guard let model, !EditorModel.isEditingTextInput else { return }
        if let objectDeletionTarget {
            model.select(objectDeletionTarget.objectID)
            model.deleteSelectedObject()
            return
        }
        guard commandScope != nil else { return }
        model.deleteSelectedObject()
    }
}

struct EffectCommands: Commands {
    let showsCockpitMode: Bool

    var body: some Commands {
        CommandMenu(WStrings.effects) { EffectMenuItems().disabled(!showsCockpitMode) }
    }
}

private struct EffectMenuItems: View {
    @FocusedValue(\.editorModel) private var model
    @FocusedValue(\.editorCommandScope) private var commandScope
    @FocusedValue(\.walavideoEffectScope) private var effectScope

    private var hasTimelineCommandContext: Bool {
        commandScope != nil
    }

    var body: some View {
        Button(WStrings.addEffectMenuItem) {
            guard let model else { return }
            model.presentEffectCatalog(primaryObjectID: model.selectedObjectID, scope: effectScope)
        }
        .keyboardShortcut("5", modifiers: .command)
        .disabled(!hasTimelineCommandContext ||
            model?.effectTargetObjectIDs(primaryObjectID: model?.selectedObjectID, scope: effectScope ?? .image).isEmpty != false)

        Divider()

        Button(WStrings.deleteEffects) {
            guard hasTimelineCommandContext, !EditorModel.isEditingTextInput else { return }
            model?.deleteSelectedEffects()
        }
        .keyboardShortcut(.delete, modifiers: [])
        .disabled(!hasTimelineCommandContext || commandScope?.isTextInputFocused == true || model?.hasSelectedEffects() != true)
    }
}

private struct WalavideoBoldActionKey: FocusedValueKey { typealias Value = () -> Void }
private struct WalavideoAddTextPartCustomizationActionKey: FocusedValueKey { typealias Value = () -> Void }

extension FocusedValues {
    @Entry var walavideoEffectScope: EffectScope?

    var walavideoBoldAction: (() -> Void)? {
        get { self[WalavideoBoldActionKey.self] }
        set { self[WalavideoBoldActionKey.self] = newValue }
    }
    var walavideoAddTextPartCustomizationAction: (() -> Void)? {
        get { self[WalavideoAddTextPartCustomizationActionKey.self] }
        set { self[WalavideoAddTextPartCustomizationActionKey.self] = newValue }
    }
}

struct WalavideoTextFormattingCommands: Commands {
    @FocusedValue(\.walavideoBoldAction) private var bold

    var body: some Commands {
        CommandGroup(before: .textFormatting) {
            Button(WStrings.bold) { bold?() }
                .keyboardShortcut("b", modifiers: .command)
                .disabled(bold == nil)
        }
    }
}

struct WalavideoHelpCommands: Commands {
    var body: some Commands {
        CommandGroup(replacing: .help) {
            let language = Bundle.main.preferredLocalizations.first ?? "ja"
            if let url = URL(string: "https://ni10.jp/\(language)/walavideo/help/") {
                Link(WStrings.helpPage, destination: url)
                    .keyboardShortcut("?", modifiers: .command)
            }
        }
    }
}

@MainActor
enum WalavideoFolderActions {
    static func approveMagicReplacement(_ url: URL, model: EditorModel) async -> Bool {
        guard let window = model.documentWindow else { return false }
        let alert = NSAlert()
        alert.messageText = WStrings.replaceExistingFile(url.lastPathComponent)
        let replace = alert.addButton(withTitle: WStrings.replaceFile)
        replace.hasDestructiveAction = true
        replace.keyEquivalent = ""
        let stop = alert.addButton(withTitle: WStrings.cancel)
        stop.keyEquivalent = "\u{1b}"
        return await alert.beginSheetModal(for: window.attachedSheet ?? window) == .alertFirstButtonReturn
    }

    static func chooseProjectFolder(initialURL: URL?, model: EditorModel) async throws -> WalavideoAPI.ProjectFolder? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = initialURL
        guard await WalavideoAlert.run(panel, for: model.documentWindow?.attachedSheet ?? model.documentWindow) == .OK,
              let folder = panel.url else { return nil }
        defer { folder.stopAccessingSecurityScopedResource() }
        try Task.checkCancellation()
        return try WalavideoAPI.ProjectFolder(selectedURL: folder)
    }

    static func chooseMagicFolder(in spaceID: UUID, replacing layerID: UUID? = nil, model: EditorModel,
                                  isCurrent: @MainActor () -> Bool = { true }) async -> UUID? {
        guard !model.hasActiveEditGesture, WalavideoAPI.space(spaceID).value(in: model.project) != nil else { return nil }
        do {
            guard let folder = try await chooseProjectFolder(initialURL: nil, model: model), model.isDocumentWindowOpen,
                  !model.hasActiveEditGesture, isCurrent(), WalavideoAPI.space(spaceID).value(in: model.project) != nil else { return nil }
            return WalavideoAPI.applyMagicFolder(folder, in: spaceID, replacing: layerID,
                                    color: layerID == nil ? WalavideoRequiredValues.cockpitModeColor() : nil, model: model)
        } catch is CancellationError { return nil }
        catch { model.presentError(error); return nil }
    }

    static func showNewMagicLayerSettings(_ layerID: UUID, in spaceID: UUID, model: EditorModel) {
        guard model.editingSpaceID == spaceID,
              let index = model.editingTimeline.layers.firstIndex(where: { $0.id == layerID }) else { return }
        model.layerSettingsTarget = LayerSettingsTarget(layerID: layerID, number: index + 1)
    }

}
