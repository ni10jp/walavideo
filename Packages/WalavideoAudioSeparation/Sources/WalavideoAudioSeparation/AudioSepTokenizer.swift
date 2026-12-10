import Foundation

/// RoBERTa byte-level BPE for the tokenizer shipped with the AudioSep text encoder.
struct AudioSepTokenizer: Sendable {
    static let length = 512
    private let vocabulary: [String: Int32]
    private let ranks: [String: Int]
    private let pieces: NSRegularExpression
    private let specials: NSRegularExpression

    private static let piecePattern = #"'s|'t|'re|'ve|'m|'ll|'d| ?\p{L}+| ?\p{N}+| ?[^\s\p{L}\p{N}]+|\s+(?!\S)|\s+"#
    private static let byteSymbols: [String] = {
        let visible = Set((33...126).map { $0 } + (161...172).map { $0 } + (174...255).map { $0 })
        var replacement = 256
        return (0...255).map { byte in
            if visible.contains(byte) { return String(UnicodeScalar(UInt8(byte))) }
            defer { replacement += 1 }
            return String(decoding: [UInt16(replacement)], as: UTF16.self)
        }
    }()

    init(contentsOf url: URL) throws {
        struct Tokenizer: Decodable {
            struct Model: Decodable {
                let vocab: [String: Int32]
                let merges: [String]
            }
            let model: Model
        }
        let model = try JSONDecoder().decode(Tokenizer.self, from: Data(contentsOf: url)).model
        guard model.vocab["<s>"] == 0, model.vocab["<pad>"] == 1, model.vocab["</s>"] == 2,
              model.vocab["<unk>"] == 3, model.vocab["<mask>"] == 50_264 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        pieces = try NSRegularExpression(pattern: Self.piecePattern)
        specials = try NSRegularExpression(pattern: #"\s*<mask>|<s>|</s>|<pad>|<unk>"#)
        vocabulary = model.vocab
        ranks = model.merges.enumerated().reduce(into: [:]) { $0[$1.element] = $1.offset }
    }

    func encode(_ text: String) throws -> (ids: [Int32], mask: [Float]) {
        var ids: [Int32] = [0]
        let limit = Self.length - 1
        func appendPieces(_ text: String, range: NSRange) throws {
            let source = text as NSString
            for match in pieces.matches(in: text, range: range) {
                var symbols = source.substring(with: match.range).utf8.map { Self.byteSymbols[Int($0)] }
                while symbols.count > 1 {
                    var best = Int.max
                    var pair: (String, String)?
                    for (left, right) in zip(symbols, symbols.dropFirst()) {
                        if let rank = ranks[left + " " + right], rank < best {
                            best = rank
                            pair = (left, right)
                        }
                    }
                    guard let (left, right) = pair else { break }
                    var merged: [String] = []
                    var index = 0
                    while index < symbols.count {
                        if symbols[index] == left, index + 1 < symbols.count, symbols[index + 1] == right {
                            merged.append(left + right)
                            index += 2
                        } else {
                            merged.append(symbols[index])
                            index += 1
                        }
                    }
                    symbols = merged
                }
                for symbol in symbols {
                    guard ids.count < limit else { return }
                    guard let id = vocabulary[symbol] else { throw CocoaError(.fileReadCorruptFile) }
                    ids.append(id)
                }
            }
        }
        let source = text as NSString
        var start = 0
        for match in specials.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            try appendPieces(text, range: NSRange(location: start, length: match.range.location - start))
            if ids.count == limit { break }
            let special = source.substring(with: match.range).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let id = vocabulary[special] else { throw CocoaError(.fileReadCorruptFile) }
            ids.append(id)
            start = NSMaxRange(match.range)
        }
        if ids.count < limit {
            try appendPieces(text, range: NSRange(location: start, length: source.length - start))
        }
        ids.append(2)
        let length = ids.count
        ids += [Int32](repeating: 1, count: Self.length - length)
        return (ids, [Float](repeating: 1, count: length) + [Float](repeating: 0, count: Self.length - length))
    }
}
