import CoreText
import Foundation

/// 日本語と欧文・数字の境目に入れる八分空き。macOS の Core Text がシステムフォントで空ける場所を、
/// Core Text 自身に問い合わせて決める。字の分類の表は持たないので、OS の判定にそのまま従う。
enum JapaneseLatinSpacing {
    /// Apple の標準の量。字の大きさに対する 1/8。
    static let amount: CGFloat = 1.0 / 8

    private static let probeSize: CGFloat = 100
    // CTFont は作ったあと変わらず、NSCache は複数のスレッドから使える。
    nonisolated(unsafe) private static let probeFont = CTFontCreateWithName(".AppleSystemUIFont" as CFString, probeSize, nil)
    nonisolated(unsafe) private static let decisions = NSCache<NSNumber, NSNumber>()

    /// `left` の直後に `right` が続くとき、その境目に空きを入れるか。
    static func spaces(between left: Unicode.Scalar, and right: Unicode.Scalar) -> Bool {
        // 空きが入るのは、字種が漢字・かなの側と、それ以外の側に分かれる境目だけ。
        guard mayBeIdeograph(left) != mayBeIdeograph(right) else { return false }
        let key = NSNumber(value: UInt64(left.value) << 32 | UInt64(right.value))
        if let known = decisions.object(forKey: key) { return known.boolValue }
        let gap = (width(String(left) + String(right)) - width(String(left)) - width(String(right))) / probeSize
        let decision = abs(gap - amount) < 0.01
        decisions.setObject(NSNumber(value: decision), forKey: key)
        return decision
    }

    /// 漢字・かな・全角形を含みうる範囲。ここに入る字と入らない字の境目だけを問い合わせる。
    private static func mayBeIdeograph(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x2E80...0x9FFF, 0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF00...0xFFEF, 0x20000...0x3134F: true
        default: false
        }
    }

    private static func width(_ string: String) -> CGFloat {
        let attributed = NSAttributedString(string: string, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): probeFont
        ])
        return CTLineGetTypographicBounds(CTLineCreateWithAttributedString(attributed), nil, nil, nil)
    }
}
