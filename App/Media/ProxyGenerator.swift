import AVFoundation
import Foundation

/// ユーザー操作でだけ生成するプレビュー用プロキシ。
/// 書き出し側にはこの URL を渡さない。
actor ProxyGenerator {
    static let shared = ProxyGenerator()

    func generate(sourceURL: URL, token: UUID) async throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("walavideo-proxies-hevc", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory
            .appendingPathComponent(token.uuidString)
            .appendingPathExtension("mp4")
        if FileManager.default.fileExists(atPath: destination.path) { return destination }

        let asset = AVURLAsset(url: sourceURL)
        guard let session = AVAssetExportSession(
            asset: asset,
            presetName: AVAssetExportPresetHEVC1920x1080
        ) else {
            throw CocoaError(.featureUnsupported)
        }
        session.shouldOptimizeForNetworkUse = true
        try await session.export(to: destination, as: .mp4)
        return destination
    }
}
