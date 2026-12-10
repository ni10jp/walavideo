import AppKit
import SwiftUI
import WalavideoCore
import WalavideoUI

/// walavideo アプリのエントリポイント。
/// 表示名は Walavi(Info.plist / PRODUCT_NAME)。内部識別子は walavideo → docs/manifest/naming.md
@main
struct WalavideoApp: App {
    @AppStorage(WalavideoPreferenceKey.usesCockpitMode) private var usesCockpitMode = WalavideoPreferenceKey.usesCockpitModeDefault
    @AppStorage(WalavideoPreferenceKey.usesGenAI) private var usesGenAI = WalavideoPreferenceKey.usesGenAIDefault

    var body: some Scene {
        // Opening, saving, autosaving and asking about unsaved changes belong to the document system.
        DocumentGroup(editor: { model in
            RootView(model: model)
                .environment(model)
                .frame(minWidth: 760, maxWidth: .infinity, minHeight: 480, maxHeight: .infinity)
                .task(id: usesGenAI) {
                    guard usesGenAI else { return }
                    try? await WalavideoChatGPTModels.shared.reload()
                }
        }, makeDocument: { configuration, _ in
            EditorModel(configuration: configuration)
        })
        .defaultSize(width: 1100, height: 720)
        .windowResizability(.contentMinSize)
        .commands {
            ToolCommands()
            WalavideoHelpCommands()
            WalavideoUndoCommands()
            let showsCockpitMode = GenAIAvailability.showsCockpitMode(preference: usesCockpitMode, usesGenAI: usesGenAI)
            ProjectCommands(showsCockpitMode: showsCockpitMode)
            ObjectCommands(showsCockpitMode: showsCockpitMode)
            EffectCommands(showsCockpitMode: showsCockpitMode)
            WalavideoManipulationCommands(showsCockpitMode: showsCockpitMode)
            WalavideoPathViewCommands(showsCockpitMode: showsCockpitMode)
            WalavideoTextFormattingCommands()
            ExportCommands()
        }

        WindowGroup(id: WalavideoWindowID.preview, for: UUID.self) { $documentID in
            DocumentWindowContent(documentID: documentID) { model in
                PreviewPane(model: model)
                    .navigationTitle(WStrings.windowTitleWithKind(model.projectDisplayName, WStrings.previewWindowKind))
                    .onAppear { model.isPreviewDetached = true }
                    .onDisappear { model.isPreviewDetached = false }
            }
        }
        .defaultLaunchBehavior(.suppressed)
        .windowManagerRole(.associated)
        .commandsRemoved()

        UtilityWindow(WStrings.manipulationView, id: WalavideoWindowID.manipulationView) {
            ManipulationViewContent()
                .frame(minWidth: 270, minHeight: 180)
        }
        .defaultSize(width: 520, height: 360)
        .windowResizability(.contentMinSize)
        .commandsRemoved()

        UtilityWindow(WStrings.fieldLinks, id: WalavideoWindowID.fieldLinks) {
            MainDocumentContent { model in
                if let target = model.linkTarget, let space = WalavideoAPI.space(target.spaceID).value(in: model.project),
                   model.receivesLink(target.field) {
                    WalavideoLinkColumns(model: model, space: space, target: target)
                        .id(target)
                }
            }
        }
        .commandsRemoved()

        UtilityWindow(WStrings.subtitleEditor, id: WalavideoWindowID.subtitlePanel) {
            SubtitlePanelContent()
                .frame(minWidth: 520, minHeight: 250)
        }
        .defaultSize(width: 800, height: 360)
        .windowResizability(.contentMinSize)
        .commandsRemoved()

        WindowGroup(WStrings.pathView, id: WalavideoWindowID.pathView, for: UUID.self) { $documentID in
            DocumentWindowContent(documentID: documentID) { model in
                WalavideoPathView(model: model)
                    .navigationTitle(WStrings.windowTitleWithKind(model.projectDisplayName, WStrings.pathView))
                    .background(WalavideoTabbingDisallowed())
                .frame(minWidth: 520, minHeight: 360)
            }
        }
        .defaultSize(width: 760, height: 520)
        .defaultLaunchBehavior(.suppressed)
        .windowManagerRole(.associated)
        .windowResizability(.contentMinSize)
        .commandsRemoved()

        WindowGroup(id: WalavideoWindowID.tachieLayers, for: TachieLayersTarget.self) { $target in
            DocumentWindowContent(documentID: target?.documentID) { model in
                TachieLayersWindow(objectID: target?.objectID, model: model)
                    .frame(minWidth: 600, minHeight: 420)
            }
        }
        .defaultSize(width: 960, height: 680)
        .windowResizability(.contentMinSize)
        .windowManagerRole(.associated)
        .commandsRemoved()

        Settings {
            WalavideoSettingsView()
        }

        WindowGroup(id: WalavideoWindowID.motion, for: MotionEditorTarget.self) { $target in
            DocumentWindowContent(documentID: target?.documentID) { model in
                if let target {
                    MotionEditorWindow(target: target, model: model)
                        .navigationTitle(WStrings.windowTitleWithKind(model.projectDisplayName, WStrings.motion))
                        .background(WalavideoTabbingDisallowed())
                        .frame(minWidth: 320, minHeight: 320)
                }
            }
        }
        .defaultSize(width: 520, height: 520)
        .windowResizability(.contentMinSize)
        .windowManagerRole(.associated)
        .commandsRemoved()

        WindowGroup(id: WalavideoWindowID.gradientStops, for: GradientStopsEditorTarget.self) { $target in
            DocumentWindowContent(documentID: target?.documentID) { model in
                if let target {
                    GradientStopsEditorWindow(target: target, model: model)
                        .navigationTitle(WStrings.windowTitleWithKind(model.projectDisplayName, WStrings.stops))
                        .background(WalavideoTabbingDisallowed())
                        .frame(width: 520, alignment: .topLeading)
                }
            }
        }
        .defaultSize(width: 520, height: 520)
        .windowResizability(.contentSize)
        .windowManagerRole(.associated)
        .commandsRemoved()

        WindowGroup(id: WalavideoWindowID.propertyCurve, for: PropertyCurveEditorTarget.self) { $target in
            DocumentWindowContent(documentID: target?.documentID) { model in
                if let target {
                    PropertyCurveEditorWindow(target: target, model: model)
                        .navigationTitle(WStrings.windowTitleWithKind(model.projectDisplayName, target.title))
                        .background(WalavideoTabbingDisallowed())
                        .frame(minWidth: 320, minHeight: 320)
                }
            }
        }
        .defaultSize(width: 520, height: 520)
        .windowResizability(.contentMinSize)
        .windowManagerRole(.associated)
        .commandsRemoved()

        WindowGroup(id: WalavideoWindowID.typography, for: TextTypographyTarget.self) { $target in
            DocumentWindowContent(documentID: target?.documentID) { model in
                if let target {
                    TextTypographyWindow(target: target, model: model)
                        .navigationTitle(WStrings.windowTitleWithKind(model.projectDisplayName, WStrings.typography))
                        .background(WalavideoTabbingDisallowed())
                        .frame(minWidth: 420, minHeight: 360)
                }
            }
        }
        .defaultSize(width: 560, height: 620)
        .windowResizability(.contentMinSize)
        .windowManagerRole(.associated)
        .commandsRemoved()
    }
}

/// The manipulation view and subtitle utility panels follow the main document window cleanly.
private struct MainDocumentContent<Content: View>: View {
    @State private var documentID: UUID?
    @ViewBuilder let content: (EditorModel) -> Content

    var body: some View {
        Group {
            if let model = documentID.flatMap(OpenDocuments.model(for:)), model.isDocumentWindowOpen {
                content(model)
                    .environment(model)
                    .id(model.documentID)
            }
        }
        .onAppear { followMainWindow(NSApp.mainWindow) }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeMainNotification)) { notification in
            followMainWindow(notification.object as? NSWindow)
        }
    }

    private func followMainWindow(_ window: NSWindow?) {
        // UtilityWindow does not receive this DocumentGroup's focused values on macOS 27.2.1.
        documentID = window.flatMap { window in
            OpenDocuments.models.first { $0.documentWindow === window }?.documentID
        }
    }
}

private struct ManipulationViewContent: View {
    var body: some View {
        MainDocumentContent { model in
            WalavideoManipulationView(model: model)
        }
    }
}

private struct SubtitlePanelContent: View {
    var body: some View {
        MainDocumentContent { model in
            if let object = model.selectedObject, object.kind == .audio || object.kind == .video {
                WalavideoSubtitlePanel(model: model, objectID: object.id)
                    .id(object.id)
            }
        }
    }
}
