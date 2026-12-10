import Foundation

/// The shared editable subtitle notation. External file formats are converted on import.
public enum SubtitleText {
    public static func line(_ subtitle: String, atSourceSeconds time: Double) -> String {
        parsed(subtitle).line(at: time)?.text ?? ""
    }

    /// A timed text object displays an excerpt of its own authored body. Keep the identities,
    /// styles and effects of the ranges that cover that excerpt.
    static func displayLine(of text: inout TextSpec, atSourceSeconds time: Double) {
        let line = parsed(text.content).line(at: time)
        func clipped<T>(_ values: [T], range: WritableKeyPath<T, TextUTF16Range>) -> [T] {
            guard let line else { return [] }
            return values.compactMap { value in
                let source = value[keyPath: range]
                let overlap = NSIntersectionRange(line.range, NSRange(location: source.location, length: source.length))
                guard overlap.length > 0 else { return nil }
                let start = line.offset(of: overlap.location)
                var copy = value
                copy[keyPath: range] = TextUTF16Range(location: start, length: line.offset(of: NSMaxRange(overlap)) - start)
                return copy
            }
        }
        text.content = line?.text ?? ""
        text.spans = clipped(text.spans, range: \.range)
        text.partCustomizations = clipped(text.partCustomizations, range: \.range)
        text.contextualBreakProfile = nil
    }

    public struct Cue: Sendable, Equatable {
        public let range: Range<Double>
        public let text: String

        public init(range: Range<Double>, text: String) {
            self.range = range
            self.text = text
        }

        /// Splits the text at a grapheme boundary and the source-time interval at the same edit.
        public func split(atSourceSeconds time: Double, utf16Offset: Int) -> (Cue, Cue)? {
            guard time.isFinite, time > range.lowerBound, time < range.upperBound,
                  let (first, second) = Self.splitText(text, utf16Offset: utf16Offset) else {
                return nil
            }
            return (
                Cue(range: range.lowerBound..<time, text: first),
                Cue(range: time..<range.upperBound, text: second)
            )
        }

        /// Moves the text boundary while leaving both source-time intervals unchanged.
        /// The offset is in the combined text of this cue followed by `next`.
        public func movingTextBoundary(with next: Cue, utf16Offset: Int) -> (Cue, Cue)? {
            guard let (first, second) = Self.splitText(text + next.text, utf16Offset: utf16Offset) else { return nil }
            return (Cue(range: range, text: first), Cue(range: next.range, text: second))
        }

        /// Moves an existing shared boundary without changing either cue's text.
        public func movingTimeBoundary(with next: Cue, toSourceSeconds time: Double) -> (Cue, Cue)? {
            guard range.upperBound == next.range.lowerBound, time.isFinite,
                  time > range.lowerBound, time < next.range.upperBound else { return nil }
            return (
                Cue(range: range.lowerBound..<time, text: text),
                Cue(range: time..<next.range.upperBound, text: next.text)
            )
        }

        private static func splitText(_ text: String, utf16Offset: Int) -> (String, String)? {
            guard utf16Offset > 0, utf16Offset < text.utf16.count,
                  let index = text.indices.first(where: { $0.utf16Offset(in: text) == utf16Offset }) else {
                return nil
            }
            return (String(text[..<index]), String(text[index...]))
        }
    }

    /// Cues in the editable notation, read once for each text.
    public static func cues(_ subtitle: String) -> [Cue] {
        parsed(subtitle).cues
    }

    private static func parsed(_ subtitle: String) -> Cues {
        if let cached = cache.object(forKey: subtitle as NSString) { return cached }
        let result = notationCues(subtitle)
        cache.setObject(result, forKey: subtitle as NSString)
        return result
    }

    /// A time as it is written in the notation: in thousandths of a second, so a position taken from a pointer
    /// or a frame does not leave a long tail of digits in the text.
    public static func rounded(_ seconds: Double) -> Double {
        (seconds * 1000).rounded() / 1000
    }

    /// Returns an edited subtitle using source time. Plain text covers the whole source.
    public static func splitting(_ subtitle: String, cueIndex: Int,
                                 atSourceSeconds time: Double, utf16Offset: Int) -> String? {
        guard var entries = editableCues(subtitle), entries.indices.contains(cueIndex),
              let (first, second) = entries[cueIndex].split(atSourceSeconds: rounded(time), utf16Offset: utf16Offset) else {
            return nil
        }
        entries.replaceSubrange(cueIndex...cueIndex, with: [first, second])
        return validatedNotation(entries)
    }

    /// Moves the boundary after the indicated cue; the offset is relative to the two cues' combined text.
    public static func movingTextBoundary(_ subtitle: String, afterCueAt cueIndex: Int,
                                          utf16Offset: Int) -> String? {
        guard var entries = editableCues(subtitle), entries.indices.contains(cueIndex),
              entries.indices.contains(cueIndex + 1),
              let (first, second) = entries[cueIndex].movingTextBoundary(with: entries[cueIndex + 1],
                                                                         utf16Offset: utf16Offset) else {
            return nil
        }
        entries[cueIndex] = first
        entries[cueIndex + 1] = second
        return validatedNotation(entries)
    }

    /// Moves a shared source-time boundary; the text on both sides stays unchanged.
    public static func movingTimeBoundary(_ subtitle: String, afterCueAt cueIndex: Int,
                                          toSourceSeconds time: Double) -> String? {
        guard var entries = editableCues(subtitle), entries.indices.contains(cueIndex),
              entries.indices.contains(cueIndex + 1),
              let (first, second) = entries[cueIndex].movingTimeBoundary(with: entries[cueIndex + 1],
                                                                         toSourceSeconds: rounded(time)) else {
            return nil
        }
        entries[cueIndex] = first
        entries[cueIndex + 1] = second
        return validatedNotation(entries)
    }

    /// Removes a shared boundary without filling an existing gap between subtitles.
    public static func removingBoundary(_ subtitle: String, afterCueAt cueIndex: Int) -> String? {
        guard var entries = editableCues(subtitle), entries.indices.contains(cueIndex),
              entries.indices.contains(cueIndex + 1) else { return nil }
        let first = entries[cueIndex]
        let second = entries[cueIndex + 1]
        guard first.range.upperBound == second.range.lowerBound else { return nil }
        let merged = Cue(range: first.range.lowerBound..<second.range.upperBound, text: first.text + second.text)
        entries.replaceSubrange(cueIndex...(cueIndex + 1), with: [merged])
        return validatedNotation(entries)
    }

    /// Changes one subtitle without changing its source-time interval. A blank line separates subtitles
    /// in the notation, so the text is saved without blank lines.
    public static func replacingText(_ subtitle: String, cueIndex: Int, with text: String) -> String? {
        let text = text.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: true).joined(separator: "\n")
        let parsed = cues(subtitle)
        if parsed.isEmpty { return cueIndex == 0 ? text : nil }
        guard var entries = editableCues(subtitle), entries.indices.contains(cueIndex) else { return nil }
        entries[cueIndex] = Cue(range: entries[cueIndex].range, text: text)
        return validatedNotation(entries)
    }

    private static func validatedNotation(_ entries: [Cue]) -> String? {
        let result = notation(entries)
        // The notation uses blank lines and trims leading/trailing newlines in a cue.
        return cues(result) == entries ? result : nil
    }

    private static func editableCues(_ subtitle: String) -> [Cue]? {
        let entries = cues(subtitle)
        if entries.isEmpty { return [Cue(range: 0..<Double.infinity, text: subtitle)] }
        // Parsing drops invalid blocks; never discard any of them while editing.
        let blocks = subtitle.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n\n")
        return entries.count == blocks.count ? entries : nil
    }

    /// External subtitle formats share this conversion with standalone text and folder imports.
    public static func imported(_ text: String, fileExtension: String) -> String {
        switch fileExtension.lowercased() {
        case "srt": return notation(srtCues(text))
        case "itt": return notation(ittCues(text))
        default: return text
        }
    }

    public static func notation(_ cues: [Cue]) -> String {
        func stamp(_ seconds: Double) -> String {
            let value = String(seconds)
            return value.hasSuffix(".0") ? String(value.dropLast(2)) : value
        }
        return cues.map { cue in
            let end = cue.range.upperBound.isFinite ? "-\(stamp(cue.range.upperBound))" : ""
            return "\(stamp(cue.range.lowerBound))\(end)\n\(cue.text)"
        }.joined(separator: "\n\n")
    }

    private static func notationCues(_ text: String) -> Cues {
        let blocks = text.split(separator: /(?:\r\n|\n){2}/, omittingEmptySubsequences: false)
        let entries: [(Double, Double?, Line)] = blocks.compactMap { block in
            let newline = block.firstIndex { $0 == "\n" || $0 == "\r\n" } ?? block.endIndex
            let first = block[..<newline]
            let times = first.split(separator: "-", omittingEmptySubsequences: false)
            guard (1...2).contains(times.count), let start = notationTime(String(times[0])) else { return nil }
            let end = times.count == 2 ? notationTime(String(times[1])) : nil
            if times.count == 2 && end == nil { return nil }
            return (start, end, Line(block[newline...], in: text, normalizeNewlines: true))
        }
        let timed: [(Cue, Line)] = entries.enumerated().compactMap { index, entry in
            let end = entry.1 ?? (index + 1 < entries.count ? entries[index + 1].0 : .infinity)
            guard end > entry.0 else { return nil }
            return (Cue(range: entry.0..<end, text: entry.2.text), entry.2)
        }
        return Cues(timed, plain: timed.isEmpty ? Line(text[...], in: text, normalizeNewlines: false) : nil)
    }

    private static func notationTime(_ text: String) -> Double? {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: ":", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var time = 0.0
        for part in parts {
            guard let value = Double(part), value.isFinite, value >= 0 else { return nil }
            time = time * 60 + value
        }
        return time.isFinite ? time : nil
    }

    private struct Line: Sendable {
        let text: String
        let range: NSRange
        let carriageReturns: [Int]

        init(_ source: Substring, in body: String, normalizeNewlines: Bool) {
            let first = source.firstIndex { !$0.isNewline } ?? source.endIndex
            let end = source.lastIndex { !$0.isNewline }.map { source.index(after: $0) } ?? first
            let content = source[first..<end]
            range = NSRange(first..<end, in: body)
            text = normalizeNewlines ? content.replacingOccurrences(of: "\r\n", with: "\n") : String(content)
            carriageReturns = normalizeNewlines ? content.ranges(of: "\r\n").map { $0.lowerBound.utf16Offset(in: body) } : []
        }

        func offset(of sourcePosition: Int) -> Int {
            sourcePosition - range.location - carriageReturns.prefix { $0 < sourcePosition }.count
        }
    }

    private final class Cues: Sendable {
        let cues: [Cue]
        let lines: [Line]
        let plain: Line?

        init(_ timed: [(Cue, Line)], plain: Line?) {
            cues = timed.map(\.0)
            lines = timed.map(\.1)
            self.plain = plain
        }

        func line(at time: Double) -> Line? {
            cues.firstIndex { $0.range.contains(time) }.map { lines[$0] } ?? plain
        }
    }

    nonisolated(unsafe) private static let cache = NSCache<NSString, Cues>()

    // MARK: SRT

    /// SRT cues: an index line, a "start --> end" line, then the text up to a blank line.
    static func srtCues(_ subtitle: String) -> [Cue] {
        let blocks = subtitle.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n\n")
        return blocks.compactMap { block in
            let lines = block.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            guard let timing = lines.firstIndex(where: { $0.contains("-->") }) else { return nil }
            let ends = lines[timing].components(separatedBy: "-->").map { $0.trimmingCharacters(in: .whitespaces) }
            guard ends.count == 2, let start = clockSeconds(ends[0], frameRate: 30),
                  let end = clockSeconds(ends[1], frameRate: 30), end > start else { return nil }
            return Cue(range: start..<end, text: lines[(timing + 1)...].joined(separator: "\n")
                .trimmingCharacters(in: .newlines))
        }
    }

    // MARK: iTT

    /// iTT (a TTML profile) cues: each `p` element with `begin` and `end`, or `dur`. Line breaks
    /// (`br`) become new lines.
    static func ittCues(_ subtitle: String) -> [Cue] {
        guard let data = subtitle.data(using: .utf8) else { return [] }
        let reader = ITTReader()
        let parser = XMLParser(data: data)
        parser.delegate = reader
        guard parser.parse() else { return [] }
        return reader.cues
    }

    private final class ITTReader: NSObject, XMLParserDelegate {
        var cues: [Cue] = []
        private var frameRate = 30.0
        private var paragraph: (begin: Double, end: Double)?
        private var text = ""

        func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String] = [:]) {
            let name = element.split(separator: ":").last.map(String.init) ?? element
            if name == "tt", let rate = attributes.first(where: { $0.key.hasSuffix("frameRate") })?.value, let value = Double(rate) {
                frameRate = value
            }
            if name == "p", let begin = attributes["begin"].flatMap({ SubtitleText.time($0, frameRate: frameRate) }) {
                let end = attributes["end"].flatMap { SubtitleText.time($0, frameRate: frameRate) }
                    ?? attributes["dur"].flatMap { SubtitleText.time($0, frameRate: frameRate) }.map { begin + $0 }
                if let end, end > begin { paragraph = (begin, end); text = "" }
            }
            if name == "br", paragraph != nil { text += "\n" }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if paragraph != nil { text += string }
        }

        func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
            let name = element.split(separator: ":").last.map(String.init) ?? element
            guard name == "p", let paragraph else { return }
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            cues.append(Cue(range: paragraph.begin..<paragraph.end, text: lines.joined(separator: "\n")
                .trimmingCharacters(in: .newlines)))
            self.paragraph = nil
        }
    }

    // MARK: Times

    /// A TTML time: a clock time ("01:02:03.5", or "01:02:03:12" in frames) or an offset with
    /// its unit ("2.5s", "500ms", "1.5m", "1h", "12f").
    static func time(_ text: String, frameRate: Double) -> Double? {
        let value = text.trimmingCharacters(in: .whitespaces)
        if value.contains(":") { return clockSeconds(value, frameRate: frameRate) }
        for (unit, scale) in [("ms", 0.001), ("h", 3600), ("m", 60), ("s", 1), ("f", 1 / frameRate)] where value.hasSuffix(unit) {
            return Double(value.dropLast(unit.count)).map { $0 * scale }
        }
        return Double(value)
    }

    /// "HH:MM:SS,mmm", "HH:MM:SS.mmm" or "HH:MM:SS:FF" in seconds.
    static func clockSeconds(_ text: String, frameRate: Double) -> Double? {
        let parts = text.replacingOccurrences(of: ",", with: ".").split(separator: ":")
        guard parts.count == 3 || parts.count == 4, let hours = Double(parts[0]), let minutes = Double(parts[1]),
              let seconds = Double(parts[2]) else { return nil }
        let frames = parts.count == 4 ? (Double(parts[3]) ?? 0) / frameRate : 0
        return hours * 3600 + minutes * 60 + seconds + frames
    }
}
