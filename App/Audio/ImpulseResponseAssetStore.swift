import Foundation
import WalavideoCore

/// Persistent generated responses, separate from disposable FFT/render caches.
struct ImpulseResponseAsset: Codable, Identifiable, Sendable, Equatable {
    let id: UUID
    let name: String
    let createdAt: Date
    let routing: ImpulseResponseRouting
    let recipe: ImpulseResponseRecipe?
    var generation: AssertionEvidence? = nil

    var displayName: String {
        BuiltinImpulseResponse.allCases.first(where: { $0.id == id })?.displayName ?? name
    }
}

struct ImpulseResponseAssetStore: Sendable {
    let directory: URL
    let bundledDirectory: URL?

    init(directory: URL = URL.applicationSupportDirectory.appending(path: "walavideo/impulse-responses", directoryHint: .isDirectory),
         bundledDirectory: URL? = Bundle.main.url(forResource: "ImpulseResponses", withExtension: nil)) {
        self.directory = directory
        self.bundledDirectory = bundledDirectory
    }

    func assets() throws -> [ImpulseResponseAsset] {
        let manager = FileManager.default
        var result: [ImpulseResponseAsset] = []
        if manager.fileExists(atPath: directory.path) {
            result = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
                                                     options: [.skipsHiddenFiles]).map {
                try read($0.appending(path: "Asset.json"))
            }.sorted { $0.createdAt > $1.createdAt }
        }
        if let bundledDirectory {
            result += try BuiltinImpulseResponse.allCases.map {
                try read(bundledDirectory.appending(path: $0.id.uuidString).appending(path: "Asset.json"))
            }
        }
        return result
    }

    func responseURL(for asset: ImpulseResponseAsset) -> URL {
        let root: URL
        if let bundledDirectory, BuiltinImpulseResponse.allCases.contains(where: { $0.id == asset.id }) {
            root = bundledDirectory
        } else { root = directory }
        return root.appending(path: asset.id.uuidString, directoryHint: .isDirectory).appending(path: "response.caf")
    }

    private func read(_ url: URL) throws -> ImpulseResponseAsset {
        try JSONDecoder().decode(ImpulseResponseAsset.self, from: Data(contentsOf: url))
    }

    /// The entire record is published by one same-volume rename, after PCM and metadata succeed.
    func save(_ response: ImpulseResponseSamples, name: String,
              recipe: ImpulseResponseRecipe? = nil, generation: AssertionEvidence? = nil) throws -> ImpulseResponseAsset {
        try Task.checkCancellation()
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let staging = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                      appropriateFor: directory, create: true)
        defer { try? manager.removeItem(at: staging) }
        let asset = ImpulseResponseAsset(id: UUID(), name: name, createdAt: .now,
                                        routing: response.routing, recipe: recipe, generation: generation)
        try ImpulseResponseFile.write(response, to: staging.appending(path: "response.caf"))
        try JSONEncoder().encode(asset).write(to: staging.appending(path: "Asset.json"), options: .atomic)
        try Task.checkCancellation()
        try manager.moveItem(at: staging, to: directory.appending(path: asset.id.uuidString, directoryHint: .isDirectory))
        return asset
    }
}
