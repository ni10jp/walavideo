import Foundation

/// The video's material appearance is saved in the project, independently of the editor's theme.
public enum FluentMaterialAppearance: String, Codable, Sendable, CaseIterable {
    case light, dark
}

public struct FluentMaterialSettings: Codable, Sendable, Equatable, Hashable {
    public var emphasizesTint = false
    public var appearance: FluentMaterialAppearance = .light
    /// `none` reads the composition behind this drawing at the time it is placed.
    public var source: EffectImageSource = .none

    public init() {}
}

public extension VideoEffectSettings {
    var fluentMaterialSource: EffectImageSource? {
        guard let content = colorContent, content.kind == .material, content.material.preset.isFluent else { return nil }
        return content.material.fluent.source
    }
}

public extension WalavideoAPI.Field where Value == ColorContent {
    var fluentMaterial: WalavideoAPI.Field<FluentMaterialSettings> {
        field(get: { $0.kind == .material && $0.material.preset.isFluent ? $0.material.fluent : nil },
              set: { $0.material.fluent = $1 })
    }
}
