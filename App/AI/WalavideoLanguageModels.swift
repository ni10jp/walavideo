import CoreFoundation
import Foundation
import FoundationModels
import CoreGraphics
import Observation
import Security

/// A model a person can choose at each AI input (2026-10-26): Apple's models in the cloud and on
/// the Mac, and the external models they registered.
enum WalavideoAIModel: Hashable, Codable, Sendable {
    case cloud, onDevice
    case external(provider: WalavideoExternalProvider, modelID: String)
    case chatGPT(modelID: String, displayName: String)
}

extension WalavideoAIModel: Identifiable {
    enum ID: Hashable, Codable, Sendable {
        case cloud, onDevice
        case external(provider: WalavideoExternalProvider, modelID: String)
        case chatGPT(modelID: String)
    }

    var id: ID {
        switch self {
        case .cloud: .cloud
        case .onDevice: .onDevice
        case .external(let provider, let modelID): .external(provider: provider, modelID: modelID)
        case .chatGPT(let modelID, _): .chatGPT(modelID: modelID)
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

/// The one model base that Insight and every AI operation share (2026-10-26: IR creation uses
/// the same base as Insight). Every model answers through the same `LanguageModelSession`.
enum WalavideoLanguageModels {
    private static let cloud = PrivateCloudComputeLanguageModel()
    private static let hasPrivateCloudComputeEntitlement: Bool = {
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(
                task, "com.apple.developer.private-cloud-compute" as CFString, nil
              ) else { return false }
        return CFGetTypeID(value) == CFBooleanGetTypeID() && CFEqual(value, kCFBooleanTrue)
    }()

    private static func isAPIProviderEnabled(_ provider: WalavideoExternalProvider) -> Bool {
        UserDefaults.standard.bool(forKey: WalavideoPreferenceKey.externalProviderEnabled(provider))
    }

    /// Apple's two models, then registered models with a configured connection.
    @MainActor
    static var usable: [WalavideoAIModel] {
        let registrations = WalavideoModelRegistrations.shared
        return registrations.availableModels.filter { model in
            guard registrations.isEnabled(model) else { return false }
            if case .external(let provider, _) = model {
                return isAPIProviderEnabled(provider)
            }
            return true
        }
    }

    @MainActor
    static func isAvailable(_ model: WalavideoAIModel) -> Bool {
        guard WalavideoModelRegistrations.shared.isEnabled(model) else { return false }
        switch model {
        case .cloud:
            // Foundation Models can report device availability without checking this process's signature.
            return hasPrivateCloudComputeEntitlement && cloud.availability == .available
        case .onDevice: return SystemLanguageModel.default.availability == .available
        case .external(let provider, _):
            return isAPIProviderEnabled(provider) && WalavideoExternalModelKeychain.hasKey(for: provider)
                && WalavideoModelRegistrations.shared.containsAPIModel(model)
        case .chatGPT(let modelID, _):
            return WalavideoChatGPTModels.shared.models.contains { $0.slug == modelID }
        }
    }

    static var isAvailable: Bool { GenAIAvailability.isEnabled }

    /// Sending to another company's model is confirmed first (2026-10-26, App Store Review
    /// Guideline 5.1.2(i)); declining cancels the operation.
    static func respond<Content: Generable>(model: WalavideoAIModel, instructions: String, prompt: String,
                                            images: [CGImage] = [],
                                            requiresSendingConfirmation: Bool = false,
                                            output type: Content.Type,
                                            onSnapshot: (@MainActor @Sendable (GeneratedContent) -> Void)? = nil,
                                            confirmSending: @MainActor @Sendable (WalavideoExternalSending) async -> Bool)
        async throws -> Content {
        guard await isAvailable(model) else {
            switch model {
            case .cloud:
                throw CocoaError(.featureUnsupported)
            case .chatGPT:
                throw URLError(.userAuthenticationRequired)
            case .external(let provider, _) where !WalavideoExternalModelKeychain.hasKey(for: provider):
                throw URLError(.userAuthenticationRequired)
            case .external, .onDevice:
                throw CocoaError(.featureUnsupported)
            }
        }
        let input = Prompt {
            prompt
            for image in images { Attachment(image) }
        }
        switch model {
        case .cloud:
            return try await response(from: LanguageModelSession(model: cloud, instructions: instructions),
                to: input, generating: type, onSnapshot: onSnapshot)
        case .onDevice:
            return try await response(from: LanguageModelSession(model: SystemLanguageModel.default, instructions: instructions),
                to: input, generating: type, onSnapshot: onSnapshot)
        case .external(let provider, let modelID):
            return try await respondExternally(.init(provider: provider, modelID: modelID), instructions: instructions,
                prompt: prompt, images: images, requiresSendingConfirmation: requiresSendingConfirmation,
                input: input, output: type, onSnapshot: onSnapshot, confirmSending: confirmSending)
        case .chatGPT(let modelID, _):
            return try await respondExternally(.init(chatGPTModelID: modelID), instructions: instructions,
                prompt: prompt, images: images, requiresSendingConfirmation: requiresSendingConfirmation,
                input: input, output: type, onSnapshot: onSnapshot, confirmSending: confirmSending)
        }
    }

    static func fitsContextSize(model: WalavideoAIModel, instructions: String, prompt: String,
                                images: [CGImage], schema: GenerationSchema, reserveTokens: Int = 1200) async -> Bool {
        let languageModel: SystemLanguageModel
        switch model {
        case .onDevice: languageModel = .default
        case .cloud, .external, .chatGPT: return true
        }
        do {
            let maxContextSize = languageModel.contextSize
            let instructionTokens = try await languageModel.tokenCount(for: Instructions(instructions))
            let promptTokens = try await languageModel.tokenCount(for: Prompt {
                prompt
                for image in images { Attachment(image) }
            })
            let schemaTokens = try await languageModel.tokenCount(for: schema)
            return instructionTokens + promptTokens + schemaTokens + reserveTokens <= maxContextSize
        } catch {
            return true
        }
    }

    private static func respondExternally<Content: Generable>(
        _ model: WalavideoExternalLanguageModel,
        instructions: String, prompt: String, images: [CGImage], requiresSendingConfirmation: Bool,
        input: Prompt, output type: Content.Type,
        onSnapshot: (@MainActor @Sendable (GeneratedContent) -> Void)?,
        confirmSending: @MainActor @Sendable (WalavideoExternalSending) async -> Bool
    ) async throws -> Content {
        let configuration = model.executorConfiguration
        guard await confirmSending(.init(provider: configuration.provider, modelID: configuration.modelID,
                                         instructions: instructions, prompt: prompt, images: images,
                                         requiresConfirmation: requiresSendingConfirmation)) else {
            throw CancellationError()
        }
        try Task.checkCancellation()
        return try await response(from: LanguageModelSession(model: model, instructions: instructions),
            to: input, generating: type, onSnapshot: onSnapshot)
    }

    private static func response<Content: Generable>(
        from session: LanguageModelSession, to prompt: Prompt, generating type: Content.Type,
        onSnapshot: (@MainActor @Sendable (GeneratedContent) -> Void)?
    ) async throws -> Content {
        guard let onSnapshot else { return try await session.respond(to: prompt, generating: type).content }
        let stream = session.streamResponse(to: prompt, generating: type)
        for try await snapshot in stream { await onSnapshot(snapshot.rawContent) }
        return try await stream.collect().content
    }
}

@MainActor
@Observable
final class WalavideoModelRegistrations {
    static let shared = WalavideoModelRegistrations()
    private var discovered: [WalavideoAIModel] {
        didSet {
            UserDefaults.standard.set(try? JSONEncoder().encode(discovered),
                                      forKey: WalavideoPreferenceKey.discoveredModels)
        }
    }
    private var shortNames: [WalavideoAIModel.ID: String] {
        didSet {
            UserDefaults.standard.set(try? JSONEncoder().encode(shortNames), forKey: WalavideoPreferenceKey.modelShortNames)
        }
    }

    func shortName(for model: WalavideoAIModel) -> String {
        shortNames[model.id] ?? model.defaultShortName
    }

    func setShortName(_ name: String, for model: WalavideoAIModel) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        shortNames[model.id] = name.isEmpty || name == model.defaultShortName ? nil : name
    }

    var models: [WalavideoAIModel] {
        didSet {
            UserDefaults.standard.set(try? JSONEncoder().encode(models), forKey: WalavideoPreferenceKey.registeredModels)
        }
    }

    private var disabledModels: Set<WalavideoAIModel.ID> {
        didSet {
            UserDefaults.standard.set(try? JSONEncoder().encode(disabledModels),
                                      forKey: WalavideoPreferenceKey.disabledModels)
        }
    }

    var availableModels: [WalavideoAIModel] {
        let chatGPT = WalavideoChatGPTModels.shared.models.map {
            WalavideoAIModel.chatGPT(modelID: $0.slug, displayName: $0.displayName)
        }
        let configured = Set(WalavideoExternalProvider.allCases.filter {
            WalavideoExternalModelKeychain.hasKey(for: $0)
        })
        let apiModels = (discovered + models).filter {
            guard case .external(let provider, _) = $0 else { return false }
            return configured.contains(provider)
        }
        var seen: Set<WalavideoAIModel.ID> = []
        return ([.cloud, .onDevice] + apiModels + chatGPT).filter { seen.insert($0.id).inserted }
    }

    func containsAPIModel(_ model: WalavideoAIModel) -> Bool {
        models.contains(model) || discovered.contains(model)
    }

    func delete(_ model: WalavideoAIModel) {
        models.removeAll { $0.id == model.id }
        if !availableModels.contains(where: { $0.id == model.id }) {
            disabledModels.remove(model.id)
        }
    }

    func refreshAnthropicModels() async throws {
        let key = try WalavideoExternalModelKeychain.key(for: .anthropic)
        let models = try await WalavideoExternalModelCatalog.listAnthropicModels(credential: key)
        try Task.checkCancellation()
        discovered = models.filter { $0.supportsStructuredOutput == true }.map {
            .external(provider: .anthropic, modelID: $0.id)
        }
    }

    func clearAnthropicModels() {
        discovered = []
    }

    func isEnabled(_ model: WalavideoAIModel) -> Bool {
        !disabledModels.contains(model.id)
    }

    func setEnabled(_ isEnabled: Bool, for model: WalavideoAIModel) {
        if isEnabled {
            disabledModels.remove(model.id)
        } else {
            disabledModels.insert(model.id)
        }
    }

    private init() {
        shortNames = UserDefaults.standard.data(forKey: WalavideoPreferenceKey.modelShortNames)
            .flatMap { try? JSONDecoder().decode([WalavideoAIModel.ID: String].self, from: $0) } ?? [:]
        models = UserDefaults.standard.data(forKey: WalavideoPreferenceKey.registeredModels)
            .flatMap { try? JSONDecoder().decode([WalavideoAIModel].self, from: $0) } ?? []
        disabledModels = UserDefaults.standard.data(forKey: WalavideoPreferenceKey.disabledModels)
            .flatMap { try? JSONDecoder().decode(Set<WalavideoAIModel.ID>.self, from: $0) } ?? []
        discovered = UserDefaults.standard.data(forKey: WalavideoPreferenceKey.discoveredModels)
            .flatMap { try? JSONDecoder().decode([WalavideoAIModel].self, from: $0) } ?? []
    }
}

extension WalavideoAIModel {
    /// Recorded with what a model produced.
    var recordedName: String {
        switch self {
        case .cloud, .onDevice: callName
        case .external(let provider, let modelID): "\(provider.rawValue):\(modelID)"
        case .chatGPT(let modelID, _): "\(WalavideoExternalProvider.openAI.rawValue):\(modelID)"
        }
    }
}

/// What would leave the Mac: where it goes and the exact text.
struct WalavideoExternalSending: Sendable, Identifiable {
    let id = UUID()
    let provider: WalavideoExternalProvider
    let modelID: String
    let instructions: String
    let prompt: String
    var images: [CGImage] = []
    var requiresConfirmation = false
}
