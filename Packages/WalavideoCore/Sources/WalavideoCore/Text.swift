import CoreGraphics
import Foundation

public enum RightsWatermarkKind: String, Codable, Sendable {
    case text, logo
}

public struct RightsWatermark: Codable, Sendable, Equatable {
    public var kind: RightsWatermarkKind = .text
    public var text = ""
    public var style = TextSpanStyle(font: .defaultText)
    public var logo: MediaRef?
    public var color: OKLCHColor = .white
    public var placement: WatermarkPlacement = .middleCenter
    public var logoSize: CGSize = .zero

    public init() {}
}


/// 保存可能なフォント参照。AppKit のフォントオブジェクトは Core 層へ持ち込まない。
public enum TextFontReference: Codable, Sendable, Equatable, Hashable {
    case system
    case appleColorEmoji
    case postScriptName(String)

    /// 新規テキストが、フォールバックなしでも既定本文を表示できる日本語フォント。
    /// 明示的に保存済みの `.system` はこの値へ読み替えない。
    public static let defaultText: TextFontReference = .postScriptName("HiraginoSans-W3")

    public var storedName: String? {
        switch self {
        case .system: nil
        case .appleColorEmoji: "AppleColorEmoji"
        case let .postScriptName(name): name
        }
    }
}

public struct TextUTF16Range: Codable, Sendable, Equatable, Hashable {
    public var location: Int
    public var length: Int

    public init(location: Int, length: Int) {
        self.location = max(0, location)
        self.length = max(0, length)
    }

    public var upperBound: Int { location + length }

    public func intersects(_ other: TextUTF16Range) -> Bool {
        location < other.upperBound && other.location < upperBound
    }
}

public enum TextAlignment: String, Codable, Sendable, CaseIterable, Hashable {
    case leftTop, centerTop, rightTop
    case leftMiddle, centerMiddle, rightMiddle
    case leftBottom, centerBottom, rightBottom

    public var displayName: String {
        switch self {
        case .leftTop: WStrings.leftTop
        case .centerTop: WStrings.centreTop
        case .rightTop: WStrings.rightTop
        case .leftMiddle: WStrings.leftMiddle
        case .centerMiddle: WStrings.centreMiddle
        case .rightMiddle: WStrings.rightMiddle
        case .leftBottom: WStrings.leftBottom
        case .centerBottom: WStrings.centreBottom
        case .rightBottom: WStrings.rightBottom
        }
    }

    public var horizontalIndex: Int {
        switch self {
        case .leftTop, .leftMiddle, .leftBottom: 0
        case .centerTop, .centerMiddle, .centerBottom: 1
        case .rightTop, .rightMiddle, .rightBottom: 2
        }
    }

    public var verticalIndex: Int {
        switch self {
        case .leftTop, .centerTop, .rightTop: 0
        case .leftMiddle, .centerMiddle, .rightMiddle: 1
        case .leftBottom, .centerBottom, .rightBottom: 2
        }
    }
}

public enum TextWrapMode: String, Codable, Sendable, CaseIterable, Hashable {
    case noWrap
    case fixedInlineExtent
    case fixedSize

    public var displayName: String {
        displayName(isVertical: false)
    }

    public func displayName(isVertical: Bool) -> String {
        switch self {
        case .noWrap: WStrings.noWrapping
        case .fixedInlineExtent: isVertical ? WStrings.fixedHeight : WStrings.fixedWidth
        case .fixedSize: WStrings.fixedSize
        }
    }
}

public enum TextObjectBoundary: String, Codable, Sendable, CaseIterable, Hashable {
    case typographic
    case ink

    public var displayName: String {
        switch self {
        case .typographic: WStrings.typographicBounds
        case .ink: WStrings.inkBounds
        }
    }
}

/// 文字範囲に対して適用できる全テキスト属性。
public struct TextSpanStyle: Codable, Sendable, Equatable, Hashable {
    public var font: TextFontReference
    /// Core Text が返す軸識別子を数値のまま保持する。
    public var variationAxes: [UInt32: Double]
    public var fontSize: Double
    public var usesAutomaticLineHeight: Bool
    /// 加算間隔ではなく、px 単位の絶対行高。
    public var manualLineHeight: Double
    public var letterSpacing: Double
    public var alignment: TextAlignment
    public var wrapMode: TextWrapMode
    public var usesContextualWrapping: Bool
    /// 横書きでは幅、縦書きでは高さ。
    public var inlineExtent: Double
    /// 横書きでは枠の高さ、縦書きでは枠の幅。
    public var blockExtent: Double
    public var boundary: TextObjectBoundary
    public var syntheticBold: Bool
    public var syntheticItalic: Bool
    public var isUnderlined: Bool
    public var isStruckThrough: Bool

    public init(
        font: TextFontReference = .system,
        variationAxes: [UInt32: Double] = [:],
        fontSize: Double = 128,
        usesAutomaticLineHeight: Bool = true,
        manualLineHeight: Double = 166.4,
        letterSpacing: Double = 0,
        alignment: TextAlignment = .leftTop,
        wrapMode: TextWrapMode = .noWrap,
        usesContextualWrapping: Bool = false,
        inlineExtent: Double = 960,
        blockExtent: Double = 540,
        boundary: TextObjectBoundary = .typographic,
        syntheticBold: Bool = false,
        syntheticItalic: Bool = false,
        isUnderlined: Bool = false,
        isStruckThrough: Bool = false
    ) {
        self.font = font
        self.variationAxes = variationAxes
        self.fontSize = max(0.01, fontSize)
        self.usesAutomaticLineHeight = usesAutomaticLineHeight
        self.manualLineHeight = max(0.01, manualLineHeight)
        self.letterSpacing = letterSpacing
        self.alignment = alignment
        self.wrapMode = wrapMode
        self.usesContextualWrapping = usesContextualWrapping
        self.inlineExtent = max(0.01, inlineExtent)
        self.blockExtent = max(0.01, blockExtent)
        self.boundary = boundary
        self.syntheticBold = syntheticBold
        self.syntheticItalic = syntheticItalic
        self.isUnderlined = isUnderlined
        self.isStruckThrough = isStruckThrough
    }

    public var effectiveStaticLineHeight: Double {
        usesAutomaticLineHeight ? fontSize * 1.3 : manualLineHeight
    }

    public var typography: TextTypography {
        get {
            TextTypography(font: font, variationAxes: variationAxes, fontSize: fontSize,
                           syntheticBold: syntheticBold, syntheticItalic: syntheticItalic,
                           isUnderlined: isUnderlined, isStruckThrough: isStruckThrough)
        }
        set {
            font = newValue.font
            variationAxes = newValue.variationAxes
            fontSize = newValue.fontSize
            syntheticBold = newValue.syntheticBold
            syntheticItalic = newValue.syntheticItalic
            isUnderlined = newValue.isUnderlined
            isStruckThrough = newValue.isStruckThrough
        }
    }

    /// 別透明ボックスに分かれる境界を決める属性。
    public var layoutSignature: TextLayoutSignature {
        TextLayoutSignature(
            alignment: alignment,
            wrapMode: wrapMode,
            usesContextualWrapping: usesContextualWrapping,
            inlineExtent: inlineExtent,
            blockExtent: blockExtent
        )
    }
}

public struct TextLayoutSignature: Codable, Sendable, Equatable, Hashable {
    public var alignment: TextAlignment
    public var wrapMode: TextWrapMode
    public var usesContextualWrapping: Bool
    public var inlineExtent: Double
    public var blockExtent: Double
}

public struct TextSpan: Identifiable, Codable, Sendable, Equatable, Hashable {
    public var id: UUID
    public var range: TextUTF16Range
    public var style: TextSpanStyle

    public init(id: UUID = UUID(), range: TextUTF16Range, style: TextSpanStyle) {
        self.id = id
        self.range = range
        self.style = style
    }
}

public struct TextPartCustomization: Identifiable, Codable, Sendable, Equatable, Hashable {
    public let id: UUID
    public var range: TextUTF16Range
    public var typography: TextTypography?
    public var effects: [VideoEffect]

    public init(id: UUID = UUID(), range: TextUTF16Range,
                typography: TextTypography? = nil, effects: [VideoEffect] = []) {
        self.id = id
        self.range = range
        self.typography = typography
        self.effects = effects
    }
}

/// Natural Language が本文の意味構造から求めた、幅に依存しない改行候補。
/// 実際に採用する位置は、その時点のフォントと論理折り返し寸法を使って
/// TextLayoutEngine が Core Text の合法な改行位置から選ぶ。
public struct TextContextualBreakCandidate: Codable, Sendable, Equatable, Hashable {
    public var location: Int
    public var priority: Int

    public init(location: Int, priority: Int) {
        self.location = max(0, location)
        self.priority = priority
    }
}

public struct TextContextualParagraphProfile: Codable, Sendable, Equatable, Hashable {
    public var range: TextUTF16Range
    public var candidates: [TextContextualBreakCandidate]

    public init(range: TextUTF16Range, candidates: [TextContextualBreakCandidate]) {
        self.range = range
        self.candidates = candidates
    }
}

public struct TextContextualBreakProfile: Codable, Sendable, Equatable, Hashable {
    public var contentFingerprint: String
    public var paragraphs: [TextContextualParagraphProfile]

    public init(
        contentFingerprint: String,
        paragraphs: [TextContextualParagraphProfile]
    ) {
        self.contentFingerprint = contentFingerprint
        self.paragraphs = paragraphs
    }
}

public struct TextSpec: Codable, Sendable, Equatable, Hashable {
    public var content: String
    public var spans: [TextSpan]
    public var characterGroups: [TextCharacterGroup]
    public var partCustomizations: [TextPartCustomization] = []
    /// 本文が空のときも次の入力書式を失わない。
    public var typingStyle: TextSpanStyle
    /// 書字方向は文字範囲ではなくテキストオブジェクト全体で一つだけ持つ。
    public var isVertical: Bool
    /// 日本語と英数字の境目に、Apple の標準と同じ八分空き(1/8 em)を入れる。
    public var spacesJapaneseLatin = true
    /// 本文から導出した保存可能な改行候補。本文変更時は一旦破棄する。
    public var contextualBreakProfile: TextContextualBreakProfile?
    /// The file the body was read from, kept so that a folder's row can find it again.
    public var sourceFileBookmark: Data?
    /// True when the body was read from a subtitle file and shows the line of each moment. A body
    /// typed by hand is shown as written.
    public var isTimedSubtitle = false
    /// The layer number whose voice's subtitle the body shows, as a tachie's mouth follows its
    /// monitored layer. Nil shows the text's own body.
    public var voiceMonitorLayer: Int?
    /// While monitoring, keeps showing the last subtitle line through the gap between two objects
    /// on the monitored layer, when that gap is at most `maximumGapFillSeconds`.
    public var fillsGaps = false
    public var maximumGapFillSeconds = 1.0

    public init(
        content: String = WStrings.text,
        style: TextSpanStyle = TextSpanStyle(font: .defaultText),
        isVertical: Bool = false
    ) {
        self.content = content
        var emoji = style.typography
        emoji.font = .appleColorEmoji
        emoji.variationAxes = [:]
        characterGroups = [TextCharacterGroup(kinds: [.emoji], typography: emoji)]
        typingStyle = style
        self.isVertical = isVertical
        contextualBreakProfile = nil
        voiceMonitorLayer = nil
        spans = [TextSpan(
            range: TextUTF16Range(location: 0, length: content.utf16.count),
            style: style
        )]
        setVertical(isVertical)
    }

    public mutating func setVertical(_ value: Bool) {
        isVertical = value
    }

    public static func defaultValue(
        projectSize: CGSize = CGSize(width: 1920, height: 1080),
        font: TextFontReference = .defaultText,
        content: String = WStrings.text
    ) -> TextSpec {
        TextSpec(content: content, style: TextSpanStyle(
            font: font,
            inlineExtent: max(1, projectSize.width / 2),
            blockExtent: max(1, projectSize.height / 2)
        ))
    }

    public var fullRange: TextUTF16Range {
        TextUTF16Range(location: 0, length: content.utf16.count)
    }

    public func characterGroup(matching character: Character) -> TextCharacterGroup? {
        characterGroups.first { group in
            group.kinds.contains { $0.matches(character) }
        }
    }

    /// Resolve typography before shaping while retaining the span's paragraph layout and boundary.
    public var shapingSpans: [TextSpan] {
        let ordered = spans.filter { $0.range.length > 0 }.sorted { $0.range.location < $1.range.location }
        let customTypography = partCustomizations.compactMap { customization in
            customization.typography.map { (range: customization.range, typography: $0) }
        }
        guard !characterGroups.isEmpty || !customTypography.isEmpty else { return ordered }
        let string = content as NSString
        var resolved: [TextSpan] = []
        var typographyByCharacter: [Character: TextTypography] = [:]
        var ungrouped: Set<Character> = []
        for span in ordered {
            var location = max(0, span.range.location)
            while location < min(span.range.upperBound, string.length) {
                let cluster = string.rangeOfComposedCharacterSequence(at: location)
                let length = min(NSMaxRange(cluster), span.range.upperBound) - location
                var style = span.style
                let range = TextUTF16Range(location: location, length: length)
                if let typography = customTypography.last(where: { $0.range.intersects(range) })?.typography {
                    style.typography = typography
                } else if let character = string.substring(with: cluster).first, !ungrouped.contains(character) {
                    if let cached = typographyByCharacter[character] {
                        style.typography = cached
                    } else if let group = characterGroup(matching: character) {
                        typographyByCharacter[character] = group.typography
                        style.typography = group.typography
                    } else {
                        ungrouped.insert(character)
                    }
                }
                if let last = resolved.last, last.id == span.id,
                   last.range.upperBound == location, last.style == style {
                    resolved[resolved.count - 1].range.length += length
                } else {
                    resolved.append(TextSpan(id: span.id, range: range, style: style))
                }
                location += length
            }
        }
        return resolved
    }

    public func normalizedSelection(_ proposed: TextUTF16Range) -> TextUTF16Range {
        let ns = content as NSString
        let boundedLocation = min(max(0, proposed.location), ns.length)
        let boundedEnd = min(max(boundedLocation, proposed.upperBound), ns.length)
        guard boundedLocation < boundedEnd else {
            return TextUTF16Range(location: boundedLocation, length: 0)
        }
        let lower = ns.rangeOfComposedCharacterSequence(at: boundedLocation)
        let upper = ns.rangeOfComposedCharacterSequence(at: boundedEnd - 1)
        return TextUTF16Range(
            location: lower.location,
            length: NSMaxRange(upper) - lower.location
        )
    }

    @discardableResult
    public mutating func addPartCustomization(in proposedRange: TextUTF16Range) -> UUID? {
        let range = normalizedSelection(proposedRange)
        guard range.length > 0 else { return nil }
        let customization = TextPartCustomization(range: range)
        partCustomizations.append(customization)
        return customization.id
    }

    /// 範囲を分割して書式を変更する。返値は「新範囲ID: 複製元ID」。
    @discardableResult
    public mutating func updateStyles(
        in proposedRange: TextUTF16Range,
        mergeAdjacent: Bool = true,
        _ update: (inout TextSpanStyle) -> Void
    ) -> [UUID: UUID] {
        let selected = normalizedSelection(proposedRange)
        let target = selected.length == 0 ? fullRange : selected
        guard target.length > 0 else {
            update(&typingStyle)
            spans = []
            return [:]
        }

        var result: [TextSpan] = []
        var clones: [UUID: UUID] = [:]
        for span in spans.sorted(by: { $0.range.location < $1.range.location }) {
            guard span.range.intersects(target) else {
                result.append(span)
                continue
            }
            let intersectionStart = max(span.range.location, target.location)
            let intersectionEnd = min(span.range.upperBound, target.upperBound)
            if span.range.location < intersectionStart {
                result.append(TextSpan(
                    id: span.id,
                    range: TextUTF16Range(
                        location: span.range.location,
                        length: intersectionStart - span.range.location
                    ),
                    style: span.style
                ))
            }
            var changedStyle = span.style
            update(&changedStyle)
            let changedID = span.range.location == intersectionStart ? span.id : UUID()
            if changedID != span.id { clones[changedID] = span.id }
            result.append(TextSpan(
                id: changedID,
                range: TextUTF16Range(
                    location: intersectionStart,
                    length: intersectionEnd - intersectionStart
                ),
                style: changedStyle
            ))
            if intersectionEnd < span.range.upperBound {
                let trailingID = UUID()
                clones[trailingID] = span.id
                result.append(TextSpan(
                    id: trailingID,
                    range: TextUTF16Range(
                        location: intersectionEnd,
                        length: span.range.upperBound - intersectionEnd
                    ),
                    style: span.style
                ))
            }
        }
        spans = result.sorted { $0.range.location < $1.range.location }
        if target == fullRange {
            update(&typingStyle)
        }
        if mergeAdjacent { _ = mergeAdjacentSpans() }
        return clones
    }

    public static func difference(from old: String, to new: String) -> (
        range: TextUTF16Range,
        replacement: String
    ) {
        // 書式モデルは拡張書記素境界へ正規化するため、差分も Character 境界で作る。
        // UTF-16コード単位で共通部分を削ると、結合文字やZWJ列の途中だけを置換し、
        // モデル側で範囲だけが書記素全体へ広がって文字を壊してしまう。
        var oldStart = old.startIndex
        var newStart = new.startIndex
        while oldStart != old.endIndex,
              newStart != new.endIndex,
              old[oldStart] == new[newStart] {
            old.formIndex(after: &oldStart)
            new.formIndex(after: &newStart)
        }

        var oldEnd = old.endIndex
        var newEnd = new.endIndex
        while oldEnd != oldStart, newEnd != newStart {
            let oldPrevious = old.index(before: oldEnd)
            let newPrevious = new.index(before: newEnd)
            guard old[oldPrevious] == new[newPrevious] else { break }
            oldEnd = oldPrevious
            newEnd = newPrevious
        }
        let oldRange = NSRange(oldStart..<oldEnd, in: old)
        return (
            TextUTF16Range(location: oldRange.location, length: oldRange.length),
            String(new[newStart..<newEnd])
        )
    }

    /// NSTextView の置換操作を書式範囲へ反映する。
    @discardableResult
    public mutating func replaceCharacters(
        in proposedRange: TextUTF16Range,
        with replacement: String,
        mergeAdjacent: Bool = true
    ) -> [UUID: UUID] {
        let target = normalizedSelection(proposedRange)
        let oldNSString = content as NSString
        let nsRange = NSRange(location: target.location, length: target.length)
        let insertionSource = spans.first(where: {
            $0.range.location <= target.location && target.location <= $0.range.upperBound
        }) ?? spans.last
        let insertionStyle = insertionSource?.style ?? typingStyle
        content = oldNSString.replacingCharacters(in: nsRange, with: replacement)
        contextualBreakProfile = nil
        let replacementLength = replacement.utf16.count
        let delta = replacementLength - target.length
        partCustomizations = partCustomizations.compactMap { customization in
            var updated = customization
            let range = customization.range
            if range.location >= target.upperBound {
                updated.range.location += delta
            } else if range.upperBound > target.location {
                let start = min(range.location, target.location)
                let end = max(target.location + replacementLength, range.upperBound + delta)
                updated.range = TextUTF16Range(location: start, length: end - start)
            }
            updated.range = normalizedSelection(updated.range)
            return updated.range.length > 0 ? updated : nil
        }
        var rebuilt: [TextSpan] = []
        var clones: [UUID: UUID] = [:]

        for span in spans {
            if span.range.upperBound <= target.location {
                rebuilt.append(span)
            } else if span.range.location >= target.upperBound {
                var shifted = span
                shifted.range.location += delta
                rebuilt.append(shifted)
            } else {
                if span.range.location < target.location {
                    rebuilt.append(TextSpan(
                        id: span.id,
                        range: TextUTF16Range(
                            location: span.range.location,
                            length: target.location - span.range.location
                        ),
                        style: span.style
                    ))
                }
                if span.range.upperBound > target.upperBound {
                    let trailing = TextSpan(
                        range: TextUTF16Range(
                            location: target.location + replacementLength,
                            length: span.range.upperBound - target.upperBound
                        ),
                        style: span.style
                    )
                    clones[trailing.id] = span.id
                    rebuilt.append(trailing)
                }
            }
        }
        if replacementLength > 0 {
            let inserted = TextSpan(
                range: TextUTF16Range(location: target.location, length: replacementLength),
                style: insertionStyle
            )
            if let sourceID = insertionSource?.id { clones[inserted.id] = sourceID }
            rebuilt.append(inserted)
        }
        spans = rebuilt.sorted { $0.range.location < $1.range.location }
        typingStyle = insertionStyle
        repairCoverage(mergeAdjacent: mergeAdjacent)
        return clones
    }

    public mutating func repairCoverage(mergeAdjacent: Bool = true) {
        let length = content.utf16.count
        if length == 0 {
            spans = []
            return
        }
        var cursor = 0
        var repaired: [TextSpan] = []
        for span in spans.sorted(by: { $0.range.location < $1.range.location }) {
            let start = min(max(cursor, span.range.location), length)
            let end = min(max(start, span.range.upperBound), length)
            if cursor < start {
                repaired.append(TextSpan(
                    range: TextUTF16Range(location: cursor, length: start - cursor),
                    style: typingStyle
                ))
            }
            if end > start {
                var span = span
                span.range = TextUTF16Range(location: start, length: end - start)
                repaired.append(span)
                cursor = end
            }
        }
        if cursor < length {
            repaired.append(TextSpan(
                range: TextUTF16Range(location: cursor, length: length - cursor),
                style: typingStyle
            ))
        }
        spans = repaired
        if mergeAdjacent { _ = mergeAdjacentSpans() }
    }

    /// 隣接する同一書式を統合し、不要になった範囲 ID を返す。
    @discardableResult
    public mutating func mergeAdjacentSpans(
        where canMerge: (UUID, UUID) -> Bool = { _, _ in true }
    ) -> [UUID] {
        var merged: [TextSpan] = []
        var retired: [UUID] = []
        for span in spans.sorted(by: { $0.range.location < $1.range.location }) {
            if let last = merged.last,
               last.range.upperBound == span.range.location,
               last.style == span.style,
               canMerge(last.id, span.id) {
                merged[merged.count - 1].range.length += span.range.length
                retired.append(span.id)
            } else {
                merged.append(span)
            }
        }
        spans = merged
        return retired
    }
}

/// 文字範囲固有の動的プロパティキー。
public enum TextAnimationKey {
    public static func fontSize(_ spanID: UUID) -> String { prefix(spanID) + "fontSize" }
    public static func lineHeight(_ spanID: UUID) -> String { prefix(spanID) + "lineHeight" }
    public static func letterSpacing(_ spanID: UUID) -> String { prefix(spanID) + "letterSpacing" }
    public static func inlineExtent(_ spanID: UUID) -> String { prefix(spanID) + "inlineExtent" }
    public static func blockExtent(_ spanID: UUID) -> String { prefix(spanID) + "blockExtent" }
    public static func axis(_ identifier: UInt32, spanID: UUID) -> String {
        prefix(spanID) + "axis.\(identifier)"
    }
    public static func prefix(_ spanID: UUID) -> String { "text.span.\(spanID.uuidString)." }
}

/// A text span's numbers, with the one name and unit they show with in the inspector, the field links and Insight.
public enum TextNumberField: Sendable {
    case fontSize, lineHeight, letterSpacing, inlineExtent, blockExtent

    /// Wrapping width and frame height swap for vertical text.
    public func presentation(isVertical: Bool) -> WalavideoAPI.NumericPresentation {
        let name = switch self {
        case .fontSize: WStrings.fontSize
        case .lineHeight: WStrings.lineSpacing
        case .letterSpacing: WStrings.characterSpacing
        case .inlineExtent: isVertical ? WStrings.wrapHeight : WStrings.wrapWidth
        case .blockExtent: isVertical ? WStrings.frameWidth : WStrings.frameHeight
        }
        return .init(name: name, unit: "px", sliderRange: nil, integer: false, sliderTracksValue: false, requiresPositive: false)
    }
}

extension TextSpec {
    mutating func visitAnimatedNumbers(_ access: inout AnimatedNumberAccess) {
        // Text with no animation retains its stored layout values.
        if case .evaluate(nil) = access.operation { return }
        let vertical = isVertical
        func shown(_ field: TextNumberField) -> WalavideoAPI.NumericPresentation? {
            guard case .definitions = access.operation else { return nil }
            return field.presentation(isVertical: vertical)
        }
        for index in spans.indices {
            let id = spans[index].id
            var style = spans[index].style
            access.number(TextAnimationKey.fontSize(id), &style.fontSize, minimum: 0.01, presentation: shown(.fontSize))
            access.number(TextAnimationKey.lineHeight(id), &style.manualLineHeight, minimum: 0.01, presentation: shown(.lineHeight))
            access.number(TextAnimationKey.letterSpacing(id), &style.letterSpacing, presentation: shown(.letterSpacing))
            access.number(TextAnimationKey.inlineExtent(id), &style.inlineExtent, minimum: 0.01, presentation: shown(.inlineExtent))
            access.number(TextAnimationKey.blockExtent(id), &style.blockExtent, minimum: 0.01, presentation: shown(.blockExtent))
            for (identifier, var value) in style.variationAxes {
                access.number(TextAnimationKey.axis(identifier, spanID: id), &value)
                style.variationAxes[identifier] = value
            }
            spans[index].style = style
        }
    }
}

public extension Object {
    /// 書式範囲分割と動的トラック複製を一つの操作として行う。
    mutating func updateTextStyles(
        in range: TextUTF16Range,
        mergeAdjacent: Bool = true,
        _ update: (inout TextSpanStyle) -> Void
    ) {
        guard var text else { return }
        let clones = text.updateStyles(in: range, mergeAdjacent: false, update)
        guard var timeline = animationTimeline else {
            if mergeAdjacent { _ = text.mergeAdjacentSpans() }
            self.text = text
            return
        }
        cloneTextAnimationTracks(clones, in: &timeline)
        if mergeAdjacent {
            _ = text.mergeAdjacentSpans { lhs, rhs in
                Self.textAnimationTracksMatch(lhs, rhs, timeline: timeline)
            }
        }
        self.text = text
        animationTimeline = timeline
        pruneUnusedTextAnimationTracks()
    }

    mutating func removeTextPartCustomization(_ id: UUID) {
        guard let index = text?.partCustomizations.firstIndex(where: { $0.id == id }),
              let customization = text?.partCustomizations.remove(at: index) else { return }
        removeEffects(ids: Set(customization.effects.map(\.id)))
    }

    /// Apply a changed file body through the same character edit as typing.
    mutating func updateTextContent(_ content: String) {
        guard let previous = text?.content, previous != content else { return }
        let change = TextSpec.difference(from: previous, to: content)
        replaceTextCharacters(in: change.range, with: change.replacement)
    }

    mutating func replaceTextCharacters(in range: TextUTF16Range, with replacement: String) {
        guard var text else { return }
        let previousEffectIDs = Set(text.partCustomizations.flatMap { $0.effects.map(\.id) })
        let clones = text.replaceCharacters(
            in: range,
            with: replacement,
            mergeAdjacent: false
        )
        guard var timeline = animationTimeline else {
            _ = text.mergeAdjacentSpans()
            self.text = text
            return
        }
        cloneTextAnimationTracks(clones, in: &timeline)
        _ = text.mergeAdjacentSpans { lhs, rhs in
            Self.textAnimationTracksMatch(lhs, rhs, timeline: timeline)
        }
        self.text = text
        animationTimeline = timeline
        pruneUnusedTextAnimationTracks()
        let retainedEffectIDs = Set(text.partCustomizations.flatMap { $0.effects.map(\.id) })
        removeEffects(ids: previousEffectIDs.subtracting(retainedEffectIDs))
    }

    private func cloneTextAnimationTracks(
        _ clones: [UUID: UUID],
        in timeline: inout ObjectAnimationTimeline
    ) {
        for (newID, sourceID) in clones {
            let sourcePrefix = TextAnimationKey.prefix(sourceID)
            let destinationPrefix = TextAnimationKey.prefix(newID)
            for (key, track) in timeline.properties where key.hasPrefix(sourcePrefix) {
                let suffix = key.dropFirst(sourcePrefix.count)
                timeline.properties[destinationPrefix + suffix] = track
            }
            for (key, model) in timeline.colorModels where key.hasPrefix(sourcePrefix) {
                let suffix = key.dropFirst(sourcePrefix.count)
                timeline.colorModels[destinationPrefix + suffix] = model
            }
        }
    }

    private static func textAnimationTracksMatch(
        _ lhs: UUID,
        _ rhs: UUID,
        timeline: ObjectAnimationTimeline
    ) -> Bool {
        func properties(_ id: UUID) -> [String: ObjectPropertyAnimation] {
            let prefix = TextAnimationKey.prefix(id)
            return Dictionary(uniqueKeysWithValues: timeline.properties.compactMap { key, value in
                guard key.hasPrefix(prefix) else { return nil }
                return (String(key.dropFirst(prefix.count)), value)
            })
        }
        func colorModels(_ id: UUID) -> [String: AnimatedColorModel] {
            let prefix = TextAnimationKey.prefix(id)
            return Dictionary(uniqueKeysWithValues: timeline.colorModels.compactMap { key, value in
                guard key.hasPrefix(prefix) else { return nil }
                return (String(key.dropFirst(prefix.count)), value)
            })
        }
        return properties(lhs) == properties(rhs) && colorModels(lhs) == colorModels(rhs)
    }

    mutating func pruneUnusedTextAnimationTracks() {
        guard let text, var timeline = animationTimeline else { return }
        let validPrefixes = text.spans.map { TextAnimationKey.prefix($0.id) }
        timeline.properties = timeline.properties.filter { key, _ in
            !key.hasPrefix("text.span.") || validPrefixes.contains(where: key.hasPrefix)
        }
        timeline.colorModels = timeline.colorModels.filter { key, _ in
            !key.hasPrefix("text.span.") || validPrefixes.contains(where: key.hasPrefix)
        }
        animationTimeline = timeline
    }
}

extension Object {
    /// 自動値から手動値へ切り替える瞬間に、見た目の値を保存値へ引き継ぐ。
    mutating func setTextAutomaticLineHeight(
        _ enabled: Bool,
        range proposedRange: TextUTF16Range,
        resolvedText: TextSpec
    ) {
        guard let original = text else { return }
        let target = proposedRange.length == 0
            ? original.fullRange
            : original.normalizedSelection(proposedRange)
        guard !enabled else {
            updateTextStyles(in: target) { $0.usesAutomaticLineHeight = true }
            return
        }

        if original.content.isEmpty {
            updateTextStyles(in: target) {
                $0.manualLineHeight = resolvedText.typingStyle.effectiveStaticLineHeight
                $0.usesAutomaticLineHeight = false
            }
            return
        }

        let shaped = resolvedText.shapingSpans
        for span in original.spans where span.range.intersects(target) {
            let lower = max(span.range.location, target.location)
            let upper = min(span.range.upperBound, target.upperBound)
            guard upper > lower else { continue }
            let range = TextUTF16Range(location: lower, length: upper - lower)
            let value = shaped.filter { $0.range.intersects(range) }
                .map(\.style.effectiveStaticLineHeight).max() ?? span.style.effectiveStaticLineHeight
            updateTextStyles(
                in: range,
                mergeAdjacent: false
            ) {
                $0.manualLineHeight = value
                $0.usesAutomaticLineHeight = false
            }
        }

        if target == original.fullRange, var text {
            text.typingStyle.manualLineHeight = resolvedText.typingStyle.effectiveStaticLineHeight
            text.typingStyle.usesAutomaticLineHeight = false
            self.text = text
        }
        synchronizeExistingLineHeightTracks(range: target)
        // 書式とトラックが同じ隣接範囲だけを再統合する。
        updateTextStyles(in: target) { _ in }
    }

    mutating func setTextWrapMode(
        _ mode: TextWrapMode,
        range proposedRange: TextUTF16Range,
        automaticInline: Double,
        automaticBlock: Double
    ) {
        guard let original = text else { return }
        let target = proposedRange.length == 0
            ? original.fullRange
            : original.normalizedSelection(proposedRange)
        let affected = original.spans.filter {
            target.length == 0 || $0.range.intersects(target)
        }.map(\.style)
        let affectedStyles = affected.isEmpty ? [original.typingStyle] : affected
        let enablesInline = mode != .noWrap
            && affectedStyles.contains { $0.wrapMode == .noWrap }
        let enablesBlock = mode == .fixedSize
            && affectedStyles.contains { $0.wrapMode != .fixedSize }

        updateTextStyles(in: target) { style in
            if style.wrapMode == .noWrap, mode != .noWrap {
                style.inlineExtent = max(0.01, automaticInline)
            }
            if style.wrapMode != .fixedSize, mode == .fixedSize {
                style.blockExtent = max(0.01, automaticBlock)
            }
            style.wrapMode = mode
        }

        guard (enablesInline || enablesBlock),
              var timeline = animationTimeline,
              let updatedText = text else { return }
        for span in updatedText.spans where target.length == 0 || span.range.intersects(target) {
            if enablesInline {
                timeline.properties.removeValue(forKey: TextAnimationKey.inlineExtent(span.id))
            }
            if enablesBlock {
                timeline.properties.removeValue(forKey: TextAnimationKey.blockExtent(span.id))
            }
        }
        animationTimeline = timeline.properties.isEmpty && timeline.colorModels.isEmpty && timeline.keyframes.count <= 2
            ? nil : timeline
        pruneUnusedTextAnimationTracks()
        updateTextStyles(in: target) { _ in }
    }

    private mutating func synchronizeExistingLineHeightTracks(range: TextUTF16Range) {
        guard var timeline = animationTimeline,
              var text else { return }
        for span in text.spans where range.length == 0 || span.range.intersects(range) {
            let lineHeightKey = TextAnimationKey.lineHeight(span.id)
            guard var lineHeightTrack = timeline.properties[lineHeightKey] else { continue }
            let fontSizeKey = TextAnimationKey.fontSize(span.id)
            if var fontSizeTrack = timeline.properties[fontSizeKey] {
                var sample = span
                for index in fontSizeTrack.values.indices {
                    sample.style.fontSize = fontSizeTrack.values[index].value
                    sample.style.usesAutomaticLineHeight = true
                    text.spans = [sample]
                    fontSizeTrack.values[index].value = text.shapingSpans
                        .map(\.style.effectiveStaticLineHeight).max() ?? sample.style.effectiveStaticLineHeight
                }
                timeline.properties[lineHeightKey] = fontSizeTrack
            } else {
                for index in lineHeightTrack.values.indices {
                    lineHeightTrack.values[index].value = span.style.manualLineHeight
                }
                timeline.properties[lineHeightKey] = lineHeightTrack
            }
        }
        animationTimeline = timeline
    }

    /// フォント変更時に、共通軸とそのアニメーションだけを範囲内へクランプして保つ。
    /// `axisBounds` はそのフォントが持つ軸ごとの範囲で、これにない軸は取り除く。
    mutating func replaceTextFont(
        range: TextUTF16Range,
        with reference: TextFontReference,
        axisBounds: [UInt32: ClosedRange<Double>]
    ) {
        guard let original = text else { return }
        let normalized = range.length == 0 ? original.fullRange : original.normalizedSelection(range)
        updateTextStyles(in: normalized) { style in
            style.font = reference
            style.variationAxes = style.variationAxes.reduce(into: [:]) { result, axis in
                guard let bounds = axisBounds[axis.key] else { return }
                result[axis.key] = min(max(axis.value, bounds.lowerBound), bounds.upperBound)
            }
        }
        guard let text else { return }
        let targetIDs = Set(text.spans.filter { $0.range.intersects(normalized) }.map(\.id))
        guard var timeline = animationTimeline else { return }
        for spanID in targetIDs {
            let prefix = TextAnimationKey.prefix(spanID) + "axis."
            for key in Array(timeline.properties.keys) where key.hasPrefix(prefix) {
                let suffix = key.dropFirst(prefix.count)
                guard let identifier = UInt32(suffix), let bounds = axisBounds[identifier] else {
                    timeline.properties.removeValue(forKey: key)
                    continue
                }
                guard var track = timeline.properties[key] else { continue }
                for index in track.values.indices {
                    track.values[index].value = min(max(track.values[index].value, bounds.lowerBound), bounds.upperBound)
                }
                timeline.properties[key] = track
            }
        }
        animationTimeline = timeline
    }

    mutating func applyTextFontPreset(
        _ reference: TextFontReference,
        axisValues: [UInt32: Double],
        axisBounds: [UInt32: ClosedRange<Double>],
        range: TextUTF16Range,
        updatesAnimation: Bool
    ) {
        replaceTextFont(range: range, with: reference, axisBounds: axisBounds)
        updateTextStyles(in: range) { $0.variationAxes = axisValues }
        if updatesAnimation, let text, var timeline = animationTimeline {
            timeline.normalize(durationFrame: durationFrame)
            for span in text.spans where span.range.intersects(range) {
                for (identifier, value) in axisValues {
                    let key = TextAnimationKey.axis(identifier, spanID: span.id)
                    guard var track = timeline.properties[key] else { continue }
                    for index in track.values.indices { track.values[index].value = value }
                    timeline.properties[key] = track
                }
            }
            animationTimeline = timeline
        }
        pruneUnusedTextAnimationTracks()
    }
}
