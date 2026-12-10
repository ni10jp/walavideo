import CoreGraphics
import Foundation

/// 権利表記と AI 出力の透かしが、スペースの上に置かれる 9 分割の位置。
public enum WatermarkPlacement: String, Codable, Sendable, CaseIterable, Hashable {
    case topLeft
    case topCenter
    case topRight
    case middleLeft
    case middleCenter
    case middleRight
    case bottomLeft
    case bottomCenter
    case bottomRight

    public var displayName: String {
        switch self {
        case .topLeft: WStrings.topLeft2
        case .topCenter: WStrings.topCentre
        case .topRight: WStrings.topRight2
        case .middleLeft: WStrings.middleLeft
        case .middleCenter: WStrings.middleCentre
        case .middleRight: WStrings.middleRight
        case .bottomLeft: WStrings.bottomLeft2
        case .bottomCenter: WStrings.bottomCentre
        case .bottomRight: WStrings.bottomRight2
        }
    }

    /// スペース内で `size` の矩形を置く左上の座標（左上原点・下向きが正）。
    /// 端に寄せるときの余白は短辺の 2.5%。
    public func origin(of size: CGSize, in space: CGSize) -> CGPoint {
        let inset = min(space.width, space.height) * 0.025
        let x: CGFloat
        let y: CGFloat
        switch self {
        case .topLeft, .middleLeft, .bottomLeft: x = inset
        case .topCenter, .middleCenter, .bottomCenter: x = (space.width - size.width) / 2
        case .topRight, .middleRight, .bottomRight: x = space.width - inset - size.width
        }
        switch self {
        case .topLeft, .topCenter, .topRight: y = inset
        case .middleLeft, .middleCenter, .middleRight: y = (space.height - size.height) / 2
        case .bottomLeft, .bottomCenter, .bottomRight: y = space.height - inset - size.height
        }
        return CGPoint(x: x, y: y)
    }
}
