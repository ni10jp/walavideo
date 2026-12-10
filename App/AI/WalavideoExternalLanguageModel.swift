import Foundation
import FoundationModels
import ImageIO
import Security
import UniformTypeIdentifiers

/// Models from external providers can be configured with a user's own key.
enum WalavideoExternalProvider: String, CaseIterable, Hashable, Codable, Sendable {
    case anthropic, openAI, gemini

    /// The company whose servers receive what is sent; a proper name, the same in every language.
    var companyName: String {
        switch self {
        case .anthropic: "Anthropic"
        case .openAI: "OpenAI"
        case .gemini: "Google"
        }
    }

    func endpoint(modelID: String) -> URL {
        switch self {
        case .anthropic: return URL(string: "https://api.anthropic.com/v1/messages")!
        case .openAI: return URL(string: "https://api.openai.com/v1/responses")!
        // The provider places the model name in the path and streams SSE chunks when `alt=sse` is supplied.
        case .gemini:
            var components = URLComponents(
                url: URL(string: "https://generativelanguage.googleapis.com/v1beta/models")!
                    .appending(path: "\(modelID):streamGenerateContent"),
                resolvingAgainstBaseURL: false
            )!
            components.queryItems = [URLQueryItem(name: "alt", value: "sse")]
            return components.url!
        }
    }

    func authorize(_ request: inout URLRequest, credential: String) {
        switch self {
        case .anthropic:
            request.setValue(credential, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        case .openAI:
            request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
        case .gemini:
            request.setValue(credential, forHTTPHeaderField: "x-goog-api-key")
        }
    }
}

/// A Foundation Models `LanguageModel` that sends the session's transcript to the provider's
/// HTTP API, so Insight and every AI operation use the same `LanguageModelSession` whichever model runs.
struct WalavideoExternalLanguageModel: LanguageModel {
    typealias Executor = WalavideoExternalExecutor

    struct Configuration: Hashable, Sendable {
        let provider: WalavideoExternalProvider
        let modelID: String
        var keychainService = WalavideoExternalModelKeychain.service
        var usesChatGPTPlan = false
    }

    let executorConfiguration: Configuration
    var capabilities: LanguageModelCapabilities { .init([.guidedGeneration, .vision]) }

    init(provider: WalavideoExternalProvider, modelID: String,
         keychainService: String = WalavideoExternalModelKeychain.service) {
        executorConfiguration = .init(provider: provider, modelID: modelID, keychainService: keychainService)
    }

    init(chatGPTModelID: String) {
        executorConfiguration = .init(provider: .openAI, modelID: chatGPTModelID, usesChatGPTPlan: true)
    }
}

struct WalavideoExternalExecutor: LanguageModelExecutor {
    /// The API requires `max_tokens`; used only when the session sets no maximum.
    private static let anthropicMaximumTokens = 16_384
    private static let requestTimeout: TimeInterval = 300
    private static let safetyFinishReasons: Set<String> = [
        "SAFETY", "PROHIBITED_CONTENT", "BLOCKLIST", "SPII", "IMAGE_SAFETY",
    ]

    struct CompletedResponse {
        var text: String
        var inputTokens: Int
        var outputTokens: Int
        var reasoningTokens: Int
        var didStreamText: Bool
        var data: Data
    }

    let configuration: WalavideoExternalLanguageModel.Configuration

    init(configuration: WalavideoExternalLanguageModel.Configuration) throws {
        self.configuration = configuration
    }

    func prewarm(model: WalavideoExternalLanguageModel, transcript: Transcript) {}

    func respond(to request: LanguageModelExecutorGenerationRequest, model: WalavideoExternalLanguageModel,
                 streamingInto channel: LanguageModelExecutorGenerationChannel) async throws {
        let provider = configuration.provider
        var system: [String] = []
        var messages: [[String: Any]] = []
        for entry in request.transcript {
            switch entry {
            case .instructions(let instructions): system.append(try Self.text(instructions.segments, entry: entry))
            case .prompt(let prompt):
                messages.append(["role": "user", "content": try Self.promptContent(prompt.segments, entry: entry, provider: provider)])
            case .response(let response): messages.append(["role": "assistant", "content": try Self.text(response.segments, entry: entry)])
            // The model declares neither tools nor reasoning, so the session never records them.
            default: throw Self.unsupported(entry)
            }
        }
        var body: [String: Any] = ["model": configuration.modelID]
        let schema = try request.schema.map { try Self.jsonSchema($0, for: provider) }
        let temperature = request.generationOptions.temperature
        let maximumTokens = request.generationOptions.maximumResponseTokens
        switch provider {
        case .anthropic:
            body["max_tokens"] = maximumTokens ?? Self.anthropicMaximumTokens
            body["messages"] = messages
            body["stream"] = true
            if !system.isEmpty { body["system"] = system.joined(separator: "\n\n") }
            if let schema { body["output_config"] = ["format": ["type": "json_schema", "schema": schema]] }
            if let temperature { body["temperature"] = temperature }
        case .openAI:
            body["input"] = messages
            body["stream"] = true
            if !system.isEmpty { body["instructions"] = system.joined(separator: "\n\n") }
            if let schema {
                body["text"] = ["format": ["type": "json_schema", "name": "response", "schema": schema, "strict": true]]
            }
            if configuration.usesChatGPTPlan {
                body["store"] = false
            } else {
                if let maximumTokens { body["max_output_tokens"] = maximumTokens }
                if let temperature { body["temperature"] = temperature }
            }
        case .gemini:
            body = ["contents": messages.map { message in
                ["role": message["role"] as? String == "assistant" ? "model" : "user",
                 "parts": message["content"] as? [[String: Any]] ?? [["text": message["content"] ?? ""]]]
            }]
            if !system.isEmpty { body["systemInstruction"] = ["parts": [["text": system.joined(separator: "\n\n")]]] }
            var outputOptions: [String: Any] = [:]
            if let maximumTokens { outputOptions["maxOutputTokens"] = maximumTokens }
            if let temperature { outputOptions["temperature"] = temperature }
            if let schema {
                outputOptions["responseMimeType"] = "application/json"
                outputOptions["responseJsonSchema"] = schema
            }
            if !outputOptions.isEmpty { body["generationConfig"] = outputOptions }
        }

        var urlRequest = URLRequest(url: provider.endpoint(modelID: configuration.modelID),
                                    timeoutInterval: Self.requestTimeout)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "content-type")
        let key: String
        if configuration.usesChatGPTPlan {
            key = try await WalavideoChatGPTSignIn.shared.accessToken()
        } else {
            key = try WalavideoExternalModelKeychain.key(for: provider, service: configuration.keychainService)
        }
        provider.authorize(&urlRequest, credential: key)
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body)

        let session = configuration.usesChatGPTPlan ? WalavideoChatGPTSignIn.session : .shared
        let completed = try await Self.executeWithTransientRetry(
            for: urlRequest, session: session, provider: provider, usesChatGPTPlan: configuration.usesChatGPTPlan
        ) { delta in
            await channel.send(.response(action: .appendText(delta, tokenCount: 0)))
        }
        if !completed.didStreamText {
            await channel.send(.response(action: .appendText(completed.text, tokenCount: completed.outputTokens)))
        }
        await channel.send(.response(action: .updateUsage(
            input: .init(totalTokenCount: completed.inputTokens, cachedTokenCount: 0),
            output: .init(totalTokenCount: completed.outputTokens, reasoningTokenCount: completed.reasoningTokens))))
    }

    private static func executeWithTransientRetry(
        for request: URLRequest, session: URLSession, provider: WalavideoExternalProvider, usesChatGPTPlan: Bool,
        onText: (String) async -> Void
    ) async throws -> CompletedResponse {
        let maxAttempts = 3
        for attempt in 0..<maxAttempts {
            var streamedAnyText = false
            do {
                return try await performAttempt(
                    for: request, session: session, provider: provider, usesChatGPTPlan: usesChatGPTPlan
                ) { delta in
                    streamedAnyText = true
                    await onText(delta)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard !streamedAnyText, attempt + 1 < maxAttempts,
                      let delay = transientRetryDelay(for: error, attempt: attempt) else {
                    throw error
                }
                try Task.checkCancellation()
                try await Task.sleep(for: .seconds(delay))
            }
        }
        throw URLError(.unknown)
    }

    private static func transientRetryDelay(for error: any Error, attempt: Int) -> TimeInterval? {
        let baseDelay = Double(attempt + 1)
        if case LanguageModelError.rateLimited(let context) = error {
            if let resetDate = context.resetDate {
                return min(max(resetDate.timeIntervalSinceNow, 0.5), 5.0)
            }
            return baseDelay
        }
        if let urlError = error as? URLError {
            if urlError.code == .networkConnectionLost || urlError.code == .cannotConnectToHost {
                return baseDelay
            }
            if urlError.code == .badServerResponse,
               let reason = (urlError as NSError).localizedFailureReason {
                let firstLine = reason.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? ""
                if ["HTTP 500", "HTTP 502", "HTTP 503", "HTTP 529",
                    "overloaded_error", "api_error", "server_error", "rate_limit_exceeded"].contains(firstLine) {
                    return baseDelay
                }
            }
        }
        return nil
    }

    static func performAttempt(
        for request: URLRequest, session: URLSession, provider: WalavideoExternalProvider, usesChatGPTPlan: Bool,
        onText: (String) async -> Void
    ) async throws -> CompletedResponse {
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        let requestID = http.value(forHTTPHeaderField: "x-request-id") ?? http.value(forHTTPHeaderField: "request-id")
        if !(200..<300).contains(http.statusCode) {
            var body = Data()
            for try await byte in bytes.prefix(16_384) { body.append(byte) }
            let retryAfter = http.value(forHTTPHeaderField: "retry-after").flatMap(TimeInterval.init)
            throw usesChatGPTPlan
                ? chatGPTHTTPError(status: http.statusCode, body: body, requestID: requestID, retryAfter: retryAfter)
                : providerHTTPError(status: http.statusCode, body: body, requestID: requestID, retryAfter: retryAfter)
        }
        if usesChatGPTPlan || http.value(forHTTPHeaderField: "Content-Type")?.lowercased().contains("text/event-stream") == true {
            switch provider {
            case .anthropic:
                return try await readAnthropicSSE(in: bytes.lines, requestID: requestID, onText: onText)
            case .openAI:
                let streamed = try await readChatGPTResponse(in: bytes.lines, requestID: requestID, onText: onText)
                return try parseResponseJSON(streamed.data, provider: .openAI, didStreamText: streamed.didStreamText)
            case .gemini:
                return try await readGeminiSSE(in: bytes.lines, requestID: requestID, onText: onText)
            }
        }
        var data = Data()
        for try await byte in bytes { data.append(byte) }
        return try parseResponseJSON(data, provider: provider, didStreamText: false)
    }

    private static func parseResponseJSON(
        _ data: Data, provider: WalavideoExternalProvider, didStreamText: Bool
    ) throws -> CompletedResponse {
        guard let reply = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw URLError(.cannotParseResponse)
        }
        let text: String
        let usage = reply["usage"] as? [String: Any]
        var input = usage?["input_tokens"] as? Int ?? 0
        var output = usage?["output_tokens"] as? Int ?? 0
        var reasoning = 0
        switch provider {
        case .anthropic:
            let blocks = reply["content"] as? [[String: Any]] ?? []
            text = blocks.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }.joined()
            try validateAnthropicStopReason(reply["stop_reason"] as? String, text: text,
                                            input: input, output: output, debugData: data)
        case .openAI:
            if let status = reply["status"] as? String, status == "incomplete" || status == "failed" {
                throw openAIStatusError(from: reply, status: status, requestID: nil)
            }
            let contents = (reply["output"] as? [[String: Any]] ?? [])
                .filter { $0["type"] as? String == "message" }
                .flatMap { $0["content"] as? [[String: Any]] ?? [] }
            if let refusal = contents.first(where: { $0["type"] as? String == "refusal" }) {
                throw LanguageModelError.refusal(.init(explanation: refusal["refusal"] as? String ?? "",
                                                       debugDescription: Self.describe(data)))
            }
            text = contents.filter { $0["type"] as? String == "output_text" }.compactMap { $0["text"] as? String }.joined()
            reasoning = (usage?["output_tokens_details"] as? [String: Any])?["reasoning_tokens"] as? Int ?? 0
        case .gemini:
            let candidate = (reply["candidates"] as? [[String: Any]])?.first
            try validateGeminiFinishReason(candidate?["finishReason"] as? String,
                                           blockReason: (reply["promptFeedback"] as? [String: Any])?["blockReason"],
                                           debugData: data)
            let parts = (candidate?["content"] as? [String: Any])?["parts"] as? [[String: Any]] ?? []
            // Thought summaries are not the answer.
            text = parts.filter { $0["thought"] as? Bool != true }.compactMap { $0["text"] as? String }.joined()
            let metadata = reply["usageMetadata"] as? [String: Any]
            input = metadata?["promptTokenCount"] as? Int ?? 0
            output = metadata?["candidatesTokenCount"] as? Int ?? 0
            reasoning = metadata?["thoughtsTokenCount"] as? Int ?? 0
        }
        return CompletedResponse(text: text, inputTokens: input, outputTokens: output,
                                 reasoningTokens: reasoning, didStreamText: didStreamText, data: data)
    }

    private static func validateAnthropicStopReason(
        _ stopReason: String?, text: String, input: Int, output: Int, debugData: Data
    ) throws {
        switch stopReason {
        case "refusal":
            throw LanguageModelError.refusal(.init(explanation: text, debugDescription: Self.describe(debugData)))
        case "model_context_window_exceeded":
            throw LanguageModelError.contextSizeExceeded(
                .init(contextSize: max(0, input + output), tokenCount: max(0, input + output),
                      debugDescription: Self.describe(debugData), metadata: [:])
            )
        case "max_tokens":
            throw URLError(.cannotParseResponse, userInfo: [NSLocalizedFailureReasonErrorKey: "HTTP 200\nmax_tokens"])
        default:
            break
        }
    }

    private static func validateGeminiFinishReason(
        _ finishReason: String?, blockReason: Any?, debugData: Data
    ) throws {
        // A blocked prompt or an answer stopped by safety filters.
        if blockReason != nil || finishReason.map(safetyFinishReasons.contains) == true {
            throw LanguageModelError.guardrailViolation(.init(debugDescription: Self.describe(debugData)))
        }
        if let finishReason, finishReason != "STOP", finishReason != "FINISH_REASON_UNSPECIFIED" {
            throw URLError(.cannotParseResponse, userInfo: [NSLocalizedFailureReasonErrorKey: finishReason])
        }
    }

    static func providerHTTPError(
        status: Int, body: Data, requestID: String?, retryAfter: TimeInterval? = nil
    ) -> any Error {
        let envelope = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let error = envelope?["error"] as? [String: Any]
        let code = (error?["type"] ?? error?["code"] ?? error?["status"]) as? String
            ?? (error?["code"] as? Int).map(String.init)
        let param = error?["param"] as? String
        let message = (error?["message"] as? String ?? envelope?["detail"] as? String)
            .map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(240)) }
        let diagnostic = ["HTTP \(status)", code, param, message, requestID].compactMap { $0 }.joined(separator: "\n")
        if status == 400 && (code == "context_length_exceeded"
            || message?.localizedCaseInsensitiveContains("prompt is too long") == true) {
            return LanguageModelError.contextSizeExceeded(
                .init(contextSize: 0, tokenCount: 0, debugDescription: diagnostic, metadata: [:])
            )
        }
        switch status {
        case 401, 403:
            return URLError(.userAuthenticationRequired, userInfo: [NSLocalizedFailureReasonErrorKey: diagnostic])
        case 429:
            return LanguageModelError.rateLimited(.init(resetDate: retryAfter.map { Date(timeIntervalSinceNow: $0) },
                                                        debugDescription: diagnostic))
        default:
            return URLError(.badServerResponse, userInfo: [NSLocalizedFailureReasonErrorKey: diagnostic])
        }
    }

    static func chatGPTHTTPError(status: Int, body: Data, requestID: String?,
                                 retryAfter: TimeInterval? = nil) -> any Error {
        let envelope = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let error = envelope?["error"] as? [String: Any]
        return chatGPTError(status: status, code: error?["code"] as? String,
                            parameter: error?["param"] as? String, requestID: requestID,
                            admissionDetail: envelope?["detail"] as? String, retryAfter: retryAfter)
    }

    private static func openAIStatusError(from response: [String: Any], status: String, requestID: String?) -> any Error {
        let error = response["error"] as? [String: Any]
        let details = response["incomplete_details"] as? [String: Any]
        let code = (error?["code"] ?? details?["reason"]) as? String ?? status
        let parameter = error?["param"] as? String
        if code == "context_length_exceeded" {
            return LanguageModelError.contextSizeExceeded(
                .init(contextSize: 0, tokenCount: 0, debugDescription: code, metadata: [:])
            )
        }
        return chatGPTError(code: code, parameter: parameter, requestID: requestID)
    }

    private static func chatGPTError(status: Int? = nil, code: String?, parameter: String?,
                                     requestID: String?, admissionDetail: String? = nil,
                                     retryAfter: TimeInterval? = nil) -> any Error {
        let diagnostic = [status.map { "HTTP \($0)" }, code, parameter, admissionDetail, requestID]
            .compactMap { $0 }.joined(separator: "\n")
        if status == 429 || code == "subscription_sharing_usage_limit_exceeded" {
            return LanguageModelError.rateLimited(.init(resetDate: retryAfter.map { Date(timeIntervalSinceNow: $0) },
                                                        debugDescription: diagnostic))
        }
        return URLError(.badServerResponse, userInfo: [NSLocalizedFailureReasonErrorKey: diagnostic])
    }

    private static func ssePayloadJSON(_ line: String) throws -> (json: [String: Any], raw: Data)? {
        guard line.hasPrefix("data:") else { return nil }
        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !payload.isEmpty, payload != "[DONE]" else { return nil }
        let raw = Data(payload.utf8)
        guard let json = try JSONSerialization.jsonObject(with: raw) as? [String: Any] else {
            throw URLError(.cannotParseResponse)
        }
        return (json, raw)
    }

    static func completedChatGPTResponse<Lines: AsyncSequence>(in lines: Lines, requestID: String? = nil)
        async throws -> Data where Lines.Element == String {
        try await readChatGPTResponse(in: lines, requestID: requestID, onText: { _ in }).data
    }

    static func readChatGPTResponse<Lines: AsyncSequence>(in lines: Lines, requestID: String?,
                                                         onText: (String) async -> Void)
        async throws -> (data: Data, didStreamText: Bool) where Lines.Element == String {
        var didStreamText = false
        for try await line in lines {
            guard let (event, _) = try ssePayloadJSON(line) else { continue }
            guard let type = event["type"] as? String else { throw URLError(.cannotParseResponse) }
            let response = event["response"] as? [String: Any]
            switch type {
            case "response.output_text.delta":
                if let delta = event["delta"] as? String, !delta.isEmpty {
                    didStreamText = true
                    await onText(delta)
                }
            case "response.completed":
                guard let response else { throw URLError(.cannotParseResponse) }
                return (try JSONSerialization.data(withJSONObject: response), didStreamText)
            case "response.failed", "response.incomplete", "error":
                let error = response?["error"] as? [String: Any]
                let details = response?["incomplete_details"] as? [String: Any]
                let code = (error?["code"] ?? details?["reason"] ?? event["code"]) as? String ?? type
                let parameter = (error?["param"] ?? event["param"]) as? String
                if code == "context_length_exceeded" {
                    throw LanguageModelError.contextSizeExceeded(
                        .init(contextSize: 0, tokenCount: 0, debugDescription: code, metadata: [:])
                    )
                }
                let mapped = chatGPTError(code: code, parameter: parameter, requestID: requestID)
                throw mapped
            default:
                break
            }
        }
        throw URLError(.networkConnectionLost)
    }

    private static func readAnthropicSSE<Lines: AsyncSequence>(
        in lines: Lines, requestID: String?, onText: (String) async -> Void
    ) async throws -> CompletedResponse where Lines.Element == String {
        var text = ""
        var inputTokens = 0
        var outputTokens = 0
        var stopReason: String?
        var didStreamText = false
        var didStop = false
        var debugPayload = Data()
        for try await line in lines {
            guard let (event, rawData) = try ssePayloadJSON(line) else { continue }
            debugPayload = rawData
            guard let type = event["type"] as? String else { throw URLError(.cannotParseResponse) }
            switch type {
            case "message_start":
                let usage = (event["message"] as? [String: Any])?["usage"] as? [String: Any]
                inputTokens = usage?["input_tokens"] as? Int ?? inputTokens
                outputTokens = usage?["output_tokens"] as? Int ?? outputTokens
            case "content_block_delta":
                if let delta = event["delta"] as? [String: Any],
                   delta["type"] as? String == "text_delta",
                   let chunk = delta["text"] as? String, !chunk.isEmpty {
                    text += chunk
                    didStreamText = true
                    await onText(chunk)
                }
            case "message_delta":
                stopReason = (event["delta"] as? [String: Any])?["stop_reason"] as? String ?? stopReason
                outputTokens = (event["usage"] as? [String: Any])?["output_tokens"] as? Int ?? outputTokens
            case "message_stop":
                didStop = true
            case "error":
                let error = event["error"] as? [String: Any]
                let errorType = error?["type"] as? String
                let message = error?["message"] as? String
                let diagnostic = [errorType, message, requestID].compactMap { $0 }.joined(separator: "\n")
                if errorType == "rate_limit_error" {
                    throw LanguageModelError.rateLimited(.init(resetDate: nil, debugDescription: diagnostic))
                }
                throw URLError(.badServerResponse, userInfo: [NSLocalizedFailureReasonErrorKey: diagnostic])
            default:
                break
            }
        }
        guard didStop else { throw URLError(.networkConnectionLost) }
        try validateAnthropicStopReason(stopReason, text: text, input: inputTokens, output: outputTokens, debugData: debugPayload)
        return CompletedResponse(text: text, inputTokens: inputTokens, outputTokens: outputTokens,
                                 reasoningTokens: 0, didStreamText: didStreamText, data: debugPayload)
    }

    private static func readGeminiSSE<Lines: AsyncSequence>(
        in lines: Lines, requestID: String?, onText: (String) async -> Void
    ) async throws -> CompletedResponse where Lines.Element == String {
        var text = ""
        var inputTokens = 0
        var outputTokens = 0
        var reasoningTokens = 0
        var finishReason: String?
        var blockReason: Any?
        var didReceiveChunk = false
        var didStreamText = false
        var lastData = Data()
        for try await line in lines {
            guard let (chunk, rawData) = try ssePayloadJSON(line) else { continue }
            lastData = rawData
            if let error = chunk["error"] as? [String: Any] {
                let statusCode = error["code"] as? Int ?? 500
                throw providerHTTPError(status: statusCode, body: rawData, requestID: requestID)
            }
            didReceiveChunk = true
            if let feedback = chunk["promptFeedback"] as? [String: Any], let reason = feedback["blockReason"] {
                blockReason = reason
            }
            if let candidate = (chunk["candidates"] as? [[String: Any]])?.first {
                if let reason = candidate["finishReason"] as? String { finishReason = reason }
                let parts = (candidate["content"] as? [String: Any])?["parts"] as? [[String: Any]] ?? []
                for part in parts where part["thought"] as? Bool != true {
                    if let delta = part["text"] as? String, !delta.isEmpty {
                        text += delta
                        didStreamText = true
                        await onText(delta)
                    }
                }
            }
            if let metadata = chunk["usageMetadata"] as? [String: Any] {
                inputTokens = metadata["promptTokenCount"] as? Int ?? inputTokens
                outputTokens = metadata["candidatesTokenCount"] as? Int ?? outputTokens
                reasoningTokens = metadata["thoughtsTokenCount"] as? Int ?? reasoningTokens
            }
            try validateGeminiFinishReason(finishReason, blockReason: blockReason, debugData: lastData)
        }
        guard didReceiveChunk else { throw URLError(.networkConnectionLost) }
        try validateGeminiFinishReason(finishReason, blockReason: blockReason, debugData: lastData)
        return CompletedResponse(text: text, inputTokens: inputTokens, outputTokens: outputTokens,
                                 reasoningTokens: reasoningTokens, didStreamText: didStreamText, data: lastData)
    }

    private static func text(_ segments: [Transcript.Segment], entry: Transcript.Entry) throws -> String {
        try segments.map { segment in
            switch segment {
            case .text(let text): text.content
            case .structure(let structure): structure.content.jsonString
            default: throw unsupported(entry)
            }
        }.joined(separator: "\n")
    }

    private static func promptContent(_ segments: [Transcript.Segment], entry: Transcript.Entry,
                                      provider: WalavideoExternalProvider) throws -> Any {
        guard segments.contains(where: { if case .attachment = $0 { return true }; return false }) else {
            return try text(segments, entry: entry)
        }
        return try segments.map { segment -> [String: Any] in
            guard case .attachment(let attachment) = segment else {
                let value = try text([segment], entry: entry)
                switch provider {
                case .openAI: return ["type": "input_text", "text": value]
                case .anthropic: return ["type": "text", "text": value]
                case .gemini: return ["text": value]
                }
            }
            guard case .image(let image) = attachment.content else { throw unsupported(entry) }
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            CGImageDestinationAddImage(destination, image.cgImage, nil)
            guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
            let base64 = data.base64EncodedString()
            switch provider {
            case .openAI: return ["type": "input_image", "image_url": "data:image/png;base64,\(base64)"]
            case .anthropic: return ["type": "image", "source": ["type": "base64", "media_type": "image/png", "data": base64]]
            case .gemini: return ["inlineData": ["mimeType": "image/png", "data": base64]]
            }
        }
    }

    private static func unsupported(_ entry: Transcript.Entry) -> LanguageModelError {
        .unsupportedTranscriptContent(.init(unsupportedContent: [entry], debugDescription: String(describing: entry)))
    }

    private static func describe(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }

    /// The session's schema as JSON Schema, kept to the subset each provider documents.
    /// Some provider schemas reject numeric bounds and item counts above one, so those go
    /// into the description for the model to follow; the decoded result is checked where it is used.
    static func jsonSchema(_ schema: GenerationSchema, for provider: WalavideoExternalProvider) throws -> [String: Any] {
        guard let root = try JSONSerialization.jsonObject(with: JSONEncoder().encode(schema)) as? [String: Any] else {
            throw CocoaError(.coderInvalidValue)
        }
        func clean(_ value: Any) -> Any {
            if let array = value as? [Any] { return array.map(clean) }
            guard var object = value as? [String: Any] else { return value }
            object["title"] = nil
            object["x-order"] = nil
            // The discriminator of a generated enum is a constant string. A single-value
            // enum expresses the same constraint in each provider's documented subset.
            if let constant = object["const"] as? String {
                object["const"] = nil
                if object["type"] == nil { object["type"] = "string" }
                object["enum"] = [constant]
            }
            if provider == .openAI, let properties = object["properties"] as? [String: [String: Any]] {
                let required = Set(object["required"] as? [String] ?? [])
                object["properties"] = Dictionary(uniqueKeysWithValues: properties.map { name, property in
                    guard !required.contains(name) else { return (name, property) }
                    var value = property
                    // A reference in a strict schema must stand alone. Describe the nullable
                    // field on the union, rather than putting the description next to its ref.
                    let description = value.removeValue(forKey: "description")
                    var nullable: [String: Any] = ["anyOf": [value, ["type": "null"]]]
                    nullable["description"] = description
                    return (name, nullable)
                })
                object["required"] = properties.keys.sorted()
            }
            // Strict schema modes require additionalProperties: false on every object schema.
            if (provider == .openAI || provider == .anthropic),
               object["type"] as? String == "object" || object["properties"] != nil {
                object["additionalProperties"] = false
            }
            // Strict schemas and structured outputs reject non-`$` siblings alongside `$ref`.
            if (provider == .openAI || provider == .gemini), object["$ref"] != nil {
                object = object.filter { $0.key.hasPrefix("$") }
            }
            if provider == .anthropic {
                var moved: [String] = []
                for key in ["minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum", "multipleOf",
                            "minLength", "maxLength", "maxItems"] {
                    if let bound = object.removeValue(forKey: key) { moved.append("\(key): \(bound)") }
                }
                if let count = object["minItems"] as? Int, count > 1 {
                    object["minItems"] = 1
                    moved.append("minItems: \(count)")
                }
                if !moved.isEmpty {
                    object["description"] = ([object["description"] as? String].compactMap { $0 } + moved)
                        .joined(separator: " ")
                }
            }
            return object.mapValues(clean)
        }
        return clean(root) as? [String: Any] ?? root
    }
}

/// Provider credentials use the app's data protection keychain.
enum WalavideoExternalModelKeychain {
    static let service = "dev.walavideo.external-model"

    private static func query(for account: String, service: String) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecUseDataProtectionKeychain: true,
        ]
    }

    static func key(for provider: WalavideoExternalProvider, service: String = service) throws -> String {
        guard let data = try data(for: provider.rawValue, service: service) else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(errSecItemNotFound))
        }
        return String(decoding: data, as: UTF8.self)
    }

    static func data(for account: String, service: String) throws -> Data? {
        var result: CFTypeRef?
        var search = query(for: account, service: service)
        search[kSecReturnData] = true
        search[kSecMatchLimit] = kSecMatchLimitOne
        let status = SecItemCopyMatching(search as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        guard let data = result as? Data else { throw CocoaError(.coderInvalidValue) }
        return data
    }

    static func hasKey(for provider: WalavideoExternalProvider, service: String = service) -> Bool {
        SecItemCopyMatching(query(for: provider.rawValue, service: service) as CFDictionary, nil) == errSecSuccess
    }

    static func setKey(_ key: String, for provider: WalavideoExternalProvider, service: String = service) throws {
        try setData(Data(key.utf8), for: provider.rawValue, service: service)
    }

    static func setData(_ data: Data, for account: String, service: String) throws {
        let query = query(for: account, service: service)
        var status = SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging([kSecValueData: data]) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    static func deleteKey(for provider: WalavideoExternalProvider, service: String = service) throws {
        try deleteData(for: provider.rawValue, service: service)
    }

    static func deleteData(for account: String, service: String) throws {
        let status = SecItemDelete(query(for: account, service: service) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }
}
