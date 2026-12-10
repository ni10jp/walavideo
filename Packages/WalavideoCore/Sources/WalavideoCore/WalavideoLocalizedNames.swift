import Foundation

public extension WStrings {
    static var vectorFieldWarpJapanese: String {
        String(localized: LocalizedStringResource("ui.vectorFieldWarp", locale: Locale(identifier: "ja"),
                                                   bundle: .atURL(Bundle.module.bundleURL)))
    }
}
