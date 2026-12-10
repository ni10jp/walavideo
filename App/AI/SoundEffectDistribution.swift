import CryptoKit
import Foundation

/// The exact license copies and archive digests shipped with this app release.
struct SoundEffectDistribution: Decodable, Sendable {
    struct Document: Decodable, Identifiable, Sendable {
        let name: String
        let title: String
        let text: String
        var id: String { name }
    }

    struct Archive: Decodable, Sendable {
        let name: String
        let key: String
        let bytes: UInt64
        let sha256: String

        /// Verify before AppleArchive sees any bytes, without loading a model into memory.
        func verify(_ url: URL) throws {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard (attributes[.size] as? NSNumber)?.uint64Value == bytes else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            var hash = SHA256()
            while let data = try file.read(upToCount: 1_048_576), !data.isEmpty {
                try Task.checkCancellation()
                hash.update(data: data)
            }
            guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == sha256 else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
    }

    let termsRevision: String
    let documents: [Document]
    let archives: [Archive]
    let downloadHosts: [String]

    static let consentKey = "sfx.acceptedTermsRevision"

    static func load(bundle: Bundle = .main) throws -> Self {
        guard let url = bundle.url(forResource: "walavideo-sfx-distribution", withExtension: "json") else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }

    func archive(named name: String) throws -> Archive {
        guard let archive = archives.first(where: { $0.name == name }) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        return archive
    }
}

/// No account, cookies, or long-lived download credential is sent by the app.
struct SoundEffectDownloadClient: Sendable {
    let endpoint: URL
    let distribution: SoundEffectDistribution

    init(endpoint: URL, distribution: SoundEffectDistribution) throws {
        guard endpoint.scheme == "https", endpoint.host != nil,
              endpoint.user == nil, endpoint.password == nil,
              endpoint.query == nil, endpoint.fragment == nil else { throw URLError(.badURL) }
        self.endpoint = endpoint
        self.distribution = distribution
    }

    func request(for archive: SoundEffectDistribution.Archive, consentedRevision: String?) throws -> URLRequest {
        guard consentedRevision == distribution.termsRevision else {
            throw URLError(.userAuthenticationRequired)
        }
        struct Consent: Encodable {
            let archive: String
            let accepted: Bool
            let termsRevision: String
        }
        var request = URLRequest(url: endpoint.appending(path: "downloads"), cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(Consent(archive: archive.name, accepted: true, termsRevision: distribution.termsRevision))
        request.httpShouldHandleCookies = false
        return request
    }

    func downloadURL(for archive: SoundEffectDistribution.Archive, consentedRevision: String?, session: URLSession) async throws -> URL {
        let request = try request(for: archive, consentedRevision: consentedRevision)
        let (data, response) = try await session.data(for: request, delegate: SoundEffectDownloadRedirectPolicy())
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        struct Grant: Decodable { let url: URL }
        let url = try JSONDecoder().decode(Grant.self, from: data).url
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        guard url.scheme == "https", let host = url.host, distribution.downloadHosts.contains(host), url.port == nil,
              url.user == nil, url.password == nil, url.fragment == nil,
              let objects = components?.queryItems,
              let expires = objects.first(where: { $0.name == "Expires" })?.value,
              let deadline = TimeInterval(expires), deadline > Date.now.timeIntervalSince1970,
              objects.contains(where: { $0.name == "Signature" && !($0.value ?? "").isEmpty }),
              objects.contains(where: { $0.name == "Policy" && !($0.value ?? "").isEmpty }),
              objects.contains(where: { $0.name == "Key-Pair-Id" && !($0.value ?? "").isEmpty }) else {
            throw URLError(.badServerResponse)
        }
        return url
    }
}

/// Neither the consent request nor a signed archive URL may redirect to another location.
final class SoundEffectDownloadRedirectPolicy: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
