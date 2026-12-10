import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers
import WalavideoCore
import WalavideoUI

/// コックピットモードとWalavi Insightを切り替える文書ウィンドウ（[画面構成](../../docs/design/ui-structure.md)）。
///
/// WWDC23 *Inspectors in SwiftUI*:
/// [`NavigationStack`](https://developer.apple.com/documentation/swiftui/navigationstack) の外に
/// [`.inspector`](https://developer.apple.com/documentation/swiftui/view/inspector(ispresented:content:))。
///
struct RootView: View {
    @Bindable var model: EditorModel
    @State private var isDropTargeted = false
    @State private var isTextInputFocused = false
    @Environment(\.undoManager) private var undoManager
    @AppStorage(WalavideoPreferenceKey.usesCockpitMode) private var usesCockpitMode = WalavideoPreferenceKey.usesCockpitModeDefault
    @AppStorage(WalavideoPreferenceKey.usesGenAI) private var usesGenAI = WalavideoPreferenceKey.usesGenAIDefault

    /// Without GenAI the normal screen cannot work, so Cockpit Mode is forced; the saved choice is kept.
    private var showsCockpitMode: Bool {
        GenAIAvailability.showsCockpitMode(preference: usesCockpitMode, usesGenAI: usesGenAI)
    }

    private enum Sheet: Hashable, Identifiable {
        case exportProgress, projectSettings, missingFonts, partialExport, stillExport
        case sourceSeparation(Progress)
        case mediaCrop(MediaCropTarget)
        case layerSettings(LayerSettingsTarget)
        case effectCatalog(UUID)
        case insightExternalSending(UUID)
        var id: Self { self }
    }

    /// The sheet on screen, and whether it is on its way off. HIG Sheets: show one sheet at a time, and
    /// close the first before showing the next. Replacing the object of a presented sheet leaves it
    /// stuck, so a different sheet waits until `onDismiss` says the one shown has closed.
    @State private var shownSheet: Sheet?
    @State private var isClosingSheet = false
    @State private var shownError: PresentedApplicationError?

    /// Requests stay in their existing source state. An active form finishes before another opens.
    private var requestedSheets: [Sheet] {
        var requests: [Sheet] = []
        if showsCockpitMode, let preparation = model.sourceSeparationPreparation, preparation.presentation == .sheet {
            requests.append(.sourceSeparation(preparation.overall))
        }
        if isExportProgressPresented && showsCockpitMode { requests.append(.exportProgress) }
        if model.isProjectSettingsPresented { requests.append(.projectSettings) }
        if model.exportSheet == .partial { requests.append(.partialExport) }
        if model.exportSheet == .still { requests.append(.stillExport) }
        if model.isMissingFontRepairPresented { requests.append(.missingFonts) }
        if let target = model.mediaCropTarget { requests.append(.mediaCrop(target)) }
        if let target = model.layerSettingsTarget { requests.append(.layerSettings(target)) }
        if let request = model.effectCatalogRequest { requests.append(.effectCatalog(request.id)) }
        if let sending = model.pendingExternalSending {
            requests.append(.insightExternalSending(sending.id))
        }
        return requests
    }

    private func showRequestedSheet() {
        guard !isClosingSheet else { return }
        if let current = shownSheet {
            // The analysis sheet observes its own request while the document is modal.
            if case .sourceSeparation = current { return }
            guard !requestedSheets.contains(current) else { return }
            isClosingSheet = true
            shownSheet = nil
        } else {
            // Includes native file panels and sheets owned by property controls in this window.
            guard shownError == nil, model.documentWindow?.attachedSheet == nil else { return }
            shownSheet = requestedSheets.first
        }
    }

    private var sheetBinding: Binding<Sheet?> {
        Binding(get: { shownSheet }, set: { _ in
            // People closed it: the state that asked for it goes, and the next sheet waits for the close.
            guard let sheet = shownSheet else { return }
            isClosingSheet = true
            shownSheet = nil
            switch sheet {
            case .exportProgress: model.cancelExport()
            case .projectSettings: model.isProjectSettingsPresented = false
            case .missingFonts: model.isMissingFontRepairPresented = false
            case .partialExport, .stillExport: model.exportSheet = nil
            case .mediaCrop: model.mediaCropTarget = nil
            case .layerSettings: model.layerSettingsTarget = nil
            case .effectCatalog: model.effectCatalogRequest = nil
            case let .insightExternalSending(id): model.answerExternalSending(id, allowed: false)
            case .sourceSeparation: break
            }
        })
    }

    private func showRequestedError() {
        guard let window = model.documentWindow, model.isDocumentWindowOpen,
              !isClosingSheet, shownError == nil,
              let error = model.presentedError else { return }
        shownError = error
        Task {
            let alert = NSAlert(error: error.error)
            // Critical NSAlerts can bypass AppKit's sheet queue and cover another sheet.
            if alert.alertStyle == .critical { alert.alertStyle = .warning }
            if model.isDocumentWindowOpen, model.documentWindow === window {
                _ = await WalavideoAlert.run(alert, for: window.attachedSheet ?? window)
                if model.presentedError?.error == error.error { model.presentedError = nil }
            }
            shownError = nil
            showRequestedSheet()
            showRequestedError()
        }
    }

    private var isExportProgressPresented: Bool {
        model.isExporting && model.exportPhase != .choosingDestination &&
            (model.presentsManualExportProgress || model.insight.presentsExportProgress)
    }

    private var showsInsightProgress: Bool {
        !showsCockpitMode && (isExportProgressPresented ||
            model.sourceSeparationPreparation?.presentation == .sheet)
    }

    private var insightPreviewControls: WalavideoInsightPresentation? {
        guard !showsCockpitMode, let target = model.insight.previewPresentation,
              target.isAvailable(in: model) else { return nil }
        return target
    }

    @ViewBuilder
    private var previewArea: some View {
        if showsInsightProgress, isExportProgressPresented {
            ExportProgressSheet(model: model)
        } else if showsInsightProgress, let preparation = model.sourceSeparationPreparation {
            SourceSeparationProgressSheet(model: model, progress: preparation.overall, inEditor: true)
        } else {
            presentedEditor
        }
    }

    @ViewBuilder
    private var presentedEditor: some View {
        if let target = insightPreviewControls, target != .timeline(model.editingSpaceID) {
            WalavideoInsightControls(model: model, target: target, close: model.insight.dismissPreviewControls)
        } else if !model.isPreviewDetached {
            PreviewPane(model: model, mediaDropTargeted: $isDropTargeted)
        }
    }

    private var editor: some View {
        NavigationStack {
            VSplitView {
                if !model.isPreviewDetached || showsInsightProgress ||
                    (insightPreviewControls != nil && insightPreviewControls != .timeline(model.editingSpaceID)) {
                    previewArea
                        .frame(maxWidth: .infinity, minHeight: EditorLayout.minPreviewHeight,
                               idealHeight: EditorLayout.initialPreviewHeight, maxHeight: .infinity)
                }
                if showsCockpitMode || insightPreviewControls == .timeline(model.editingSpaceID) {
                    TimelinePane(model: model, mediaDropTargeted: $isDropTargeted)
                        .frame(maxWidth: .infinity, minHeight: EditorLayout.minTimelineHeight, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onDeleteCommand {
                handleDeleteCommand()
            }
            .onKeyPress(.deleteForward, phases: .down) { press in
                handleForwardObjectDelete(press)
            }
        }
    }

    var body: some View {
        Group {
            if showsCockpitMode {
                editor
                    .inspector(isPresented: .constant(true)) {
                        InspectorPane(model: model)
                            .environment(\.walavideoCanChooseLinkSource, true)
                            .inspectorColumnWidth(min: WalavideoInspectorLayout.minWidth,
                                                  ideal: WalavideoInspectorLayout.idealWidth, max: 480)
                            .interactiveDismissDisabled()
                    }
                    // The preview and the timeline take a drop through their own AppKit views, which
                    // cover this one; everything else in the window takes it here.
                    .dropDestination(for: URL.self) { urls, _ in
                        let media = urls.filter { EditorModel.mediaKind(for: $0) != nil }
                        guard !media.isEmpty else { return false }
                        model.insertMedia(urls: media)
                        return true
                    } isTargeted: { isDropTargeted = $0 }
            } else {
                NavigationSplitView {
                    WalavideoInsightPane(model: model)
                        .navigationSplitViewColumnWidth(min: WalavideoInsightPane.minimumColumnWidth,
                                                        ideal: WalavideoInsightPane.idealColumnWidth)
                } detail: {
                    editor
                }
                .toolbar {
                    ToolbarItem {
                        WalavideoInsightModelMenu(conversation: model.insight)
                    }
                    if case .chatGPT = model.insight.languageModel,
                       WalavideoLanguageModels.isAvailable(model.insight.languageModel) {
                        ToolbarItem {
                            WalavideoChatGPTUsageButton()
                        }
                    }
                }
                .background {
                    ForEach(model.insight.panels.filter { $0.content.isAvailable(in: model) }) { request in
                        WalavideoInsightPanelHost(owner: model.documentWindow, request: request, undoManager: model.undoManager,
                            onClose: { model.insight.dismissPanel(request.id) }) {
                            WalavideoInsightControls(model: model, target: request.content,
                                close: { model.insight.dismissPanel(request.id) })
                                .environment(model)
                        }
                    }
                }
                .inspector(isPresented: Binding(
                    get: { model.insight.showsInspector(in: model) },
                    set: { if !$0 { model.insight.dismissInspector() } }
                )) {
                    if let target = model.insight.inspectorPresentation, target.isAvailable(in: model) {
                        WalavideoInsightControls(model: model, target: target, close: model.insight.dismissInspector)
                            .inspectorColumnWidth(min: WalavideoInspectorLayout.minWidth,
                                              ideal: WalavideoInspectorLayout.idealWidth, max: 480)
                    }
                }
            }
        }
        .overlay {
            if isDropTargeted {
                ConcentricRectangle(corners: .concentric(minimum: .fixed(4)), isUniform: true)
                    .stroke(Color.accentColor, lineWidth: 2)
                    .padding(4)
                    .allowsHitTesting(false)
            }
        }
        .background {
            if model.layerSettingsTarget?.layerID.flatMap({ model.magicInitialReads[$0] }) == nil {
                FileLoadingProgressPanel(progress: model.fileLoading, owner: model.documentWindow)
            }
            ObjectEditActions(
                onCut: { timelineFocused in
                    guard showsCockpitMode else { return false }
                    return (!timelineFocused && model.cutSelectedEffects())
                        || model.cutSelectedObjects()
                },
                onCopy: { timelineFocused in
                    guard showsCockpitMode else { return false }
                    return (!timelineFocused && model.copySelectedEffects())
                        || model.copySelectedObjects()
                },
                onPaste: {
                    guard showsCockpitMode else { return false }
                    return model.pasteEffects()
                        || !model.pasteObjects().isEmpty
                },
                onSelectAll: {
                    guard showsCockpitMode else { return false }
                    model.selectAllObjects()
                    return true
                },
                canCutOrCopy: { timelineFocused in
                    showsCockpitMode && ((!timelineFocused && model.hasSelectedEffects()) || !model.selectedObjectIDs.isEmpty)
                },
                canPaste: {
                    guard showsCockpitMode else { return false }
                    let types = NSPasteboard.general.types ?? []
                    return types.contains(.walavideoObjects)
                        || types.contains(NSPasteboard.PasteboardType(UTType.walavideoEffects.identifier))
                },
                canSelectAll: {
                    showsCockpitMode && !isTextInputFocused
                },
                onSelectSide: { toRight, selectedLayersOnly in
                    guard showsCockpitMode else { return false }
                    model.selectObjectsAtPlayhead(toRight: toRight, selectedLayersOnly: selectedLayersOnly)
                    return true
                },
                onTogglePlayback: {
                    guard showsCockpitMode else { return false }
                    model.togglePlayback()
                    return true
                },
                onWindowAttach: { view in
                    // AppKit can attach the view while SwiftUI is updating its hierarchy.
                    Task { @MainActor [weak view] in
                        guard model.documentWindow == nil, let window = view?.window,
                              let document = NSDocumentController.shared.document(for: window),
                              document.windowForSheet === window,
                              document.fileURL == model.projectFileURL else { return }
                        model.undoManager = undoManager
                        model.isDocumentWindowOpen = true
                        model.documentWindow = window
                    }
                }
            )
        }
        .onReceive(model.documentWindow?.publisher(for: \.firstResponder)
            .receive(on: RunLoop.main).eraseToAnyPublisher() ?? Just<NSResponder?>(nil).eraseToAnyPublisher()) { responder in
            isTextInputFocused = EditorModel.isTextInputResponder(responder)
        }
        .focusedSceneValue(\.editorCommandScope, showsCockpitMode ? EditorCommandScope(
            canSelectAllInSelectedLayers: !model.selectedObjectIDs.isEmpty && !isTextInputFocused,
            isTextInputFocused: isTextInputFocused
        ) : nil)
        .focusedSceneValue(\.editorModel, model)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notification in
            guard let window = model.documentWindow, (notification.object as? NSWindow) === window else { return }
            model.documentWindow = nil
            model.isDocumentWindowOpen = false
            model.closeWindowResources()
        }
        .pasteDestination(for: EffectTransfer.self) { transfers in
            guard showsCockpitMode, !EditorModel.isEditingTextInput, let transfer = transfers.last else { return }
            model.pasteEffectTransfer(
                transfer,
                primaryObjectID: model.selectedObjectID,
                insertionAfterEffectID: model.rememberedEffectInsertionAfter()
            )
        }
        .onChange(of: model.magicFolderConfigurations, initial: true) { previous, current in
            model.configureMagicFolders(previous: previous, current: current)
        }
        .onChange(of: model.selectedManipulationTarget, initial: true) { _, _ in
            model.followManipulationSelection()
        }
        .onChange(of: model.selectedPathViewTarget, initial: true) { _, _ in
            model.followPathViewSelection()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSFont.fontSetChangedNotification)) { _ in
            InstalledFontCatalog.invalidate()
            model.fontSetDidChange()
        }
        .onChange(of: requestedSheets, initial: true) { showRequestedSheet() }
        .onChange(of: model.project) { _, _ in model.ensureTimelineClock() }
        .onChange(of: model.presentedError?.id, initial: true) { _, _ in showRequestedError() }
        .onChange(of: model.documentWindow) { _, _ in showRequestedError() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndSheetNotification)) { notification in
            guard let window = model.documentWindow, (notification.object as? NSWindow) === window else { return }
            showRequestedSheet()
            showRequestedError()
        }
        .sheet(item: sheetBinding, onDismiss: {
            isClosingSheet = false
            showRequestedSheet()
            showRequestedError()
        }) { sheet in
            Group { switch sheet {
            case let .layerSettings(target):
                LayerSettingsSheet(layerID: target.layerID, layerNumber: target.number, model: model)
            case let .sourceSeparation(progress):
                SourceSeparationProgressSheet(model: model, progress: progress)
            case .exportProgress: ExportProgressSheet(model: model)
            case .projectSettings: ProjectSettingsView(model: model)
            case .partialExport: PartialExportSheet(model: model)
            case .stillExport: StillExportSheet(model: model)
            case .missingFonts: MissingFontRepairSheet(model: model)
            case let .mediaCrop(target): MediaCropSheet(target: target, model: model)
            case .effectCatalog:
                if let request = model.effectCatalogRequest { EffectCatalogSheet(model: model, request: request) }
            case let .insightExternalSending(id):
                if let sending = model.pendingExternalSending, sending.id == id {
                    WalavideoExternalSendingSheet(sending: sending) { allowed, skips in
                        model.answerExternalSending(id, allowed: allowed, skipsConfirmation: skips)
                    }
                }
            } }
        }
    }

    private func handleDeleteCommand() {
        guard showsCockpitMode, !EditorModel.isEditingTextInput else { return }
        if NSEvent.modifierFlags.contains(.command) {
            model.deleteSelectedObject()
        } else {
            model.deleteSelectedEffects()
        }
    }

    /// `onDeleteCommand` は素の Delete / Forward Delete をレスポンダーチェーンへ
    /// 渡す。Command を伴う Forward Delete はここで純正のキープレスとして扱う。
    private func handleForwardObjectDelete(_ press: KeyPress) -> KeyPress.Result {
        guard showsCockpitMode, press.modifiers == .command,
              !EditorModel.isEditingTextInput else { return .ignored }
        model.deleteSelectedObject()
        return .handled
    }
}

private struct SourceSeparationProgressSheet: View {
    let model: EditorModel
    let progress: Progress
    var inEditor = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if inEditor {
            VStack {
                status
                cancel
            }
            .scenePadding()
        } else {
            status
                .scenePadding()
                .frame(idealWidth: 420)
                .presentationSizing(.fitted)
                .interactiveDismissDisabled()
                .toolbar { ToolbarItem(placement: .cancellationAction) { cancel } }
                .onChange(of: model.sourceSeparationPreparation?.overall === progress, initial: true) { _, isCurrent in
                    if !isCurrent { dismiss() }
                }
        }
    }

    private var status: some View {
        VStack(alignment: .leading) {
            Text(WStrings.detectingAudioToSeparate).font(.headline)
            ProgressView(progress)
                .progressViewStyle(.linear)
                .labelsHidden()
        }
    }

    private var cancel: some View {
        Button(role: .cancel) { model.cancelSourceSeparationPreparation() }
    }
}

enum EditorLayout {
    /// The preview's height when the window opens; the split view's divider changes it.
    static let initialPreviewHeight: CGFloat = 360
    static let minPreviewHeight: CGFloat = 120
    static let minTimelineHeight: CGFloat = 120
}
