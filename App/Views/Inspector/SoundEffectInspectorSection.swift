import AVFoundation
import AppKit
import NaturalLanguage
import SwiftUI
import Translation
import WalavideoCore

/// The prompt field shared by AI output features: the text view, the model's attribution, then the feature's own row.
struct WalavideoAIPromptGroup<Accessory: View>: View {
    let title: String
    let text: String
    let attribution: String?
    let onEditingBegan: () -> Void
    let onTextChange: (String) -> Void
    let onEditingEnded: () -> Void
    @ViewBuilder var accessory: Accessory
    @State private var selection = TextUTF16Range(location: 0, length: 0)

    var body: some View {
        WalavideoInspectorGroup(title) {
            VStack(alignment: .leading, spacing: 4) {
                TextInspectorNativeField(text: text, selection: $selection,
                                         onTextChange: { value, isComposing in
                                             // Like the text body, marked text is saved once the input method commits it.
                                             if !isComposing { onTextChange(value) }
                                         },
                                         onEditingBegan: onEditingBegan, onEditingEnded: onEditingEnded)
                    .accessibilityLabel(title)
                if let attribution {
                    Text(attribution)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            accessory
        }
    }
}

struct SoundEffectSection: View {
    @Binding var object: Object
    let model: EditorModel

    @AppStorage(WalavideoPreferenceKey.usesGenAI) private var usesGenAI = WalavideoPreferenceKey.usesGenAIDefault
    @AppStorage(WalavideoPreferenceKey.usesSoundEffects) private var usesSoundEffects = true
    @AppStorage(WalavideoPreferenceKey.soundEffectModel) private var selectedModel = SoundEffectModel.small
    @AppStorage(WalavideoPreferenceKey.soundEffectInitialNoiseLevel) private var initialNoiseLevel = 0.25
    @State private var takes: [SoundEffectTake] = []
    @State private var translationConfiguration: TranslationSession.Configuration?
    @State private var translationRequest: (objectID: UUID, prompt: String, work: @MainActor (String) async throws -> Void)?
    private var isRunning: Bool {
        translationRequest?.objectID == object.id || model.runningSoundEffectObjectIDs.contains(object.id)
    }
    @State private var player = SoundEffectTakePlayer()
    @Environment(\.defaultMinListRowHeight) private var defaultMinListRowHeight
    private let store = SoundEffectModelStore.shared

    var body: some View {
        if !GenAIAvailability.isEnabled {
            unavailable(WStrings.enableGenAI) {
                usesGenAI = true
                NotificationCenter.default.post(name: .walavideoGenAISettingChanged, object: nil)
            }
        } else if !usesSoundEffects {
            unavailable(WStrings.enableSoundEffects) { usesSoundEffects = true }
        } else {
            available
        }
    }

    private func unavailable(_ action: String, enable: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(WStrings.soundEffectUnavailable)
                .foregroundStyle(.secondary)
            Button(action, action: enable)
        }
    }

    @ViewBuilder private var available: some View {
        let _ = store.revision
        WalavideoAIPromptGroup(title: WStrings.soundEffectPrompt, text: object.soundEffect?.prompt ?? "", attribution: WStrings.poweredByStabilityAI,
                               onEditingBegan: model.beginEditGesture,
                               onTextChange: { value in model.edit([WalavideoAPI.objectSoundEffectPrompt(object.id)]) { $0 = value } },
                               onEditingEnded: { model.endEditGesture(actionName: WStrings.editSoundEffectPrompt) }) {
            HStack {
                SoundEffectModelPopUp(selection: $selectedModel, revision: store.revision)
                    .fixedSize()
                Spacer()
                if isRunning {
                    ProgressView().controlSize(.small)
                }
                Button(WStrings.soundEffectOutput) {
                    run { [objectID = object.id, selectedModel] prompt, englishPrompt in
                        _ = try await model.outputSoundEffect(objectID: objectID, model: selectedModel,
                            prompt: prompt, englishPrompt: englishPrompt, isCurrent: { model.isDocumentWindowOpen })
                    }
                }
                .disabled(isRunning || !selectedModel.isDownloaded)
            }
        }
        WalavideoInspectorGroup(WStrings.soundEffectHistory) {
            List(selection: selection) {
                ForEach(takes) { take in
                    row(take).tag(take.url)
                }
                if isRunning {
                    Text(verbatim: "walavideo-placeholder_0s").redacted(reason: .placeholder).accessibilityHidden(true)
                }
            }
            .listStyle(.bordered)
            .scrollContentBackground(.visible)
            .frame(height: max(1, Double(defaultMinListRowHeight)) * 8)
            .contextMenu(forSelectionType: URL.self) { urls in
                if !urls.isEmpty {
                    Button(WStrings.delete, role: .destructive) { delete(urls) }
                        .disabled(takes.contains { urls.contains($0.url) && model.isSoundEffectTakeInUse($0) })
                }
            }
        }
        VStack(alignment: .leading, spacing: 16) {
            Button {
                run { [objectID = object.id, selectedModel, initialNoiseLevel] _, englishPrompt in
                    try await model.fitSoundEffectLength(objectID: objectID, model: selectedModel,
                                                         initialNoiseLevel: initialNoiseLevel,
                                                         englishPrompt: englishPrompt)
                }
            } label: {
                Text(WStrings.fitSoundEffectLengthButton).frame(maxWidth: .infinity)
            }
            .disabled(isRunning || object.media == nil || !selectedModel.isDownloaded
                      || model.soundEffectLengthMatches(object, in: takes))
            WNumericRow(title: WStrings.soundEffectInitialNoiseLevel, value: $initialNoiseLevel, sliderRange: 0...1)
            Divider()
        }
        .translationTask(translationConfiguration) { @Sendable session in
            guard let request = await translationRequest else { return }
            do {
                let response = try await session.translate(request.prompt)
                try Task.checkCancellation()
                try await request.work(response.targetText)
            } catch {
                if !Task.isCancelled { await model.presentError(error) }
            }
            await finish()
        }
        .task(id: object.id) { player.stop(); reload() }
        .onDisappear { player.stop() }
        .onReceive(NotificationCenter.default.publisher(for: .NSUndoManagerDidUndoChange)) { _ in reload() }
        .onReceive(NotificationCenter.default.publisher(for: .NSUndoManagerDidRedoChange)) { _ in reload() }
    }

    private func row(_ take: SoundEffectTake) -> some View {
        let name = take.url.deletingPathExtension().lastPathComponent
        let isPlaying = player.playing == take.url
        return HStack {
            Button {
                player.toggle(take.url)
            } label: {
                Image(systemName: isPlaying ? "stop.fill" : "play.fill")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(isPlaying ? WStrings.stopPreviewingSoundEffectTake(name) : WStrings.previewSoundEffectTake(name))
            .help(isPlaying ? WStrings.stopPreviewingSoundEffectTake(name) : WStrings.previewSoundEffectTake(name))
            Text(name)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Button {
                delete([take.url])
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .disabled(model.isSoundEffectTakeInUse(take))
            .accessibilityLabel(WStrings.deleteSoundEffectTakeNamed(name))
            .help(WStrings.deleteSoundEffectTakeNamed(name))
        }
    }

    /// The list's selection is the object's sound; choosing another file changes it.
    private var selection: Binding<URL?> {
        Binding {
            guard let url = object.media.flatMap(model.resolvedURL(for:)) else { return nil }
            return takes.first { $0.url.standardizedFileURL == url.standardizedFileURL }?.url
        } set: { url in
            guard let take = takes.first(where: { $0.url == url }) else { return }
            model.selectSoundEffectTake(objectID: object.id, take: take)
        }
    }

    private func delete(_ urls: Set<URL>) {
        for url in urls { model.deleteSoundEffectTake(at: url) }
        reload()
    }

    private func run(_ work: @escaping @MainActor (String, String) async throws -> Void) {
        guard !isRunning, let prompt = object.soundEffect?.prompt else { return }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(prompt)
        if recognizer.dominantLanguage == .english || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Task { await perform { try await work(prompt, prompt) } }
            return
        }
        translationRequest = (object.id, prompt, { try await work(prompt, $0) })
        translationConfiguration = .init(
            source: recognizer.dominantLanguage.map { Locale.Language(identifier: $0.rawValue) },
            target: Locale.Language(identifier: "en"), preferredStrategy: .lowLatency)
    }

    private func perform(_ work: @MainActor () async throws -> Void) async {
        do {
            try await work()
        } catch {
            model.presentError(error)
        }
        finish()
    }

    private func finish() {
        translationRequest = nil
        translationConfiguration = nil
        reload()
    }

    private func reload() {
        Task {
            do {
                takes = try await model.soundEffectTakes()
            } catch {
                model.presentError(error)
            }
        }
    }
}

/// Plays one file of the list at a time.
@MainActor @Observable
final class SoundEffectTakePlayer: NSObject, AVAudioPlayerDelegate {
    private(set) var playing: URL?
    @ObservationIgnored private var player: AVAudioPlayer?

    func stop() {
        player?.stop()
        player = nil
        playing = nil
    }

    func toggle(_ url: URL) {
        player?.stop()
        guard playing != url else {
            playing = nil
            return
        }
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            player.delegate = self
            player.play()
            self.player = player
            playing = url
        } catch {
            NSApp.presentError(error)
            playing = nil
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.playing = nil }
    }
}

/// The standard pop-up button. A model that is not downloaded is a dimmed object that cannot be chosen; the button
/// itself stays available even when every object is dimmed (HIG, Menus).
struct SoundEffectModelPopUp: NSViewRepresentable {
    @Binding var selection: SoundEffectModel
    /// Changes when a model is downloaded or deleted.
    let revision: Int

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: false)
        button.autoenablesItems = false
        button.target = context.coordinator
        button.action = #selector(Coordinator.choose(_:))
        return button
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        context.coordinator.parent = self
        button.removeAllItems()
        for model in SoundEffectModel.allCases {
            button.addItem(withTitle: model.displayName)
            button.lastItem?.representedObject = model.rawValue
            button.lastItem?.isEnabled = model.isDownloaded
        }
        button.selectItem(at: SoundEffectModel.allCases.firstIndex(of: selection) ?? 0)
    }

    @MainActor
    final class Coordinator: NSObject {
        var parent: SoundEffectModelPopUp

        init(_ parent: SoundEffectModelPopUp) {
            self.parent = parent
        }

        @objc func choose(_ sender: NSPopUpButton) {
            guard let raw = sender.selectedItem?.representedObject as? String,
                  let model = SoundEffectModel(rawValue: raw) else { return }
            parent.selection = model
        }
    }
}
