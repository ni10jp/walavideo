import Foundation

public extension ColorContent {
    /// 描画に使う設定だけが同じなら `true`。編集用の識別子と、選んでいない種類の設定は比べない。
    /// 素材は `MediaRef.token` で区別し、ファイルは開かない。
    func isEquivalentForCondition(to other: ColorContent) -> Bool {
        guard kind == other.kind, paint.isEquivalentInUse(to: other.paint) else { return false }
        return kind != .material || material.isEquivalentInUse(to: other.material)
    }
}

private extension ColorPaint {
    func isEquivalentInUse(to other: ColorPaint) -> Bool {
        guard kind == other.kind else { return false }
        switch kind {
        case .solid: return color == other.color
        case .gradient: return gradient.isEquivalentInUse(to: other.gradient)
        case .pattern: return pattern.map(\.inUse) == other.pattern.map(\.inUse)
        case .media: return media.isEquivalentInUse(to: other.media)
        }
    }
}

private extension ColorPattern {
    /// 色は種類が使う数までを使う。
    var inUse: ColorPattern {
        var copy = self
        copy.colors = Array(colors.prefix(kind.colorCount))
        return copy
    }
}

private extension ColorMedia {
    func isEquivalentInUse(to other: ColorMedia) -> Bool {
        guard media?.token == other.media?.token, crop == other.crop else { return false }
        return media?.kind != .video || (repetition == other.repetition && speedPercent == other.speedPercent)
    }
}

private extension FillGradientSettings {
    func isEquivalentInUse(to other: FillGradientSettings) -> Bool {
        guard inUse == other.inUse,
              orderedStops.elementsEqual(other.orderedStops, by: { $0.positionPercent == $1.positionPercent && $0.color == $1.color })
        else { return false }
        guard colorCurve.kind == .custom else { return true }
        let points = colorCurve.customCurve?.evaluatedPoints, otherPoints = other.colorCurve.customCurve?.evaluatedPoints
        return (points == nil) == (otherPoints == nil) && (points ?? []).elementsEqual(otherPoints ?? [], by: {
            $0.anchor == $1.anchor && $0.incomingHandle == $1.incomingHandle && $0.outgoingHandle == $1.outgoingHandle
        })
    }

    /// 描画は位置でストップを選ぶので、同じ位置を一つにしたうえで位置の順に並べる。
    private var orderedStops: [FillGradientStop] {
        evaluationStops.sorted { $0.positionPercent < $1.positionPercent }
    }

    /// 形状が使わない値と、別に比べるストップ・カスタムカーブを空にした写し。
    private var inUse: FillGradientSettings {
        var copy = self
        if shape == .conic { copy.width = 0 }
        if shape != .diamond { copy.height = 0 }
        if shape == .radial { copy.angleDegrees = 0 }
        copy.stops = []
        copy.colorCurve.customCurve = nil
        return copy
    }
}

private extension MotionCurve {
    /// 評価と同じ端点・順序へ整えた点。評価はアンカーと区間のハンドルだけを使い、ハンドルモードは使わない。
    var evaluatedPoints: [MotionCurvePoint] {
        var normalized = self
        normalized.ensureEndpoints()
        return normalized.points
    }
}

private extension ColorMaterial {
    /// 色味の塗り（`paint`）は呼び出し側が比べる。ここでは種類ごとに使う設定だけを比べる。
    func isEquivalentInUse(to other: ColorMaterial) -> Bool {
        guard preset == other.preset else { return false }
        switch preset {
        case .frostedGlass:
            return frostedGlass == other.frostedGlass
        case .plastic:
            return plastic.inUse == other.plastic.inUse
        case .mica, .acrylic:
            return fluent.appearance == other.fluent.appearance
                && (preset == .acrylic || fluent.emphasizesTint == other.fluent.emphasizesTint)
                && fluent.source.kind == other.fluent.source.kind
                && fluent.source.media?.token == other.fluent.source.media?.token
                && fluent.source.reference == other.fluent.source.reference
        }
    }
}

private extension ColorMaterial.Plastic {
    /// コントラストの調整は透明のときだけ、参照するレイヤーはその調整のときだけ使う。
    var inUse: ColorMaterial.Plastic {
        var copy = self
        if !isTransparent { copy.adjustsContrast = false }
        if !copy.adjustsContrast { copy.contentLayer = nil }
        return copy
    }
}
