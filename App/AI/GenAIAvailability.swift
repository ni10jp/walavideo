import WalavideoCore
import FoundationModels
import Foundation

/// 保存済みの利用者設定とは分けて扱う、端末上の GenAI 利用可否。
/// 利用不可でも設定値を書き換えないため、モデル準備後には利用者の選択がそのまま戻る。
enum GenAIAvailability {
    static var isAvailable: Bool { SystemLanguageModel.default.availability == .available }

    static var isEnabled: Bool {
        (UserDefaults.standard.object(forKey: WalavideoPreferenceKey.usesGenAI) as? Bool ?? WalavideoPreferenceKey.usesGenAIDefault) && isAvailable
    }

    static func showsCockpitMode(preference: Bool, usesGenAI: Bool) -> Bool {
        preference || !(usesGenAI && isAvailable)
    }
}

extension Notification.Name {
    static let walavideoGenAISettingChanged = Notification.Name("walavideo.genAISettingChanged")
}

/// App-wide reading switches narrow an object's single refusal. No file-format settings remain.
struct GenAIReadingPolicy: Sendable, Equatable {
    let enabled: Bool
    let kinds: Set<AIReadingKind>
    let objectKinds: Set<ObjectKind>

    static let sourceKinds: [ObjectKind] = [.video, .image, .vectorImage, .audio, .character, .soundEffect]
    static func key(_ kind: AIReadingKind) -> String { "genai.reading.\(kind.rawValue)" }
    static func key(_ kind: ObjectKind) -> String { "genai.reading.object.\(kind.rawValue)" }

    static func current(_ defaults: UserDefaults = .standard) -> Self {
        func isOn(_ key: String) -> Bool { defaults.object(forKey: key) as? Bool ?? true }
        return Self(enabled: GenAIAvailability.isEnabled,
                    kinds: Set(AIReadingKind.allCases.filter { isOn(key($0)) }),
                    objectKinds: Set(sourceKinds.filter { isOn(key($0)) }))
    }

    func reads(_ kind: AIReadingKind) -> Bool { enabled && kinds.contains(kind) }

    func allows(_ kind: AIReadingKind, source: ObjectKind) -> Bool {
        reads(kind) && (!Self.sourceKinds.contains(source) || objectKinds.contains(source))
    }

    func allows(_ kind: AIReadingKind, object: Object, in project: Project) -> Bool {
        allows(kind, source: object.tachie == nil ? object.kind : .character) && project.allowsAIReading(objectID: object.id)
    }
}

/// `AI出力物を書き出しから除外`: possible AI outputs are left out of that part of an export.
/// Each is its own switch, off by default. The preview always includes them.
enum GenAIExportExclusion: String, CaseIterable, Sendable {
    case video, audio

    var preferenceKey: String { "genai.exportExclusion.\(rawValue)" }
}
