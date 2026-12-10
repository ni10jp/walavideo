import CoreGraphics
import Foundation

public extension Object {
    /// Preserve an explicitly placed path while its source bounds change during point editing.
    mutating func keepLineInPlace(from oldBox: CGRect, projectSize: CGSize) {
        guard kind == .shape, let shape, shape.kind == .path,
              projectSize.width > 0, projectSize.height > 0,
              let index = effects.lastIndex(where: {
                  if case let .video(effect) = $0 { return effect.settings.declaration.keepingOriginInPlace != nil }
                  return false
              }), case var .video(effect) = effects[index] else { return }
        let box = shape.geometryBox
        guard !box.isNull,
              let settings = effect.settings.declaration.keepingOriginInPlace?(oldBox, box, projectSize) else { return }
        effect.settings = settings
        effects[index] = .video(effect)
    }
}
