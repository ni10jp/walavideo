import CoreGraphics
import Foundation
import WalavideoCore

/// タイムラインのレイアウト定数と座標変換。
enum TimelineLayout {
    /// 既定の横方向拡大率(px/frame)。実行時ズームは `EditorModel.timelinePxPerFrame`。
    /// 1× の目安: MacBook Air 13" 相当（トラック幅 ≈ 900pt・60fps）で約 30 秒が見える。
    /// `900 / (30 * 60) = 0.5`。
    static let defaultPxPerFrame: CGFloat = 0.5
    /// 最小ズーム（1× の約 0.1 倍）。`defaultPxPerFrame * 0.1`。
    static let minPxPerFrame: CGFloat = 0.05
    /// 1 フレームを画面幅近くまで拡大できるようにする（フレーム単位の微調整用）。
    static let maxPxPerFrame: CGFloat = 512

    static let rowHeight: CGFloat = 28
    static let rulerHeight: CGFloat = 26
    /// フローティングズーム Glass の端からの余白。
    static let zoomOverlayPadding: CGFloat = 10
    /// 左列(レイヤー名)の固定幅。可変にすると列間に巨大な隙間が空くため固定。
    static let headerWidth: CGFloat = 128
    static let visibilityControlWidth: CGFloat = 16
    /// 右端オブジェクトからの横余白（秒）。動画長 = 右端オブジェクト終端。
    static let trailingPaddingSeconds: Double = 30
    /// 最下位オブジェクト行からの縦余白（空レイヤー数）。
    static let trailingEmptySlots: Int = 10
    /// 目盛の目標間隔(px)。ズームに合わせてフレーム間隔を選ぶ。
    static let tickTargetSpacing: CGFloat = 56

    static func clampPxPerFrame(_ value: CGFloat) -> CGFloat {
        min(maxPxPerFrame, max(minPxPerFrame, value))
    }

    /// 論理フレーム数（動画長 + 30 秒）。スクロール上限の根拠。
    static func logicalFrames(durationFrame: Int, paddingFrames: Int) -> Int {
        max(0, durationFrame) + max(0, paddingFrames)
    }

    /// ビューポートを覆うのに必要なフレーム数（`ceil`。端数で右端が見切れないようにする）。
    static func coveringFrameCount(viewportWidth: CGFloat, pxPerFrame: CGFloat) -> Int {
        max(1, Int(ceil(max(0, viewportWidth) / max(pxPerFrame, 0.001))))
    }

    /// 描画・document に使う総フレーム数。
    /// - 論理端: duration+30s
    /// - 見切れ防止: ビューポートを覆うフレーム数（`ceil`）
    static func totalFrames(
        durationFrame: Int,
        paddingFrames: Int,
        viewportWidth: CGFloat,
        pxPerFrame: CGFloat
    ) -> Int {
        max(
            logicalFrames(durationFrame: durationFrame, paddingFrames: paddingFrames),
            coveringFrameCount(viewportWidth: viewportWidth, pxPerFrame: pxPerFrame)
        )
    }

    /// 描画・document 幅。フレーム数×px を基本とし、ビューポート未満なら底上げ。
    static func documentWidth(totalFrames: Int, pxPerFrame: CGFloat, viewportWidth: CGFloat) -> CGFloat {
        let content = CGFloat(max(totalFrames, 1)) * max(pxPerFrame, 0.001)
        return max(content, max(viewportWidth, 1))
    }

    /// スクロール論理端のレイヤー行数（使用行 + 10）。
    static func logicalLayerCount(usedLayerCount: Int) -> Int {
        max(1, max(0, usedLayerCount) + trailingEmptySlots)
    }

    /// ビューポートを覆うのに必要な行数（`ceil`。端数で最下行が見切れないようにする）。
    static func coveringRowCount(viewportHeight: CGFloat) -> Int {
        max(1, Int(ceil(max(0, viewportHeight) / rowHeight)))
    }

    /// 表示・確保するレイヤー行数。
    /// - 論理端: used+10
    /// - 見切れ防止: ビューポートを覆う行数（`ceil`）
    static func layerCount(usedLayerCount: Int, viewportHeight: CGFloat) -> Int {
        max(logicalLayerCount(usedLayerCount: usedLayerCount), coveringRowCount(viewportHeight: viewportHeight))
    }

    /// 描画・document 高。
    /// 行数×行高を基本とし、ビューポート未満なら底上げ（見切れ防止）。
    static func documentHeight(layerCount: Int, viewportHeight: CGFloat) -> CGFloat {
        let content = CGFloat(max(layerCount, 1)) * rowHeight
        return max(content, max(viewportHeight, 1))
    }

    static func x(forFrame frame: Int, pxPerFrame: CGFloat) -> CGFloat {
        CGFloat(frame) * pxPerFrame
    }

    /// 再生ヘッドの描画 X（コンテンツ座標）。フレーム境界に合わせ整数ピクセルへ丸める。
    static func playheadX(forFrame frame: Int, pxPerFrame: CGFloat) -> CGFloat {
        (CGFloat(max(0, frame)) * max(pxPerFrame, 0.001)).rounded()
    }

    static func frame(atX x: CGFloat, pxPerFrame: CGFloat) -> Int {
        TimelineMath.snapFrame(Double(x / max(pxPerFrame, 0.001)))
    }

    /// ズーム後も基準フレームを同じ画面位置に保つスクロール原点。
    static func zoomedOriginX(
        originX: CGFloat,
        cursorX: CGFloat,
        oldPxPerFrame: CGFloat,
        newPxPerFrame: CGFloat
    ) -> CGFloat {
        let oldScale = max(oldPxPerFrame, 0.001)
        let newScale = max(newPxPerFrame, 0.001)
        let frame = (originX + cursorX) / oldScale
        return frame * newScale - cursorX
    }

    /// 目盛間隔(フレーム)。ズーム(`pxPerFrame`)に応じて見やすい刻みを選ぶ。
    static func tickInterval(pxPerFrame: CGFloat) -> Int {
        let nice = [1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 1800, 3600]
        let raw = max(1, Int((tickTargetSpacing / max(pxPerFrame, 0.001)).rounded()))
        return nice.first(where: { $0 >= raw }) ?? nice[nice.count - 1]
    }
}

/// タイムライン表示行。
struct TimelineDisplayRow: Identifiable, Equatable {
    let number: Int
    let layer: Layer

    var id: UUID { layer.id }

    init(_ row: TimelineRow) {
        number = row.number
        layer = row.layer
    }
}
