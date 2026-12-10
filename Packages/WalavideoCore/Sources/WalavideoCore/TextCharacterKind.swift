import Foundation

public struct TextTypography: Codable, Sendable, Hashable {
    public var font: TextFontReference
    public var variationAxes: [UInt32: Double]
    public var fontSize: Double
    public var syntheticBold: Bool
    public var syntheticItalic: Bool
    public var isUnderlined: Bool
    public var isStruckThrough: Bool
}

public struct TextCharacterGroup: Identifiable, Codable, Sendable, Hashable {
    public let id: UUID
    public let kinds: [TextCharacterKind]
    public var typography: TextTypography

    public init(id: UUID = UUID(), kinds: [TextCharacterKind], typography: TextTypography) {
        self.id = id
        self.kinds = kinds
        self.typography = typography
    }
}

/// A character type can be matched without knowing how an editor presents its groups.
public enum TextCharacterKind: Codable, Sendable, Hashable {
    case emoji
    case decimalNumber
    case symbol
    case script(String)

    public static let availableKinds: [Self] = [.emoji, .decimalNumber, .symbol]
        + scriptNames.split(whereSeparator: \.isWhitespace).map(String.init)
            .filter { scriptExpression($0) != nil }
            .map(Self.script)

    public var unicodeName: String {
        switch self {
        case .emoji: "Emoji"
        case .decimalNumber: "Decimal_Number"
        case .symbol: "Symbol"
        case let .script(name): name
        }
    }

    // Unicode 17.0 PropertyValueAliases, Script long names. Foundation selects the
    // scripts the current OS can match. Common, Inherited, and Unknown are ungrouped.
    private static let scriptNames = """
        Adlam Ahom Anatolian_Hieroglyphs Arabic Armenian Avestan
        Balinese Bamum Bassa_Vah Batak Bengali Beria_Erfe
        Bhaiksuki Bopomofo Brahmi Braille Buginese Buhid
        Canadian_Aboriginal Carian Caucasian_Albanian Chakma Cham Cherokee
        Chorasmian Coptic Cuneiform Cypriot Cypro_Minoan Cyrillic
        Deseret Devanagari Dives_Akuru Dogra Duployan Egyptian_Hieroglyphs
        Elbasan Elymaic Ethiopic Garay Georgian Glagolitic
        Gothic Grantha Greek Gujarati Gunjala_Gondi Gurmukhi
        Gurung_Khema Han Hangul Hanifi_Rohingya Hanunoo Hatran
        Hebrew Hiragana Imperial_Aramaic Inscriptional_Pahlavi Inscriptional_Parthian Javanese
        Kaithi Kannada Katakana Kawi Kayah_Li Kharoshthi
        Khitan_Small_Script Khmer Khojki Khudawadi Kirat_Rai Lao
        Latin Lepcha Limbu Linear_A Linear_B Lisu
        Lycian Lydian Mahajani Makasar Malayalam Mandaic
        Manichaean Marchen Masaram_Gondi Medefaidrin Meetei_Mayek Mende_Kikakui
        Meroitic_Cursive Meroitic_Hieroglyphs Miao Modi Mongolian Mro
        Multani Myanmar Nabataean Nag_Mundari Nandinagari New_Tai_Lue
        Newa Nko Nushu Nyiakeng_Puachue_Hmong Ogham Ol_Chiki
        Ol_Onal Old_Hungarian Old_Italic Old_North_Arabian Old_Permic Old_Persian
        Old_Sogdian Old_South_Arabian Old_Turkic Old_Uyghur Oriya Osage
        Osmanya Pahawh_Hmong Palmyrene Pau_Cin_Hau Phags_Pa Phoenician
        Psalter_Pahlavi Rejang Runic Samaritan Saurashtra Sharada
        Shavian Siddham Sidetic SignWriting Sinhala Sogdian
        Sora_Sompeng Soyombo Sundanese Sunuwar Syloti_Nagri Syriac
        Tagalog Tagbanwa Tai_Le Tai_Tham Tai_Viet Tai_Yo
        Takri Tamil Tangsa Tangut Telugu Thaana
        Thai Tibetan Tifinagh Tirhuta Todhri Tolong_Siki
        Toto Tulu_Tigalari Ugaritic Vai Vithkuqi Wancho
        Warang_Citi Yezidi Yi Zanabazar_Square
        """

    public func matches(_ character: Character) -> Bool {
        let scalars = character.unicodeScalars
        let emoji = scalars.contains { $0.properties.isEmojiPresentation }
            || (scalars.contains { [0x200D, 0x20E3, 0xFE0F].contains($0.value) }
                && scalars.contains { $0.properties.isEmoji })
        if emoji { return self == .emoji }
        guard let scalar = scalars.first else { return false }
        if scalar.properties.generalCategory == .decimalNumber {
            return self == .decimalNumber
        }
        switch scalar.properties.generalCategory {
        case .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation,
             .initialPunctuation, .finalPunctuation, .otherPunctuation,
             .mathSymbol, .currencySymbol, .modifierSymbol, .otherSymbol:
            return self == .symbol
        default:
            break
        }
        guard case let .script(name) = self,
              name.unicodeScalars.allSatisfy({
                  (65...90).contains($0.value) || (97...122).contains($0.value)
                      || $0.value == 95 || $0.value == 45 || $0.value == 32
              }),
              !["common", "inherited", "unknown", "zyyy", "zinh", "zzzz"].contains(
                  name.lowercased().filter { $0 != "_" && $0 != "-" && $0 != " " }
              ),
              let expression = Self.scriptExpression(name) else { return false }
        let text = String(scalar)
        return expression.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)) != nil
    }

    private static func scriptExpression(_ name: String) -> NSRegularExpression? {
        if let cached = scriptExpressions.object(forKey: name as NSString) { return cached }
        guard let expression = try? NSRegularExpression(pattern: "\\p{Script=\(name)}") else { return nil }
        scriptExpressions.setObject(expression, forKey: name as NSString)
        return expression
    }

    nonisolated(unsafe) private static let scriptExpressions = NSCache<NSString, NSRegularExpression>()
}
