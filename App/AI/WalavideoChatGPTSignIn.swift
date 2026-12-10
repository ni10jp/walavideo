import AppKit
import CryptoKit
import Foundation
import Observation
import Security

actor WalavideoChatGPTSignIn {
    static let shared = WalavideoChatGPTSignIn()
    static let usageURL = URL(string: "https://chatgpt.com/settings/usage")!
    private static let issuer = "https://auth.openai.com"
    private static let resource = "https://api.openai.com/v1"
    private static let tokenURL = URL(string: issuer + "/api/accounts/oauth/token")!
    private static let revocationURL = URL(string: issuer + "/api/accounts/oauth/revoke")!
    private static let planScope = "chatgpt.tokens.use.direct"
    private static let dynamicClientID = "dynamic_agent_client"
    private static let account = "session"
    static let session = URLSession(configuration: .ephemeral)
    private let httpSession: URLSession
    private let keychainService: String
    private let hostID: String
    private let openAuthorization: @Sendable (URL) throws -> Void

    init(session: URLSession = WalavideoChatGPTSignIn.session, keychainService: String = "dev.walavideo.chatgpt",
         hostID: String? = nil,
         openAuthorization: @escaping @Sendable (URL) throws -> Void = { url in
             guard NSWorkspace.shared.open(url) else { throw URLError(.cannotOpenFile) }
         }) {
        self.httpSession = session
        self.keychainService = keychainService
        self.hostID = hostID ?? Self.storedHostID()
        self.openAuthorization = openAuthorization
    }

    struct Model: Decodable, Identifiable, Sendable {
        let slug: String
        let displayName: String
        let visibility: String
        var id: String { slug }

        enum CodingKeys: String, CodingKey {
            case slug, visibility
            case displayName = "display_name"
        }
    }

    struct Connection: Equatable, Sendable {
        let clientID: String
        let sessionID: UUID
        let accountName: String
        let planEnabled: Bool
    }

    private struct TokenResponse: Decodable, Sendable {
        let idToken: String?
        let accessToken: String
        let refreshToken: String?
        let expiresIn: TimeInterval
        let scope: String?

        enum CodingKeys: String, CodingKey {
            case idToken = "id_token"
            case accessToken = "access_token"
            case refreshToken = "refresh_token"
            case expiresIn = "expires_in"
            case scope
        }
    }

    private struct Tokens: Codable, Sendable {
        let idToken: String
        let sessionID: UUID
        let accessToken: String
        let refreshToken: String?
        let expiry: Date
        let scopes: Set<String>
        var canUsePlan: Bool { scopes.contains(WalavideoChatGPTSignIn.planScope) }
    }

    private struct Registration: Codable, Sendable {
        let clientID: String
        var identity: Identity?
        var tokens: Tokens?
        var planConsentDeclined: Bool?

        var connection: Connection? {
            guard let identity, let tokens else { return nil }
            return Connection(clientID: clientID, sessionID: tokens.sessionID, accountName: identity.accountName,
                              planEnabled: tokens.canUsePlan)
        }
    }

    private struct OAuthError: Error, CustomNSError {
        let code: String
        let status: Int
        let requestID: String?

        static let errorDomain = "dev.walavideo.chatgpt.oauth"
        var errorCode: Int { status }
        var errorUserInfo: [String: Any] {
            var info: [String: Any] = [NSDebugDescriptionErrorKey: code]
            info["requestID"] = requestID
            return info
        }
    }

    private var authorizationInProgress = false
    private var refreshTask: Task<Tokens, any Error>?

    func connection() throws -> Connection? { try registration()?.connection }

    func signIn() async throws -> Connection {
        guard !authorizationInProgress else { throw CancellationError() }
        authorizationInProgress = true
        defer { authorizationInProgress = false }
        if let refreshTask { _ = try? await refreshTask.value }
        let saved = try registration()
        let state = try Self.randomValue()
        let nonce = try Self.randomValue()
        let verifier = try Self.randomValue()
        let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let hostID = self.hostID
        let requestedClientID = saved?.clientID ?? Self.dynamicClientID

        let callback = try await WalavideoChatGPTCallback.authorize(state: state) { [openAuthorization] redirectURI in
            var url = URLComponents(string: Self.issuer + "/api/accounts/authorize")!
            url.queryItems = [
                .init(name: "client_id", value: requestedClientID),
                .init(name: "ext_agent_host_id", value: hostID),
                .init(name: "response_type", value: "code"),
                .init(name: "redirect_uri", value: redirectURI),
                .init(name: "scope", value: "openid profile email offline_access resource.invoke " + Self.planScope),
                .init(name: "resource", value: Self.resource),
                .init(name: "state", value: state),
                .init(name: "nonce", value: nonce),
                .init(name: "code_challenge_method", value: "S256"),
                .init(name: "code_challenge", value: challenge),
            ]
            if saved == nil {
                url.queryItems?.append(.init(name: "agent_name_hint", value: "Walavi"))
            } else {
                if let idToken = saved?.tokens?.idToken {
                    url.queryItems?.append(.init(name: "id_token_hint", value: idToken))
                }
                if saved?.planConsentDeclined == true {
                    url.queryItems?.append(.init(name: "prompt", value: "consent"))
                }
            }
            // A literal '+' in an OAuth query parameter must survive form decoding.
            url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            guard let result = url.url else { throw URLError(.badURL) }
            try openAuthorization(result)
        }

        let clientID: String
        if let saved {
            guard callback.clientID == nil || callback.clientID == saved.clientID else {
                throw URLError(.userAuthenticationRequired)
            }
            clientID = saved.clientID
        } else {
            guard let issued = callback.clientID, issued.hasPrefix("oaiapp_") else {
                throw URLError(.userAuthenticationRequired)
            }
            clientID = issued
            try store(Registration(clientID: clientID))
        }

        let response = try await exchange([
            "grant_type": "authorization_code", "client_id": clientID, "code": callback.code,
            "code_verifier": verifier, "redirect_uri": callback.redirectURI, "resource": Self.resource,
        ])
        guard let idToken = response.idToken, let scopes = response.scope else {
            throw URLError(.userAuthenticationRequired)
        }
        let keysURL = URL(string: Self.issuer + "/.well-known/jwks.json")!
        let keys = try await data(for: URLRequest(url: keysURL, cachePolicy: .reloadIgnoringLocalCacheData))
        let identity = try Self.verifyIdentity(idToken, clientID: clientID, nonce: nonce, keys: keys)
        guard saved?.identity == nil || saved?.identity?.subject == identity.subject else {
            throw URLError(.userAuthenticationRequired)
        }
        let tokens = try Self.tokens(response, idToken: idToken, sessionID: UUID(),
                                    scopes: Set(scopes.split(separator: " ").map(String.init)))
        try Task.checkCancellation()
        let registration = Registration(clientID: clientID, identity: identity, tokens: tokens,
                                        planConsentDeclined: !tokens.canUsePlan)
        try store(registration)
        return Connection(clientID: clientID, sessionID: tokens.sessionID,
                          accountName: identity.accountName, planEnabled: tokens.canUsePlan)
    }

    func signOut() async throws {
        guard !authorizationInProgress else { throw CancellationError() }
        authorizationInProgress = true
        defer { authorizationInProgress = false }
        if let refreshTask { _ = try? await refreshTask.value }
        guard var saved = try registration(), let tokens = saved.tokens else { return }
        if let refreshToken = tokens.refreshToken {
            let request = Self.formRequest(to: Self.revocationURL, fields: [
                "token": refreshToken, "token_type_hint": "refresh_token", "client_id": saved.clientID,
            ])
            _ = try? await data(for: request)
        }
        saved.tokens = nil
        try store(saved)
    }

    func models() async throws -> [Model] {
        struct Catalog: Decodable { let models: [Model] }
        var request = URLRequest(url: URL(string: Self.resource + "/models")!)
        request.setValue("Bearer \(try await accessToken())", forHTTPHeaderField: "Authorization")
        let data = try await data(for: request)
        return try JSONDecoder().decode(Catalog.self, from: data).models.filter { $0.visibility == "list" }
    }

    func accessToken() async throws -> String {
        guard !authorizationInProgress, let saved = try registration(), let tokens = saved.tokens,
              tokens.canUsePlan else {
            throw URLError(.userAuthenticationRequired)
        }
        if tokens.expiry.timeIntervalSinceNow > 60 { return tokens.accessToken }
        guard let refreshToken = tokens.refreshToken else {
            if tokens.expiry <= .now {
                var expired = saved
                expired.tokens = nil
                try await save(expired)
                throw URLError(.userAuthenticationRequired)
            }
            return tokens.accessToken
        }
        let refresh: Task<Tokens, any Error>
        let startedRefresh = refreshTask == nil
        if let refreshTask {
            refresh = refreshTask
        } else {
            refresh = Task { try await self.refresh(saved, tokens: tokens, refreshToken: refreshToken) }
            refreshTask = refresh
        }
        defer { if startedRefresh { refreshTask = nil } }
        let renewed = try await refresh.value
        guard !authorizationInProgress, try registration()?.tokens?.sessionID == renewed.sessionID else {
            throw URLError(.userAuthenticationRequired)
        }
        return renewed.accessToken
    }

    private func refresh(_ saved: Registration, tokens: Tokens, refreshToken: String) async throws -> Tokens {
        var saved = saved
        do {
            let response = try await exchange([
                "grant_type": "refresh_token", "client_id": saved.clientID,
                "refresh_token": refreshToken, "resource": Self.resource,
            ])
            let scopes = response.scope.map { Set($0.split(separator: " ").map(String.init)) } ?? tokens.scopes
            let renewed = try Self.tokens(response, idToken: tokens.idToken, sessionID: tokens.sessionID, scopes: scopes)
            saved.tokens = renewed
            saved.planConsentDeclined = !renewed.canUsePlan
            try store(saved)
            guard renewed.canUsePlan else {
                await WalavideoChatGPTModels.shared.updateConnection(saved.connection)
                throw URLError(.userAuthenticationRequired)
            }
            return renewed
        } catch let error as OAuthError where [
            "invalid_grant", "invalid_refresh_token", "token_expired", "refresh_token_expired",
            "refresh_token_invalidated", "refresh_token_reused",
        ].contains(error.code) {
            saved.tokens = nil
            try await save(saved)
            throw URLError(.userAuthenticationRequired)
        }
    }

    private func registration() throws -> Registration? {
        try WalavideoExternalModelKeychain.data(for: Self.account, service: keychainService).map {
            try JSONDecoder().decode(Registration.self, from: $0)
        }
    }

    private func store(_ registration: Registration) throws {
        let data = try JSONEncoder().encode(registration)
        try WalavideoExternalModelKeychain.setData(data, for: Self.account, service: keychainService)
    }

    private func save(_ registration: Registration) async throws {
        try store(registration)
        await WalavideoChatGPTModels.shared.updateConnection(registration.connection)
    }

    private static func tokens(_ response: TokenResponse, idToken: String, sessionID: UUID, scopes: Set<String>) throws -> Tokens {
        guard !response.accessToken.isEmpty, response.expiresIn > 0 else { throw URLError(.cannotParseResponse) }
        let refreshToken = response.refreshToken.flatMap { $0.isEmpty ? nil : $0 }
        return Tokens(idToken: idToken, sessionID: sessionID, accessToken: response.accessToken, refreshToken: refreshToken,
                      expiry: Date().addingTimeInterval(response.expiresIn), scopes: scopes)
    }

    private static func storedHostID() -> String {
        let key = "ai.chatgpt.hostID"
        if let existing = UserDefaults.standard.string(forKey: key) { return existing }
        let value = "urn:uuid:" + UUID().uuidString.lowercased()
        UserDefaults.standard.set(value, forKey: key)
        return value
    }

    private static func formRequest(to url: URL, fields: [String: String]) -> URLRequest {
        var components = URLComponents()
        components.queryItems = fields.map { URLQueryItem(name: $0.key, value: $0.value) }
        let form = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B") ?? ""
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(form.utf8)
        return request
    }

    private func exchange(_ fields: [String: String]) async throws -> TokenResponse {
        let request = Self.formRequest(to: Self.tokenURL, fields: fields)
        let data = try await data(for: request)
        return try JSONDecoder().decode(TokenResponse.self, from: data)
    }

    private func data(for request: URLRequest) async throws -> Data {
        struct ErrorBody: Decodable { let error: String }
        let (data, response) = try await httpSession.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        let status = http.statusCode
        guard (200..<300).contains(status) else {
            if let body = try? JSONDecoder().decode(ErrorBody.self, from: data) {
                throw OAuthError(code: body.error, status: status, requestID: http.value(forHTTPHeaderField: "x-request-id"))
            }
            throw URLError(status == 401 || status == 403 ? .userAuthenticationRequired : .badServerResponse)
        }
        return data
    }

    private static func randomValue() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        return base64URL(Data(bytes))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func decodeBase64URL(_ value: String) -> Data? {
        let base64 = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: base64 + String(repeating: "=", count: (4 - base64.count % 4) % 4))
    }
}

@MainActor
@Observable
final class WalavideoChatGPTModels {
    static let shared = WalavideoChatGPTModels()

    private(set) var connection: WalavideoChatGPTSignIn.Connection?
    private(set) var models: [WalavideoChatGPTSignIn.Model] = []

    func updateConnection(_ value: WalavideoChatGPTSignIn.Connection?) {
        if connection != value {
            connection = value
            models = []
        }
    }

    func reload() async throws {
        let signIn = WalavideoChatGPTSignIn.shared
        let previous = connection
        let current = try await signIn.connection()
        try Task.checkCancellation()
        guard connection == previous else { return }
        updateConnection(current)
        guard current?.planEnabled == true else { return }
        let catalog = try await signIn.models()
        try Task.checkCancellation()
        if connection == current { models = catalog }
    }
}

extension WalavideoChatGPTSignIn {
    struct Identity: Codable, Sendable {
        let subject: String
        let name: String?
        let email: String?

        var accountName: String { email ?? name ?? subject }
    }

    static func verifyIdentity(_ token: String, clientID: String, nonce: String, keys: Data) throws -> Identity {
        struct Header: Decodable { let alg: String; let kid: String }
        struct JWK: Decodable { let kid: String; let kty: String; let n: String; let e: String }
        struct Keys: Decodable { let keys: [JWK] }
        struct Claims: Decodable {
            let iss: String
            let aud: Audience
            let sub: String
            let exp: TimeInterval
            let iat: TimeInterval
            let nonce: String
            let email: String?
            let name: String?
            let azp: String?

            struct Audience: Decodable {
                let values: [String]

                init(from decoder: any Decoder) throws {
                    let container = try decoder.singleValueContainer()
                    if let single = try? container.decode(String.self) {
                        values = [single]
                    } else {
                        values = try container.decode([String].self)
                    }
                }
            }
        }

        let parts = token.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, let headerData = decodeBase64URL(parts[0]),
              let claimsData = decodeBase64URL(parts[1]), let signature = decodeBase64URL(parts[2]) else {
            throw URLError(.userAuthenticationRequired)
        }
        let decoder = JSONDecoder()
        let header = try decoder.decode(Header.self, from: headerData)
        guard header.alg == "RS256" else { throw URLError(.userAuthenticationRequired) }

        let publicKeys = try decoder.decode(Keys.self, from: keys).keys
        guard let jwk = publicKeys.first(where: { $0.kid == header.kid && $0.kty == "RSA" }),
              let modulus = decodeBase64URL(jwk.n), let exponent = decodeBase64URL(jwk.e),
              !modulus.isEmpty, !exponent.isEmpty else {
            throw URLError(.userAuthenticationRequired)
        }
        // Security imports RSA public keys as PKCS #1 DER. JWK stores the two unsigned integers.
        let rsaKey = der(0x30, body: derInteger(modulus) + derInteger(exponent))
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic]
        guard let key = SecKeyCreateWithData(rsaKey as CFData, attributes as CFDictionary, nil),
              SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256,
                                    Data((parts[0] + "." + parts[1]).utf8) as CFData, signature as CFData, nil) else {
            throw URLError(.userAuthenticationRequired)
        }
        let claims = try decoder.decode(Claims.self, from: claimsData)
        let now = Date().timeIntervalSince1970
        guard claims.iss == issuer, claims.aud.values.contains(clientID),
              claims.aud.values.count == 1 || claims.azp == clientID,
              claims.azp == nil || claims.azp == clientID,
              claims.exp > now, claims.iat <= now + 5, claims.nonce == nonce, !claims.sub.isEmpty else {
            throw URLError(.userAuthenticationRequired)
        }
        return Identity(subject: claims.sub, name: claims.name, email: claims.email)
    }

    private static func derInteger(_ bytes: Data) -> Data {
        let unsigned = bytes.drop(while: { $0 == 0 })
        let prefix: [UInt8] = unsigned.first.map { $0 >= 0x80 ? [0] : [] } ?? [0]
        return der(0x02, body: Data(prefix) + unsigned)
    }

    private static func der(_ tag: UInt8, body: Data) -> Data {
        if body.count < 128 { return Data([tag, UInt8(body.count)]) + body }
        let length = withUnsafeBytes(of: UInt(body.count).bigEndian) { Data($0.drop(while: { $0 == 0 })) }
        return Data([tag, 0x80 | UInt8(length.count)]) + length + body
    }
}
