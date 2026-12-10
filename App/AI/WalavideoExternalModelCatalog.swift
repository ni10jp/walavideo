import Foundation

enum WalavideoExternalModelCatalog {
    struct Model: Sendable {
        let id: String
        let supportsStructuredOutput: Bool?
    }

    static func listAnthropicModels(credential: String, session: URLSession = .shared) async throws -> [Model] {
        let url = URL(string: "https://api.anthropic.com/v1/models")!
        var models: [Model] = []
        var cursor: String?
        var seenCursors: Set<String> = []
        repeat {
            let pageURL = cursor.map { url.appending(queryItems: [.init(name: "after_id", value: $0)]) } ?? url
            var request = URLRequest(url: pageURL)
            WalavideoExternalProvider.anthropic.authorize(&request, credential: credential)
            request.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            guard (200..<300).contains(http.statusCode) else {
                throw URLError(.badServerResponse, userInfo: [NSDebugDescriptionErrorKey: String(http.statusCode)])
            }
            let page = try JSONDecoder().decode(AnthropicPage.self, from: data)
            models += page.data.map {
                Model(id: $0.id, supportsStructuredOutput: $0.capabilities?.structured_outputs?.supported)
            }
            cursor = page.has_more ? page.last_id : nil
            guard !page.has_more || cursor.map({ !$0.isEmpty && seenCursors.insert($0).inserted }) == true else {
                throw URLError(.cannotParseResponse)
            }
        } while cursor != nil
        return models
    }

    private struct AnthropicPage: Decodable {
        struct Entry: Decodable {
            struct Capabilities: Decodable {
                struct Support: Decodable { let supported: Bool }
                let structured_outputs: Support?
            }
            let id: String
            let capabilities: Capabilities?
        }
        let data: [Entry]
        let has_more: Bool
        let last_id: String?
    }
}
