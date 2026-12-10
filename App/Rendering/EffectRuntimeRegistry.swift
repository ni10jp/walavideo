import WalavideoCore

enum VideoEffectRuntimeRegistry {
    static var all: [VideoEffectRuntimeDefinition] { EffectFrameEvaluator.runtimeDefinitions }

    private static let definitionsByTypeID = Dictionary(
        uniqueKeysWithValues: all.map { ($0.typeID, $0) }
    )

    static func definition(for typeID: EffectTypeID) -> VideoEffectRuntimeDefinition? {
        definitionsByTypeID[typeID]
    }
}
