import Foundation

/// The T5Gemma tokenizer that Stable Audio 3 uses, read from its `tokenizer.json`.
///
/// Matches the Hugging Face fast tokenizer for this file: added tokens are split out first, spaces are replaced by
/// "▁", the whole text is one BPE word (the split on " " no longer matches after the replacement), merges are applied
/// by rank, and pieces that are not in the vocabulary fall back to their UTF-8 bytes (`<0xXX>`). No BOS/EOS is added.
/// Sequences are truncated and right-padded with id 0 to `maxLength`.
struct T5GemmaTokenizer: Sendable {
    let vocab: [String: Int32]
    let ranks: [String: Int]
    let addedTokens: [(content: String, id: Int32)]

    private struct File: Decodable {
        struct Model: Decodable {
            let type: String
            let byte_fallback: Bool
            let vocab: [String: Int32]
            let merges: [[String]]
        }
        struct AddedToken: Decodable { let content: String; let id: Int32 }
        let model: Model
        let added_tokens: [AddedToken]
    }

    init(contentsOf url: URL) throws {
        let file = try JSONDecoder().decode(File.self, from: Data(contentsOf: url))
        guard file.model.type == "BPE", file.model.byte_fallback else { throw CocoaError(.featureUnsupported) }
        guard file.model.merges.allSatisfy({ $0.count == 2 }),
              file.added_tokens.allSatisfy({ !$0.content.isEmpty }) else { throw CocoaError(.fileReadCorruptFile) }
        vocab = file.model.vocab
        var ranks: [String: Int] = [:]
        for (rank, pair) in file.model.merges.enumerated() {
            ranks[pair[0] + " " + pair[1]] = rank
        }
        self.ranks = ranks
        addedTokens = file.added_tokens
            .map { ($0.content, $0.id) }
            .sorted { $0.content.count > $1.content.count }
    }

    /// Token ids and the attention mask (1 = token, 0 = padding), both `maxLength` long.
    func encode(_ text: String, maxLength: Int = 256) throws -> (ids: [Int32], mask: [Int32]) {
        var ids: [Int32] = []
        for segment in splitAddedTokens(text) {
            switch segment {
            case .added(let id): ids.append(id)
            case .text(let piece): ids += try bpe(piece.replacingOccurrences(of: " ", with: "▁"))
            }
        }
        ids = Array(ids.prefix(maxLength))
        let mask = [Int32](repeating: 1, count: ids.count) + [Int32](repeating: 0, count: maxLength - ids.count)
        return (ids + [Int32](repeating: 0, count: maxLength - ids.count), mask)
    }

    enum Segment { case added(Int32), text(String) }

    func splitAddedTokens(_ text: String) -> [Segment] {
        var segments: [Segment] = []
        var pending = ""
        var rest = Substring(text)
        outer: while !rest.isEmpty {
            for token in addedTokens where rest.hasPrefix(token.content) {
                if !pending.isEmpty { segments.append(.text(pending)); pending = "" }
                segments.append(.added(token.id))
                rest = rest.dropFirst(token.content.count)
                continue outer
            }
            pending.append(rest.removeFirst())
        }
        if !pending.isEmpty { segments.append(.text(pending)) }
        return segments
    }

    func bpe(_ word: String) throws -> [Int32] {
        var symbols = word.unicodeScalars.map { String($0) }
        while symbols.count > 1 {
            var best: (rank: Int, index: Int)?
            for i in 0..<(symbols.count - 1) {
                if let rank = ranks[symbols[i] + " " + symbols[i + 1]], rank < (best?.rank ?? .max) {
                    best = (rank, i)
                }
            }
            guard let best else { break }
            let merged = symbols[best.index] + symbols[best.index + 1]
            // Merge every occurrence of this pair from left to right, as the reference BPE does for one rank.
            var next: [String] = []
            var i = 0
            while i < symbols.count {
                if i < symbols.count - 1, symbols[i] + symbols[i + 1] == merged,
                   ranks[symbols[i] + " " + symbols[i + 1]] == best.rank {
                    next.append(merged)
                    i += 2
                } else {
                    next.append(symbols[i])
                    i += 1
                }
            }
            symbols = next
        }
        return try symbols.flatMap { symbol -> [Int32] in
            if let id = vocab[symbol] { return [id] }
            return try symbol.utf8.map { byte in
                guard let id = vocab[String(format: "<0x%02X>", byte)] else { throw CocoaError(.fileReadCorruptFile) }
                return id
            }
        }
    }
}
