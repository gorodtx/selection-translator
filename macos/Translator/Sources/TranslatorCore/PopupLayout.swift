import CoreGraphics
import Foundation

/// Geometry for the translation panel.
///
/// The panel follows Maccy's floating panel: its top-left corner sits at the pointer,
/// clamped into the visible frame of that screen; its width is decided once per lookup
/// from the query alone; its height is whatever the content needs, up to a cap, with the
/// top edge fixed while it grows.
public enum PopupLayout {
    /// A word or a short phrase.
    public static let narrowWidth: CGFloat = 380
    /// A sentence, or a word too long for the narrow panel.
    public static let wideWidth: CGFloat = 440
    /// Width of the panel that only says something (no lookup behind it).
    public static let announcementWidth: CGFloat = 320

    /// Up to this many words the query is shown as a headword; beyond it, as a sentence.
    public static let headwordMaxWords = 3
    public static let narrowMaxCharacters = 32

    /// Absolute ceiling on the panel height, and the share of the screen it may take.
    public static let maxHeight: CGFloat = 620
    public static let maxScreenShare: CGFloat = 0.66
    /// Never shorter than one line of banner or header.
    public static let minHeight: CGFloat = 36

    public static func wordCount(_ query: String) -> Int {
        query.split(whereSeparator: { $0.isWhitespace }).count
    }

    /// More than a few words: shown as a quoted sentence with the translation as the main text.
    public static func isSentence(_ query: String) -> Bool {
        wordCount(query.trimmingCharacters(in: .whitespacesAndNewlines)) > headwordMaxWords
    }

    /// Decided at show time from the query and kept for the whole lookup, so the panel
    /// never jumps sideways while the result fills in.
    public static func width(forQuery query: String) -> CGFloat {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return narrowWidth }
        if wordCount(trimmed) <= headwordMaxWords && trimmed.count <= narrowMaxCharacters {
            return narrowWidth
        }
        return wideWidth
    }

    /// The tallest the panel may be on a screen whose visible frame is `visibleHeight` tall.
    public static func heightCap(forVisibleHeight visibleHeight: CGFloat) -> CGFloat {
        max(minHeight, min(visibleHeight * maxScreenShare, maxHeight))
    }

    /// The content's natural height, capped; the body scrolls inside when capped.
    public static func height(forNatural natural: CGFloat, visibleHeight: CGFloat) -> CGFloat {
        let rounded = natural.rounded(.up)
        return min(max(rounded, minHeight), heightCap(forVisibleHeight: visibleHeight))
    }

    /// Top-left corner at the pointer (AppKit coordinates, origin bottom-left), the whole
    /// panel kept inside `visible` so it never spills onto a neighbouring screen.
    public static func frame(for size: CGSize, pointer: CGPoint, visible: CGRect) -> CGRect {
        let origin = CGPoint(x: pointer.x, y: pointer.y - size.height)
        return CGRect(origin: constrained(origin, size: size, to: visible), size: size)
    }

    /// Leave the originating card readable when opening a translation from inside it.
    /// On a narrow screen, offset the new card so the earlier headers stay reachable.
    public static func nextPointer(
        _ pointer: CGPoint, width: CGFloat, visible: CGRect?, occupied: [CGRect]
    ) -> CGPoint {
        guard let visible else { return pointer }
        let size = CGSize(width: width, height: minHeight)
        let initial = frame(for: size, pointer: pointer, visible: visible)
        guard let previous = occupied.first(where: { $0.contains(pointer) || $0.intersects(initial) })
        else { return pointer }
        for x in [previous.maxX + 12, previous.minX - width - 12] {
            let candidate = CGRect(x: x, y: initial.minY, width: width, height: minHeight)
            if visible.contains(candidate), !occupied.contains(where: { $0.intersects(candidate) }) {
                return CGPoint(x: x, y: initial.maxY)
            }
        }
        let y = previous.maxY - minHeight
        return CGPoint(
            x: min(initial.minX + 24, max(visible.minX, visible.maxX - width)),
            y: y >= visible.minY + minHeight ? y : pointer.y
        )
    }

    /// A new height with the top edge fixed. When growing would cross the bottom of the
    /// visible frame the panel moves up just enough; it never leaves the screen at the top.
    public static func resized(_ frame: CGRect, toHeight height: CGFloat, visible: CGRect) -> CGRect {
        let size = CGSize(width: frame.width, height: height)
        let origin = CGPoint(x: frame.minX, y: frame.maxY - height)
        return CGRect(origin: constrained(origin, size: size, to: visible), size: size)
    }

    private static func constrained(_ origin: CGPoint, size: CGSize, to visible: CGRect) -> CGPoint {
        CGPoint(
            x: min(max(origin.x, visible.minX), max(visible.minX, visible.maxX - size.width)),
            y: min(max(origin.y, visible.minY), max(visible.minY, visible.maxY - size.height))
        )
    }
}

/// Which action ended a panel presentation.
public enum PopupHideReason: String, Equatable, Sendable {
    case dismissed
    case announcementEnded
    case programmatic

    public var endsSession: Bool { self == .dismissed }
}

/// What the panel has to show for a state.
public enum PopupContent {
    /// Whether the lookup produced anything worth reading.
    ///
    /// An engine that knows nothing about the text echoes it back as the "translation";
    /// that is no result, and the panel says so instead of repeating the query.
    public static func hasResult(_ state: ViewState) -> Bool {
        !PopupResult(state).isEmpty
    }

    /// The translation split into the alternatives the engines gave.
    ///
    /// The backend joins alternatives with "; ". For words that reads as a list
    /// ("банка; банк; берег") and stays one line of text; for sentences it glues two
    /// whole sentences together ("…все счета.; Комитет…"), so there each alternative
    /// becomes its own paragraph.
    public static func translationParagraphs(_ text: String) -> [String] {
        let parts = text.components(separatedBy: "; ")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let endsSentence: (String) -> Bool = { part in
            guard let last = part.last else { return false }
            return ".!?…".contains(last)
        }
        guard parts.count > 1, parts.dropLast().contains(where: endsSentence) else {
            return text.isEmpty ? [] : [text]
        }
        return parts
    }
}

/// Matches the lookup text on word boundaries while keeping the source spelling intact.
public struct PopupTermMatch {
    private let pattern: NSRegularExpression?

    public init(_ term: String) {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            pattern = nil
            return
        }
        let literal = NSRegularExpression.escapedPattern(for: trimmed)
        let wordCharacters = #"[\p{L}\p{M}\p{N}_]"#
        pattern = try? NSRegularExpression(
            pattern: "(?<!\(wordCharacters))\(literal)(?!\(wordCharacters))",
            options: .caseInsensitive
        )
    }

    public func ranges(in text: String) -> [Range<String.Index>] {
        guard let pattern else { return [] }
        let bounds = NSRange(text.startIndex..., in: text)
        return pattern.matches(in: text, range: bounds).compactMap { Range($0.range, in: text) }
    }
}

// MARK: - Footer

/// The menu-like rows at the bottom of the panel, in display order.
public enum PopupFooterRow: String, CaseIterable, Equatable, Sendable {
    case addToAnki
    case copyTranslation
    case newExamples
    case history

    public var title: String {
        switch self {
        case .addToAnki: return "Add to Anki…"
        case .copyTranslation: return "Copy Translation"
        case .newExamples: return "New Examples"
        case .history: return "History"
        }
    }

    /// The row Return activates when no row is highlighted (`.defaultAction`).
    public static let defaultRow: PopupFooterRow = .addToAnki

    /// The examples row's title, or nil when the row is not shown.
    ///
    /// "New Examples" replaces examples on screen; with none shown there is nothing to
    /// replace, and the command finds some. A sentence never shows examples, so it gets
    /// no row at all, whatever the backend offers.
    public static func examplesTitle(canRefresh: Bool, isSentence: Bool, hasExamples: Bool) -> String? {
        guard canRefresh else { return nil }
        if hasExamples { return PopupFooterRow.newExamples.title }
        return isSentence ? nil : "Find Examples"
    }
}

/// Keyboard selection through the footer rows, as ↑/↓ move through a menu.
public enum PopupFooterNavigation {
    public typealias Rows = [(row: PopupFooterRow, enabled: Bool)]

    /// The row highlighted after one arrow press. Disabled rows are skipped; with nothing
    /// highlighted, ↓ starts at the first enabled row and ↑ at the last. At either end the
    /// highlight stays where it is.
    ///
    /// - Parameters:
    ///   - rows: the rows on screen, in order, each with whether it is enabled.
    ///   - step: positive for ↓, negative for ↑.
    public static func move(from current: PopupFooterRow?, step: Int, rows: Rows) -> PopupFooterRow? {
        let enabled = rows.filter(\.enabled).map(\.row)
        guard !enabled.isEmpty else { return nil }
        guard let current, let index = enabled.firstIndex(of: current) else {
            return step >= 0 ? enabled.first : enabled.last
        }
        let next = min(max(index + (step >= 0 ? 1 : -1), 0), enabled.count - 1)
        return enabled[next]
    }

    /// What Return activates: the highlighted row when it is enabled, else the default
    /// row when that one is on screen and enabled, else nothing.
    public static func activation(highlighted: PopupFooterRow?, rows: Rows) -> PopupFooterRow? {
        let enabled = Set(rows.filter(\.enabled).map(\.row))
        if let highlighted, enabled.contains(highlighted) { return highlighted }
        return enabled.contains(PopupFooterRow.defaultRow) ? PopupFooterRow.defaultRow : nil
    }
}

/// Shortcut glyphs as VoiceOver should say them.
public enum KeyGlyphs {
    /// "⇧⌘" + "C" → "Shift-Command-C", "" + "↩" → "Return".
    public static func spoken(modifiers: String, key: String) -> String {
        (modifiers.map { name(for: String($0)) } + [name(for: key)]).joined(separator: "-")
    }

    private static func name(for glyph: String) -> String {
        switch glyph {
        case "⌃": return "Control"
        case "⌥": return "Option"
        case "⇧": return "Shift"
        case "⌘": return "Command"
        case "↩": return "Return"
        case "⌤": return "Enter"
        case "⎋": return "Escape"
        case "⇥": return "Tab"
        case "⌫": return "Delete"
        default: return glyph
        }
    }
}

// MARK: - Speech

/// What VoiceOver announces when a lookup settles. The panel never takes VoiceOver's
/// cursor (the user's app stays active), so a result nobody announces is never heard.
public enum PopupSpeech {
    /// The headword and its first translation, a sentence's translation, the reason the
    /// lookup failed, or that nothing was found.
    public static func summary(for state: ViewState, error: String?, result: PopupResult? = nil) -> String {
        let query = state.originalText.trimmingCharacters(in: .whitespacesAndNewlines)
        let result = result ?? PopupResult(state)
        guard !result.isEmpty else {
            if let error, !error.isEmpty { return error }
            return "No translation for “\(query)”."
        }
        let spokenTranslations = result.isSentence ? result.translations.prefix(1) : result.translations[...]
        let details = result.definitions.first ?? result.examples.first?.en ?? ""
        let spoken = spokenTranslations.isEmpty ? details : spokenTranslations.joined(separator: "; ")
        return result.isSentence ? spoken : "\(query): \(spoken)"
    }
}
