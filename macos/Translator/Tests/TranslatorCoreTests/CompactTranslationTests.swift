import Testing
@testable import TranslatorCore

struct CompactTranslationTests {
    @Test func keepsRankedTranslationsWithoutAppendingDictionaryRows() {
        let state = ViewState(
            original: "bank",
            translationRaw: "берег; банк; БАНК",
            definitionsItems: ["An organization that keeps money."],
            examples: [.init(en: "A river bank."), .init(en: "She works at a bank.")],
            apple: AppleLexical(entries: [
                .init(pos: "noun", senses: [
                    .init(index: 1, translation: "берег"),
                    .init(index: 2, translation: "насыпь"),
                    .init(index: 3, translation: "отмель"),
                ]),
            ])
        )

        let preview = CompactTranslation(state)

        #expect(preview.translations == ["берег", "банк"])
        #expect(preview.example == "A river bank.")
        #expect(preview.remainder == "An organization that keeps money.\nShe works at a bank.")
    }

    @Test func handlesAnEchoAndDictionaryExamplesFromAnOlderPayload() {
        let state = ViewState(
            original: "bank",
            translation: "bank",
            examples: [.init(en: " ")],
            apple: AppleLexical(senses: [
                .init(index: 1, translation: "берег", examples: [
                    .init(en: "river bank", ru: "берег реки"),
                    .init(en: "at the bank", ru: ""),
                ]),
            ])
        )

        let preview = CompactTranslation(state)

        #expect(preview.translations == ["берег"])
        #expect(preview.example == "river bank — берег реки")
        #expect(preview.remainder == "at the bank")
    }

    @Test func doesNotInventHiddenContentForASingleTranslation() {
        let preview = CompactTranslation(ViewState(original: "hello", translationRaw: "привет"))

        #expect(preview.translations == ["привет"])
        #expect(preview.example == nil)
        #expect(preview.remainder == nil)
    }

    @Test func capsLabeledSentenceAlternatives() {
        let preview = CompactTranslation(ViewState(
            original: "The bank is open today.",
            translationRaw: "Банк сегодня открыт.; Сегодня банк работает.; Банк работает сегодня.; Сегодня банк открыт."
        ))

        #expect(preview.translations == ["Банк сегодня открыт.", "Сегодня банк работает.", "Банк работает сегодня."])
        #expect(preview.remainder == "Сегодня банк открыт.")
    }
}
