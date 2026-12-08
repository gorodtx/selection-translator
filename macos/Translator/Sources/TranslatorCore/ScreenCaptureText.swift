import Foundation

/// Text in screen reading order. Token bounds use normalized top-left coordinates.
public struct ScreenCaptureText: Sendable {
    public struct Token: Sendable {
        public let text: String
        public let bounds: CGRect
        public let line: Int
        public let isTranslatable: Bool
        fileprivate let containsLatin: Bool
        private static let latin = try! NSRegularExpression(pattern: #"\p{Latin}"#)
        private static let otherLetter = try! NSRegularExpression(pattern: #"(?!\p{Latin})\p{L}"#)

        public init(text: String, bounds: CGRect, line: Int) {
            self.text = text
            self.bounds = bounds
            self.line = line
            let range = NSRange(location: 0, length: text.utf16.count)
            let containsLatin = Self.latin.rangeOfFirstMatch(in: text, range: range).location != NSNotFound
            self.containsLatin = containsLatin
            isTranslatable = containsLatin
                && Self.otherLetter.rangeOfFirstMatch(in: text, range: range).location == NSNotFound
        }
    }

    public let tokens: [Token]

    public init(tokens: [Token]) {
        self.tokens = tokens
    }

    public func query(from start: Int, through end: Int) -> String? {
        guard tokens.indices.contains(start), tokens.indices.contains(end) else { return nil }
        let selection = tokens[min(start, end)...max(start, end)]
        guard selection.contains(where: \.containsLatin) else { return nil }
        let hasMixedToken = selection.contains { $0.containsLatin && !$0.isTranslatable }
        let words = hasMixedToken ? Array(selection) : selection.filter(\.isTranslatable)
        return words.map(\.text).joined(separator: " ")
    }
}
