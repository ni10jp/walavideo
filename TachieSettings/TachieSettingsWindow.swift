import AppKit
import SwiftUI
import WalavideoCore
import WalavideoUI

private struct TachieSettingsModelFocusedKey: FocusedValueKey {
    typealias Value = TachieSettingsModel
}

extension FocusedValues {
    var tachieSettingsModel: TachieSettingsModel? {
        get { self[TachieSettingsModelFocusedKey.self] }
        set { self[TachieSettingsModelFocusedKey.self] = newValue }
    }
}

struct TachieSettingsWindow: View {
    let model: TachieSettingsModel

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            TachieLayerTree(model: model)
                .navigationSplitViewColumnWidth(min: 220, ideal: 300, max: 480)
        } detail: {
            Group {
                if model.document != nil { TachiePreview(model: model) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .toolbar {
                ToolbarItemGroup {
                    TachiePreviewFlipControls(horizontal: $model.previewFlipHorizontal, vertical: $model.previewFlipVertical)
                        .disabled(model.document == nil)
                }
                ToolbarSpacer(.fixed)
                ToolbarItem {
                    Button(WStrings.export2, systemImage: "square.and.arrow.up", action: model.presentExportPanel)
                        .labelStyle(.iconOnly)
                        .disabled(!model.canExport)
                }
                ToolbarSpacer(.fixed)
                ToolbarItem {
                    Button(WStrings.toggleInspector, systemImage: "sidebar.trailing") {
                        model.isInspectorPresented.toggle()
                    }
                    .labelStyle(.iconOnly)
                    .help(WStrings.toggleInspector)
                }
            }
        }
        .searchable(text: $model.layerSearch, placement: .sidebar)
        .inspector(isPresented: $model.isInspectorPresented) {
            TachieInspector(model: model)
                .disabled(model.document == nil)
        }
        .alert(WStrings.name, isPresented: $model.isNamingMerge) {
            TextField("", text: $model.mergeName)
                .accessibilityLabel(WStrings.newLayerName)
            Button(role: .confirm) { model.mergeSelection(named: model.mergeName) }
            Button(role: .cancel) {}
        }
        .focusedSceneValue(\.tachieSettingsModel, model)
        .navigationTitle(WStrings.tachieSettings)
        .background(WindowSetup(model: model, url: model.url))
        .onDisappear {
            model.partsPreview = nil
        }
        .onChange(of: model.error != nil) { _, hasError in
            guard hasError, let error = model.error else { return }
            Task {
                _ = await WalavideoAlert.run(NSAlert(error: error), for: model.window?.attachedSheet ?? model.window)
                model.error = nil
            }
        }
    }
}

/// The document system must not count the edits as unsaved changes, because the file that was
/// opened is never written: the document gives up its undo manager and the window keeps its own.
/// Tabs show the file's name; the window keeps its own.
private struct WindowSetup: NSViewRepresentable {
    let model: TachieSettingsModel
    /// The file once it is read, so that the view is updated again then.
    let url: URL?

    func makeNSView(context: Context) -> NSView { Setup(model: model) }
    func updateNSView(_ view: NSView, context: Context) { (view as? Setup)?.configure() }

    private final class Setup: NSView {
        let model: TachieSettingsModel
        init(model: TachieSettingsModel) {
            self.model = model
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            configure()
        }

        func configure() {
            guard let window else { return }
            NSDocumentController.shared.document(for: window)?.hasUndoManager = false
            model.undoManager = window.undoManager
            model.window = window
            if let url = model.url { window.tab.title = FileManager.default.displayName(atPath: url.path) }
        }
    }
}

/// File menu items of the active tachie settings window.
private struct TachieFileMenuItems: View {
    @FocusedValue(\.tachieSettingsModel) private var model

    var body: some View {
        Button(model?.folderActionTitle ?? WStrings.addFolder) { model?.addFolder() }
            .disabled(model?.document == nil)
        Button(WStrings.mergeParts) { model?.merge() }
            .keyboardShortcut("e", modifiers: .command)
            .disabled(model.flatMap { $0.mergeRoots(of: $0.selection) } == nil)
        Button(WStrings.addBlankLayer) { model?.addEmptyExclusiveLayer() }
            .disabled(model?.canAddEmptyExclusiveLayer != true)
    }
}

/// Menu content is a view so that it follows the editor model; conditions written in the
/// Commands body were evaluated again only when focus changed, leaving Delete disabled.
struct TachieCommands: Commands {
    var body: some Commands {
        CommandGroup(replacing: .importExport) {
            TachieFileMenuItems()
            TachieExportMenuItem()
        }
        CommandGroup(after: .pasteboard) { TachieEditMenuItems() }
        CommandGroup(after: .toolbar) { TachieViewMenuItems() }
    }
}

private struct TachieExportMenuItem: View {
    @FocusedValue(\.tachieSettingsModel) private var model

    var body: some View {
        Button(WStrings.exportTachie) { model?.presentExportPanel() }
            .keyboardShortcut("e", modifiers: [.command, .shift])
            .disabled(model?.canExport != true)
    }
}

private struct TachieEditMenuItems: View {
    @FocusedValue(\.tachieSettingsModel) private var model

    var body: some View {
        moveButton(WStrings.moveUp, direction: .up, key: .upArrow)
        moveButton(WStrings.moveDown, direction: .down, key: .downArrow)
        moveButton(WStrings.moveLeft, direction: .left, key: .leftArrow)
        moveButton(WStrings.moveRight, direction: .right, key: .rightArrow)
        TachieDisplayModePicker(model: model, showsShortcuts: true)
    }

    private func moveButton(_ title: String, direction: TachieSettingsModel.MoveDirection, key: KeyEquivalent) -> some View {
        Button(title) {
            guard !(NSApp.keyWindow?.firstResponder is NSTextInputClient) else { return }
            model?.move(direction)
        }
        .keyboardShortcut(key, modifiers: [.option, .command])
        .disabled(model?.destination(for: direction) == nil)
    }
}

private struct TachieViewMenuItems: View {
    @FocusedValue(\.tachieSettingsModel) private var model
    @FocusedValue(\.tachiePreviewZoom) private var zoom

    var body: some View {
        if let model {
            @Bindable var model = model
            Group {
                Toggle(WStrings.previewFlipHorizontal, isOn: $model.previewFlipHorizontal)
                Toggle(WStrings.previewFlipVertical, isOn: $model.previewFlipVertical)
            }
            .disabled(model.document == nil)
        }
        Button(WStrings.checkParts) { model?.togglePartsPreview() }
            .keyboardShortcut("y")
            .disabled(model?.selection.isEmpty != false)
        // The standard View menu items and keys for scaling content.
        Button(WStrings.zoomIn) { zoom?.zoom(by: 2) }
            .keyboardShortcut("+")
            .disabled(zoom == nil)
        Button(WStrings.zoomOut) { zoom?.zoom(by: 0.5) }
            .keyboardShortcut("-")
            .disabled(zoom == nil)
    }
}
