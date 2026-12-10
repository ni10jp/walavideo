import Foundation

extension Timeline {
    /// どのレイヤーにもオブジェクトが無く、後ろにオブジェクトが続く区間。
    public var gaps: [Range<Int>] {
        var gaps: [Range<Int>] = []
        var coveredEnd = 0
        for object in topLevelObjects.sorted(by: { $0.startFrame < $1.startFrame }) {
            if object.startFrame > coveredEnd {
                gaps.append(coveredEnd..<object.startFrame)
            }
            coveredEnd = max(coveredEnd, object.endFrame)
        }
        return gaps
    }

    /// `gaps` の区間を削除し、後ろの全オブジェクトを区間の長さだけ前へ詰める。
    public mutating func removeGap(_ gap: Range<Int>) {
        var startsByParent: [UUID: [UUID: Int]] = [:]
        for layerIndex in layers.indices {
            let parent = layers[layerIndex].magicParentID
            for objectIndex in layers[layerIndex].objects.indices
            where layers[layerIndex].objects[objectIndex].startFrame >= gap.upperBound {
                let object = layers[layerIndex].objects[objectIndex]
                let start = object.startFrame - gap.count
                if let parent {
                    startsByParent[parent, default: [:]][object.id] = start
                } else {
                    layers[layerIndex].objects[objectIndex].startFrame = start
                }
            }
        }
        for (parent, startFrames) in startsByParent {
            layoutMagicLayer(parent, startFrames: startFrames)
        }
    }
}
