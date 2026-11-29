import Foundation

/// A preview of the same lookup shown by the expanded card.
public struct CompactTranslation {
    public let translations: [String]
    public let example: String?
    public let remainder: String?

    public init(_ state: ViewState) {
        let senses = (state.apple?.groupedEntries ?? []).flatMap(\.senses)
        let inlineTranslations = state.translationText.components(separatedBy: "; ")
        let query = state.originalText.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidates = inlineTranslations + senses.map(\.translation)
        var seen = Set<String>()
        let alternatives = candidates.map(Self.trimmed).filter { candidate in
            !candidate.isEmpty && candidate.caseInsensitiveCompare(query) != .orderedSame
                && seen.insert(candidate.lowercased()).inserted
        }

        let dictionaryExamples = senses.flatMap(\.examples).map { pair in
            pair.ru.isEmpty ? pair.en : "\(pair.en) — \(pair.ru)"
        }
        let examples = (state.examples.map(\.en) + dictionaryExamples)
            .map(Self.trimmed).filter { !$0.isEmpty }
        translations = Array(alternatives.prefix(3))
        example = examples.first
        let extraExamples = examples.dropFirst().filter { $0 != examples.first }
        let hidden = Array(alternatives.dropFirst(translations.count))
            + state.definitionsItems + extraExamples + senses.map(\.label)
        let excerpt = hidden.lazy.map(Self.trimmed).filter { !$0.isEmpty }.prefix(2).joined(separator: "\n")
        remainder = excerpt.isEmpty ? nil : excerpt
    }

    private static func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
