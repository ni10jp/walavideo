import Foundation

/// タイムラインのフレーム計算(スナップ・クランプ・重なり判定)。UI ドラッグとモデル更新の共通ロジック。
public enum TimelineMath {
    /// 連続値を最寄りのフレーム番号(整数)へ。
    public static func snapFrame(_ value: Double) -> Int {
        max(0, Int(value.rounded()))
    }

    public static func snapFrame(_ value: Int) -> Int {
        max(0, value)
    }

    /// The frame whose start is at or before `time`, including a time constructed as frame / frameRate.
    public static func frame(containingTime time: Double, frameRate: Double) -> Int {
        let nearest = Int((time * frameRate).rounded())
        return time < Double(nearest) / frameRate ? nearest - 1 : nearest
    }

    /// 再生ヘッド等を [0, maxFrame] に収める。
    public static func clampFrame(_ frame: Int, max maxFrame: Int) -> Int {
        min(max(0, frame), max(0, maxFrame))
    }

    /// 開始位置と長さを正規化する。
    public static func clampStart(_ start: Int, duration: Int) -> (start: Int, duration: Int) {
        (max(0, start), max(1, duration))
    }

    /// 半開区間 `[aStart, aStart+aDuration)` と `[bStart, bStart+bDuration)` が重なるか。
    public static func rangesOverlap(aStart: Int, aDuration: Int, bStart: Int, bDuration: Int) -> Bool {
        let a0 = aStart
        let a1 = aStart + max(1, aDuration)
        let b0 = bStart
        let b1 = bStart + max(1, bDuration)
        return a0 < b1 && a1 > b0
    }
}
