import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreText
import CryptoKit
import NaturalLanguage
import SwiftUI
import WalavideoCore

private extension NSAttributedString.Key {
    /// Apple Color Emoji 以外の絵文字ランを、縦書きの論理セル中央へ正規化する印。
    static let walavideoNormalizesVerticalEmojiOrigin = NSAttributedString.Key(
        "dev.walavideo.text.normalizes-vertical-emoji-origin"
    )
    /// カラー絵文字では foregroundColor を外すため、装飾線の色を別に保持する。
    static let walavideoDecorationColor = NSAttributedString.Key(
        "dev.walavideo.text.decoration-color"
    )
    static let walavideoSyntheticItalic = NSAttributedString.Key("dev.walavideo.text.synthetic-italic")
    /// 日本語と欧文の境目の八分空きとして、直前の字の送りへ足した量。行末では取り除く。
    static let walavideoJapaneseLatinGap = NSAttributedString.Key("dev.walavideo.text.japanese-latin-gap")
}

private func coreTextFont(in attributes: NSDictionary) -> CTFont? {
    guard let rawFont = attributes[
        NSAttributedString.Key(kCTFontAttributeName as String)
    ] else { return nil }
    let value = rawFont as CFTypeRef
    guard CFGetTypeID(value) == CTFontGetTypeID() else { return nil }
    return unsafeDowncast(rawFont as AnyObject, to: CTFont.self)
}

private func glyphStringRanges(in run: CTRun) -> [(index: CFIndex, range: NSRange)] {
    let count = CTRunGetGlyphCount(run)
    guard count > 0 else { return [] }
    var indices = Array(repeating: CFIndex(kCFNotFound), count: count)
    CTRunGetStringIndices(run, CFRange(location: 0, length: count), &indices)
    let runRange = CTRunGetStringRange(run)
    let end = runRange.location + runRange.length
    let boundaries = Set(indices.filter { $0 >= runRange.location && $0 < end }).sorted() + [end]
    let upperBounds = Dictionary(uniqueKeysWithValues: zip(boundaries, boundaries.dropFirst()))
    return indices.enumerated().compactMap { index, location in
        guard let upperBound = upperBounds[location] else { return nil }
        return (index, NSRange(location: location, length: upperBound - location))
    }
}

/// ランの全グリフの画像範囲を、行の座標で返す。縦書きの複数グリフのランでは `CTRunGetImageBounds` に
/// ランまたは範囲をまとめて渡すと実際の描画位置と合わないため、グリフごとに求めて合わせる。
private func perGlyphImageBounds(of run: CTRun, glyphRange: CFRange? = nil) -> CGRect {
    let count = CTRunGetGlyphCount(run)
    guard count > 0 else { return .null }
    let first = glyphRange?.location ?? 0
    let end = glyphRange.map { min(count, $0.location + $0.length) } ?? count
    var result = CGRect.null
    for index in first..<max(first, end) {
        let bounds = CTRunGetImageBounds(run, nil, CFRange(location: index, length: 1))
        if !bounds.isNull, !bounds.isEmpty { result = result.union(bounds) }
    }
    return result
}

/// 一部のサードパーティ絵文字フォントは縦原点を持たず、縦書きでも横書きの
/// 原点 `(0, 0)` を返す。Core Text が決めたインライン送りは維持したまま、
/// 実インクだけをその送りセルの中央へ移す。
private func verticalEmojiOriginOffset(for run: CTRun, in line: CTLine) -> CGPoint {
    let attributes = CTRunGetAttributes(run) as NSDictionary
    guard (attributes[NSAttributedString.Key.walavideoNormalizesVerticalEmojiOrigin] as? NSNumber)?.boolValue
            == true else {
        return .zero
    }
    let imageBounds = perGlyphImageBounds(of: run)
    guard !imageBounds.isNull, !imageBounds.isEmpty,
          imageBounds.minX.isFinite, imageBounds.midX.isFinite,
          imageBounds.minY.isFinite, imageBounds.midY.isFinite else {
        return .zero
    }

    let stringRange = CTRunGetStringRange(run)
    guard stringRange.location != kCFNotFound, stringRange.length > 0 else { return .zero }
    var lowerSecondary = CGFloat.nan
    var upperSecondary = CGFloat.nan
    let lower = CTLineGetOffsetForStringIndex(line, stringRange.location, &lowerSecondary)
    let upper = CTLineGetOffsetForStringIndex(
        line,
        stringRange.location + stringRange.length,
        &upperSecondary
    )
    let offsets = [lower, lowerSecondary, upper, upperSecondary].filter(\.isFinite)
    guard let inlineMinimum = offsets.min(), let inlineMaximum = offsets.max() else {
        return .zero
    }
    let inlineCenter = (inlineMinimum + inlineMaximum) / 2
    return CGPoint(
        x: inlineCenter - imageBounds.midX,
        y: -imageBounds.midY
    )
}

private func decorationRects(
    for run: CTRun,
    in line: CTLine,
    stringRange targetStringRange: NSRange? = nil
) -> [CGRect] {
    let attributes = CTRunGetAttributes(run) as NSDictionary
    guard let font = coreTextFont(in: attributes) else { return [] }
    let underlined = (attributes[NSAttributedString.Key.underlineStyle] as? NSNumber)?.intValue ?? 0 != 0
    let struckThrough = (attributes[NSAttributedString.Key.strikethroughStyle] as? NSNumber)?.intValue ?? 0 != 0
    guard underlined || struckThrough else { return [] }

    let runStringRange = CTRunGetStringRange(run)
    let available = NSRange(location: runStringRange.location, length: runStringRange.length)
    let decorated = targetStringRange.map { NSIntersectionRange(available, $0) } ?? available
    guard decorated.length > 0 else { return [] }
    var lowerSecondary: CGFloat = 0
    var upperSecondary: CGFloat = 0
    let lower = CTLineGetOffsetForStringIndex(line, decorated.location, &lowerSecondary)
    let upper = CTLineGetOffsetForStringIndex(line, NSMaxRange(decorated), &upperSecondary)
    let offsets = [lower, lowerSecondary, upper, upperSecondary]
    let minimum = offsets.min() ?? lower
    let maximum = offsets.max() ?? upper

    let runMatrix = CTRunGetTextMatrix(run)
    let crossAxisScale = max(1, hypot(runMatrix.c, runMatrix.d))
    let thickness = max(1, CTFontGetUnderlineThickness(font) * crossAxisScale)
    var result: [CGRect] = []
    if underlined {
        result.append(CGRect(
            x: minimum,
            y: CTFontGetUnderlinePosition(font) - thickness / 2,
            width: max(1, maximum - minimum),
            height: thickness
        ))
    }
    if struckThrough {
        result.append(CGRect(
            x: minimum,
            y: CTFontGetXHeight(font) * 0.5 - thickness / 2,
            width: max(1, maximum - minimum),
            height: thickness
        ))
    }
    return result
}

/// 通常行は CTLineDraw のネイティブ描画をそのまま使う。縦原点の補正が必要な
/// 絵文字を含む行だけラン単位で描き、測定と同じ移動を合成する。
private func drawCoreTextLine(_ line: CTLine, in context: CGContext) {
    let runs = CTLineGetGlyphRuns(line) as? [CTRun] ?? []
    let needsRunDrawing = runs.contains { run in
        let attributes = CTRunGetAttributes(run) as NSDictionary
        return (attributes[NSAttributedString.Key.walavideoNormalizesVerticalEmojiOrigin] as? NSNumber)?.boolValue
            == true
            || (attributes[NSAttributedString.Key.walavideoSyntheticItalic] as? NSNumber)?.boolValue == true
    }
    guard needsRunDrawing else {
        CTLineDraw(line, context)
        return
    }

    let textPosition = context.textPosition
    for run in runs {
        let offset = verticalEmojiOriginOffset(for: run, in: line)
        let attributes = CTRunGetAttributes(run) as NSDictionary
        let decorationColor = attributes[NSAttributedString.Key.walavideoDecorationColor] as? NSColor
            ?? attributes[NSAttributedString.Key.foregroundColor] as? NSColor

        context.saveGState()
        context.translateBy(x: offset.x, y: offset.y)
        if drawManualRunFillIfNeeded(run, attributes: attributes, in: context) {
            // Glyph pathで塗ったランは CTRunDraw へ渡さない。
        } else {
            var textMatrix = CTRunGetTextMatrix(run)
            textMatrix.tx = textPosition.x
            textMatrix.ty = textPosition.y
            context.textMatrix = textMatrix
            CTRunDraw(run, context, CFRange(location: 0, length: 0))
        }
        context.restoreGState()

        guard let decorationColor, decorationColor.alphaComponent > 0 else { continue }
        let rects = decorationRects(for: run, in: line)
        guard !rects.isEmpty else { continue }
        context.saveGState()
        context.translateBy(x: offset.x, y: offset.y)
        context.setFillColor(decorationColor.cgColor)
        for rect in rects { context.fill(rect) }
        context.restoreGState()
    }
}

/// 白い通常文字と元の色のカラーグリフを、Core Text が確定したグリフ範囲から描く。
/// 選択矩形で切らないため、斜体・合字・縦書きでも実際の字形アルファを保つ。
private func drawCoreTextLineSource(
    _ line: CTLine,
    in context: CGContext
) {
    let textPosition = context.textPosition
    for run in (CTLineGetGlyphRuns(line) as? [CTRun] ?? []) {
        let attributes = CTRunGetAttributes(run) as NSDictionary
        guard let font = coreTextFont(in: attributes) else { continue }
        let color = (attributes[NSAttributedString.Key.foregroundColor] as? NSColor) ?? .white
        guard color.alphaComponent > 0 else { continue }
        let glyphCount = CTRunGetGlyphCount(run)
        guard glyphCount > 0 else { continue }
        let glyphRange = CFRange(location: 0, length: glyphCount)
        let offset = verticalEmojiOriginOffset(for: run, in: line)

        context.saveGState()
        context.translateBy(x: offset.x, y: offset.y)
        drawGlyphs(run, range: glyphRange, font: font, attributes: attributes,
                   color: NSColor.white.cgColor, textPosition: textPosition, in: context)
        context.restoreGState()

        context.saveGState()
        context.translateBy(x: offset.x, y: offset.y)
        context.setFillColor(NSColor.white.cgColor)
        for rect in decorationRects(for: run, in: line, stringRange: nil) {
            context.fill(rect)
        }
        context.restoreGState()
    }
}

private func drawGlyphs(
    _ run: CTRun,
    range: CFRange,
    font: CTFont,
    attributes: NSDictionary,
    color: CGColor,
    textPosition: CGPoint,
    in context: CGContext
) {
    if CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs) {
        var textMatrix = CTRunGetTextMatrix(run)
        textMatrix.tx = textPosition.x
        textMatrix.ty = textPosition.y
        context.textMatrix = textMatrix
        CTRunDraw(run, context, range)
    } else if let path = glyphPath(for: run, glyphRange: range, attributes: attributes) {
        context.setFillColor(color)
        context.addPath(path)
        context.fillPath()
        if let width = attributes[NSAttributedString.Key.strokeWidth] as? NSNumber,
           width.doubleValue < 0 {
            let amount = abs(CGFloat(width.doubleValue)) / 100 * CTFontGetSize(font)
            context.setStrokeColor(color)
            context.setLineWidth(amount)
            context.addPath(path)
            context.strokePath()
        }
    }
}

private func drawManualRunFillIfNeeded(
    _ run: CTRun,
    attributes: NSDictionary,
    in context: CGContext
) -> Bool {
    guard (attributes[NSAttributedString.Key.walavideoSyntheticItalic] as? NSNumber)?.boolValue == true,
          let font = coreTextFont(in: attributes),
          !CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs),
          let color = attributes[NSAttributedString.Key.foregroundColor] as? NSColor,
          color.alphaComponent > 0,
          let path = glyphPath(for: run, attributes: attributes) else {
        return false
    }
    context.saveGState()
    context.setFillColor(color.cgColor)
    context.addPath(path)
    context.fillPath()
    context.restoreGState()
    return true
}

private func glyphPath(
    for run: CTRun,
    glyphRange: CFRange? = nil,
    attributes: NSDictionary
) -> CGPath? {
    guard let font = coreTextFont(in: attributes) else { return nil }
    let runGlyphCount = CTRunGetGlyphCount(run)
    let requestedRange = glyphRange ?? CFRange(location: 0, length: runGlyphCount)
    guard requestedRange.location >= 0,
          requestedRange.length > 0,
          requestedRange.location + requestedRange.length <= runGlyphCount else {
        return nil
    }
    let count = requestedRange.length
    guard count > 0 else { return nil }
    var glyphs = Array(repeating: CGGlyph(), count: count)
    var positions = Array(repeating: CGPoint.zero, count: count)
    CTRunGetGlyphs(run, requestedRange, &glyphs)
    CTRunGetPositions(run, requestedRange, &positions)
    var textMatrix = CTRunGetTextMatrix(run)
    if (attributes[NSAttributedString.Key.walavideoSyntheticItalic] as? NSNumber)?.boolValue == true {
        textMatrix = textMatrix.concatenating(CGAffineTransform(
            a: 1,
            b: 0,
            c: tan(CGFloat(14) * CGFloat.pi / 180),
            d: 1,
            tx: 0,
            ty: 0
        ))
    }
    let combined = CGMutablePath()
    var glyphPaths: [CGGlyph: CGPath] = [:]
    for index in 0..<count where glyphs[index] != 0 {
        let glyph = glyphs[index]
        let path: CGPath
        if let cached = glyphPaths[glyph] {
            path = cached
        } else {
            guard let created = CTFontCreatePathForGlyph(font, glyph, nil) else { continue }
            glyphPaths[glyph] = created
            path = created
        }
        let transform = textMatrix.translatedBy(x: positions[index].x, y: positions[index].y)
        combined.addPath(path, transform: transform)
    }
    return combined.isEmpty ? nil : combined
}

struct TextVariationAxis: Identifiable, Equatable {
    let identifier: UInt32
    let name: String
    let minimum: Double
    let defaultValue: Double
    let maximum: Double
    let isHidden: Bool

    var id: UInt32 { identifier }
}

enum TextFontCatalog {
    private final class MetadataCache: @unchecked Sendable {
        let lock = NSLock()
        var axes: [TextFontReference: [TextVariationAxis]] = [:]
        var displayNames: [TextFontReference: String] = [:]
    }

    private static let metadataCache = MetadataCache()

    static func displayName(for reference: TextFontReference) -> String {
        if let cached = metadataCache.lock.withLock({ metadataCache.displayNames[reference] }) {
            return cached
        }
        let result: String = switch reference {
        case .system:
            NSFont.systemFont(ofSize: NSFont.systemFontSize).displayName ?? WStrings.systemFont
        case .appleColorEmoji:
            "Apple Color Emoji"
        case let .postScriptName(name):
            NSFont(name: name, size: NSFont.systemFontSize)?.displayName ?? name
        }
        metadataCache.lock.withLock { metadataCache.displayNames[reference] = result }
        return result
    }

    /// The font new text starts in: the default font when it has every glyph of `text`, otherwise the
    /// font the system itself picks for `text`. Drawing uses no fallback, so the default text has to be
    /// drawable by its own font (the Arabic default text has no glyphs in the Japanese default font).
    static func defaultFont(showing text: String) -> TextFontReference {
        let base = TextFontReference.defaultText
        guard case let .postScriptName(name) = base, let font = NSFont(name: name, size: 16) else { return base }
        let units = Array(text.utf16)
        var glyphs = [CGGlyph](repeating: 0, count: units.count)
        if CTFontGetGlyphsForCharacters(font, units, &glyphs, units.count) { return base }
        let chosen = CTFontCreateForString(font, text as CFString, CFRange(location: 0, length: units.count))
        return .postScriptName(CTFontCopyPostScriptName(chosen) as String)
    }

    static func isInstalled(_ reference: TextFontReference) -> Bool {
        switch reference {
        case .system, .appleColorEmoji: true
        case let .postScriptName(name): NSFont(name: name, size: 12) != nil
        }
    }

    static func axes(for reference: TextFontReference, font knownFont: CTFont? = nil) -> [TextVariationAxis] {
        if let cached = metadataCache.lock.withLock({ metadataCache.axes[reference] }) {
            return cached
        }
        let font: CTFont?
        if let knownFont {
            font = knownFont
        } else {
            let resolved = resolvedFont(reference, size: 16, axes: [:])
            font = resolved.isMissing ? nil : resolved.font
        }
        guard let font else {
            metadataCache.lock.withLock { metadataCache.axes[reference] = [] }
            return []
        }
        let rawAxes = CTFontCopyVariationAxes(font) as? [[CFString: Any]] ?? []
        let currentVariation = CTFontCopyVariation(font) as? [NSNumber: NSNumber] ?? [:]
        let result: [TextVariationAxis] = rawAxes.compactMap { axis in
            guard let number = axis[kCTFontVariationAxisIdentifierKey] as? NSNumber,
                  let minimum = axis[kCTFontVariationAxisMinimumValueKey] as? NSNumber,
                  let defaultValue = axis[kCTFontVariationAxisDefaultValueKey] as? NSNumber,
                  let maximum = axis[kCTFontVariationAxisMaximumValueKey] as? NSNumber
            else { return nil }
            let name = axisTag(for: number.uint32Value)
            let hidden = (axis[kCTFontVariationAxisHiddenKey] as? NSNumber)?.boolValue ?? false
            return TextVariationAxis(
                identifier: number.uint32Value,
                name: name,
                minimum: minimum.doubleValue,
                // 名前付きインスタンスでは軸辞書の設計既定値ではなく、
                // そのインスタンス自身の現在値をインスペクタの初期値にする。
                defaultValue: currentVariation[number]?.doubleValue ?? defaultValue.doubleValue,
                maximum: maximum.doubleValue,
                isHidden: hidden
            )
        }
        metadataCache.lock.withLock { metadataCache.axes[reference] = result }
        return result
    }

    /// Core Textの軸識別子はbig-endianの4文字SFNTタグ。
    /// ローカライズ名へ置き換えず、フォントが返した4バイトをそのまま表示する。
    static func axisTag(for identifier: UInt32) -> String {
        let bytes: [UInt8] = [
            UInt8((identifier >> 24) & 0xFF),
            UInt8((identifier >> 16) & 0xFF),
            UInt8((identifier >> 8) & 0xFF),
            UInt8(identifier & 0xFF),
        ]
        return (String(bytes: bytes, encoding: .isoLatin1)
            ?? String(format: "%08X", identifier))
            .uppercased()
    }

    static func invalidateMetadataCaches() {
        metadataCache.lock.withLock {
            metadataCache.axes.removeAll()
            metadataCache.displayNames.removeAll()
        }
    }

    static func clampedAxes(
        _ values: [UInt32: Double],
        for reference: TextFontReference
    ) -> [UInt32: Double] {
        let available = Dictionary(uniqueKeysWithValues: axes(for: reference).map { ($0.identifier, $0) })
        var result: [UInt32: Double] = [:]
        for (identifier, value) in values {
            guard let axis = available[identifier] else { continue }
            result[identifier] = min(max(value, axis.minimum), axis.maximum)
        }
        return result
    }

    static func resolvedFont(
        _ reference: TextFontReference,
        size: Double,
        axes: [UInt32: Double]
    ) -> (font: CTFont?, isMissing: Bool) {
        let pointSize = CGFloat(max(0.01, size))
        let base: CTFont
        switch reference {
        case .system:
            let nsFont = NSFont.systemFont(ofSize: pointSize)
            base = CTFontCreateWithName(nsFont.fontName as CFString, pointSize, nil)
        case .appleColorEmoji:
            base = CTFontCreateWithName("AppleColorEmoji" as CFString, pointSize, nil)
        case let .postScriptName(name):
            guard let nsFont = NSFont(name: name, size: pointSize) else {
                let fallback = NSFont.systemFont(ofSize: pointSize)
                return (CTFontCreateWithName(fallback.fontName as CFString, pointSize, nil), true)
            }
            base = CTFontCreateWithName(nsFont.fontName as CFString, pointSize, nil)
        }
        guard !axes.isEmpty else { return (base, false) }
        let values = Dictionary(uniqueKeysWithValues: axes.map {
            (NSNumber(value: $0.key), NSNumber(value: $0.value))
        })
        let descriptor = CTFontCopyFontDescriptor(base)
        let varied = CTFontDescriptorCreateCopyWithAttributes(
            descriptor,
            [kCTFontVariationAttribute: values] as CFDictionary
        )
        return (CTFontCreateWithFontDescriptor(varied, pointSize, nil), false)
    }

    /// フォントが持つ軸ごとの範囲。フォント変更時のクランプに共通編集操作へ渡す。
    static func axisBounds(for reference: TextFontReference) -> [UInt32: ClosedRange<Double>] {
        Dictionary(uniqueKeysWithValues: axes(for: reference).map {
            ($0.identifier, $0.minimum...$0.maximum)
        })
    }
}

final class TextLayoutResult {
    struct ShapedCharacter {
        struct RunSlice {
            let run: CTRun
            var range: CFRange
        }

        let sourceRange: TextUTF16Range
        let slices: [RunSlice]

    }

    struct LineFragment {
        let line: CTLine
        /// プロジェクト本文に対する範囲。レイアウト専用文字は一切含まない。
        let sourceRange: TextUTF16Range
        /// Core Text のローカル原点を、上原点のボックス座標へ置く位置。
        let anchor: CGPoint
        /// 横書きはY反転、縦書きはインライン軸を下向きへ回す共通変換。
        let textTransform: CGAffineTransform
        let typographicBounds: CGRect
        let inkBounds: CGRect
        /// この行内で、各書式範囲の境界指定を適用した選択領域。
        let selectedBounds: CGRect

        /// Preserve both the font's shaping and Foundation's composed character
        /// boundaries. Restore run and glyph order after merging source ranges.
        func shapedCharacters(in text: NSString) -> [ShapedCharacter] {
            guard sourceRange.length > 0 else { return [] }
            // A typesetter can cover only one part of the object text.
            let sourceOffset = sourceRange.location - CTLineGetStringRange(line).location
            let runs = CTLineGetGlyphRuns(line) as? [CTRun] ?? []
            let glyphs = runs.enumerated().flatMap { runIndex, run in
                glyphStringRanges(in: run).map { glyph in
                    let range = text.rangeOfComposedCharacterSequences(for: NSRange(
                        location: sourceOffset + glyph.range.location, length: glyph.range.length
                    ))
                    return (run: runIndex, index: glyph.index,
                            range: TextUTF16Range(location: range.location, length: range.length))
                }
            }
            var groups: [(range: TextUTF16Range, indices: [Int])] = []
            for index in glyphs.indices.sorted(by: { glyphs[$0].range.location < glyphs[$1].range.location }) {
                let range = glyphs[index].range
                if let last = groups.indices.last, groups[last].range.intersects(range) {
                    let first = groups[last].range.location
                    let end = max(groups[last].range.upperBound, range.upperBound)
                    groups[last].range.length = end - first
                    groups[last].indices.append(index)
                } else {
                    groups.append((range, [index]))
                }
            }
            return groups.map { (range: $0.range, indices: $0.indices.sorted()) }
                .sorted { $0.indices[0] < $1.indices[0] }
                .map { group in
                    var slices: [ShapedCharacter.RunSlice] = []
                    var lastRun: Int?
                    for index in group.indices {
                        let glyph = glyphs[index]
                        if let last = slices.indices.last, lastRun == glyph.run,
                           slices[last].range.location + slices[last].range.length == glyph.index {
                            slices[last].range.length += 1
                        } else {
                            slices.append(.init(run: runs[glyph.run],
                                                range: CFRange(location: glyph.index, length: 1)))
                            lastRun = glyph.run
                        }
                    }
                    return ShapedCharacter(sourceRange: group.range, slices: slices)
                }
        }

        func draw(in context: CGContext, offset: CGPoint) {
            context.saveGState()
            context.translateBy(x: offset.x + anchor.x, y: offset.y + anchor.y)
            context.concatenate(textTransform)
            context.textPosition = .zero
            drawCoreTextLine(line, in: context)
            context.restoreGState()
        }

        func draw(_ character: ShapedCharacter, in context: CGContext, offset: CGPoint) {
            context.saveGState()
            defer { context.restoreGState() }
            context.translateBy(x: offset.x + anchor.x, y: offset.y + anchor.y)
            context.concatenate(textTransform)
            let localRange = NSRange(
                location: character.sourceRange.location - sourceRange.location + CTLineGetStringRange(line).location,
                length: character.sourceRange.length
            )
            var decoratedRuns = Set<ObjectIdentifier>()
            for slice in character.slices {
                let run = slice.run
                let attributes = CTRunGetAttributes(run) as NSDictionary
                guard let font = coreTextFont(in: attributes) else { continue }
                let color = (attributes[NSAttributedString.Key.foregroundColor] as? NSColor) ?? .white
                guard color.alphaComponent > 0 else { continue }
                let origin = verticalEmojiOriginOffset(for: run, in: line)
                context.saveGState()
                context.translateBy(x: origin.x, y: origin.y)
                context.textPosition = .zero
                drawGlyphs(run, range: slice.range, font: font, attributes: attributes,
                           color: color.cgColor, textPosition: .zero, in: context)
                context.restoreGState()
                if decoratedRuns.insert(ObjectIdentifier(run)).inserted {
                    context.setFillColor(color.cgColor)
                    for rect in decorationRects(for: run, in: line, stringRange: localRange) {
                        context.fill(rect.offsetBy(dx: origin.x, dy: origin.y))
                    }
                }
            }
        }

        func drawSource(in context: CGContext, offset: CGPoint) {
            context.saveGState()
            context.translateBy(x: offset.x + anchor.x, y: offset.y + anchor.y)
            context.concatenate(textTransform)
            context.textPosition = .zero
            drawCoreTextLineSource(line, in: context)
            context.restoreGState()
        }

    }

    struct Box {
        let lines: [LineFragment]
        let origin: CGPoint
        /// オブジェクト境界・折り返し・固定サイズに使う論理寸法。
        let size: CGSize
        let clip: CGRect?
        let drawOffset: CGPoint
        let typographicBounds: CGRect
        let inkBounds: CGRect
        let selectedBounds: CGRect
        let firstBaseline: CGFloat
    }

    let boxes: [Box]
    let boundaryBounds: CGRect
    let paintBounds: CGRect

    struct PositionedCharacter {
        let fragment: LineFragment
        let character: ShapedCharacter
        let offset: CGPoint
        let clip: CGRect?

        var bounds: CGRect {
            let range = NSRange(
                location: character.sourceRange.location - fragment.sourceRange.location
                    + CTLineGetStringRange(fragment.line).location,
                length: character.sourceRange.length
            )
            let bounds = TextLayoutEngine.lineInkBounds(fragment.line, stringRange: range, slices: character.slices)
                .applying(fragment.textTransform)
                .offsetBy(dx: fragment.anchor.x + offset.x, dy: fragment.anchor.y + offset.y)
            return clip.map { bounds.intersection($0) } ?? bounds
        }

        func draw(in context: CGContext, at origin: CGPoint) {
            context.saveGState()
            context.translateBy(x: origin.x, y: origin.y)
            if let clip { context.clip(to: clip) }
            fragment.draw(character, in: context, offset: offset)
            context.restoreGState()
        }
    }

    func positionedCharacters(in text: NSString) -> [PositionedCharacter] {
        boxes.flatMap { box in
            let boxX = box.origin.x - boundaryBounds.minX
            let boxY = box.origin.y - boundaryBounds.minY
            let offset = CGPoint(x: boxX + box.drawOffset.x, y: boxY + box.drawOffset.y)
            let clip = box.clip?.offsetBy(dx: boxX, dy: boxY)
            return box.lines.flatMap { fragment in
                fragment.shapedCharacters(in: text).map {
                    PositionedCharacter(fragment: fragment, character: $0, offset: offset, clip: clip)
                }
            }
        }
    }

    var size: CGSize {
        CGSize(
            width: max(1, boundaryBounds.width),
            height: max(1, boundaryBounds.height)
        )
    }

    init(boxes: [Box], boundaryBounds: CGRect, paintBounds: CGRect) {
        self.boxes = boxes
        self.boundaryBounds = boundaryBounds
        self.paintBounds = paintBounds
    }

    func draw(in context: CGContext, at origin: CGPoint = .zero) {
        context.saveGState()
        context.translateBy(
            x: origin.x - boundaryBounds.minX,
            y: origin.y - boundaryBounds.minY
        )
        for box in boxes {
            context.saveGState()
            if let clip = box.clip { context.clip(to: clip.offsetBy(dx: box.origin.x, dy: box.origin.y)) }
            let offset = CGPoint(
                x: box.origin.x + box.drawOffset.x,
                y: box.origin.y + box.drawOffset.y
            )
            for line in box.lines { line.draw(in: context, offset: offset) }
            context.restoreGState()
        }
        context.restoreGState()
    }

    func drawSource(in context: CGContext, at origin: CGPoint = .zero) {
        context.saveGState()
        context.translateBy(
            x: origin.x - boundaryBounds.minX,
            y: origin.y - boundaryBounds.minY
        )
        for box in boxes {
            context.saveGState()
            if let clip = box.clip {
                context.clip(to: clip.offsetBy(dx: box.origin.x, dy: box.origin.y))
            }
            let offset = CGPoint(
                x: box.origin.x + box.drawOffset.x,
                y: box.origin.y + box.drawOffset.y
            )
            for line in box.lines {
                line.drawSource(in: context, offset: offset)
            }
            context.restoreGState()
        }
        context.restoreGState()
    }

    func makeImage(scale: CGFloat = 1) -> CGImage? {
        let width = max(1, Int(ceil(max(paintBounds.maxX - boundaryBounds.minX, size.width) * scale)))
        let height = max(1, Int(ceil(max(paintBounds.maxY - boundaryBounds.minY, size.height) * scale)))
        let space = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        draw(in: context)
        return context.makeImage()
    }
}

enum TextContextualBreakAnalyzer {
    static func fingerprint(_ content: String) -> String {
        SHA256.hash(data: Data(content.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    static func analyze(_ content: String) -> TextContextualBreakProfile {
        let nsContent = content as NSString
        let paragraphs = paragraphRanges(in: content).map { paragraphRange in
            TextContextualParagraphProfile(
                range: TextUTF16Range(
                    location: paragraphRange.location,
                    length: paragraphRange.length
                ),
                candidates: candidates(
                    in: nsContent.substring(with: paragraphRange),
                    globalOffset: paragraphRange.location
                )
            )
        }
        return TextContextualBreakProfile(
            contentFingerprint: fingerprint(content),
            paragraphs: paragraphs
        )
    }

    static func updatedProfile(for spec: TextSpec) -> TextContextualBreakProfile? {
        guard spec.spans.contains(where: { $0.style.usesContextualWrapping }),
              spec.contextualBreakProfile?.contentFingerprint != fingerprint(spec.content)
        else { return spec.contextualBreakProfile }
        return analyze(spec.content)
    }

    static func refresh(_ spec: inout TextSpec) {
        spec.contextualBreakProfile = updatedProfile(for: spec)
    }

    /// The profiles `refresh(_:)` renews, by object.
    static func renewedProfiles(in project: Project) -> [UUID: TextContextualBreakProfile] {
        var profiles: [UUID: TextContextualBreakProfile] = [:]
        for object in project.spaces.flatMap({ $0.timeline.layers.flatMap(\.objects) }) {
            guard var text = object.text else { continue }
            let profile = text.contextualBreakProfile
            refresh(&text)
            if text.contextualBreakProfile != profile { profiles[object.id] = text.contextualBreakProfile }
        }
        return profiles
    }

    static func refresh(_ project: inout Project) {
        var spaces = project.spaces
        for spaceIndex in spaces.indices {
            for layerIndex in spaces[spaceIndex].timeline.layers.indices {
                for objectIndex in spaces[spaceIndex].timeline.layers[layerIndex].objects.indices {
                    guard var text = spaces[spaceIndex].timeline.layers[layerIndex].objects[objectIndex].text else { continue }
                    let profile = text.contextualBreakProfile
                    refresh(&text)
                    if text.contextualBreakProfile != profile {
                        spaces[spaceIndex].timeline.layers[layerIndex].objects[objectIndex].text = text
                    }
                }
            }
        }
        project.spaces = spaces
    }

    /// 本文編集で影響した段落だけを再解析し、以降の未変更段落は
    /// UTF-16 位置だけをシフトして再利用する。
    static func updating(
        _ oldProfile: TextContextualBreakProfile?,
        oldContent: String,
        newContent: String,
        replacing oldRange: TextUTF16Range,
        with replacement: String
    ) -> TextContextualBreakProfile {
        guard let oldProfile,
              oldProfile.contentFingerprint == fingerprint(oldContent) else {
            return analyze(newContent)
        }
        let oldNSString = oldContent as NSString
        let newNSString = newContent as NSString
        let delta = replacement.utf16.count - oldRange.length
        let newEditEnd = oldRange.location + replacement.utf16.count
        var rebuilt: [TextContextualParagraphProfile] = []

        for newRange in paragraphRanges(in: newContent) {
            let oldCandidateRange: NSRange?
            if NSMaxRange(newRange) <= oldRange.location {
                oldCandidateRange = newRange
            } else if newRange.location >= newEditEnd {
                oldCandidateRange = NSRange(
                    location: newRange.location - delta,
                    length: newRange.length
                )
            } else {
                oldCandidateRange = nil
            }

            if let oldCandidateRange,
               oldCandidateRange.location >= 0,
               NSMaxRange(oldCandidateRange) <= oldNSString.length,
               oldNSString.substring(with: oldCandidateRange)
                    == newNSString.substring(with: newRange),
               let oldParagraph = oldProfile.paragraphs.first(where: {
                   $0.range.location == oldCandidateRange.location
                       && $0.range.length == oldCandidateRange.length
               }) {
                let shift = newRange.location - oldCandidateRange.location
                rebuilt.append(TextContextualParagraphProfile(
                    range: TextUTF16Range(
                        location: newRange.location,
                        length: newRange.length
                    ),
                    candidates: oldParagraph.candidates.map {
                        TextContextualBreakCandidate(
                            location: $0.location + shift,
                            priority: $0.priority
                        )
                    }
                ))
            } else {
                rebuilt.append(TextContextualParagraphProfile(
                    range: TextUTF16Range(
                        location: newRange.location,
                        length: newRange.length
                    ),
                    candidates: candidates(
                        in: newNSString.substring(with: newRange),
                        globalOffset: newRange.location
                    )
                ))
            }
        }
        return TextContextualBreakProfile(
            contentFingerprint: fingerprint(newContent),
            paragraphs: rebuilt
        )
    }

    private static func paragraphRanges(in content: String) -> [NSRange] {
        let nsContent = content as NSString
        var result: [NSRange] = []
        var cursor = 0
        while cursor <= nsContent.length {
            let searchRange = NSRange(location: cursor, length: nsContent.length - cursor)
            let newline = nsContent.rangeOfCharacter(
                from: .newlines,
                options: [],
                range: searchRange
            )
            let end = newline.location == NSNotFound ? nsContent.length : newline.location
            result.append(NSRange(location: cursor, length: max(0, end - cursor)))
            guard newline.location != NSNotFound else { break }
            cursor = NSMaxRange(nsContent.rangeOfComposedCharacterSequence(at: newline.location))
            if cursor == nsContent.length {
                result.append(NSRange(location: cursor, length: 0))
                break
            }
        }
        return result
    }

    private static func candidates(
        in paragraph: String,
        globalOffset: Int
    ) -> [TextContextualBreakCandidate] {
        guard !paragraph.isEmpty else { return [] }
        let nsParagraph = paragraph as NSString
        var priorities: [Int: Int] = [:]
        func record(_ localLocation: Int, priority: Int) {
            guard localLocation > 0, localLocation < nsParagraph.length else { return }
            let globalLocation = globalOffset + localLocation
            priorities[globalLocation] = min(priorities[globalLocation] ?? priority, priority)
        }

        // 言語を一つに固定しない。NLTokenizer 自身の多言語境界を段落ごとに使うことで、
        // 日本語中の英数字や中国語を別の本文へ分断しない。
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = paragraph
        for token in tokenizer.tokens(for: paragraph.startIndex..<paragraph.endIndex) {
            var end = NSMaxRange(NSRange(token, in: paragraph))
            while end < nsParagraph.length {
                let range = nsParagraph.rangeOfComposedCharacterSequence(at: end)
                let cluster = nsParagraph.substring(with: range)
                guard cluster.rangeOfCharacter(from: .whitespaces) != nil else { break }
                end = NSMaxRange(range)
            }
            record(end, priority: 0)
        }

        var location = 0
        while location < nsParagraph.length {
            let range = nsParagraph.rangeOfComposedCharacterSequence(at: location)
            let cluster = nsParagraph.substring(with: range)
            let end = NSMaxRange(range)
            if cluster.rangeOfCharacter(from: .whitespaces) != nil {
                record(end, priority: -20)
            } else if cluster.rangeOfCharacter(from: CharacterSet(charactersIn: "。！？.!?")) != nil {
                record(end, priority: -30)
            } else if cluster.rangeOfCharacter(from: CharacterSet(charactersIn: "、，,；;：:")) != nil {
                record(end, priority: -12)
            }
            location = end
        }
        return priorities
            .map { TextContextualBreakCandidate(location: $0.key, priority: $0.value) }
            .sorted { $0.location < $1.location }
    }
}

enum TextLayoutEngine {
    /// Core Text のY上向き行座標を、WalaviのY下向きレイアウト座標へ変換する。
    /// 縦組みも回転だけで済ませず、横組みと同じく座標系の反転を一度含める。
    private enum TextWritingTransform {
        static func matrix(isVertical: Bool) -> CGAffineTransform {
            if isVertical {
                return CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
            }
            return CGAffineTransform(scaleX: 1, y: -1)
        }
    }

    private final class LayoutCacheKey: NSObject {
        let spec: TextSpec

        init(_ spec: TextSpec) {
            self.spec = spec
        }

        override var hash: Int { spec.hashValue }

        override func isEqual(_ object: Any?) -> Bool {
            guard let other = object as? LayoutCacheKey else { return false }
            return spec == other.spec
        }
    }

    /// 折り返し寸法が変わっても、本文と字形属性が同じなら
    /// Core Text の字形化結果は再利用できる。配置だけに使う属性を
    /// キーから除き、スライダー中のフォント解決・収録検査を重複させない。
    private struct PreparedGroupSignature: Hashable {
        let string: String
        let spans: [TextSpan]
        let isVertical: Bool
        let spacesJapaneseLatin: Bool

        init(string: String, group: SpanGroup, isVertical: Bool, spacesJapaneseLatin: Bool) {
            self.string = string
            spans = group.spans.map { span in
                var normalized = span
                normalized.style.alignment = .leftTop
                normalized.style.inlineExtent = 1
                normalized.style.blockExtent = 1
                normalized.style.boundary = .typographic
                return normalized
            }
            self.isVertical = isVertical
            self.spacesJapaneseLatin = spacesJapaneseLatin
        }
    }

    private final class PreparedGroupCacheKey: NSObject {
        let signature: PreparedGroupSignature

        init(_ signature: PreparedGroupSignature) {
            self.signature = signature
        }

        override var hash: Int { signature.hashValue }

        override func isEqual(_ object: Any?) -> Bool {
            guard let other = object as? PreparedGroupCacheKey else { return false }
            return signature == other.signature
        }
    }

    private final class PreparedGroupText: NSObject {
        let attributed: NSAttributedString
        let typesetter: CTTypesetter
        let contentStart: Int

        init(attributed: NSAttributedString, typesetter: CTTypesetter, contentStart: Int) {
            self.attributed = attributed
            self.typesetter = typesetter
            self.contentStart = contentStart
        }
    }

    private final class CacheStore: @unchecked Sendable {
        let layouts: NSCache<LayoutCacheKey, TextLayoutResult> = {
            let cache = NSCache<LayoutCacheKey, TextLayoutResult>()
            cache.countLimit = 512
            return cache
        }()
        let preparedGroups: NSCache<PreparedGroupCacheKey, PreparedGroupText> = {
            let cache = NSCache<PreparedGroupCacheKey, PreparedGroupText>()
            cache.countLimit = 512
            return cache
        }()
    }

    private static let cacheStore = CacheStore()

    private struct SpanGroup {
        var spans: [TextSpan]
        var signature: TextLayoutSignature
    }

    private struct DraftLine {
        let line: CTLine
        let sourceRange: TextUTF16Range
        let transform: CGAffineTransform
        /// CTLine が返す論理インライン方向のタイポグラフィ送り。
        /// 折り返しなしでは、明示改行された全行／列の最大値を自動寸法に使う。
        let inlineAdvance: CGFloat
        let transformedTypography: CGRect
        let transformedInk: CGRect
        let transformedSelection: CGRect
        let lineHeight: CGFloat
    }

    static func layout(_ spec: TextSpec) -> TextLayoutResult {
        var shapingSpec = spec
        shapingSpec.partCustomizations = spec.partCustomizations.compactMap { customization in
            guard let typography = customization.typography else { return nil }
            return TextPartCustomization(id: customization.id, range: customization.range, typography: typography)
        }
        let key = LayoutCacheKey(shapingSpec)
        if let cached = cacheStore.layouts.object(forKey: key) { return cached }
        let groups = layoutGroups(spec)
        guard !groups.isEmpty else {
            let result = TextLayoutResult(
                boxes: [],
                boundaryBounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                paintBounds: .zero
            )
            cacheStore.layouts.setObject(result, forKey: key)
            return result
        }
        let profile = contextualProfile(for: spec)
        let rawBoxes = groups.map {
            makeBox(
                group: $0,
                content: spec.content,
                isVertical: spec.isVertical,
                spacesJapaneseLatin: spec.spacesJapaneseLatin,
                profile: profile
            )
        }
        let outerIsVertical = spec.isVertical
        var boxes: [TextLayoutResult.Box] = []

        if outerIsVertical {
            var cursorY: CGFloat = 0
            for box in rawBoxes {
                boxes.append(copy(box, origin: CGPoint(x: 0, y: cursorY)))
                cursorY += box.size.height
            }
        } else {
            let baseline = rawBoxes.map(\.firstBaseline).max() ?? 0
            var cursorX: CGFloat = 0
            for box in rawBoxes {
                boxes.append(copy(
                    box,
                    origin: CGPoint(x: cursorX, y: baseline - box.firstBaseline)
                ))
                cursorX += box.size.width
            }
        }

        var typography = CGRect.null
        var paint = CGRect.null
        var selected = CGRect.null
        for box in boxes {
            let translatedTypography = box.typographicBounds.offsetBy(dx: box.origin.x, dy: box.origin.y)
            let translatedInk = box.inkBounds.offsetBy(dx: box.origin.x, dy: box.origin.y)
            let translatedSelection = box.selectedBounds.offsetBy(dx: box.origin.x, dy: box.origin.y)
            typography = typography.union(translatedTypography)
            paint = paint.union(translatedInk)
            selected = selected.union(translatedSelection)
        }
        if selected.isNull || selected.isEmpty {
            let anchor = typography.isNull ? CGPoint.zero : typography.origin
            selected = CGRect(origin: anchor, size: CGSize(width: 1, height: 1))
        }
        if paint.isNull { paint = selected }
        let result = TextLayoutResult(boxes: boxes, boundaryBounds: selected, paintBounds: paint)
        cacheStore.layouts.setObject(result, forKey: key)
        return result
    }

    static func invalidateCaches() {
        cacheStore.layouts.removeAllObjects()
        cacheStore.preparedGroups.removeAllObjects()
    }

    private static func copy(_ box: TextLayoutResult.Box, origin: CGPoint) -> TextLayoutResult.Box {
        TextLayoutResult.Box(
            lines: box.lines,
            origin: origin,
            size: box.size,
            clip: box.clip,
            drawOffset: box.drawOffset,
            typographicBounds: box.typographicBounds,
            inkBounds: box.inkBounds,
            selectedBounds: box.selectedBounds,
            firstBaseline: box.firstBaseline
        )
    }

    private static func layoutGroups(_ spec: TextSpec) -> [SpanGroup] {
        var result: [SpanGroup] = []
        for span in spec.shapingSpans {
            let signature = span.style.layoutSignature
            if result.last?.signature == signature {
                result[result.count - 1].spans.append(span)
            } else {
                result.append(SpanGroup(spans: [span], signature: signature))
            }
        }
        return result
    }

    private static func makeBox(
        group: SpanGroup,
        content: String,
        isVertical: Bool,
        spacesJapaneseLatin: Bool,
        profile: TextContextualBreakProfile?
    ) -> TextLayoutResult.Box {
        let prepared = preparedGroupText(
            group: group,
            content: content,
            isVertical: isVertical,
            spacesJapaneseLatin: spacesJapaneseLatin
        )
        let attributed = prepared.attributed
        let typesetter = prepared.typesetter
        let safeStart = prepared.contentStart
        let localRanges = lineRanges(
            in: attributed,
            typesetter: typesetter,
            signature: group.signature,
            contentStart: safeStart,
            profile: profile
        )
        let transform = TextWritingTransform.matrix(isVertical: isVertical)
        let drafts = localRanges.map { localRange -> DraftLine in
            let line = makeLine(
                typesetter: typesetter,
                attributed: attributed,
                range: localRange
            )
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            var leading: CGFloat = 0
            let advance = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
            if ascent + descent + leading <= 0 {
                let metrics = fallbackMetrics(in: group)
                ascent = metrics.ascent
                descent = metrics.descent
                leading = metrics.leading
            }
            let sourceRange = TextUTF16Range(
                location: safeStart + localRange.location,
                length: localRange.length
            )
            let lineHeight = effectiveLineHeight(for: sourceRange, in: group)
            let rawTypography: CGRect
            if isVertical {
                // 縦メトリクを持たない絵文字フォントは、Core Text が返す
                // ascent/descent がグリフサイズから大きく外れることがある。
                // 列のタイポグラフィ領域は Walavi の実効行高で固定し、
                // グリフ原点自体は Core Text の縦方向変換に任せる。
                rawTypography = CGRect(
                    x: 0,
                    y: -lineHeight / 2,
                    width: max(0, advance),
                    height: max(1, lineHeight)
                )
            } else {
                rawTypography = CGRect(
                    x: 0,
                    y: -descent,
                    width: max(0, advance),
                    height: max(1, ascent + descent + leading)
                )
            }
            let rawInk = lineInkBounds(line)
            let rawSelection = lineSelectionBounds(
                line,
                localLineRange: localRange,
                contentStart: safeStart,
                group: group,
                typographicBounds: rawTypography
            )
            return DraftLine(
                line: line,
                sourceRange: sourceRange,
                transform: transform,
                inlineAdvance: max(0, advance),
                transformedTypography: rawTypography.applying(transform).standardized,
                transformedInk: rawInk.isNull
                    ? .null : rawInk.applying(transform).standardized,
                transformedSelection: rawSelection.isNull
                    ? .null : rawSelection.applying(transform).standardized,
                lineHeight: lineHeight
            )
        }

        return makeBox(
            drafts: drafts,
            group: group,
            isVertical: isVertical
        )
    }

    private static func preparedGroupText(
        group: SpanGroup,
        content: String,
        isVertical: Bool,
        spacesJapaneseLatin: Bool
    ) -> PreparedGroupText {
        let start = group.spans.first?.range.location ?? 0
        let end = group.spans.last?.range.upperBound ?? start
        let nsContent = content as NSString
        let safeStart = min(max(0, start), nsContent.length)
        let safeEnd = min(max(safeStart, end), nsContent.length)
        let string = nsContent.substring(with: NSRange(location: safeStart, length: safeEnd - safeStart))
        let key = PreparedGroupCacheKey(PreparedGroupSignature(
            string: string,
            group: group,
            isVertical: isVertical,
            spacesJapaneseLatin: spacesJapaneseLatin
        ))
        if let cached = cacheStore.preparedGroups.object(forKey: key) { return cached }

        let attributed = NSMutableAttributedString(string: string)

        for span in group.spans {
            let localStart = max(0, span.range.location - safeStart)
            let localEnd = min(attributed.length, span.range.upperBound - safeStart)
            guard localEnd > localStart else { continue }
            apply(
                span.style,
                to: attributed,
                range: NSRange(location: localStart, length: localEnd - localStart),
                isVertical: isVertical
            )
        }
        validateGlyphCoverage(
            in: attributed, group: group, contentStart: safeStart, isVertical: isVertical
        )
        if spacesJapaneseLatin { applyJapaneseLatinSpacing(to: attributed) }
        let frozen = NSAttributedString(attributedString: attributed)
        let result = PreparedGroupText(
            attributed: frozen,
            typesetter: CTTypesetterCreateWithAttributedString(frozen),
            contentStart: safeStart
        )
        cacheStore.preparedGroups.setObject(result, forKey: key)
        return result
    }

    private static func makeBox(
        drafts: [DraftLine],
        group: SpanGroup,
        isVertical: Bool
    ) -> TextLayoutResult.Box {
        // 行をすべて生成してから、揃えの基準となる論理インライン寸法を決める。
        // 折り返しなしでも明示改行された短い行／列には余白があるため、
        // 最長のタイポグラフィ送りに対して各 CTLine を個別に flush する。
        let flushInlineExtent: CGFloat = switch group.signature.wrapMode {
        case .noWrap:
            max(1, drafts.map(\.inlineAdvance).max() ?? 0)
        case .fixedInlineExtent, .fixedSize:
            CGFloat(max(1, group.signature.inlineExtent))
        }
        var fragments: [TextLayoutResult.LineFragment] = []
        var contentTypography = CGRect.null
        var contentInk = CGRect.null
        var contentSelection = CGRect.null
        if isVertical {
            var blockCursor: CGFloat = 0
            for draft in drafts {
                let inlineOffset = lineFlushOffset(
                    for: draft.line,
                    alignment: group.signature.alignment,
                    inlineExtent: flushInlineExtent,
                    isVertical: true
                )
                let anchor = CGPoint(
                    x: -blockCursor,
                    y: inlineOffset - draft.transformedTypography.minY
                )
                let typography = draft.transformedTypography.offsetBy(dx: anchor.x, dy: anchor.y)
                let ink = draft.transformedInk.isNull
                    ? .null : draft.transformedInk.offsetBy(dx: anchor.x, dy: anchor.y)
                let selection = draft.transformedSelection.isNull
                    ? .null : draft.transformedSelection.offsetBy(dx: anchor.x, dy: anchor.y)
                fragments.append(.init(
                    line: draft.line,
                    sourceRange: draft.sourceRange,
                    anchor: anchor,
                    textTransform: draft.transform,
                    typographicBounds: typography,
                    inkBounds: ink,
                    selectedBounds: selection
                ))
                contentTypography = contentTypography.union(typography)
                contentInk = contentInk.union(ink)
                contentSelection = contentSelection.union(selection)
                blockCursor += draft.lineHeight
            }
        } else {
            var blockCursor: CGFloat = 0
            for draft in drafts {
                let inlineOffset = lineFlushOffset(
                    for: draft.line,
                    alignment: group.signature.alignment,
                    inlineExtent: flushInlineExtent,
                    isVertical: false
                )
                let anchor = CGPoint(
                    x: inlineOffset - draft.transformedTypography.minX,
                    y: -draft.transformedTypography.minY + blockCursor
                )
                let typography = draft.transformedTypography.offsetBy(dx: anchor.x, dy: anchor.y)
                let ink = draft.transformedInk.isNull
                    ? .null : draft.transformedInk.offsetBy(dx: anchor.x, dy: anchor.y)
                let selection = draft.transformedSelection.isNull
                    ? .null : draft.transformedSelection.offsetBy(dx: anchor.x, dy: anchor.y)
                fragments.append(.init(
                    line: draft.line,
                    sourceRange: draft.sourceRange,
                    anchor: anchor,
                    textTransform: draft.transform,
                    typographicBounds: typography,
                    inkBounds: ink,
                    selectedBounds: selection
                ))
                contentTypography = contentTypography.union(typography)
                contentInk = contentInk.union(ink)
                contentSelection = contentSelection.union(selection)
                blockCursor += draft.lineHeight
            }
        }

        if contentTypography.isNull {
            contentTypography = CGRect(x: 0, y: 0, width: 1, height: 1)
        }
        // 縦組みは最初の列を右端にする。全フラグメントへ同じ正規化を掛けるので、
        // 描画・タイポグラフィ・インクの座標が分岐しない。
        // インライン軸は各行のflush位置を保持する。正規化するのは列／行が積まれる
        // ブロック軸だけで、短い行を再び左上へ戻さない。
        let normalization = isVertical
            ? CGPoint(x: -contentTypography.minX, y: 0)
            : CGPoint(x: 0, y: -contentTypography.minY)
        if normalization != .zero {
            fragments = fragments.map { fragment in
                TextLayoutResult.LineFragment(
                    line: fragment.line,
                    sourceRange: fragment.sourceRange,
                    anchor: CGPoint(
                        x: fragment.anchor.x + normalization.x,
                        y: fragment.anchor.y + normalization.y
                    ),
                    textTransform: fragment.textTransform,
                    typographicBounds: fragment.typographicBounds.offsetBy(
                        dx: normalization.x,
                        dy: normalization.y
                    ),
                    inkBounds: fragment.inkBounds.isNull ? .null : fragment.inkBounds.offsetBy(
                        dx: normalization.x,
                        dy: normalization.y
                    ),
                    selectedBounds: fragment.selectedBounds.isNull ? .null : fragment.selectedBounds.offsetBy(
                        dx: normalization.x,
                        dy: normalization.y
                    )
                )
            }
            contentTypography = contentTypography.offsetBy(dx: normalization.x, dy: normalization.y)
            if !contentInk.isNull {
                contentInk = contentInk.offsetBy(dx: normalization.x, dy: normalization.y)
            }
            if !contentSelection.isNull {
                contentSelection = contentSelection.offsetBy(dx: normalization.x, dy: normalization.y)
            }
        }

        let inline = CGFloat(max(1, group.signature.inlineExtent))
        let block = CGFloat(max(1, group.signature.blockExtent))
        let autoWidth = max(1, ceil(contentTypography.maxX))
        let autoHeight = max(1, ceil(contentTypography.maxY))
        let size: CGSize
        if isVertical {
            size = switch group.signature.wrapMode {
            case .noWrap: CGSize(width: autoWidth, height: autoHeight)
            case .fixedInlineExtent: CGSize(width: autoWidth, height: inline)
            case .fixedSize: CGSize(width: block, height: inline)
            }
        } else {
            size = switch group.signature.wrapMode {
            case .noWrap: CGSize(width: autoWidth, height: autoHeight)
            case .fixedInlineExtent: CGSize(width: inline, height: autoHeight)
            case .fixedSize: CGSize(width: inline, height: block)
            }
        }
        let drawOffset = blockAlignmentOffset(
            alignment: group.signature.alignment,
            isVertical: isVertical,
            container: size,
            content: contentTypography
        )
        var ink = contentInk.isNull ? .null : contentInk.offsetBy(
            dx: drawOffset.x,
            dy: drawOffset.y
        )
        let clip: CGRect? = group.signature.wrapMode == .fixedSize
            ? CGRect(origin: .zero, size: size) : nil
        if let clip, !ink.isNull { ink = ink.intersection(clip) }
        let typography = CGRect(origin: .zero, size: size)
        let allTypography = group.spans.allSatisfy { $0.style.boundary == .typographic }
        var selectionBounds = allTypography
            ? typography
            : (contentSelection.isNull ? .null : contentSelection.offsetBy(
                dx: drawOffset.x,
                dy: drawOffset.y
            ))
        if let clip, !selectionBounds.isNull { selectionBounds = selectionBounds.intersection(clip) }
        if selectionBounds.isNull || selectionBounds.isEmpty {
            let anchor = CGPoint(
                x: min(max(0, drawOffset.x + contentTypography.minX), max(0, size.width - 1)),
                y: min(max(0, drawOffset.y + contentTypography.minY), max(0, size.height - 1))
            )
            selectionBounds = CGRect(origin: anchor, size: CGSize(width: 1, height: 1))
        }
        let firstBaseline = fragments.first.map {
            isVertical ? $0.anchor.x + drawOffset.x : $0.anchor.y + drawOffset.y
        } ?? 0
        return TextLayoutResult.Box(
            lines: fragments,
            origin: .zero,
            size: size,
            clip: clip,
            drawOffset: drawOffset,
            typographicBounds: typography,
            inkBounds: ink.isNull ? .zero : ink,
            selectedBounds: selectionBounds,
            firstBaseline: firstBaseline
        )
    }

    private static func lineRanges(
        in attributed: NSAttributedString,
        typesetter: CTTypesetter,
        signature: TextLayoutSignature,
        contentStart: Int,
        profile: TextContextualBreakProfile?
    ) -> [NSRange] {
        let string = attributed.string as NSString
        let length = string.length
        guard length > 0 else { return [NSRange(location: 0, length: 0)] }
        let inline = CGFloat(max(1, signature.inlineExtent))
        let candidates = profile?.paragraphs
            .flatMap(\.candidates)
            .map { TextContextualBreakCandidate(
                location: $0.location - contentStart,
                priority: $0.priority
            ) }
            .filter { $0.location > 0 && $0.location < length } ?? []
        var result: [NSRange] = []
        var paragraphStart = 0
        while paragraphStart <= length {
            let searchRange = NSRange(location: paragraphStart, length: length - paragraphStart)
            let newlineLocation = string.rangeOfCharacter(
                from: .newlines,
                options: [],
                range: searchRange
            ).location
            let paragraphEnd = newlineLocation == NSNotFound ? length : newlineLocation
            appendLineRanges(
                paragraphStart..<paragraphEnd,
                to: &result,
                string: string,
                typesetter: typesetter,
                signature: signature,
                usesContextualWrapping: signature.usesContextualWrapping && profile != nil,
                inline: inline,
                candidates: candidates
            )
            guard newlineLocation != NSNotFound else { break }
            let newlineRange = string.rangeOfComposedCharacterSequence(at: newlineLocation)
            paragraphStart = NSMaxRange(newlineRange)
            if paragraphStart == length {
                result.append(NSRange(location: length, length: 0))
                break
            }
        }
        return result
    }

    private static func appendLineRanges(
        _ paragraph: Range<Int>,
        to result: inout [NSRange],
        string: NSString,
        typesetter: CTTypesetter,
        signature: TextLayoutSignature,
        usesContextualWrapping: Bool,
        inline: CGFloat,
        candidates: [TextContextualBreakCandidate]
    ) {
        guard !paragraph.isEmpty else {
            result.append(NSRange(location: paragraph.lowerBound, length: 0))
            return
        }
        if signature.wrapMode == .noWrap {
            result.append(NSRange(
                location: paragraph.lowerBound,
                length: paragraph.count
            ))
            return
        }
        var start = paragraph.lowerBound
        while start < paragraph.upperBound {
            var count: Int
            if usesContextualWrapping {
                count = min(
                    CTTypesetterSuggestLineBreak(typesetter, start, inline),
                    paragraph.upperBound - start
                )
            } else {
                count = min(
                    CTTypesetterSuggestClusterBreak(typesetter, start, inline),
                    paragraph.upperBound - start
                )
            }
            if count <= 0 {
                count = min(
                    CTTypesetterSuggestClusterBreak(typesetter, start, inline),
                    paragraph.upperBound - start
                )
            }
            if count <= 0 {
                count = max(1, NSMaxRange(string.rangeOfComposedCharacterSequence(at: start)) - start)
            }
            let nativeEnd = min(paragraph.upperBound, start + count)
            let end: Int
            if usesContextualWrapping {
                end = preferredContextualBreak(
                    from: start,
                    nativeEnd: nativeEnd,
                    inline: inline,
                    typesetter: typesetter,
                    candidates: candidates
                )
            } else {
                end = nativeEnd
            }
            let safeEnd = max(start + 1, min(end, paragraph.upperBound))
            result.append(NSRange(location: start, length: safeEnd - start))
            start = safeEnd
        }
    }

    private static func preferredContextualBreak(
        from start: Int,
        nativeEnd: Int,
        inline: CGFloat,
        typesetter: CTTypesetter,
        candidates: [TextContextualBreakCandidate]
    ) -> Int {
        let viable = candidates.filter { candidate in
            candidate.location > start && candidate.location <= nativeEnd
        }
        var bestEnd = nativeEnd
        var bestScore: CGFloat = 38
        for candidate in viable {
            let range = CFRange(
                location: start,
                length: candidate.location - start
            )
            let line = CTTypesetterCreateLine(typesetter, range)
            let advance = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            let fill = min(1, max(0, advance / max(1, inline)))
            // 文節候補が行の半分にも届かない場合は、通常のUnicode改行を優先する。
            guard fill >= 0.5 || candidate.priority < 0 else { continue }
            let legalCount = CTTypesetterSuggestLineBreak(
                typesetter,
                start,
                max(1, advance + 0.25)
            )
            guard legalCount == candidate.location - start else { continue }
            let raggedness = (1 - fill) * (1 - fill) * 100
            let score = raggedness + CGFloat(candidate.priority)
            if score < bestScore {
                bestScore = score
                bestEnd = candidate.location
            }
        }
        return bestEnd
    }

    /// 日本語と欧文の境目の直前の字に、字の大きさの 1/8 を送りとして足す。
    private static func applyJapaneseLatinSpacing(to attributed: NSMutableAttributedString) {
        let string = attributed.string as NSString
        var previous: (range: NSRange, scalar: Unicode.Scalar)?
        var gaps: [NSRange] = []
        string.enumerateSubstrings(in: NSRange(location: 0, length: string.length),
                                   options: .byComposedCharacterSequences) { cluster, range, _, _ in
            guard let scalar = cluster?.unicodeScalars.first else { return }
            if let previous, JapaneseLatinSpacing.spaces(between: previous.scalar, and: scalar) {
                gaps.append(previous.range)
            }
            previous = (range, scalar)
        }
        for range in gaps {
            let attributes = attributed.attributes(at: range.location, effectiveRange: nil) as NSDictionary
            guard let font = coreTextFont(in: attributes) else { continue }
            let gap = JapaneseLatinSpacing.amount * CTFontGetSize(font)
            let kern = (attributes[NSAttributedString.Key.kern] as? NSNumber)?.doubleValue ?? 0
            attributed.addAttributes([.kern: kern + gap, .walavideoJapaneseLatinGap: gap], range: range)
        }
    }

    private static func makeLine(
        typesetter: CTTypesetter,
        attributed: NSAttributedString,
        range: NSRange
    ) -> CTLine {
        guard range.length > 0 else {
            let attributes: [NSAttributedString.Key: Any]
            if attributed.length > 0 {
                attributes = attributed.attributes(
                    at: min(range.location, attributed.length - 1),
                    effectiveRange: nil
                )
            } else {
                attributes = [:]
            }
            return CTLineCreateWithAttributedString(NSAttributedString(string: "", attributes: attributes))
        }
        let line = CTTypesetterCreateLine(
            typesetter,
            CFRange(location: range.location, length: range.length)
        )
        // Core Text は、行末の境目の八分空きを行に残さない。
        let last = (attributed.string as NSString).rangeOfComposedCharacterSequence(at: range.upperBound - 1)
        guard let gap = (attributed.attribute(.walavideoJapaneseLatinGap, at: last.location, effectiveRange: nil)
                as? NSNumber)?.doubleValue else { return line }
        let trimmed = NSMutableAttributedString(attributedString: attributed)
        let kern = (attributed.attribute(.kern, at: last.location, effectiveRange: nil) as? NSNumber)?.doubleValue ?? 0
        trimmed.addAttribute(.kern, value: kern - gap, range: last)
        trimmed.removeAttribute(.walavideoJapaneseLatinGap, range: last)
        return CTTypesetterCreateLine(CTTypesetterCreateWithAttributedString(trimmed),
                                      CFRange(location: range.location, length: range.length))
    }

    private static func fallbackMetrics(
        in group: SpanGroup
    ) -> (ascent: CGFloat, descent: CGFloat, leading: CGFloat) {
        let style = group.spans.first?.style ?? TextSpanStyle()
        let font = TextFontCatalog.resolvedFont(
            style.font,
            size: style.fontSize,
            axes: style.variationAxes
        ).font
        guard let font else {
            return (CGFloat(style.fontSize), 0, 0)
        }
        return (CTFontGetAscent(font), CTFontGetDescent(font), CTFontGetLeading(font))
    }

    private static func effectiveLineHeight(
        for range: TextUTF16Range,
        in group: SpanGroup
    ) -> CGFloat {
        let matching = group.spans.filter {
            range.length == 0
                ? $0.range.location <= range.location && range.location <= $0.range.upperBound
                : $0.range.intersects(range)
        }
        return CGFloat(max(
            0.01,
            (matching.isEmpty ? group.spans : matching)
                .map(\.style.effectiveStaticLineHeight)
                .max() ?? 1
        ))
    }

    private static func lineSelectionBounds(
        _ line: CTLine,
        localLineRange: NSRange,
        contentStart: Int,
        group: SpanGroup,
        typographicBounds: CGRect
    ) -> CGRect {
        let globalLineRange = NSRange(
            location: contentStart + localLineRange.location,
            length: localLineRange.length
        )
        var result = CGRect.null
        for span in group.spans {
            let intersection = NSIntersectionRange(
                NSRange(location: span.range.location, length: span.range.length),
                globalLineRange
            )
            guard intersection.length > 0 else { continue }
            let local = NSRange(
                location: intersection.location - contentStart,
                length: intersection.length
            )
            switch span.style.boundary {
            case .typographic:
                var lowerSecondary: CGFloat = 0
                var upperSecondary: CGFloat = 0
                let lower = CTLineGetOffsetForStringIndex(
                    line,
                    local.location,
                    &lowerSecondary
                )
                let upper = CTLineGetOffsetForStringIndex(
                    line,
                    NSMaxRange(local),
                    &upperSecondary
                )
                let offsets = [lower, lowerSecondary, upper, upperSecondary]
                let minimum = offsets.min() ?? lower
                let maximum = offsets.max() ?? upper
                result = result.union(CGRect(
                    x: minimum,
                    y: typographicBounds.minY,
                    width: max(1, maximum - minimum),
                    height: typographicBounds.height
                ))
            case .ink:
                result = result.union(lineInkBounds(line, stringRange: local))
            }
        }
        return result
    }

    fileprivate static func lineInkBounds(
        _ line: CTLine,
        stringRange targetStringRange: NSRange? = nil,
        slices: [TextLayoutResult.ShapedCharacter.RunSlice]? = nil
    ) -> CGRect {
        var result = CGRect.null
        // Shaped characters already carry the ranges selected from each run, in glyph order.
        let slicesByRun = slices.map { Dictionary(grouping: $0, by: { ObjectIdentifier($0.run) }) }
        let runs = (CTLineGetGlyphRuns(line) as? [CTRun] ?? [])
        for run in runs {
            let attributes = CTRunGetAttributes(run) as NSDictionary
            if let color = attributes[NSAttributedString.Key.foregroundColor] as? NSColor,
               color.alphaComponent <= 0,
               attributes[NSAttributedString.Key.strokeColor] == nil {
                continue
            }
            let glyphRanges: [CFRange]
            if let slicesByRun {
                glyphRanges = slicesByRun[ObjectIdentifier(run)]?.map(\.range) ?? []
            } else {
                glyphRanges = selectedGlyphRanges(in: run, stringRange: targetStringRange)
            }
            guard !glyphRanges.isEmpty else { continue }
            let font = coreTextFont(in: attributes)
            let originOffset = verticalEmojiOriginOffset(for: run, in: line)
            for glyphRange in glyphRanges {
                let glyphOutline = glyphPath(
                    for: run,
                    glyphRange: glyphRange,
                    attributes: attributes
                )
                let normalizesOrigin = (attributes[NSAttributedString.Key.walavideoNormalizesVerticalEmojiOrigin]
                    as? NSNumber)?.boolValue == true
                var bounds = glyphOutline?.boundingBoxOfPath
                    ?? (normalizesOrigin ? perGlyphImageBounds(of: run, glyphRange: glyphRange)
                                         : CTRunGetImageBounds(run, nil, glyphRange))
                if !bounds.isNull, !bounds.isEmpty,
                   let width = attributes[NSAttributedString.Key.strokeWidth] as? NSNumber,
                   let font {
                    let expansion = abs(CGFloat(width.doubleValue)) / 100 * CTFontGetSize(font) / 2
                    bounds = bounds.insetBy(dx: -expansion, dy: -expansion)
                }
                if !bounds.isNull, !bounds.isEmpty {
                    bounds = bounds.offsetBy(dx: originOffset.x, dy: originOffset.y)
                }
                if !bounds.isNull, !bounds.isEmpty { result = result.union(bounds) }
            }

            for decoration in decorationRects(
                for: run,
                in: line,
                stringRange: targetStringRange
            ) {
                result = result.union(decoration.offsetBy(
                    dx: originOffset.x,
                    dy: originOffset.y
                ))
            }
        }
        return result
    }

    private static func selectedGlyphRanges(
        in run: CTRun,
        stringRange: NSRange?
    ) -> [CFRange] {
        let glyphCount = CTRunGetGlyphCount(run)
        guard glyphCount > 0 else { return [] }
        guard let stringRange else {
            return [CFRange(location: 0, length: glyphCount)]
        }
        let selected = glyphStringRanges(in: run).compactMap { glyph in
            NSIntersectionRange(glyph.range, stringRange).length > 0 ? glyph.index : nil
        }
        guard let first = selected.first else { return [] }
        var result: [CFRange] = []
        var start = first
        var previous = first
        for index in selected.dropFirst() {
            if index != previous + 1 {
                result.append(CFRange(location: start, length: previous - start + 1))
                start = index
            }
            previous = index
        }
        result.append(CFRange(location: start, length: previous - start + 1))
        return result
    }

    private static func lineFlushOffset(
        for line: CTLine,
        alignment: WalavideoCore.TextAlignment,
        inlineExtent: CGFloat,
        isVertical: Bool
    ) -> CGFloat {
        let index = isVertical ? alignment.verticalIndex : alignment.horizontalIndex
        let flush = CGFloat(index) / 2
        return CGFloat(CTLineGetPenOffsetForFlush(
            line,
            flush,
            max(1, inlineExtent)
        ))
    }

    private static func blockAlignmentOffset(
        alignment: WalavideoCore.TextAlignment,
        isVertical: Bool,
        container: CGSize,
        content: CGRect
    ) -> CGPoint {
        let remainingX = container.width - content.width
        let remainingY = container.height - content.height
        if isVertical {
            let targetX: CGFloat = switch alignment.horizontalIndex {
            case 1: remainingX / 2
            case 2: remainingX
            default: 0
            }
            return CGPoint(x: targetX - content.minX, y: 0)
        }
        let targetY: CGFloat = switch alignment.verticalIndex {
        case 1: remainingY / 2
        case 2: remainingY
        default: 0
        }
        return CGPoint(x: 0, y: targetY - content.minY)
    }

    private static func contextualProfile(for spec: TextSpec) -> TextContextualBreakProfile? {
        guard spec.spans.contains(where: { $0.style.usesContextualWrapping }) else { return nil }
        let fingerprint = TextContextualBreakAnalyzer.fingerprint(spec.content)
        if let stored = spec.contextualBreakProfile,
           stored.contentFingerprint == fingerprint {
            return stored
        }
        return TextContextualBreakAnalyzer.analyze(spec.content)
    }

    private static func apply(
        _ style: TextSpanStyle,
        to attributed: NSMutableAttributedString,
        range: NSRange,
        isVertical: Bool
    ) {
        let resolved = TextFontCatalog.resolvedFont(
            style.font,
            size: style.fontSize,
            axes: style.variationAxes
        )
        guard let resolvedFont = resolved.font else { return }
        let font = resolved.isMissing
            ? resolvedFont
            : fontWithoutCascade(resolvedFont, size: style.fontSize)
        let paragraph = NSMutableParagraphStyle()
        // 揃えは各CTLineへCTLineGetPenOffsetForFlushで一度だけ適用する。
        paragraph.alignment = .natural
        paragraph.lineBreakMode = switch (style.wrapMode, style.usesContextualWrapping) {
        case (.noWrap, _): .byClipping
        case (_, true): .byWordWrapping
        case (_, false): .byCharWrapping
        }
        paragraph.lineBreakStrategy = []
        let lineHeight = CGFloat(style.effectiveStaticLineHeight)
        paragraph.minimumLineHeight = lineHeight
        paragraph.maximumLineHeight = lineHeight

        var attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            .kern: style.letterSpacing,
            .paragraphStyle: paragraph,
            NSAttributedString.Key(kCTVerticalFormsAttributeName as String): isVertical,
            // 通常文字と装飾線の描画元は白。
            .walavideoDecorationColor: NSColor.white,
        ]
        if resolved.isMissing {
            attributes[.foregroundColor] = NSColor.clear
        } else {
            attributes[.foregroundColor] = NSColor.white
            if style.syntheticItalic {
                // `.obliqueness` は Core Text のネイティブ描画経路には便利だが、
                // glyph path を使う枠線・インク境界経路とは反映タイミングがずれる。
                // Walavi の擬似イタリックは glyph path 生成時に同じ 14° シアーを
                // 一度だけ合成し、プレビュー・書き出し・境界で完全に共有する。
                attributes[.walavideoSyntheticItalic] = true
            }
            if style.syntheticBold {
                let strokePercent = 4.0
                attributes[.strokeWidth] = -strokePercent
                attributes[.strokeColor] = NSColor.white
            }
            attributes[.underlineStyle] = style.isUnderlined ? NSUnderlineStyle.single.rawValue : 0
            attributes[.strikethroughStyle] = style.isStruckThrough ? NSUnderlineStyle.single.rawValue : 0
        }
        attributed.addAttributes(attributes, range: range)
    }

    private static func validateGlyphCoverage(
        in attributed: NSMutableAttributedString,
        group: SpanGroup,
        contentStart: Int,
        isVertical: Bool
    ) {
        let string = attributed.string as NSString
        var coverage: [TextTypography: [String: Bool]] = [:]
        var resolvedFonts: [TextTypography: CTFont] = [:]
        var spanIndex = 0
        var location = 0
        while location < string.length {
            let range = string.rangeOfComposedCharacterSequence(at: location)
            let cluster = string.substring(with: range)
            let globalLocation = contentStart + location
            location = NSMaxRange(range)
            while spanIndex < group.spans.count,
                  group.spans[spanIndex].range.upperBound <= globalLocation {
                spanIndex += 1
            }
            guard spanIndex < group.spans.count,
                  group.spans[spanIndex].range.location <= globalLocation,
                  let character = cluster.first, !character.isNewline else { continue }
            let typography = group.spans[spanIndex].style.typography
            let font: CTFont
            if let cached = resolvedFonts[typography] {
                font = cached
            } else {
                let resolved = TextFontCatalog.resolvedFont(
                    typography.font, size: typography.fontSize, axes: typography.variationAxes
                )
                guard !resolved.isMissing, let installed = resolved.font else { continue }
                font = fontWithoutCascade(installed, size: typography.fontSize)
                resolvedFonts[typography] = font
            }
            let isEmoji = TextCharacterKind.emoji.matches(character)
            let contains = coverage[typography]?[cluster] ?? (isEmoji
                ? fontContainsEmojiSequence(font, string: cluster)
                : fontContainsSequence(font, string: cluster))
            coverage[typography, default: [:]][cluster] = contains
            if !contains {
                applyMissingGlyph(to: attributed, range: range, baseString: cluster, font: font)
            }
            guard isEmoji else { continue }
            if isVertical, !(CTFontCopyPostScriptName(font) as String).hasPrefix("AppleColorEmoji") {
                attributed.addAttribute(.walavideoNormalizesVerticalEmojiOrigin, value: true, range: range)
            }
            if CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs) {
                attributed.removeAttribute(.strokeWidth, range: range)
                attributed.removeAttribute(.strokeColor, range: range)
                attributed.removeAttribute(.foregroundColor, range: range)
            }
        }
    }

    private static func applyMissingGlyph(
        to attributed: NSMutableAttributedString,
        range: NSRange,
        baseString: String,
        font: CTFont
    ) {
        attributed.addAttribute(
            NSAttributedString.Key(kCTFontAttributeName as String),
            value: font,
            range: range
        )
        // kCTVerticalFormsAttributeName が true のまま glyph 0 を渡すと、Core Text は
        // 指定フォントではなく縦組み用の日本語インターフェースフォントへ置換する。
        // 未収録文字は横組みと同じ「指定フォント自身の豆腐」に固定する。
        attributed.addAttribute(
            NSAttributedString.Key(kCTVerticalFormsAttributeName as String),
            value: false,
            range: range
        )
        guard let glyphInfo = CTGlyphInfoCreateWithGlyph(0, font, baseString as CFString) else {
            return
        }
        attributed.addAttribute(
            NSAttributedString.Key(kCTGlyphInfoAttributeName as String),
            value: glyphInfo,
            range: range
        )
    }

    private static func fontWithoutCascade(_ font: CTFont, size: Double) -> CTFont {
        let descriptor = CTFontCopyFontDescriptor(font)
        let withoutCascade = CTFontDescriptorCreateCopyWithAttributes(
            descriptor,
            [kCTFontCascadeListAttribute: []] as CFDictionary
        )
        return CTFontCreateWithFontDescriptor(withoutCascade, CGFloat(size), nil)
    }

    /// UTF-16コード単位ではなく Core Text の実シェーピング結果で書記素全体の収録を判定する。
    private static func fontContainsSequence(_ font: CTFont, string: String) -> Bool {
        let attributed = NSAttributedString(
            string: string,
            attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]
        )
        let line = CTLineCreateWithAttributedString(attributed)
        let expectedName = CTFontCopyPostScriptName(font) as String
        var glyphCount = 0
        for run in (CTLineGetGlyphRuns(line) as? [CTRun] ?? []) {
            let attributes = CTRunGetAttributes(run) as NSDictionary
            guard let rawFont = attributes[NSAttributedString.Key(kCTFontAttributeName as String)] else {
                return false
            }
            let fontValue = rawFont as CFTypeRef
            guard CFGetTypeID(fontValue) == CTFontGetTypeID() else { return false }
            let runFont = unsafeDowncast(rawFont as AnyObject, to: CTFont.self)
            guard CTFontCopyPostScriptName(runFont) as String == expectedName else { return false }
            let count = CTRunGetGlyphCount(run)
            guard count > 0 else { continue }
            var glyphs = Array(repeating: CGGlyph(), count: count)
            CTRunGetGlyphs(run, CFRange(location: 0, length: 0), &glyphs)
            guard !glyphs.contains(0) else { return false }
            glyphCount += count
        }
        return glyphCount > 0
    }

    private static func fontContainsEmojiSequence(_ font: CTFont, string: String) -> Bool {
        guard fontContainsSequence(font, string: string) else { return false }
        let attributed = NSAttributedString(
            string: string,
            attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]
        )
        let glyphCount = (CTLineGetGlyphRuns(CTLineCreateWithAttributedString(attributed)) as? [CTRun] ?? [])
            .reduce(0) { $0 + CTRunGetGlyphCount($1) }
        let scalars = Array(string.unicodeScalars)
        let isRegionalFlag = scalars.count == 2 && scalars.allSatisfy {
            (0x1F1E6...0x1F1FF).contains($0.value)
        }
        let requiresSingleGlyph = isRegionalFlag || (scalars.count > 1 && scalars.contains {
            $0.value == 0x200D || $0.value == 0x20E3 || $0.value == 0xFE0F
                || (0x1F3FB...0x1F3FF).contains($0.value)
                || (0xE0020...0xE007F).contains($0.value)
        })
        return !requiresSingleGlyph || glyphCount == 1
    }

    private static func nsColor(_ color: OKLCHColor) -> NSColor {
        let rgb = OKLCHConversion.displayRGB(from: color, headroom: 1)
        return NSColor(
            displayP3Red: min(max(rgb.red, 0), 1),
            green: min(max(rgb.green, 0), 1),
            blue: min(max(rgb.blue, 0), 1),
            alpha: min(max(color.alpha, 0), 1)
        )
    }
}
