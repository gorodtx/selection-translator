import Foundation

/// Display content only. Copy and Add to Anki still use the full lookup.
public struct PopupResult {
    public let translations: [String]
    public let definitions: [String]
    public let examples: [ExamplePair]
    public let isSentence: Bool

    public init(_ state: ViewState) {
        isSentence = PopupLayout.isSentence(state.originalText)
        let query = Self.translationKey(state.originalText)
        let parts = isSentence
            ? PopupContent.translationParagraphs(state.translationText)
            : state.translationText.components(separatedBy: "; ")
        let senses = (state.apple?.groupedEntries ?? []).flatMap(\.senses)
        let ranked = Self.unique(parts.map(Self.cleanTranslation)).filter { Self.translationKey($0) != query }
        // Older lookups can have a dictionary result without a ranked translation.
        translations = ranked.isEmpty && !isSentence
            ? Self.unique(senses.flatMap { $0.translation.components(separatedBy: " / ") }.map(Self.cleanTranslation))
                .filter { Self.translationKey($0) != query }
            : ranked
        definitions = Self.unique(state.definitionsItems.map(Self.trimmed))
        var seen = Set<String>()
        let dictionaryExamples = senses.flatMap(\.examples)
        let candidates = state.examples.map { ExamplePair(en: $0.en, ru: "") } + dictionaryExamples
        let translatedExamples = dictionaryExamples.reduce(into: [String: String]()) { translations, pair in
            let key = Self.translationKey(Self.stripLabels(pair.en))
            let russian = Self.cleanTranslation(pair.ru)
            if !russian.isEmpty, translations[key] == nil { translations[key] = russian }
        }
        examples = candidates.compactMap { pair in
            let english = Self.stripLabels(pair.en)
            let key = Self.translationKey(english)
            guard !key.isEmpty, !Self.isCredit(english), seen.insert(key).inserted else { return nil }
            return ExamplePair(en: english, ru: translatedExamples[key] ?? "")
        }
    }

    public var isEmpty: Bool { translations.isEmpty && definitions.isEmpty && examples.isEmpty }

    private static let serviceLabels = try! NSRegularExpression(
        pattern: #"\s*\((?:m|f|masc|fem|impf|pf|interrog|rel|informal|directory)\.?\)"#,
        options: .caseInsensitive
    )
    private static let cyrillicStress = try! NSRegularExpression(pattern: "(?<=\\p{IsCyrillic})[\u{0300}\u{0301}]")
    private static let subtitleCredits = try! NSRegularExpression(
        pattern: #"\b(?:main translator|spot translator|subtitles? by)\s*:"#, options: .caseInsensitive
    )

    private static func cleanTranslation(_ text: String) -> String {
        let value = replace(cyrillicStress, in: stripLabels(text).decomposedStringWithCanonicalMapping)
        return value.precomposedStringWithCanonicalMapping
    }

    private static func stripLabels(_ text: String) -> String { trimmed(replace(serviceLabels, in: text)) }

    private static func replace(_ expression: NSRegularExpression, in text: String) -> String {
        expression.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
    }

    private static func isCredit(_ text: String) -> Bool {
        subtitleCredits.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter {
            let key = translationKey($0)
            return !key.isEmpty && seen.insert(key).inserted
        }
    }

    private static func translationKey(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)).lowercased()
    }

    private static func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
}
