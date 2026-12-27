import SwiftUI
import TranslatorCore

/// The content of the translation panel: a dictionary entry laid out like a system
/// popover, with Maccy's menu-like footer.
///
/// It never sizes its window. It reports its natural height — header + body + banner +
/// footer, each measured at the width it is given — and the panel controller decides the
/// frame. The body is the only flexible part: when the panel is capped, it scrolls inside
/// its own clipped region and nothing can draw over the header or the footer.
struct TranslationPopupView: View {
    @Bindable var model: TranslationModel
    var chrome: PopupChrome
    var onNaturalHeight: (CGFloat, Bool, Int) -> Void
    /// A footer row was clicked or its shortcut pressed; the panel controller runs it.
    var onActivate: (PopupFooterRow) -> Void
    var onExpand: () -> Void
    var onClose: () -> Void

    @State private var parts = HeightParts()
    /// The body is scrolled away from its top: a hairline separates it from the header,
    /// as a title bar gains its separator once content moves under it.
    @State private var scrolled = false

    var body: some View {
        GeometryReader { geometry in
            let progress = chrome.progress(at: geometry.size.height)
            VStack(alignment: .leading, spacing: 0) {
                measured(\.header) { header }
                    .overlay(alignment: .bottom) {
                        if scrolled {
                            Divider().padding(.horizontal, PopupMetrics.rowInset + PopupMetrics.separatorInset)
                        }
                    }
                ScrollView(.vertical) {
                    measured(\.body) { content(progress: progress) }
                }
                .scrollBounceBehavior(.basedOnSize)
                .scrollIndicators(.never)
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    geometry.contentOffset.y + geometry.contentInsets.top > 0.5
                } action: { _, isScrolled in
                    scrolled = isScrolled
                }
                // A new lookup starts at the top, not where the last one was scrolled to.
                .id(query)
                bottom(progress: progress)
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .top)
        }
        .clipped()
        // The bare background moves the panel; text on top of it selects instead.
        .background { WindowDragArea() }
        .ignoresSafeArea()
        // The model animates its state changes; the panel does not cross-fade text.
        .transaction { $0.animation = nil }
    }

    // MARK: - Measuring

    /// Wraps a fixed-height part and reports its natural height. The wrapper always
    /// exists, so a part that empties reports zero instead of keeping its last value.
    private func measured(
        _ part: ReferenceWritableKeyPath<HeightParts, CGFloat>,
        @ViewBuilder _ content: () -> some View
    ) -> some View {
        let isBody = part == \HeightParts.body
        let compact = isBody && chrome.isCompact
        let showing = chrome.showCount
        return VStack(alignment: .leading, spacing: 0) { content() }
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: HeightSample.self) {
                HeightSample(height: $0.size.height, compact: compact, showing: showing)
            } action: { sample in
                guard sample.showing == chrome.showCount else { return }
                let modeChanged = isBody && parts.bodyIsCompact != sample.compact
                guard modeChanged || abs(parts[keyPath: part] - sample.height) > 0.25 else { return }
                parts[keyPath: part] = sample.height
                if isBody {
                    parts.bodyIsCompact = sample.compact
                    if sample.compact { parts.compactBody = sample.height }
                }
                let footerInset = showsFooter ? PopupMetrics.rowInset : 0
                let historyHeight = showsFooter && parts.bodyIsCompact ? PopupMetrics.rowHeight : 0
                onNaturalHeight(parts.total + footerInset + historyHeight, parts.bodyIsCompact, sample.showing)
            }
            // A full result can measure the same height as a short compact result.
            .id(compact)
    }

    // MARK: - State

    private var state: ViewState { model.state }
    private var query: String { state.originalText.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isSentence: Bool { PopupLayout.isSentence(query) }

    private var hasResult: Bool { !model.popupResult.isEmpty }
    private var showsFooter: Bool { !announcing && hasResult }

    /// A finished lookup that found nothing (as opposed to an announcement, which has no query).
    private var isNoResult: Bool { !query.isEmpty && !state.loading && !hasResult }

    /// The panel holds an announcement. The lookup stays in the model underneath it —
    /// Add to Anki may be reading it — and is simply not drawn.
    private var announcing: Bool { chrome.announcing }

    // MARK: - Header

    @ViewBuilder
    private var header: some View {
        if !announcing, !query.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if isSentence {
                    Text(query)
                        .font(PopupTypography.body)
                        .popupSecondaryText()
                        .lineLimit(4)
                        .truncationMode(.tail)
                        .textSelection(.enabled)
                } else {
                    Text(query)
                        .font(PopupTypography.headword.weight(.semibold))
                        .lineLimit(2)
                        .textSelection(.enabled)
                }
                Spacer(minLength: 0)
                if state.hasTranslation && !state.loading {
                    Button { model.openMemory?() } label: {
                        Image(systemName: "photo.on.rectangle.angled")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Create Association")
                    .help("Create Association")
                }
                if state.loading {
                    ProgressView()
                        .controlSize(.small)
                        .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
                        .accessibilityLabel("Translating")
                }
            }
            .padding(.trailing, 30)
            .overlay(alignment: .topTrailing) {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Close Translation")
                .help("Close Translation (⌘W)")
            }
            .padding(.horizontal, PopupMetrics.textInset)
            .padding(.top, 12)
            .padding(.bottom, 8)
        }
    }

    // MARK: - Body

    @ViewBuilder
    private func content(progress: Double) -> some View {
        if announcing {
            EmptyView()
        } else if hasResult, chrome.isCompact {
            compactContent
        } else if hasResult, chrome.revealProgress != nil {
            resultContent(model.popupResult)
                .mask { revealDetailMask(progress: progress) }
                .overlay(alignment: .top) {
                    compactContent
                        .opacity(max(0, 1 - progress / 0.55))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
        } else if hasResult {
            resultContent(model.popupResult)
        } else if isNoResult {
            if let error = model.lastError {
                // A fault, not an empty result: it carries its status symbol, as the
                // banner that would otherwise repeat it does.
                BannerRow(text: error, level: model.lastErrorLevel)
                    .textSelection(.enabled)
                    .padding(.top, 2)
                    .padding(.bottom, 12)
            } else {
                Text("No translation for “\(query)”.")
                    .font(PopupTypography.body)
                    .popupSecondaryText()
                    .textSelection(.enabled)
                    .padding(.horizontal, PopupMetrics.textInset)
                    .padding(.bottom, 12)
            }
        }
    }

    private func revealDetailMask(progress: Double) -> some View {
        GeometryReader { geometry in
            // Detail below the outgoing preview becomes visible first. The text at the
            // top fades in after the preview has dimmed so the two layouts don't read as one.
            let edge = min(1, parts.compactBody / max(1, geometry.size.height))
            let top = Color.black.opacity(max(0, (progress - 0.48) / 0.52))
            let bottom = Color.black.opacity(min(1, progress * 1.4))
            LinearGradient(stops: [
                .init(color: top, location: 0),
                .init(color: top, location: max(0, edge - 0.08)),
                .init(color: bottom, location: min(1, edge + 0.06)),
                .init(color: bottom, location: 1),
            ], startPoint: .top, endPoint: .bottom)
        }
    }

    private var compactContent: some View {
        let preview = CompactTranslation(result: model.popupResult)
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                translationLines(preview.translations, sentence: isSentence)
                if let example = preview.example {
                    SectionHeader("Examples", first: preview.translations.isEmpty)
                    PopupTermText(text: example, match: PopupTermMatch(query)).font(PopupTypography.body)
                }
            }
            .textSelection(.enabled)
            .padding(.horizontal, PopupMetrics.textInset)
            if let remainder = preview.remainder {
                CompactRemainder(
                    text: remainder, definition: state.definitionsItems.first,
                    previewReducesTransparency: chrome.previewReducesTransparency, action: onExpand
                )
            }
        }
        .padding(.bottom, preview.remainder == nil ? 12 : PopupMetrics.rowInset)
    }

    private func resultContent(_ result: PopupResult) -> some View {
        let match = PopupTermMatch(query)
        return VStack(alignment: .leading, spacing: 0) {
            translationLines(result.translations, sentence: result.isSentence)
            if !result.definitions.isEmpty {
                if !result.translations.isEmpty {
                    Divider().padding(.top, PopupMetrics.sectionDividerGap)
                }
                SectionHeader(
                    result.definitions.count == 1 ? "Definition" : "Definitions",
                    first: result.translations.isEmpty,
                    font: PopupTypography.body.weight(.semibold)
                )
                VStack(alignment: .leading, spacing: PopupMetrics.rowGap) {
                    ForEach(result.definitions, id: \.self) { definition in
                        PopupTermText(text: definition, match: match).font(PopupTypography.body)
                    }
                }
            }
            if !result.examples.isEmpty {
                if !result.definitions.isEmpty {
                    Divider().padding(.top, PopupMetrics.sectionDividerGap)
                }
                SectionHeader("Examples", first: result.translations.isEmpty && result.definitions.isEmpty)
                VStack(alignment: .leading, spacing: PopupMetrics.exampleGap) {
                    ForEach(result.examples, id: \.en) { example in
                        VStack(alignment: .leading, spacing: 2) {
                            PopupTermText(text: example.en, match: match).font(PopupTypography.body)
                            if !example.ru.isEmpty {
                                PopupTermText(text: example.ru, match: match)
                                    .font(PopupTypography.detail).popupSecondaryText()
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
        .padding(.horizontal, PopupMetrics.textInset)
        .padding(.bottom, PopupMetrics.rowGap)
    }

    @ViewBuilder
    private func translationLines(_ items: [String], sentence: Bool) -> some View {
        if sentence {
            VStack(alignment: .leading, spacing: PopupMetrics.rowGap) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, text in
                    Text(text).font(index == 0 ? PopupTypography.translation : PopupTypography.body)
                }
            }
        } else if !items.isEmpty {
            Text(items.joined(separator: " · ")).font(PopupTypography.translation)
        }
    }

    // MARK: - Banner and footer

    /// A failed lookup says why in the body; the banner with the same words would say it
    /// a second time.
    private var visibleBanner: AppModel.BannerMessage? {
        guard let banner = model.banner else { return nil }
        if isNoResult, banner.text == model.lastError { return nil }
        return banner
    }

    private func bottom(progress: Double) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            measured(\.bottom) {
                if announcing {
                    // The announcement holds the panel's vertical rhythm on its own.
                    if let announcement = chrome.announcement {
                        BannerRow(text: announcement.text, level: announcement.level)
                            .padding(.vertical, 12)
                    }
                } else if let banner = visibleBanner {
                    BannerRow(text: banner.text, level: banner.level)
                        .padding(.top, query.isEmpty ? 12 : 2)
                        .padding(.bottom, hasResult ? 6 : 12)
                }
                if showsFooter {
                    footer
                        // Reset hover when a panel is shown again.
                        .id(chrome.showCount)
                }
            }
            if showsFooter && (chrome.isCompact || chrome.revealProgress != nil) {
                let visible = chrome.isCompact ? 1 : 1 - max(0, (progress - 0.32) / 0.68)
                let opacity = chrome.isCompact ? 1 : max(0, 1 - progress / 0.32)
                MenuRow(item: PopupFooter.history, chrome: chrome) { onActivate(.history) }
                    .padding(.horizontal, PopupMetrics.rowInset)
                    .frame(height: PopupMetrics.rowHeight * visible, alignment: .top)
                    .clipped()
                    .opacity(opacity)
                    .allowsHitTesting(chrome.isCompact)
                    .accessibilityHidden(!chrome.isCompact)
                    .id(chrome.showCount)
            }
        }
        .padding(.bottom, showsFooter ? PopupMetrics.rowInset : 0)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider()
                .padding(.horizontal, PopupMetrics.separatorInset)
                .padding(.bottom, PopupMetrics.separatorInset)
            ForEach(PopupFooter.rows(for: model), id: \.row) { item in
                MenuRow(item: item, chrome: chrome) { onActivate(item.row) }
            }
        }
        .padding(.horizontal, PopupMetrics.rowInset)
    }
}

// MARK: - Footer rows

/// One footer row as it stands now.
struct FooterRowState {
    let row: PopupFooterRow
    /// What the row says; the examples row's depends on whether there are any.
    var title: String
    /// Non-nil disables the row and says why.
    let disabledReason: String?
    var busy = false

    var enabled: Bool { disabledReason == nil }
}

/// Which footer rows show and which work: read by the view to draw them and by the
/// panel controller to move the keyboard highlight through them.
@MainActor
enum PopupFooter {
    static let history = FooterRowState(row: .history, title: PopupFooterRow.history.title, disabledReason: nil)

    /// Empty until there is a result: the footer shows only then.
    static func rows(for model: TranslationModel, compact: Bool = false) -> [FooterRowState] {
        let state = model.state
        let result = model.popupResult
        guard !result.isEmpty else { return [] }
        var rows = [
            FooterRowState(
                row: .addToAnki, title: PopupFooterRow.addToAnki.title,
                disabledReason: ankiUnavailableReason(model)
            ),
            FooterRowState(
                row: .copyTranslation, title: PopupFooterRow.copyTranslation.title,
                disabledReason: state.hasTranslation ? nil : "There’s no translation to copy."
            ),
        ]
        if let title = PopupFooterRow.examplesTitle(
            canRefresh: state.canRefreshExamples,
            isSentence: PopupLayout.isSentence(state.originalText),
            hasExamples: !state.examples.isEmpty
        ) {
            rows.append(FooterRowState(
                row: .newExamples, title: title,
                disabledReason: state.refreshingExamples ? "Looking for examples." : nil,
                busy: state.refreshingExamples
            ))
        }
        if compact {
            rows.append(history)
        }
        return rows
    }

    private static func ankiUnavailableReason(_ model: TranslationModel) -> String? {
        if !model.app.ankiStatus.available { return "Anki isn’t running, or AnkiConnect isn’t installed." }
        if !model.state.canAddAnki { return "This result can’t be added to Anki." }
        return nil
    }
}

extension PopupFooterRow {
    var hint: KeyHint? {
        switch self {
        case .addToAnki: return KeyHint(key: "↩")
        case .copyTranslation: return KeyHint(modifiers: "⇧⌘", key: "C")
        case .newExamples: return KeyHint(modifiers: "⌘", key: "R")
        case .history: return nil
        }
    }

    /// ⌘C stays free for copying a text selection, so copying the translation is ⇧⌘C.
    var keyboardShortcut: KeyboardShortcut? {
        switch self {
        case .addToAnki: return .defaultAction
        case .copyTranslation: return KeyboardShortcut("c", modifiers: [.shift, .command])
        case .newExamples: return KeyboardShortcut("r", modifiers: .command)
        case .history: return nil
        }
    }
}

// MARK: - Metrics

/// Maccy's popup geometry on macOS 26: rows inset 5 pt from the panel edge, their text a
/// further 10 pt in, highlights with 7 pt corners so they stay concentric with the 12 pt
/// panel.
enum PopupMetrics {
    static let rowInset: CGFloat = 5
    static let textInset: CGFloat = 15
    static let rowHeight: CGFloat = 24
    static let rowRadius: CGFloat = 7
    static let separatorInset: CGFloat = 6
    static let rowGap: CGFloat = 8
    static let sectionDividerGap: CGFloat = 12
    static let exampleGap: CGFloat = 10
    static let compactRemainderHeight: CGFloat = 72
}

/// Set by the panel controller: whether the panel is capped, so the body scrolls, and
/// which footer row is highlighted.
@MainActor
@Observable
final class PopupChrome {
    var bodyScrolls = false
    var isCompact = false
    /// Nil outside a reveal. Zero holds the old body while the new body is measured.
    var revealProgress: Double?
    var revealHeights: (initial: CGFloat, target: CGFloat)?

    func progress(at height: CGFloat) -> Double {
        guard let revealHeights else { return revealProgress ?? 1 }
        let fraction = (height - revealHeights.initial) / (revealHeights.target - revealHeights.initial)
        return min(1, max(0, fraction))
    }
    /// Only set by the isolated snapshot harness.
    var previewReducesTransparency: Bool?
    /// The one highlighted footer row, as in a menu: the pointer puts it there, and so do
    /// ↑/↓. Cleared on every show.
    var highlightedRow: PopupFooterRow?
    /// Bumped on every show.
    var showCount = 0
    /// This showing is an announcement: only its message is drawn, never the lookup the
    /// model still holds.
    var announcing = false
    /// The announcement's message; nil once it is over.
    var announcement: AppModel.BannerMessage?
}

/// Natural heights of the parts, kept outside SwiftUI's state so writing one does not
/// trigger another layout pass.
private final class HeightParts {
    var header: CGFloat = 0
    var body: CGFloat = 0
    var bottom: CGFloat = 0
    var compactBody: CGFloat = 0
    var bodyIsCompact = false
    var total: CGFloat { header + body + bottom }
}

private struct HeightSample: Equatable {
    let height: CGFloat
    let compact: Bool
    let showing: Int
}

// Selectable SwiftUI text inside NSGlassEffectView can flatten hierarchical shape
// styles. Keep AppKit's adaptive primary foreground and apply the secondary tone to
// the view, after the glass treatment, so section labels and example translations stay subordinate.
private extension View {
    func popupSecondaryText() -> some View {
        foregroundStyle(.primary).opacity(0.65)
    }
}

// MARK: - Pieces

private enum PopupTypography {
    static let headword = enlarged(.title2)
    static let translation = enlarged(.title3)
    static let body = enlarged(.body)
    static let section = enlarged(.subheadline)
    static let detail = enlarged(.callout)

    private static func enlarged(_ style: NSFont.TextStyle) -> Font {
        let nativeSize = NSFont.preferredFont(forTextStyle: style, options: [:]).pointSize
        return .system(size: nativeSize + 1)
    }
}

private struct CompactRemainder: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let text: String
    let definition: String?
    var previewReducesTransparency: Bool?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("Show Full Translation", systemImage: "chevron.down")
                .font(PopupTypography.detail.weight(.medium))
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Color.primary.opacity(0.10), in: Capsule())
                .padding(.leading, PopupMetrics.textInset)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: PopupMetrics.compactRemainderHeight)
                .background {
                    if !(previewReducesTransparency ?? reduceTransparency) {
                        blurredDetail
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Show Full Translation")
        .accessibilityIdentifier("compact-expand")
    }

    private var detail: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let definition, !text.contains(definition) {
                Text(definition).lineLimit(2)
            }
            Text(text).lineLimit(3)
        }
        .font(PopupTypography.body)
        .foregroundStyle(.primary)
        .padding(.horizontal, PopupMetrics.textInset)
        .padding(.top, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var blurredDetail: some View {
        ZStack {
            // The window's Liquid Glass remains the surface under the reveal.
            // A second material would show its own rectangular compositing edge.
            verticalMask([
                .init(color: .clear, location: 0),
                .init(color: .primary.opacity(0.035), location: 0.57),
                .init(color: .clear, location: 1),
            ])
            detail.blur(radius: 12)
                .mask(verticalMask([
                    .init(color: .black.opacity(0.40), location: 0),
                    .init(color: .black.opacity(0.36), location: 0.28),
                    .init(color: .clear, location: 0.69),
                ]))
            detail.blur(radius: 26)
                .mask(verticalMask([
                    .init(color: .clear, location: 0.12),
                    .init(color: .black.opacity(0.68), location: 0.65),
                ]))
        }
        // Feather the whole composite after blurring so both edges meet the card
        // background even when the concealed text fills the entire preview.
        .mask(verticalMask([
            .init(color: .clear, location: 0),
            .init(color: .black.opacity(0.2), location: 0.12),
            .init(color: .black, location: 0.45),
            .init(color: .black, location: 0.74),
            .init(color: .clear, location: 1),
        ]))
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func verticalMask(_ stops: [Gradient.Stop]) -> LinearGradient {
        LinearGradient(stops: stops, startPoint: .top, endPoint: .bottom)
    }
}

/// Keeps the text in one selectable view, with the emphasis attached to matching runs.
private struct PopupTermText: View {
    @Environment(\.colorScheme) private var colorScheme

    let text: String
    let match: PopupTermMatch

    var body: some View {
        let ranges = match.ranges(in: text)
        if ranges.isEmpty {
            Text(verbatim: text)
        } else {
            let styled = highlighted(ranges)
            // The selectable text uses native drawing. Render the haze separately.
            styled.background(alignment: .topLeading) {
                styled
                    .textRenderer(TermHaze())
                    .textSelection(.disabled)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }

    private func highlighted(_ ranges: [Range<String.Index>]) -> Text {
        let illuminatedInk = colorScheme == .dark ? Color.white : Color(white: 0.30)
        var result = Text(verbatim: "")
        var start = text.startIndex
        for range in ranges {
            let prefix = Text(verbatim: String(text[start..<range.lowerBound]))
            let term = Text(verbatim: String(text[range]))
                .fontWeight(.semibold)
                .foregroundStyle(illuminatedInk)
                .customAttribute(TranslatedTerm())
            result = Text("\(result)\(prefix)\(term)")
            start = range.upperBound
        }
        let suffix = Text(verbatim: String(text[start...]))
        return Text("\(result)\(suffix)")
    }
}

private struct TranslatedTerm: TextAttribute {}

private struct TermHaze: TextRenderer {
    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        for line in layout {
            for run in line where run[TranslatedTerm.self] != nil {
                let bounds = run.typographicBounds.rect
                var haze = context
                haze.translateBy(x: bounds.midX, y: bounds.midY)
                haze.scaleBy(x: bounds.width / 2, y: bounds.height * 0.45)
                haze.fill(
                    Path(ellipseIn: CGRect(x: -1, y: -1, width: 2, height: 2)),
                    with: .radialGradient(
                        Gradient(colors: [.primary.opacity(0.07), .clear]),
                        center: .zero, startRadius: 0, endRadius: 1
                    )
                )
            }
        }
    }
}

private struct SectionHeader: View {
    let title: String
    let first: Bool
    let font: Font

    init(_ title: String, first: Bool, font: Font = PopupTypography.section.weight(.semibold)) {
        self.title = title
        self.first = first
        self.font = font
    }

    var body: some View {
        Text(title)
            .font(font)
            .popupSecondaryText()
            .padding(.top, first ? 0 : PopupMetrics.rowGap)
            .padding(.bottom, 4)
            .accessibilityAddTraits(.isHeader)
    }
}

/// A status line: a banner, an announcement, or the reason a lookup failed.
private struct BannerRow: View {
    let text: String
    let level: NotificationLevel

    var body: some View {
        Label {
            Text(text)
                .font(.callout)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: level.panelSymbol)
                .foregroundStyle(level.panelTint)
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, PopupMetrics.textInset)
        .accessibilityElement(children: .combine)
    }
}

/// A shortcut hint drawn like Maccy's: one glyph per modifier, the key in a fixed cell.
struct KeyHint: View {
    var modifiers: String = ""
    var key: String

    /// The glyphs are hidden from VoiceOver; the row says this instead ("Shift-Command-C").
    var spoken: String { KeyGlyphs.spoken(modifiers: modifiers, key: key) }

    var body: some View {
        HStack(spacing: 1) {
            ForEach(Array(modifiers.enumerated()), id: \.offset) { _, glyph in
                Text(String(glyph))
            }
            Text(key).frame(width: 12, alignment: .center)
        }
        .lineLimit(1)
        .opacity(0.7)
        .accessibilityHidden(true)
    }
}

/// A popup action with its keyboard hint aligned to the trailing edge.
private struct MenuRow: View {
    let item: FooterRowState
    let chrome: PopupChrome
    let action: () -> Void

    private var title: String { item.title }
    private var enabled: Bool { item.enabled }
    private var highlighted: Bool { chrome.highlightedRow == item.row && enabled }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 0) {
                if item.row == .history {
                    Label(title, systemImage: "clock.arrow.circlepath")
                        .font(.body)
                } else {
                    Text(title).font(.body).lineLimit(1)
                }
                Spacer(minLength: 8)
                if item.busy {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.8)
                        .frame(height: 16)
                } else if let hint = item.row.hint {
                    hint.font(.body)
                }
            }
            .padding(.horizontal, PopupMetrics.textInset - PopupMetrics.rowInset)
            .frame(maxWidth: .infinity, minHeight: PopupMetrics.rowHeight, alignment: .leading)
            .foregroundStyle(highlighted ? Color.white : Color.primary)
            .opacity(enabled ? 1 : 0.4)
            // macOS 26 needs some background for hover to register (Maccy's workaround).
            .background(
                highlighted ? AnyShapeStyle(Color.accentColor.opacity(0.8)) : AnyShapeStyle(Color.white.opacity(0.001)),
                in: .rect(cornerRadius: PopupMetrics.rowRadius, style: .continuous)
            )
            .contentShape(.rect(cornerRadius: PopupMetrics.rowRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .keyboardShortcut(item.row.keyboardShortcut)
        .disabled(!enabled)
        // The pointer and the arrow keys share one highlight, as in a menu.
        .onHover { inside in
            if inside {
                chrome.highlightedRow = item.row
            } else if chrome.highlightedRow == item.row {
                chrome.highlightedRow = nil
            }
        }
        .help(item.disabledReason ?? "")
        .accessibilityLabel(title)
        .accessibilityIdentifier("popup-footer-\(item.row.rawValue)")
        // The shortcut glyphs are hidden from VoiceOver, so the hint says the shortcut.
        .accessibilityHint(item.disabledReason ?? item.row.hint?.spoken ?? "")
    }
}

/// Lets the bare background of the panel drag the window, as a title bar would.
private struct WindowDragArea: View {
    var body: some View {
        Color.clear
            .contentShape(.rect)
            .gesture(WindowDragGesture())
    }
}

extension NotificationLevel {
    /// The status symbol shown in the panel's banner row.
    var panelSymbol: String {
        switch self {
        case .success: return "checkmark.circle.fill"
        case .info: return "info.circle"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.octagon.fill"
        }
    }

    var panelTint: Color {
        switch self {
        case .success: return .green
        case .info: return .secondary
        case .warning: return .orange
        case .error: return .red
        }
    }
}
