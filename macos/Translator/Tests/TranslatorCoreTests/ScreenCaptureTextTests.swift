import Foundation
import Testing
@testable import TranslatorCore

@Suite struct ScreenCaptureTextTests {
    @Test func cleansMixedLinesInReadingOrder() {
        let text = ScreenCaptureText(tokens: [
            .init(text: "look", bounds: .zero, line: 0),
            .init(text: "это", bounds: .zero, line: 0),
            .init(text: "up", bounds: .zero, line: 1),
            .init(text: "unrelated", bounds: .zero, line: 2),
        ])

        #expect(text.query(from: 0, through: 0) == "look")
        #expect(text.query(from: 0, through: 2) == "look up")
        #expect(text.query(from: 2, through: 0) == "look up")
        #expect(text.query(from: 1, through: 1) == nil)
        #expect(text.query(from: 0, through: 4) == nil)
    }

    @Test func acceptsNamesAndPunctuationInsideLatinWords() {
        let text = ScreenCaptureText(tokens: [
            .init(text: "NASA", bounds: .zero, line: 0),
            .init(text: "don’t", bounds: .zero, line: 0),
            .init(text: "B2B", bounds: .zero, line: 0),
            .init(text: "café", bounds: .zero, line: 0),
            .init(text: "42", bounds: .zero, line: 0),
        ])

        #expect(text.tokens.map(\.isTranslatable) == [true, true, true, true, false])
        #expect(text.query(from: 0, through: 4) == "NASA don’t B2B café")
    }

    @Test func classifiesWholeUnicodeTokensIncludingSupplementaryScalars() {
        let tokens = ["e\u{301}", "😀É", "A𐌰", "👩‍💻", "LatinК", "Å", ""]
        #expect(tokens.map { ScreenCaptureText.Token(text: $0, bounds: .zero, line: 0).isTranslatable }
                == [true, true, false, false, false, true, false])
    }

    @Test func retainsOnlyTheSelectedSpanWhenATokenCannotBeCleaned() {
        let text = ScreenCaptureText(tokens: [
            .init(text: "outside", bounds: .zero, line: 0),
            .init(text: "lookэто", bounds: .zero, line: 0),
            .init(text: "up", bounds: .zero, line: 0),
        ])

        #expect(!text.tokens[1].isTranslatable)
        #expect(text.query(from: 1, through: 2) == "lookэто up")
    }
}
