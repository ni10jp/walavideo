import Foundation

/// 合成モード。App 層で SwiftUI `BlendMode` / `CGBlendMode` に写像する。
/// 現行の選択肢と表示名はデザイン責任者の承認済み。
public enum BlendMode: String, Codable, Sendable, CaseIterable, Hashable {
    case normal
    case multiply
    case screen
    case overlay
    case darken
    case lighten
    case colorDodge
    case colorBurn
    case softLight
    case hardLight
    case difference
    case exclusion
    case hue
    case saturation
    case color
    case luminosity
    case plusLighter

    public var displayName: String {
        switch self {
        case .normal: return WStrings.normal
        case .multiply: return WStrings.multiply
        case .screen: return WStrings.screen
        case .overlay: return WStrings.overlay
        case .darken: return WStrings.darken
        case .lighten: return WStrings.lighten
        case .colorDodge: return WStrings.colourDodge
        case .colorBurn: return WStrings.colourBurn
        case .softLight: return WStrings.softLight
        case .hardLight: return WStrings.hardLight
        case .difference: return WStrings.difference
        case .exclusion: return WStrings.exclusion
        case .hue: return WStrings.hue
        case .saturation: return WStrings.saturation
        case .color: return WStrings.colour2
        case .luminosity: return WStrings.luminosity
        case .plusLighter: return WStrings.add
        }
    }
}
