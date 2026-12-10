import AppKit
import CoreGraphics
import CoreText
import Foundation
import WalavideoCore

/// 書き出しフレームへだけ合成する、AI 出力の強制透かし。
///
/// 素材・タイムライン・プレビューを変更せず、最終フレームを描き終えた後に重ねる。
/// そのため各フレームで実際に寄与しているオブジェクトだけを判定できる。
enum AIWatermarkRenderer {
    private static let opacity: CGFloat = 0.6

    static func draw(
        placement: WatermarkPlacement,
        projectSize: CGSize,
        in context: CGContext
    ) {
        guard projectSize.width > 0, projectSize.height > 0 else { return }

        let shortEdge = min(projectSize.width, projectSize.height)
        let fontSize = min(max(shortEdge * 0.1, 48), 320)
        let font = NSFont.systemFont(ofSize: fontSize, weight: .bold)
        let text = NSAttributedString(
            string: "AI",
            attributes: [
                .font: font,
                .foregroundColor: NSColor.white.withAlphaComponent(opacity),
            ]
        )
        let line = CTLineCreateWithAttributedString(text)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil))
        let origin = placement.origin(of: CGSize(width: width, height: ascent + descent), in: projectSize)

        context.saveGState()
        // 呼び出し元は UI と同じ左上原点。Core Text だけを通常の左下原点へ戻す。
        context.translateBy(x: 0, y: projectSize.height)
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = .identity
        context.textPosition = CGPoint(x: origin.x, y: projectSize.height - origin.y - ascent)
        CTLineDraw(line, context)
        context.restoreGState()
    }
}
