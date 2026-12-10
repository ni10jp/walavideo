import UniformTypeIdentifiers
import Foundation
import WalavideoCore
import WalavideoUI

struct TachieAsset: Sendable {
    let document: PSDDocument
    let compositor: PSDCompositor
    init(url: URL) throws {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let source = try PSDDocument(data: data)
        document = TachiePlayback.addingAnimationChoices(to: source, name: WStrings.tachieAutomatic)
        compositor = try FileReadProgress.reporting { try PSDCompositor(data: data) }
    }
}

actor TachieAssets {
    static let shared = TachieAssets()
    private var assets: [URL: TachieAsset] = [:]

    func asset(at url: URL) throws -> TachieAsset {
        if let value = assets[url] { return value }
        let value = try TachieAsset(url: url)
        assets[url] = value
        return value
    }
}

extension UTType {
    /// PSD and PSB, the files a tachie object reads.
    static let tachieDocuments = [UTType(importedAs: "com.adobe.photoshop-image"), UTType(importedAs: "dev.walavideo.psb")]
}
