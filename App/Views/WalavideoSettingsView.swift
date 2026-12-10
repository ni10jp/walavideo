import AppKit
import SwiftUI
import WalavideoCore

enum MultipleResizeMode: String, CaseIterable, Identifiable {
    case frame = "フレーム"
    case ratio = "比率"
    var displayName: String {
        switch self {
        case .frame: WStrings.frames
        case .ratio: WStrings.ratio
        }
    }
    var id: Self { self }
}

enum SplitSelectionSide: String, CaseIterable, Identifiable {
    case left = "左側"
    case right = "右側"
    var displayName: String {
        switch self {
        case .left: WStrings.leftSide
        case .right: WStrings.rightSide
        }
    }
    var id: Self { self }
}

enum WalavideoPreferenceKey {
    static let multipleResizeMode = "timeline.multipleResizeMode"
    static let splitSelectionSide = "timeline.splitSelectionSide"
    static let showAllKeyframes = "cockpitMode.showAllKeyframes"
    /// Controls whether to show Cockpit Mode when GenAI is available and enabled.
    static let usesCockpitMode = "cockpitMode.enabled"
    static let usesCockpitModeDefault = true
    static let curveButtonGlassMaterial = "cockpitMode.curveButtonGlassMaterial"
    static let usesGenAI = "genai.enabled"
    static let usesGenAIDefault = false
    static let usesSoundEffects = "sfx.enabled"
    static let soundEffectInitialNoiseLevel = "sfx.initialNoiseLevel"
    static let soundEffectModel = "sfx.model"
    static let registeredModels = "ai.models.registered"
    static let disabledModels = "ai.models.disabled"
    static let discoveredModels = "ai.models.discovered"
    static let modelShortNames = "ai.models.shortNames"
    static let didShowChatGPTConnectionCompletion = "ai.chatgpt.didShowConnectionCompletion"
    static let settingsPane = "settings.pane"
    static func skipsExternalSendingConfirmation(_ provider: WalavideoExternalProvider) -> String { "ai.external.\(provider.rawValue).skipsSendingConfirmation" }
    static func externalProviderEnabled(_ provider: WalavideoExternalProvider) -> String { "ai.external.\(provider.rawValue).enabled" }
}

struct WalavideoSettingsView: View {
    @AppStorage(WalavideoPreferenceKey.usesGenAI)
    private var usesGenAI = WalavideoPreferenceKey.usesGenAIDefault

    @AppStorage(GenAIReadingPolicy.key(AIReadingKind.visual)) private var readsVideo = true
    @AppStorage(GenAIReadingPolicy.key(AIReadingKind.audio)) private var readsAudio = true

    @AppStorage(GenAIExportExclusion.video.preferenceKey)
    private var excludesAIVideoFromExport = false
    @AppStorage(GenAIExportExclusion.audio.preferenceKey)
    private var excludesAIAudioFromExport = false

    @AppStorage(WalavideoPreferenceKey.usesSoundEffects)
    private var usesSoundEffects = true
    @Bindable private var soundEffectModels = SoundEffectModelStore.shared

    @AppStorage(WalavideoPreferenceKey.usesCockpitMode)
    private var usesCockpitMode = WalavideoPreferenceKey.usesCockpitModeDefault

    @AppStorage(WalavideoPreferenceKey.curveButtonGlassMaterial)
    private var curveButtonGlassMaterial = false

    @AppStorage(WalavideoPreferenceKey.settingsPane) private var pane = WalavideoSettingsPane.cockpitMode
    @State private var availablePaneHeight: CGFloat?

    #if DEBUG
    @State private var debugLanguage = Bundle.preferredLocalizations(
        from: Bundle.main.localizations,
        forPreferences: UserDefaults.standard.stringArray(forKey: "AppleLanguages")
    ).first ?? ""
    #endif

    var body: some View {
        // A Mac settings window switches panes from its toolbar and reopens the last one (HIG Settings).
        TabView(selection: $pane) {
            Tab(WStrings.cockpitMode, systemImage: "pianokeys", value: WalavideoSettingsPane.cockpitMode) {
                paneForm {
                    Section(WStrings.cockpitMode) {
                        // Without GenAI Cockpit Mode is forced; the saved choice is kept for when GenAI returns.
                        Toggle(WStrings.cockpitMode, isOn: $usesCockpitMode)
                            .disabled(!GenAIAvailability.isEnabled)
                    }
                }
            }
            Tab(WStrings.settingsPaneAIPermissions, systemImage: "hand.raised.circle", value: WalavideoSettingsPane.aiPermissions) {
                paneForm {
                    Section(WStrings.genAI) {
                        Toggle(WStrings.useGenai, isOn: $usesGenAI)
                            .disabled(!GenAIAvailability.isAvailable)
                        if !GenAIAvailability.isAvailable {
                            Text(WStrings.appleIntelligenceIsNotAvailableOnThisMac)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Section {
                        Toggle(WStrings.video2, isOn: $readsVideo)
                        Toggle(WStrings.audio, isOn: $readsAudio)
                    } header: {
                        Text(WStrings.aiReading)
                    } footer: {
                        Text(WStrings.aiReadingExplanation)
                    }
                    Section(WStrings.readingObjectKinds) {
                        AIReadingKindToggle(WStrings.video, kind: .video)
                        AIReadingKindToggle(WStrings.image, kind: .image)
                        AIReadingKindToggle(WStrings.vectorImage, kind: .vectorImage)
                        AIReadingKindToggle(WStrings.audio, kind: .audio)
                        AIReadingKindToggle(WStrings.tachieMaterial, kind: .character)
                        AIReadingKindToggle(WStrings.aiSoundEffect, kind: .soundEffect)
                    }
                    Section(WStrings.excludeAIOutputFromExport) {
                        Toggle(WStrings.video2, isOn: $excludesAIVideoFromExport)
                        Toggle(WStrings.audio, isOn: $excludesAIAudioFromExport)
                    }
                }
            }
            Tab(WStrings.walavideoInsight, systemImage: "oval.portrait.fill", value: WalavideoSettingsPane.insight) {
                paneForm {
                    WalavideoAIModelSettings()
                }
            }
            Tab(WStrings.settingsPaneDetails, systemImage: "gearshape.2", value: WalavideoSettingsPane.details) {
                paneForm {
                    Section(WStrings.aiSoundEffect) {
                        Toggle(WStrings.aiSoundEffect, isOn: $usesSoundEffects)
                        ForEach(SoundEffectModel.allCases, id: \.self) { model in
                            SoundEffectModelRow(model: model, store: soundEffectModels)
                        }
                        VStack(alignment: .leading) {
                            HStack {
                                Text(WStrings.soundEffectTranslation)
                                    .font(.headline)
                                Spacer()
                                Link(destination: URL(string: "x-apple.systempreferences:com.apple.Localization-Settings.extension?translation")!) {
                                    Image(systemName: "arrow.down.circle")
                                }
                                .buttonStyle(.bordered)
                                .accessibilityLabel(WStrings.soundEffectTranslation)
                                .help(WStrings.soundEffectTranslation)
                            }
                            Text(WStrings.soundEffectTranslationExplanation)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .sheet(item: $soundEffectModels.pendingConsent) { consent in
                    SoundEffectTermsSheet(consent: consent, store: soundEffectModels)
                }
            }
            Tab(WStrings.settingsPaneDebug, systemImage: "ladybug", value: WalavideoSettingsPane.debug) {
                paneForm {
                    Section(WStrings.debug) {
                        #if DEBUG
                        Picker(WStrings.language, selection: $debugLanguage) {
                            ForEach(Bundle.main.localizations.sorted(), id: \.self) { language in
                                Text(verbatim: Locale(identifier: language).localizedString(forIdentifier: language) ?? language)
                                    .tag(language)
                            }
                        }
                        .pickerStyle(.menu)
                        .onChange(of: debugLanguage) { _, language in
                            // FoundationとAppKitの起動時ローカライズへ渡す。反映は次回起動時。
                            UserDefaults.standard.set([language], forKey: "AppleLanguages")
                        }
                        #endif
                        Toggle(WStrings.curveButtonLiquidGlassDesign, isOn: $curveButtonGlassMaterial)
                    }
                }
            }
        }
        .windowResizeAnchor(.topLeading)
        .background {
            WalavideoSettingsScreenHeight(availableHeight: $availablePaneHeight)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .onChange(of: usesGenAI) { _, _ in
            NotificationCenter.default.post(name: .walavideoGenAISettingChanged, object: nil)
        }
    }

    /// Let Settings fit the current form, leaving its scrolling available on smaller screens.
    private func paneForm(@ViewBuilder _ content: () -> some View) -> some View {
        Form { content() }
            .formStyle(.grouped)
            .frame(minWidth: 560, maxWidth: 560, maxHeight: availablePaneHeight)
            .fixedSize(horizontal: false, vertical: availablePaneHeight != nil)
    }
}

/// The pane and the window's title bar and toolbar must fit on the window's screen.
private struct WalavideoSettingsScreenHeight: NSViewRepresentable {
    @Binding var availableHeight: CGFloat?

    func makeNSView(context: Context) -> ScreenView { ScreenView() }

    func updateNSView(_ view: ScreenView, context: Context) {
        view.availableHeight = $availableHeight
    }

    final class ScreenView: NSView {
        var availableHeight: Binding<CGFloat?>?
        private var observers: [NotificationCenter.ObservationToken] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.removeAll()
            guard let window else { return }
            let center = NotificationCenter.default
            observers = [
                center.addObserver(of: window, for: NSWindow.DidChangeScreenMessage.self) { [weak self] _ in
                    self?.updateHeight()
                },
                center.addObserver(of: NSApp, for: NSApplication.DidChangeScreenParametersMessage.self) { [weak self] _ in
                    self?.updateHeight()
                },
                center.addObserver(of: window, for: NSWindow.DidResizeMessage.self) { [weak self] _ in
                    self?.keepResizedWindowOnScreen()
                }
            ]
            updateHeight()
        }

        override func layout() {
            super.layout()
            updateHeight()
        }

        private func updateHeight() {
            // Publish after AppKit finishes the layout that supplied the window geometry.
            Task { @MainActor [weak self] in
                guard let self, let availableHeight, let window, let screen = window.screen else { return }
                let titleBarAndToolbarHeight = window.frame.height - window.contentLayoutRect.height
                let height = max(0, screen.visibleFrame.height - titleBarAndToolbarHeight)
                if availableHeight.wrappedValue != height { availableHeight.wrappedValue = height }
            }
        }

        private func keepResizedWindowOnScreen() {
            Task { @MainActor [weak self] in
                guard let window = self?.window, window.isVisible, let screen = window.screen else { return }
                let frame = window.frame
                let visibleFrame = screen.visibleFrame
                // A taller pane can extend below the screen while Settings holds the top edge in place.
                if frame.height <= visibleFrame.height, frame.minY < visibleFrame.minY {
                    window.setFrameOrigin(NSPoint(x: frame.minX, y: visibleFrame.minY))
                }
            }
        }
    }
}

enum WalavideoSettingsPane: String {
    case cockpitMode
    case aiPermissions, insight, details, debug
}

/// Download, progress with cancel, and delete for one model, all inside its own row.
private struct SoundEffectModelRow: View {
    let model: SoundEffectModel
    let store: SoundEffectModelStore

    var body: some View {
        LabeledContent(model.displayName) {
            let _ = store.revision
            if let fraction = store.progress[model] {
                HStack {
                    ProgressView(value: fraction)
                    Button(WStrings.cancel) { store.cancel(model) }
                }
            } else if model.isDownloaded {
                Button {
                    store.delete(model)
                } label: {
                    Image(systemName: "trash")
                }
                .accessibilityLabel(WStrings.deleteSoundEffectModel(model.displayName))
                .help(WStrings.deleteSoundEffectModel(model.displayName))
            } else {
                Button(WStrings.downloadSoundEffectModel) { store.download(model) }
            }
        }
    }
}

/// A standard sheet for the one-time model download agreement, with the supplied copies readable in place.
private struct SoundEffectTermsSheet: View {
    let consent: SoundEffectModelStore.Consent
    let store: SoundEffectModelStore

    var body: some View {
        VStack(alignment: .leading) {
            Text(WStrings.soundEffectTermsTitle)
                .font(.headline)
            Text(WStrings.soundEffectTermsExplanation)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading) {
                    ForEach(consent.distribution.documents) { document in
                        Text(verbatim: document.title).font(.headline)
                        Text(verbatim: document.text)
                    }
                }
                .textSelection(.enabled)
            }
            HStack {
                Spacer()
                Button(WStrings.cancel) { store.pendingConsent = nil }
                    .keyboardShortcut(.cancelAction)
                Button(WStrings.agreeAndDownloadSoundEffectModel) { store.acceptTerms(consent) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .presentationSizing(.form)
    }
}

private struct AIReadingKindToggle: View {
    let title: String
    @AppStorage private var isOn: Bool

    init(_ title: String, kind: ObjectKind) {
        self.title = title
        _isOn = AppStorage(wrappedValue: true, GenAIReadingPolicy.key(kind))
    }

    var body: some View { Toggle(title, isOn: $isOn) }
}
