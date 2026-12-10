import Accessibility
import AppKit
import CoreText
import SwiftUI
import WalavideoCore

struct TextPartRangeSheet: View {
    struct Request: Identifiable {
        let id = UUID()
        let objectID: UUID
        let content: String
        let location: Int
    }

    private let text: TextPartRangeText
    private let add: (TextUTF16Range) -> Bool
    @State private var selection: Range<Int>
    @Environment(\.dismiss) private var dismiss

    init(request: Request, add: @escaping (TextUTF16Range) -> Bool) {
        let text = TextPartRangeText(request.content)
        let position = text.boundary(atUTF16Location: request.location)
        self.text = text
        self.add = add
        _selection = State(initialValue: position..<position)
    }

    var body: some View {
        VStack(alignment: .trailing) {
            wheel(start: true)
            wheel(start: false)
            HStack {
                Button(WStrings.cancel, role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(WStrings.confirmAddTextPartRange) {
                    if add(text.utf16Range(selection)) { dismiss() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(selection.isEmpty)
            }
        }
        .padding()
    }

    private func wheel(start: Bool) -> some View {
        let position = start ? selection.lowerBound : selection.upperBound
        let title = start ? WStrings.textPartRangeStart : WStrings.textPartRangeEnd
        let allowed = start ? 0...selection.upperBound : selection.lowerBound...text.characters.count
        func move(_ step: Int) -> Bool {
            let position = start ? selection.lowerBound : selection.upperBound
            let next = position + step
            let allowed = start ? 0...selection.upperBound : selection.lowerBound...text.characters.count
            guard allowed.contains(next) else { return false }
            selection = start ? next..<selection.upperBound : selection.lowerBound..<next
            return true
        }
        return LabeledContent {
            HStack {
                Button(WStrings.textPartRangeMoveBackward, systemImage: "chevron.backward") { _ = move(-1) }
                    .help(WStrings.textPartRangeMoveBackward)
                    .disabled(position == allowed.lowerBound)
                TextPartRangeWheel(
                    title: title, text: text, position: position, selection: selection, start: start, move: move
                )
                Button(WStrings.textPartRangeMoveForward, systemImage: "chevron.forward") { _ = move(1) }
                    .help(WStrings.textPartRangeMoveForward)
                    .disabled(position == allowed.upperBound)
            }
            .labelStyle(.iconOnly)
        } label: {
            Text(title)
                .accessibilityHidden(true)
        }
    }
}

/// Every boundary is in source order. A shaped line can put adjacent source
/// boundaries on opposite sides of a bidirectional run or at the same x.
struct TextPartRangeText {
    struct Line {
        let characterRange: Range<Int>
        let shaped: CTLine
        let leading: [CGFloat]
        let trailing: [CGFloat]

        init(_ characters: ArraySlice<Character>, offsets: ArraySlice<Int>, font: NSFont) {
            let content = String(characters)
            let origin = offsets[offsets.startIndex]
            let offsets = offsets.map { $0 - origin }
            let shaped = CTLineCreateWithAttributedString(NSAttributedString(
                string: content,
                attributes: [
                    .font: font,
                    NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
                ]
            ))
            var leadingByOffset: [Int: CGFloat] = [:]
            var trailingByOffset: [Int: CGFloat] = [:]
            CTLineEnumerateCaretOffsets(shaped) { x, offset, leading, _ in
                if leading { leadingByOffset[offset] = x }
                else { trailingByOffset[offset] = x }
            }
            characterRange = characters.indices
            self.shaped = shaped
            leading = offsets.dropLast().map { offset in
                leadingByOffset[offset] ?? CTLineGetOffsetForStringIndex(shaped, offset, nil)
            }
            trailing = offsets.dropFirst().map { offset in
                trailingByOffset[offset - 1] ?? CTLineGetOffsetForStringIndex(shaped, offset, nil)
            }
        }

        func caret(at position: Int, start: Bool) -> CGFloat {
            let local = position - characterRange.lowerBound
            if start, leading.indices.contains(local) { return leading[local] }
            if trailing.indices.contains(local - 1) { return trailing[local - 1] }
            return leading.first ?? 0
        }

        func selectedColumns(_ selection: Range<Int>, in height: CGFloat) -> Path {
            Path { path in
                for index in selection.clamped(to: characterRange) {
                    let local = index - characterRange.lowerBound
                    let first = leading[local]
                    let last = trailing[local]
                    path.addRect(CGRect(x: min(first, last), y: 0, width: abs(last - first), height: height))
                }
            }
        }
    }

    let characters: [Character]
    let font = NSFont.systemFont(ofSize: 20)
    private let utf16Offsets: [Int]
    private let lines: [Line]
    private let lineByBoundary: [Int]

    init(_ content: String) {
        let characters = Array(content)
        self.characters = characters
        var utf16Offsets = [0]
        var location = 0
        for character in characters {
            location += String(character).utf16.count
            utf16Offsets.append(location)
        }
        self.utf16Offsets = utf16Offsets

        var start = 0
        var lines: [Line] = []
        var lineByBoundary: [Int] = []
        for end in characters.indices where characters[end].isNewline {
            lineByBoundary.append(contentsOf: repeatElement(lines.count, count: end - start + 1))
            lines.append(Line(characters[start..<end], offsets: utf16Offsets[start...end], font: font))
            start = end + 1
        }
        lineByBoundary.append(contentsOf: repeatElement(lines.count, count: characters.count - start + 1))
        lines.append(Line(characters[start..<characters.count], offsets: utf16Offsets[start...], font: font))
        self.lines = lines
        self.lineByBoundary = lineByBoundary
    }

    func boundary(atUTF16Location location: Int) -> Int {
        utf16Offsets.lastIndex(where: { $0 <= location }) ?? 0
    }

    func line(at position: Int) -> Line {
        lines[lineByBoundary[position]]
    }

    func utf16Range(_ selection: Range<Int>) -> TextUTF16Range {
        let start = utf16Offsets[selection.lowerBound]
        return .init(location: start, length: utf16Offsets[selection.upperBound] - start)
    }

    func spokenBoundary(at position: Int) -> String {
        let count = characters.count.formatted()
        guard !characters.isEmpty else { return "" }
        if position == 0, let first = characters.first {
            return WStrings.textPartRangeAtStart(count, spoken(first))
        }
        if position == characters.count, let last = characters.last {
            return WStrings.textPartRangeAtEnd(count, spoken(last))
        }
        return WStrings.textPartRangeBoundary(
            count, position.formatted(), (position + 1).formatted(),
            spoken(characters[position - 1]), spoken(characters[position])
        )
    }

    private func spoken(_ character: Character) -> String {
        if character.isNewline { return WStrings.textPartRangeLineBreak }
        if character.isWhitespace { return WStrings.textPartRangeSpace }
        return String(character)
    }
}

private struct TextPartRangeWheel: View {
    let title: String
    let text: TextPartRangeText
    let position: Int
    let selection: Range<Int>
    let start: Bool
    let move: (Int) -> Bool
    @Environment(\.self) private var environment

    var body: some View {
        Canvas { context, size in
            let line = text.line(at: position)
            let dx = size.width / 2 - line.caret(at: position, start: start || selection.isEmpty)
            var translated = context
            translated.translateBy(x: dx, y: 0)
            let selected = line.selectedColumns(selection, in: size.height)
            let label = Color(nsColor: .labelColor).resolve(in: environment)
            var dimmed = translated
            dimmed.clip(to: selected, options: .inverse)
            // Opacity applies to color glyphs as well as regular text.
            dimmed.opacity = dimmedOpacity(for: label)
            draw(line.shaped, in: dimmed, height: size.height, color: label.cgColor)
            translated.clip(to: selected)
            draw(line.shaped, in: translated, height: size.height, color: label.cgColor)
        }
        .mask {
            GeometryReader { geometry in
                let fraction = min(text.font.pointSize / max(1, geometry.size.width), 0.5)
                LinearGradient(
                    stops: [.init(color: .clear, location: 0), .init(color: .black, location: fraction),
                            .init(color: .black, location: 1 - fraction), .init(color: .clear, location: 1)],
                    startPoint: .leading, endPoint: .trailing
                )
            }
        }
        .overlay {
            Rectangle()
                .fill(.primary)
                .frame(width: 1 / environment.displayScale)
                .allowsHitTesting(false)
        }
        .overlay {
            TextPartRangeScrollInput(
                title: title, value: text.spokenBoundary(at: position),
                selectedText: String(text.characters[selection]), readingDirection: readingDirection, move: move
            )
        }
        .frame(height: max(28, ceil(text.font.ascender - text.font.descender + text.font.leading)))
        .frame(idealWidth: 180)
    }

    private var readingDirection: Int { environment.layoutDirection == .rightToLeft ? -1 : 1 }

    private func dimmedOpacity(for label: Color.Resolved) -> Double {
        let window = Color(nsColor: .windowBackgroundColor).resolve(in: environment)
        let secondary = Color(nsColor: .secondaryLabelColor).resolve(in: environment)
        func luminance(_ color: Color.Resolved) -> Float {
            0.2126 * color.linearRed + 0.7152 * color.linearGreen + 0.0722 * color.linearBlue
        }
        let background = luminance(window)
        let difference = luminance(label) - background
        guard difference != 0, label.opacity > 0 else { return 1 }
        // Small text needs 4.5:1 against the window, even outside the selection.
        let limitingLuminance = difference < 0 ? (background + 0.05) / 4.5 - 0.05 : (background + 0.05) * 4.5 - 0.05
        let minimum = (limitingLuminance - background) / difference
        return Double(min(1, max(secondary.opacity, minimum) / label.opacity))
    }

    private func draw(_ line: CTLine, in context: GraphicsContext, height: CGFloat, color: CGColor) {
        context.withCGContext { graphics in
            graphics.setFillColor(color)
            graphics.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
            let baseline = (height + text.font.ascender + text.font.descender) / 2
            graphics.textPosition = CGPoint(x: 0, y: baseline)
            CTLineDraw(line, graphics)
        }
    }
}

struct TextPartRangeScrollInput: NSViewRepresentable {
    let title: String
    let value: String
    let selectedText: String
    let readingDirection: Int
    let move: (Int) -> Bool

    func makeNSView(context: Context) -> InputView { InputView() }

    func updateNSView(_ view: InputView, context: Context) {
        view.move = move
        view.readingDirection = readingDirection
        view.setAccessibilityLabel(title)
        view.accessibilityCustomContent = selectedText.isEmpty ? [] : [
            AXCustomContent(label: WStrings.textPartRangeToAdd, value: selectedText),
        ]
        if view.accessibilityValue() as? String != value {
            view.setAccessibilityValue(value)
            NSAccessibility.post(element: view, notification: .valueChanged)
        }
    }

    final class InputView: NSView, @MainActor NSAccessibilityStepper, @MainActor AXCustomContentProvider {
        var move: (Int) -> Bool = { _ in false }
        var readingDirection = 1
        var accessibilityCustomContent: [AXCustomContent]!
        private var movedInGesture = false

        override var acceptsFirstResponder: Bool { true }
        override var focusRingMaskBounds: NSRect { bounds }
        override func drawFocusRingMask() { bounds.fill() }
        override func isAccessibilityElement() -> Bool { true }
        override func accessibilityRole() -> NSAccessibility.Role? { .incrementor }
        override func isAccessibilityFocused() -> Bool { window?.firstResponder === self }
        override func accessibilityPerformIncrement() -> Bool { move(1) }
        override func accessibilityPerformDecrement() -> Bool { move(-1) }

        override func keyDown(with event: NSEvent) {
            if event.modifierFlags.isDisjoint(with: [.command, .control, .option, .shift]) {
                switch event.specialKey {
                case .leftArrow: _ = move(-readingDirection)
                case .rightArrow: _ = move(readingDirection)
                default: super.keyDown(with: event)
                }
            } else {
                super.keyDown(with: event)
            }
        }

        override func scrollWheel(with event: NSEvent) {
            guard event.momentumPhase.isEmpty, event.phase != .mayBegin else { return }
            if event.phase == .began { movedInGesture = false }
            if event.phase == .ended || event.phase == .cancelled {
                movedInGesture = false
                return
            }
            let isDiscrete = event.phase.isEmpty
            let horizontal = event.scrollingDeltaX
            let vertical = event.scrollingDeltaY
            let usesVerticalWheel = isDiscrete && horizontal == 0
            let delta = usesVerticalWheel ? vertical : horizontal
            guard delta != 0, isDiscrete || abs(horizontal) >= abs(vertical) else { return }
            guard isDiscrete || !movedInGesture else { return }
            movedInGesture = !isDiscrete
            let step = delta < 0 ? 1 : -1
            _ = move(usesVerticalWheel ? step : step * readingDirection)
        }
    }
}
