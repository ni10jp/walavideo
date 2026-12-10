import Foundation

/// メディア種別。
public enum MediaKind: String, Codable, Sendable {
    case video
    case audio
    case image
    case vectorImage
}

/// メディア参照。App サンドボックス下で再アクセスするため security-scoped bookmark を保持する。
/// bookmark の生成/解決は App 層で行う([docs/features/drag-and-drop.md])。
public struct MediaRef: Codable, Sendable, Equatable, Hashable {
    /// セッション内でライブ URL を引くためのトークン(App 層のキャッシュキー)。
    public var token: UUID
    public var bookmark: Data?
    public var displayName: String
    public var kind: MediaKind

    public init(token: UUID = UUID(), bookmark: Data? = nil, displayName: String = "", kind: MediaKind) {
        self.token = token
        self.bookmark = bookmark
        self.displayName = displayName
        self.kind = kind
    }
}

/// 動画／音声メディアの再生パラメータ。
public struct MediaParams: Codable, Sendable, Equatable {
    /// 分割・トリミング後に素材のどこから再生を始めるか（秒）。
    public var sourceOffsetSeconds: Double
    /// 動画／音声素材の末尾を越えたときの扱い。
    public var tailMode: MediaTailMode
    /// Mutes playback without changing audio effects.
    public var isMuted: Bool
    /// The subtitle as written: one line for the whole source, or timed lines in a subtitle
    /// format such as SRT. Its times are the source's, so speed and splitting keep it with the voice.
    public var subtitle: String

    public init(sourceOffsetSeconds: Double = 0,
                tailMode: MediaTailMode = .holdLastFrame,
                isMuted: Bool = false,
                subtitle: String = "") {
        self.sourceOffsetSeconds = max(0, sourceOffsetSeconds)
        self.tailMode = tailMode
        self.isMuted = isMuted
        self.subtitle = subtitle
    }

}

public enum MediaTailMode: String, Codable, Sendable, CaseIterable {
    case loop
    case holdLastFrame

    public var displayName: String {
        switch self {
        case .loop: WStrings.loop
        case .holdLastFrame: WStrings.lastFrame
        }
    }
}
