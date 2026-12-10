import FoundationModels
import WalavideoCore

/// The one entry for a required value that nobody supplied (2026-11-18, the design lead).
/// When Walavi Insight can be used it chooses the value, and a failure is an error. Otherwise
/// Cockpit Mode chooses any value. Nothing here is a default stored in the model or the API.
@MainActor
enum WalavideoRequiredValues {
    @Generable
    struct ColorChoice {
        @Guide(description: "OKLCH lightness.", .range(0.35...0.85)) var lightness: Double
        @Guide(description: "OKLCH chroma.", .range(0.04...0.2)) var chroma: Double
        @Guide(description: "OKLCH hue in degrees.", .range(0...359)) var hue: Double
    }

    /// Whether Walavi Insight can choose the value now.
    static func insightIsUsable(_ choice: WalavideoAIModel) -> Bool {
        WalavideoLanguageModels.isAvailable && WalavideoLanguageModels.isAvailable(choice)
    }

    static func color(forVoiceLayerNamed name: String, usedColors: [OKLCHColor], in model: EditorModel) async throws -> OKLCHColor {
        let choice = model.insight.languageModel
        guard insightIsUsable(choice) else {
            return cockpitModeColor()
        }
        let used = usedColors.map { "L \($0.lightness) C \($0.chroma) H \($0.hue)" }.joined(separator: "; ")
        let output = try await WalavideoLanguageModels.respond(
            model: choice,
            instructions: "Choose one color for a new voice layer so that its objects are easy to tell apart from the other layers.",
            prompt: "Voice layer name: \(name). Colors already used: \(used.isEmpty ? "none" : used).",
            requiresSendingConfirmation: true, output: ColorChoice.self,
            confirmSending: model.confirmExternalSending)
        return OKLCHColor(lightness: output.lightness, chroma: output.chroma, hue: output.hue)
    }

    /// Cockpit Mode's own choice: any hue, at the timeline's lightness.
    static func cockpitModeColor() -> OKLCHColor {
        OKLCHColor(lightness: OKLCHColor.timelineDisplayLightness, chroma: 0.12, hue: .random(in: 0..<360))
    }
}
