import WalavideoCore
import Foundation

/// デザイン責任者が承認した、意味を変えてはならないユーザー向け文言。
enum ApprovedUIStrings {
    static let split = WStrings.split
    static let splitAndDelete = WStrings.splitAndDelete
    static let layerNumber = WStrings.layerNumber
    static let chooseFile = WStrings.chooseFile
}

/// デザイン責任者が承認した解像度プリセット。任意入力はこれとは別に常に許可する。
enum ApprovedSpaceResolutionPreset: String, CaseIterable, Identifiable {
    case landscape4K
    case landscapeFHD

    var id: String { rawValue }

    var width: Int {
        switch self {
        case .landscape4K: 3840
        case .landscapeFHD: 1920
        }
    }

    var height: Int {
        switch self {
        case .landscape4K: 2160
        case .landscapeFHD: 1080
        }
    }

    var title: String { "\(width) × \(height)" }

    static func matching(width: Int, height: Int) -> Self? {
        allCases.first { $0.width == width && $0.height == height }
    }
}
