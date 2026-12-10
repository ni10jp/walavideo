import AppKit
import SwiftUI
import WalavideoCore
import WalavideoUI

/// Model selection, API credentials, and account connections in Settings.
struct WalavideoAIModelSettings: View {
    private let registrations = WalavideoModelRegistrations.shared
    private let chatGPT = WalavideoChatGPTModels.shared
    @Environment(\.defaultMinListRowHeight) private var rowHeight
    @State private var isRegistering = false
    @State private var isAddingKey = false
    @State private var isConnectingChatGPT = false
    @State private var isLoggingOut = false
    @State private var analysisRequest: UUID?
    @State private var activeAnalysis: UUID?
    /// Provider switches and keys, read again after the key dialog closes.
    @State private var enabled = Dictionary(uniqueKeysWithValues: WalavideoExternalProvider.allCases.map {
        ($0, UserDefaults.standard.bool(forKey: WalavideoPreferenceKey.externalProviderEnabled($0)))
    })
    @State private var keyRevision = 0
    @State private var selectedModelID: WalavideoAIModel.ID?
    @State private var hostWindow: NSWindow?

    var body: some View {
        let _ = keyRevision
        let configuredProviders = WalavideoExternalProvider.allCases.filter {
            WalavideoExternalModelKeychain.hasKey(for: $0)
        }
        let analyzeAnthropic = configuredProviders.contains(.anthropic)
        let selectedRegisteredModel = selectedModelID.flatMap { id in
            registrations.models.first { $0.id == id }
        }
        Section(WStrings.aiModels) {
            VStack(spacing: 0) {
                ScrollView {
                    LazyVStack(alignment: .leading) {
                        ForEach(registrations.availableModels) { model in
                            let isRegistered = registrations.models.contains(where: { $0.id == model.id })
                            let isSelected = selectedModelID == model.id
                            VStack(alignment: .leading) {
                                Toggle(isOn: Binding(get: { registrations.isEnabled(model) },
                                                     set: { registrations.setEnabled($0, for: model) })) {
                                    Text(verbatim: model.callName)
                                }
                                .toggleStyle(.switch)
                                WalavideoModelShortNameField(model: model)
                            }
                            .frame(maxWidth: .infinity, minHeight: rowHeight, alignment: .leading)
                            .padding(.horizontal, 6)
                            .background(
                                isSelected ? Color.accentColor.opacity(0.14) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 6)
                            )
                            .contentShape(Rectangle())
                            .onTapGesture {
                                selectedModelID = isRegistered ? model.id : nil
                            }
                            .contextMenu {
                                if isRegistered {
                                    Button(WStrings.delete, role: .destructive) {
                                        if selectedModelID == model.id { selectedModelID = nil }
                                        registrations.delete(model)
                                    }
                                }
                            }
                        }
                    }
                }
                .frame(height: max(1, rowHeight) * 8)
                WalavideoEditableListBar {
                    WalavideoEditableListButton(systemName: "arrow.trianglehead.2.clockwise.rotate.90",
                                                name: WStrings.analyzeAIModels,
                                                disabled: activeAnalysis != nil || (!analyzeAnthropic && chatGPT.connection?.planEnabled != true)) {
                        analysisRequest = UUID()
                    }
                    WalavideoEditableListButton(systemName: "plus", name: WStrings.newRegistration,
                                                disabled: configuredProviders.isEmpty) { isRegistering = true }
                    WalavideoEditableListButton(systemName: "minus", name: WStrings.delete,
                                                disabled: selectedRegisteredModel == nil) {
                        if let model = selectedRegisteredModel {
                            selectedModelID = nil
                            registrations.delete(model)
                        }
                    }
                }
            }
        }
        Section(WStrings.aiModelAPI) {
            Button(WStrings.addAPIKey) { isAddingKey = true }
            ForEach(configuredProviders, id: \.self) { provider in
                HStack {
                    Toggle(provider.displayName, isOn: Binding(get: { enabled[provider] ?? false }, set: { isOn in
                        enabled[provider] = isOn
                        UserDefaults.standard.set(isOn, forKey: WalavideoPreferenceKey.externalProviderEnabled(provider))
                    }))
                    Spacer()
                    Button(role: .destructive) {
                        deleteAPIKey(for: provider)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(WStrings.delete)
                    .help(WStrings.delete)
                }
                .contextMenu {
                    Button(WStrings.delete, role: .destructive) {
                        deleteAPIKey(for: provider)
                    }
                }
            }
        }
        Section(WStrings.aiModelAccount) {
            LabeledContent {
                if let connection = chatGPT.connection {
                    HStack {
                        Text(verbatim: connection.accountName)
                        Button(WStrings.chatGPTLogOut, action: logOut)
                            .disabled(isLoggingOut)
                        WalavideoChatGPTUsageButton()
                    }
                } else {
                    Button(WStrings.chatGPTLogIn) { isConnectingChatGPT = true }
                }
            } label: {
                Text(verbatim: "ChatGPT")
            }
        }
        .background(WalavideoWindowObserver { hostWindow = $0 })
        .sheet(isPresented: $isRegistering) {
            if let firstProvider = configuredProviders.first {
                WalavideoModelRegistrationSheet(registered: registrations.availableModels, providers: configuredProviders,
                                               provider: firstProvider) { registrations.models.append($0) }
            }
        }
        .sheet(isPresented: $isAddingKey, onDismiss: { keyRevision += 1 }) {
            WalavideoAPIKeySheet { provider in
                if provider == .anthropic { registrations.clearAnthropicModels() }
                enabled[provider] = true
                UserDefaults.standard.set(true, forKey: WalavideoPreferenceKey.externalProviderEnabled(provider))
                analysisRequest = nil
            }
        }
        .sheet(isPresented: $isConnectingChatGPT) {
            WalavideoChatGPTConnectionSheet()
        }
        .task(id: CatalogRefresh(keyRevision: keyRevision, request: analysisRequest)) {
            let window = hostWindow ?? NSApp.keyWindow
            let analysisID = UUID()
            activeAnalysis = analysisID
            let requestedManually = analysisRequest != nil
            defer {
                if activeAnalysis == analysisID { activeAnalysis = nil }
            }
            do {
                try await analyze(refreshAnthropic: analyzeAnthropic, refreshChatGPT: requestedManually)
            } catch where !Task.isCancelled && requestedManually {
                _ = await WalavideoAlert.run(NSAlert(error: error), for: window)
            } catch {}
        }
        .task(id: chatGPT.connection) {
            try? await chatGPT.reload()
        }
    }

    private func deleteAPIKey(for provider: WalavideoExternalProvider) {
        do {
            try WalavideoExternalModelKeychain.deleteKey(for: provider)
            enabled[provider] = false
            UserDefaults.standard.set(false, forKey: WalavideoPreferenceKey.externalProviderEnabled(provider))
            if provider == .anthropic { registrations.clearAnthropicModels() }
            keyRevision += 1
        } catch {
            let window = hostWindow ?? NSApp.keyWindow
            Task { _ = await WalavideoAlert.run(NSAlert(error: error), for: window) }
        }
    }

    private struct CatalogRefresh: Equatable {
        let keyRevision: Int
        let request: UUID?
    }

    private func analyze(refreshAnthropic: Bool, refreshChatGPT: Bool) async throws {
        var firstError: (any Error)?
        if refreshAnthropic {
            do {
                try await registrations.refreshAnthropicModels()
            } catch {
                firstError = error
            }
        }
        if refreshChatGPT {
            try Task.checkCancellation()
            do {
                try await chatGPT.reload()
            } catch {
                firstError = firstError ?? error
            }
        }
        if let firstError { throw firstError }
    }

    private func logOut() {
        let window = hostWindow ?? NSApp.keyWindow
        isLoggingOut = true
        Task {
            defer { isLoggingOut = false }
            do {
                try await WalavideoChatGPTSignIn.shared.signOut()
                chatGPT.updateConnection(nil)
            } catch {
                _ = await WalavideoAlert.run(NSAlert(error: error), for: window)
            }
        }
    }
}

private struct WalavideoModelShortNameField: View {
    let model: WalavideoAIModel
    @State private var name = ""
    @FocusState private var isEditing: Bool

    var body: some View {
        TextField(WStrings.modelShortName, text: $name)
            .focused($isEditing)
            .onAppear { name = WalavideoModelRegistrations.shared.shortName(for: model) }
            .onSubmit(commit)
            .onChange(of: isEditing) { _, focused in
                if !focused { commit() }
            }
    }

    private func commit() {
        let registrations = WalavideoModelRegistrations.shared
        registrations.setShortName(name, for: model)
        name = registrations.shortName(for: model)
    }
}

struct WalavideoInsightModelMenu: View {
    @Bindable var conversation: WalavideoInsightConversation

    var body: some View {
        Menu {
            Picker(WStrings.modelToUse, selection: $conversation.languageModel) {
                ForEach(WalavideoLanguageModels.usable) { model in
                    Text(verbatim: model.pickerName).tag(model)
                        .disabled(!WalavideoLanguageModels.isAvailable(model))
                }
            }
            .pickerStyle(.inline)
        } label: {
            Text(verbatim: WalavideoModelRegistrations.shared.shortName(for: conversation.languageModel))
                .lineLimit(1)
        }
        .accessibilityLabel(WStrings.modelToUse)
        .accessibilityValue(conversation.languageModel.pickerName)
        .help(conversation.languageModel.pickerName)
    }
}

struct WalavideoChatGPTUsageButton: View {
    var body: some View {
        Button {
            NSWorkspace.shared.open(WalavideoChatGPTSignIn.usageURL)
        } label: {
            Label(WStrings.chatGPTUsage, systemImage: "powermeter")
                .labelStyle(.iconOnly)
        }
        .help(WStrings.chatGPTUsage)
    }
}

private struct WalavideoChatGPTConnectionSheet: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage(WalavideoPreferenceKey.didShowChatGPTConnectionCompletion) private var didShowCompletion = false
    @State private var connectionTask: Task<Void, Never>?
    @State private var showsCompletion = false
    @State private var hostWindow: NSWindow?

    private static let privacyPolicy = URL(string: "https://openai.com/ja-JP/policies/row-privacy-policy/")!

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(showsCompletion ? WStrings.chatGPTConnectionComplete : "ChatGPT")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text(showsCompletion ? WStrings.chatGPTConnectionCompleteMessage : WStrings.chatGPTConnectionMessage)
                .fixedSize(horizontal: false, vertical: true)
            if !showsCompletion {
                Link(WStrings.openAIPrivacyPolicy, destination: Self.privacyPolicy)
            }
            HStack {
                Spacer()
                if showsCompletion {
                    Button(WStrings.chatGPTConnectionDone) { dismiss() }
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button(WStrings.cancel, role: .cancel) {
                        connectionTask?.cancel()
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)
                    Button(action: connect) {
                        Label {
                            Text(WStrings.signInWithChatGPT)
                        } icon: {
                            Image(decorative: "chatgptSignInMark")
                                .renderingMode(.template)
                        }
                        .labelStyle(.titleAndIcon)
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(connectionTask != nil)
                }
            }
        }
        .padding(20)
        .frame(width: 400)
        .background(WalavideoWindowObserver { hostWindow = $0 })
        .onDisappear { connectionTask?.cancel() }
    }

    private func connect() {
        let window = hostWindow ?? NSApp.keyWindow
        connectionTask = Task {
            defer { connectionTask = nil }
            do {
                let connection = try await WalavideoChatGPTSignIn.shared.signIn()
                WalavideoChatGPTModels.shared.updateConnection(connection)
                try Task.checkCancellation()
                if connection.planEnabled, !didShowCompletion {
                    didShowCompletion = true
                    showsCompletion = true
                } else {
                    dismiss()
                }
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                _ = await WalavideoAlert.run(NSAlert(error: error), for: window)
            }
        }
    }
}

/// `モデルを登録`: a model's name as its provider calls it, and the provider.
private struct WalavideoModelRegistrationSheet: View {
    let registered: [WalavideoAIModel]
    let providers: [WalavideoExternalProvider]
    let register: (WalavideoAIModel) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var provider: WalavideoExternalProvider

    init(registered: [WalavideoAIModel], providers: [WalavideoExternalProvider],
         provider: WalavideoExternalProvider, register: @escaping (WalavideoAIModel) -> Void) {
        self.registered = registered
        self.providers = providers
        self.register = register
        _provider = State(initialValue: provider)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(WStrings.registerModelTitle).font(.headline)
            Form {
                TextField(WStrings.modelName, text: $name)
                Picker(WStrings.connectionTarget, selection: $provider) {
                    ForEach(providers, id: \.self) { Text($0.displayName).tag($0) }
                }
            }
            HStack {
                Spacer()
                Button(WStrings.cancel, role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                let model = WalavideoAIModel.external(provider: provider,
                                                      modelID: name.trimmingCharacters(in: .whitespacesAndNewlines))
                Button(WStrings.registerAction) {
                    register(model)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                // A list row is the model itself, so one already listed cannot be added twice.
                .disabled(model.callName.isEmpty || registered.contains(model))
            }
        }
        .padding(20)
        .frame(width: 400)
    }
}

/// `APIキーを追加`: a two-step dialog, the provider by radio buttons and then its key,
/// which goes to the keychain.
private struct WalavideoAPIKeySheet: View {
    let added: (WalavideoExternalProvider) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var provider = WalavideoExternalProvider.anthropic
    @State private var choosesKey = false
    @State private var key = ""
    @State private var hostWindow: NSWindow?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if choosesKey {
                Text(WStrings.enterAPIKey).font(.headline)
                Form {
                    SecureField(WStrings.apiKeyField, text: $key)
                }
            } else {
                Picker(WStrings.connectionTarget, selection: $provider) {
                    ForEach(WalavideoExternalProvider.allCases, id: \.self) { Text($0.displayName).tag($0) }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
            }
            HStack {
                Spacer()
                Button(WStrings.cancel, role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if choosesKey {
                    Button(WStrings.registerAction) {
                        do {
                            try WalavideoExternalModelKeychain.setKey(key.trimmingCharacters(in: .whitespacesAndNewlines),
                                                                      for: provider)
                            added(provider)
                            dismiss()
                        } catch {
                            let window = hostWindow ?? NSApp.keyWindow
                            Task { _ = await WalavideoAlert.run(NSAlert(error: error), for: window) }
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } else {
                    Button(WStrings.nextStep) { choosesKey = true }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 400)
        .background(WalavideoWindowObserver { hostWindow = $0 })
    }
}

private struct WalavideoWindowObserver: NSViewRepresentable {
    let onChange: (NSWindow?) -> Void

    func makeNSView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ view: ObserverView, context: Context) {
        view.onChange = onChange
    }

    final class ObserverView: NSView {
        var onChange: ((NSWindow?) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onChange?(window)
        }
    }
}

extension WalavideoExternalProvider {
    var displayName: String {
        switch self {
        case .anthropic: WStrings.providerClaude
        case .openAI: WStrings.providerOpenAI
        case .gemini: WStrings.providerGemini
        }
    }
}

extension WalavideoAIModel {
    var defaultShortName: String {
        let id: String
        switch self {
        case .cloud: return "PCC"
        case .onDevice: return "AFM"
        case .external(_, let modelID): id = modelID
        case .chatGPT(let modelID, _): id = modelID
        }
        let identifiers = [id.lowercased(), callName.lowercased().replacingOccurrences(of: " ", with: "-")]
        for identifier in identifiers {
            let snapshot = identifier.firstMatch(of: /-(?:\d{4}-\d{2}-\d{2}|\d{8})$/)
            let name = snapshot.map { String(identifier[..<$0.range.lowerBound]) } ?? identifier
            if let match = name.wholeMatch(of: /(?:gpt|gemini)-(\d+(?:\.\d+)?)-(astra|sol|terra|luna|carbon|argon|hydrogen|pro|flash(?:-lite)?|mini|nano)(?:-preview)?/) {
                return "\(match.1) \(match.2.split(separator: "-").map { $0.capitalized }.joined(separator: " "))"
            }
            if let match = name.wholeMatch(of: /claude-(opus|sonnet|haiku|fable|mythos)-(\d+)(?:[.-](\d+))?/) {
                let version = String(match.2) + (match.3.map { ".\($0)" } ?? "")
                return "\(version) \(match.1.capitalized)"
            }
        }
        return callName
    }

    var pickerName: String {
        if case .chatGPT = self { return WStrings.chatGPTPlanModelName(callName) }
        return callName
    }

    /// The name the model is called by, as the design owner asked: Apple's model types and the
    /// providers' model IDs, the same in every language.
    var callName: String {
        switch self {
        case .cloud: "PrivateCloudComputeLanguageModel"
        case .onDevice: "SystemLanguageModel"
        case .external(_, let modelID): modelID
        case .chatGPT(_, let displayName): displayName
        }
    }
}
