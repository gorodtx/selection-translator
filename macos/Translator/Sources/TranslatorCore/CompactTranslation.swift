import Foundation

/// A preview of the same lookup shown by the expanded card.
public struct CompactTranslation {
    public let translations: [String]
    public let example: String?
    public let remainder: String?

    public init(_ state: ViewState) {
        self.init(result: PopupResult(state))
    }

    public init(result: PopupResult) {
        let examples = result.examples.prefix(3).map { pair in
            pair.ru.isEmpty ? pair.en : "\(pair.en) — \(pair.ru)"
        }
        translations = Array(result.translations.prefix(3))
        example = examples.first
        let hidden = result.translations.dropFirst(translations.count).prefix(2) + result.definitions.prefix(2) + examples.dropFirst()
        let excerpt = hidden.prefix(2).joined(separator: "\n")
        remainder = excerpt.isEmpty ? nil : excerpt
    }
}
