import Foundation

/// タイムラインの 1 行(レイヤー)。オブジェクトとは別実体。
/// 1 レイヤー上に複数オブジェクトを時間軸で並べられる。
public struct Layer: Identifiable, Codable, Sendable, Equatable {
    public var magic: MagicLayer?
    public var voice: VoiceLayer?
    public var magicParentID: UUID? { magic == nil ? voice?.parentID : id }

    public let id: UUID
    /// レイヤー名。既定は「レイヤー1」など。
    public var name: String
    /// レイヤー非表示。
    public var isHidden: Bool
    /// レイヤー不透明度(%)。オブジェクトの `transform.opacityPercent` とは独立。
    public var opacityPercent: Double
    /// レイヤー音量(%)。オブジェクトの音量エフェクト とは独立。
    public var volumePercent: Double
    /// レイヤーミュート。`true` のとき実効音量は 0（`volumePercent` は保持）。
    public var isMuted: Bool
    /// この行上のオブジェクト(複数可)。
    public var objects: [Object]

    public init(id: UUID = UUID(),
                name: String = "",
                isHidden: Bool = false,
                opacityPercent: Double = 100,
                volumePercent: Double = 100,
                isMuted: Bool = false,
                objects: [Object] = [],
                magic: MagicLayer? = nil, voice: VoiceLayer? = nil) {
        self.magic = magic
        self.voice = voice
        self.id = id
        self.name = name
        self.isHidden = isHidden
        self.opacityPercent = opacityPercent
        self.volumePercent = volumePercent
        self.isMuted = isMuted
        self.objects = objects
    }

    /// ミュートを反映した実効音量(%)。
    public var effectiveVolumePercent: Double {
        isMuted ? 0 : volumePercent
    }

    public var supportsObjectBoundaryOutput: Bool { magicParentID == nil }

    /// Drawing objects that can provide this layer's boundary during their active frames.
    public var objectBoundarySources: some Sequence<Object> {
        let candidates = supportsObjectBoundaryOutput && !isHidden ? objects : []
        return candidates.lazy.filter { !$0.isHidden && $0.supportsDrawing }
    }

    public func objectBoundarySource(atFrame frame: Int) -> Object? {
        objectBoundarySources.first { $0.isVisible(atFrame: frame) }
    }

    /// 既定名（例: レイヤー1）。番号は地域の数字で書く。名前は保存せず、表示のたびにその行の番号から作る。
    public static func defaultName(number: Int) -> String {
        WStrings.layerValue(max(1, number).formatted())
    }

    /// 表示する名前：自身の名前、空なら `number` 行目の既定名。
    public func displayName(number: Int) -> String {
        name.isEmpty ? Self.defaultName(number: number) : name
    }

    // MARK: 時間重なり禁止（同一レイヤー）

    /// `[start, start+duration)` が他オブジェクトと重なるか。
    public func hasTimeOverlap(start: Int, duration: Int, excluding excludedID: UUID? = nil) -> Bool {
        let start = TimelineMath.snapFrame(start)
        let duration = max(1, duration)
        for object in objects where object.id != excludedID {
            if TimelineMath.rangesOverlap(
                aStart: start, aDuration: duration,
                bStart: object.startFrame, bDuration: object.durationFrame
            ) {
                return true
            }
        }
        return false
    }

    /// `preferredStart` 付近で、長さ `duration` が収まる最初の開始フレーム。
    /// 同一レイヤー上で時間重なりは許さない。
    public func firstFreeStart(duration: Int, preferredStart: Int, excluding excludedID: UUID? = nil) -> Int {
        let duration = max(1, duration)
        let preferred = TimelineMath.snapFrame(preferredStart)
        if !hasTimeOverlap(start: preferred, duration: duration, excluding: excludedID) {
            return preferred
        }

        let others = objects
            .filter { $0.id != excludedID }
            .sorted { $0.startFrame < $1.startFrame }

        if preferred == 0 || preferred < (others.first?.startFrame ?? Int.max) {
            if !hasTimeOverlap(start: 0, duration: duration, excluding: excludedID) {
                return 0
            }
        }

        for object in others where object.endFrame >= preferred {
            let candidate = object.endFrame
            if !hasTimeOverlap(start: candidate, duration: duration, excluding: excludedID) {
                return candidate
            }
        }

        if let last = others.last {
            let candidate = last.endFrame
            if !hasTimeOverlap(start: candidate, duration: duration, excluding: excludedID) {
                return candidate
            }
        }

        return preferred
    }

    /// ドラッグ中の開始位置。重ならなければ `preferred`。
    /// 重なる場合は直前／直後のうち近い方へ最小移動（`firstFreeStart` の前方ジャンプによる荒ぶりを避ける）。
    public func dragResolvedStart(preferredStart: Int, duration: Int, excluding excludedID: UUID? = nil) -> Int {
        let duration = max(1, duration)
        let preferred = TimelineMath.snapFrame(preferredStart)
        if !hasTimeOverlap(start: preferred, duration: duration, excluding: excludedID) {
            return preferred
        }

        let others = objects
            .filter { $0.id != excludedID }
            .sorted { $0.startFrame < $1.startFrame }

        var best = preferred
        var bestDistance = Int.max

        func consider(_ candidate: Int) {
            let start = TimelineMath.snapFrame(candidate)
            guard start >= 0,
                  !hasTimeOverlap(start: start, duration: duration, excluding: excludedID)
            else { return }
            let distance = abs(start - preferred)
            if distance < bestDistance {
                bestDistance = distance
                best = start
            }
        }

        for other in others {
            consider(other.endFrame)
            consider(other.startFrame - duration)
        }
        consider(0)

        return best
    }

    /// 終端を伸ばすときの上限（次オブジェクトの開始。無ければ nil）。
    public func maxEndFrame(for objectID: UUID, startFrame: Int) -> Int? {
        objects
            .filter { $0.id != objectID && $0.startFrame >= startFrame }
            .map(\.startFrame)
            .min()
    }

    /// 始端を動かすときの下限（直前オブジェクトの終了。無ければ 0）。
    public func minStartFrame(for objectID: UUID, endFrame: Int) -> Int {
        objects
            .filter { $0.id != objectID && $0.endFrame <= endFrame && $0.startFrame < endFrame }
            .map(\.endFrame)
            .max() ?? 0
    }
}
