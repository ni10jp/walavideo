import Foundation

/// Only editable source data belongs to the object. Output controls belong to the app.
public struct SoundEffectSpec: Codable, Sendable, Equatable {
    public var prompt: String

    public init(prompt: String = "") {
        self.prompt = prompt
    }
}
