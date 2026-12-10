import Foundation

public enum TachieDisplayMode: String, Sendable, CaseIterable {
    case selection
    case exclusive
    case forced
}

public enum TachieAnimationKind: String, Sendable, CaseIterable {
    case lip
    case blink
}

public enum TachieFlipDirection: String, Sendable, CaseIterable {
    case horizontal = ":flipx"
    case vertical = ":flipy"
    case both = ":flipxy"
}

public struct TachieControlName: Sendable, Equatable {
    public var rawName: String
    public var displayName: String
    public var displayMode: TachieDisplayMode
    public var cooperationGroup: String?
    public var animation: TachieAnimationKind?
    public var flipDirection: TachieFlipDirection?
    public var overlaysOriginal: Bool

    public static func parse(_ rawName: String, isFolder: Bool) -> Self {
        let flip = firstFlip(in: rawName)
        if let flip {
            return Self(
                rawName: rawName,
                displayName: removing(flip.range, from: rawName),
                displayMode: .selection,
                cooperationGroup: nil,
                animation: nil,
                flipDirection: flip.direction,
                overlaysOriginal: flip.overlaysOriginal
            )
        }

        let displayMode: TachieDisplayMode
        let displayRange: Range<String.Index>?
        if rawName.first == "*" {
            displayMode = .exclusive
            displayRange = rawName.startIndex..<rawName.index(after: rawName.startIndex)
        } else if rawName.first == "!" {
            displayMode = .forced
            displayRange = rawName.startIndex..<rawName.index(after: rawName.startIndex)
        } else {
            displayMode = .selection
            displayRange = nil
        }

        let cooperation = displayMode != .forced ? firstCooperation(in: rawName) : nil
        let animation = isFolder ? firstAnimation(in: rawName) : nil
        let activeRanges = [displayRange, cooperation?.range, animation?.range].compactMap { $0 }
        return Self(
            rawName: rawName,
            displayName: removing(activeRanges, from: rawName),
            displayMode: displayMode,
            cooperationGroup: cooperation?.name,
            animation: animation?.kind,
            flipDirection: nil,
            overlaysOriginal: false
        )
    }

    public func settingDisplayMode(_ mode: TachieDisplayMode) -> String {
        var value = rawName
        if value.first == "*" || value.first == "!" { value.removeFirst() }
        switch mode {
        case .selection: return value
        case .exclusive: return "*" + value
        case .forced: return "!" + value
        }
    }

    public func settingAnimation(_ kind: TachieAnimationKind?) -> String {
        var value = rawName
        if let existing = Self.firstAnimation(in: value) {
            value.removeSubrange(existing.range)
        }
        guard let kind else { return value }
        return value + (kind == .lip ? ":lip" : ":blink")
    }

    public func settingCooperationGroup(_ name: String?) -> String {
        var value = rawName
        let token = name.map { ":common:(\($0))" } ?? ""
        guard let existing = Self.firstCooperation(in: value) else { return value + token }
        value.replaceSubrange(existing.range, with: token)
        return value
    }

    /// A cooperation group names its category before the first "/", like 服/デフォルト服.
    public static func cooperationCategory(of group: String) -> String? {
        group.firstIndex(of: "/").map { String(group[..<$0]) }
    }

    /// The same group under another category, or under none.
    public static func cooperationGroup(_ group: String, inCategory category: String?) -> String {
        let name = group.firstIndex(of: "/").map { String(group[group.index(after: $0)...]) } ?? group
        return category.map { $0 + "/" + name } ?? name
    }

    public func settingFlip(_ direction: TachieFlipDirection?) -> String {
        var value = rawName
        if let existing = Self.firstFlip(in: value) {
            value.removeSubrange(existing.range)
        }
        guard let direction else { return value }
        return value + direction.rawValue
    }

    private struct FlipMatch {
        var range: Range<String.Index>
        var direction: TachieFlipDirection
        var overlaysOriginal: Bool
    }

    private struct CooperationMatch {
        var range: Range<String.Index>
        var name: String
    }

    private struct AnimationMatch {
        var range: Range<String.Index>
        var kind: TachieAnimationKind
    }

    private static func firstFlip(in value: String) -> FlipMatch? {
        var matches: [FlipMatch] = []
        for direction in TachieFlipDirection.allCases {
            var searchStart = value.startIndex
            while searchStart < value.endIndex,
                  let range = value.range(of: direction.rawValue, range: searchStart..<value.endIndex) {
                var end = range.upperBound
                var overlay = false
                if end < value.endIndex, value[end] == "+" {
                    overlay = true
                    end = value.index(after: end)
                }
                matches.append(FlipMatch(
                    range: range.lowerBound..<end,
                    direction: direction,
                    overlaysOriginal: overlay
                ))
                searchStart = end
            }
        }
        return matches.min {
            if $0.range.lowerBound != $1.range.lowerBound {
                return $0.range.lowerBound < $1.range.lowerBound
            }
            return value.distance(from: $0.range.lowerBound, to: $0.range.upperBound)
                > value.distance(from: $1.range.lowerBound, to: $1.range.upperBound)
        }
    }

    private static func firstCooperation(in value: String) -> CooperationMatch? {
        let marker = ":common:("
        guard let start = value.range(of: marker),
              let end = value[start.upperBound...].firstIndex(of: ")") else { return nil }
        return CooperationMatch(
            range: start.lowerBound..<value.index(after: end),
            name: String(value[start.upperBound..<end])
        )
    }

    private static func firstAnimation(in value: String) -> AnimationMatch? {
        let candidates: [(String, TachieAnimationKind)] = [(":lip", .lip), (":blink", .blink)]
        return candidates.compactMap { marker, kind in
            value.range(of: marker).map { AnimationMatch(range: $0, kind: kind) }
        }.min { $0.range.lowerBound < $1.range.lowerBound }
    }

    private static func removing(_ range: Range<String.Index>, from value: String) -> String {
        removing([range], from: value)
    }

    private static func removing(_ ranges: [Range<String.Index>], from value: String) -> String {
        var result = value
        for range in ranges.sorted(by: { $0.lowerBound > $1.lowerBound }) {
            result.removeSubrange(range)
        }
        return result
    }
}
