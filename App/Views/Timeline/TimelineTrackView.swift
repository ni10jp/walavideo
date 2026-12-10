import SwiftUI
import WalavideoCore

/// 1 レイヤー行分のトラック背景 + 当該レイヤー上の全クリップ。
struct TimelineTrackRowView: View {
    let display: TimelineDisplayRow
    @Bindable var model: EditorModel
    let contentWidth: CGFloat
    let pxPerFrame: CGFloat
    @Binding var draggingObjectID: UUID?

    var body: some View {
        ZStack(alignment: .leading) {
            TimelineRowChrome.stripe(display.number)
                .contentShape(Rectangle())
                // simultaneous: スクロール／パンを奪わない。
                .simultaneousGesture(
                    TapGesture().onEnded { model.clearSelection() }
                )

            TimelineGapShading(model: model, contentWidth: contentWidth, pxPerFrame: pxPerFrame)

            ForEach(display.layer.objects) { object in
                TimelineClipView(
                    object: object,
                    model: model,
                    pxPerFrame: pxPerFrame,
                    layerNumber: display.number,
                    layerIsHidden: display.layer.isHidden,
                    onDraggingObjectChanged: { draggingObjectID = $0 }
                )
            }
        }
        .frame(width: contentWidth, height: TimelineLayout.rowHeight, alignment: .leading)
        .overlay(alignment: .bottom) {
            TimelineRowChrome.separator
        }
    }
}

/// どのレイヤーにもオブジェクトが無い時間帯を、システムの塗り色で示す。
struct TimelineGapShading: View {
    let model: EditorModel
    let contentWidth: CGFloat
    let pxPerFrame: CGFloat

    var body: some View {
        model.timelineGapPath(width: contentWidth, pxPerFrame: pxPerFrame)
            .fill(Color(nsColor: .quaternarySystemFill))
            .allowsHitTesting(false)
    }
}

enum TimelineGapShape {
    static func makePath(gaps: [Range<Int>], endFrame: Int, pxPerFrame: CGFloat, width: CGFloat) -> Path {
        let height = TimelineLayout.rowHeight
        var path = Path()
        for gap in gaps {
            let minX = TimelineLayout.x(forFrame: gap.lowerBound, pxPerFrame: pxPerFrame)
            let maxX = TimelineLayout.x(forFrame: gap.upperBound, pxPerFrame: pxPerFrame)
            path.addRect(CGRect(x: minX, y: 0, width: maxX - minX, height: height))
        }
        let endX = TimelineLayout.x(forFrame: endFrame, pxPerFrame: pxPerFrame)
        if endX < width {
            path.addRect(CGRect(x: endX, y: 0, width: width - endX, height: height))
        }
        return path
    }
}
