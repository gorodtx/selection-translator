import AppKit
import SwiftUI
import TranslatorCore

/// A floating, key-capable translation panel that leaves the source application active.
final class TranslationPanel: NSPanel {
    /// Called for an explicit close action.
    var onCancel: (() -> Void)?
    /// Offered every other key press first; true when it was handled.
    var onKeyDown: ((NSEvent) -> Bool)?

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: PopupLayout.narrowWidth, height: 120),
            styleMask: [.nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.auxiliary, .stationary, .moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]
        hidesOnDeactivate = false
        animationBehavior = .none
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        // Text is selectable everywhere, so a drag on text must select, not move the
        // window. The panel moves by its bare background instead (see the root view).
        isMovableByWindowBackground = false
        isReleasedWhenClosed = false
        becomesKeyOnlyIfNeeded = false
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        guard isKeyWindow else { return }
        onCancel?()
    }

    // The panel has custom chrome. AppKit's default performClose requires a title-bar
    // close button, so the existing File > Close command routes here instead.
    override func performClose(_ sender: Any?) {
        guard isKeyWindow else { return }
        onCancel?()
    }

    /// ⌘C copies selected text. An accessory app that is not active may have no Edit
    /// menu to turn the key into `copy:`, so the panel sends it down the responder chain.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if isKeyWindow, flags == .command, event.charactersIgnoringModifiers?.lowercased() == "w" {
            performClose(nil)
            return true
        }
        if super.performKeyEquivalent(with: event) { return true }
        guard flags == .command, event.charactersIgnoringModifiers == "c" else { return false }
        return firstResponder?.tryToPerform(#selector(NSText.copy(_:)), with: self) == true
    }

    /// Esc is taken before any view sees it: nothing in the panel has a use for it, and a
    /// selectable text view would otherwise swallow it.
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, isKeyWindow, event.keyCode == Self.escapeKeyCode {
            cancelOperation(nil)
            return
        }
        if event.type == .keyDown, onKeyDown?(event) == true { return }
        super.sendEvent(event)
    }

    static let escapeKeyCode: UInt16 = 53
}

/// Owns the translation panel: where it appears, how big it is, and when it goes away.
///
/// It is the only owner of the window size. The hosting view does not size the window
/// (`sizingOptions = []`); the SwiftUI content reports its natural height and this
/// controller applies it on the next run-loop turn. Two owners fighting over the frame is
/// what used to end in AppKit's "more Update Constraints in Window passes than there are
/// views" exception on a long sentence.
@MainActor
final class PopupPanelController: NSObject {
    private var panel: TranslationPanel?
    private var hosting: NSHostingView<TranslationPopupView>?
    let model: TranslationModel
    /// What the content needs to know about the frame it was given.
    private let chrome = PopupChrome()

    private var onDismiss: (() -> Void)?
    private var openAnki: (() -> Void)?
    private var openHistory: (() -> Void)?

    private var width: CGFloat = PopupLayout.narrowWidth
    private var naturalHeight: CGFloat = 0
    private var naturalHeightWidth: CGFloat = 0
    private var naturalHeightIsCompact = false
    private var heightReports = 0
    private var resizeScheduled = false
    private struct RevealFade {
        let started: CFTimeInterval
        let duration: Double
    }

    private var revealFade: RevealFade?
    private var revealDisplayLink: CADisplayLink?
    /// The first height after showing is applied without animation: there is no open
    /// animation, so the panel must not visibly grow into its first size.
    private var sizedSinceShow = false
    private var awaitsFirstResultGrowth = false
    /// A new lookup replaced the content of a panel already on screen: it keeps its
    /// height while loading instead of collapsing to one line and growing back.
    private var holdsHeightWhileLoading = false

    private var globalMonitor: Any?
    /// The panel holds an announcement: it was shown without taking key, and going away
    /// ends no lookup.
    private(set) var showingAnnouncement = false

    /// Lets snapshot probes measure the announcement timer while the desktop is in use.
    var suspendsAnnouncementOutsideClick = false
    /// The last reason the panel went away, for the behaviour probes.
    private(set) var lastHideReason: PopupHideReason?
    /// How many times hiding ended the backend session (called `onDismiss`).
    private(set) var sessionsEnded = 0

    init(model: TranslationModel) {
        self.model = model
        super.init()
    }

    var isVisible: Bool { panel?.isVisible ?? false }
    /// The panel has keyboard focus (a lookup; an announcement never takes it).
    var isKey: Bool { panel?.isKeyWindow ?? false }
    var isCompact: Bool { chrome.isCompact }

    func expandCompact() {
        guard isVisible, chrome.isCompact else { return }
        chrome.revealProgress = 0
        chrome.isCompact = false
        if chrome.highlightedRow == .history { chrome.highlightedRow = nil }
    }

    var snapshotRevealing: Bool { chrome.revealProgress != nil }

    func snapshotReduceCompactTransparency(_ enabled: Bool?) {
        chrome.previewReducesTransparency = enabled
    }

    /// The last footer row the keyboard or a click activated, for the behaviour probes.
    private(set) var lastActivatedRow: PopupFooterRow?

    /// The window itself, for the snapshot harness.
    var window: NSWindow? { panel }

    /// The footer row drawn highlighted, by the pointer or the arrow keys.
    var highlightedRow: PopupFooterRow? {
        get { chrome.highlightedRow }
        set { chrome.highlightedRow = newValue }
    }

    /// The announcement on screen; nil ends it (the panel then hides, see `hideIfEmpty`).
    var announcement: AppModel.BannerMessage? {
        get { chrome.announcement }
        set { chrome.announcement = newValue }
    }

    /// Show the panel with its top-left corner at `pointer`.
    ///
    /// - Parameters:
    ///   - width: decided by the caller from the query and kept for the lookup.
    ///   - announcement: shown instead of the lookup, which stays in the model untouched
    ///     (Add to Anki may be preparing a note from it). A lookup takes keyboard focus
    ///     (Esc, Return, the arrows); an announcement does not, so the keys the user is
    ///     typing stay in their app.
    func show(
        width: CGFloat,
        at pointer: CGPoint,
        announcement: AppModel.BannerMessage? = nil,
        compact: Bool = false,
        lookupLevel: NSWindow.Level = .floating,
        openAnki: @escaping () -> Void,
        openHistory: @escaping () -> Void = {},
        onDismiss: @escaping () -> Void
    ) {
        resetCompactReveal()
        self.onDismiss = onDismiss
        self.openAnki = openAnki
        self.openHistory = openHistory
        let takesKey = announcement == nil
        discardPanelIfAppearanceChanged()
        let reusesPanel = self.panel != nil
        let panel = ensurePanel()
        panel.level = takesKey ? lookupLevel : .popUpMenu
        if !takesKey, panel.isKeyWindow { panel.orderOut(nil) }
        showingAnnouncement = !takesKey
        chrome.announcing = !takesKey
        chrome.isCompact = takesKey && compact
        chrome.announcement = announcement
        self.width = width
        sizedSinceShow = false
        awaitsFirstResultGrowth = takesKey && !compact && model.state.loading && model.popupResult.isEmpty
        holdsHeightWhileLoading = panel.isVisible
        chrome.showCount &+= 1
        // A new showing starts with no row highlighted.
        chrome.highlightedRow = nil

        let visible = screen(containing: pointer).visibleFrame
        // The previous lookup's height animation may still be running (a second lookup
        // within 0.2 s); left alone it lands on its own frame, the old width, after this
        // show. A zero-length animation of the frame replaces it.
        if reusesPanel {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                panel.animator().setFrame(panel.frame, display: false)
            }
        }
        // Size from the content as it is now. A hidden window keeps its last drawing, so
        // the content is laid out and drawn before the panel is ordered front: otherwise
        // the first frame on screen is the previous lookup. The content reports its
        // height during the layout the first frame change triggers, and the panel takes
        // that height before it is ever on screen.
        let reports = heightReports
        // Already on screen (a new lookup while open): no provisional height that could
        // reach the screen for a frame.
        let provisional = panel.isVisible ? panel.frame.height : Self.headerOnlyHeight
        panel.setFrame(frame(height: provisional, pointer: pointer, visible: visible), display: false)
        hosting?.layoutSubtreeIfNeeded()
        let measuredForShowing = naturalHeightWidth == width && naturalHeightIsCompact == chrome.isCompact
        if heightReports != reports || measuredForShowing {
            panel.setFrame(frame(height: naturalHeight, pointer: pointer, visible: visible), display: false)
            hosting?.layoutSubtreeIfNeeded()
        }
        let scrolls = measuredForShowing && naturalHeight.rounded(.up) > panel.frame.height
        if chrome.bodyScrolls != scrolls {
            chrome.bodyScrolls = scrolls
            hosting?.layoutSubtreeIfNeeded()
        }
        panel.displayIfNeeded()
        // A reused surface can still hold an earlier showing. A fresh surface has
        // only its current tree, so let its layers commit with the normal display pass.
        if reusesPanel { CATransaction.flush() }
        panel.invalidateShadow()
        panel.orderFrontRegardless()
        if takesKey {
            panel.makeKey()
            // A text view the last lookup's selection left first responder would keep
            // the arrow keys from the footer.
            panel.makeFirstResponder(nil)
        }
        shownAppearance = Self.currentAppearance
        if showingAnnouncement { installMonitors() }
        scheduleResize()
    }

    /// Hide without ending the lookup (a new lookup, an announcement ending, the harness).
    func hide() {
        hide(reason: .programmatic)
    }

    func hide(reason: PopupHideReason) {
        guard let panel, panel.isVisible else { return }
        removeMonitors()
        lastHideReason = reason
        panel.orderOut(nil)
        panel.level = .floating
        resetCompactReveal()
        if reason.endsSession {
            sessionsEnded += 1
            onDismiss?()
        }
    }

    /// Close this panel through its own button or keyboard command.
    func dismiss() {
        hide(reason: showingAnnouncement ? .announcementEnded : .dismissed)
    }

    // MARK: - Size

    /// The content's natural height changed (reported by the root view's geometry).
    fileprivate func naturalHeightChanged(_ height: CGFloat, compact: Bool, showing: Int) {
        guard compact == chrome.isCompact, showing == chrome.showCount else { return }
        naturalHeight = height
        naturalHeightWidth = width
        naturalHeightIsCompact = compact
        heightReports &+= 1
        scheduleResize()
        if height < 0.5 {
            DispatchQueue.main.async { [weak self] in self?.hideIfEmpty() }
        }
    }

    /// Nothing left to show — an announcement that ended before its panel — leaves no
    /// empty glass on screen.
    private func hideIfEmpty() {
        guard isVisible, naturalHeight < 0.5 else { return }
        let empty = showingAnnouncement
            ? chrome.announcement == nil
            : model.state.originalText.isEmpty && model.banner == nil
        guard empty else { return }
        hide(reason: .announcementEnded)
    }

    private func frame(height natural: CGFloat, pointer: CGPoint, visible: CGRect) -> CGRect {
        let height = PopupLayout.height(forNatural: natural, visibleHeight: visible.height)
        return PopupLayout.frame(for: CGSize(width: width, height: height), pointer: pointer, visible: visible)
    }

    /// Frame changes wait for the next run-loop turn, so they never land inside the
    /// layout pass that reported them.
    private func scheduleResize() {
        guard !resizeScheduled else { return }
        resizeScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.resizeScheduled = false
            self.applyHeight()
        }
    }

    private func applyHeight() {
        guard let panel, panel.isVisible, naturalHeight > 0 else { return }
        guard naturalHeightIsCompact == chrome.isCompact else { return }
        // Measurements arriving during the reveal are applied once it settles.
        guard chrome.revealHeights == nil, revealFade == nil else { return }
        let visible = (panel.screen ?? screen(containing: panel.frame.origin)).visibleFrame
        var height = PopupLayout.height(forNatural: naturalHeight, visibleHeight: visible.height)
        if holdsHeightWhileLoading {
            if model.state.loading {
                height = max(height, panel.frame.height)
            } else {
                holdsHeightWhileLoading = false
            }
        }
        // The width is the lookup's, whatever frame an earlier animation left behind.
        var current = panel.frame
        current.size.width = width
        let target = PopupLayout.resized(current, toHeight: height, visible: visible)
        let scrolls = naturalHeight.rounded(.up) > height
        if chrome.bodyScrolls != scrolls { chrome.bodyScrolls = scrolls }
        if chrome.revealProgress == 0 {
            startCompactReveal(to: target, panel: panel)
            return
        }
        guard abs(target.height - panel.frame.height) > 0.5 || abs(target.minY - panel.frame.minY) > 0.5
            || abs(target.width - panel.frame.width) > 0.5
        else {
            sizedSinceShow = true
            return
        }
        let firstResultGrowth = awaitsFirstResultGrowth && target.height > panel.frame.height + 0.5
            && !model.popupResult.isEmpty
        if firstResultGrowth { awaitsFirstResultGrowth = false }
        if !sizedSinceShow || Motion.reduceMotion {
            sizedSinceShow = true
            panel.setFrame(target, display: true)
            panel.invalidateShadow()
            return
        }
        // Make the first result readable quickly without clipping it behind the
        // loading header for the whole standard resize. Later updates keep the
        // usual top-anchored motion.
        NSAnimationContext.runAnimationGroup { context in
            context.duration = firstResultGrowth ? 0.08 : 0.2
            context.allowsImplicitAnimation = false
            panel.animator().setFrame(target, display: true)
        } completionHandler: { [weak self, weak panel] in
            // A clear window's shadow follows its drawn shape only when told to.
            panel?.invalidateShadow()
            // A new lookup may have started while this ran; fit its frame.
            MainActor.assumeIsolated {
                if let self, let panel, abs(panel.frame.width - self.width) > 0.5 { self.scheduleResize() }
            }
        }
    }

    private func startCompactReveal(to frame: NSRect, panel: TranslationPanel) {
        sizedSinceShow = true
        let reduced = Motion.reduceMotion
        // SwiftUI observes the actual native viewport height, so nothing can fade or
        // move ahead of the window as AppKit resizes it.
        if !reduced, abs(frame.height - panel.frame.height) > 0.5 {
            chrome.revealHeights = (panel.frame.height, frame.height)
            let showing = chrome.showCount
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Motion.compactRevealDuration
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                context.allowsImplicitAnimation = false
                panel.animator().setFrame(frame, display: true)
            } completionHandler: { [weak self, weak panel] in
                MainActor.assumeIsolated {
                    guard let self, let panel, panel.isVisible,
                          self.chrome.showCount == showing, self.chrome.revealHeights != nil else { return }
                    self.finishCompactReveal(panel: panel)
                }
            }
            return
        }

        panel.setFrame(frame, display: true)
        // A capped popup or Reduce Motion has no intermediate window sizes to follow.
        revealFade = RevealFade(
            started: CACurrentMediaTime(),
            duration: reduced ? Motion.reducedRevealDuration : Motion.compactRevealDuration
        )
        let link = panel.displayLink(target: self, selector: #selector(advanceRevealFade(_:)))
        revealDisplayLink = link
        link.add(to: .main, forMode: .common)
    }

    @objc private func advanceRevealFade(_ link: CADisplayLink) {
        guard link === revealDisplayLink, let reveal = revealFade, let panel, panel.isVisible else { return }
        let elapsed = max(0, link.targetTimestamp - reveal.started)
        let t = min(1, elapsed / reveal.duration)
        chrome.revealProgress = t * t * (3 - 2 * t)
        if t == 1 { finishCompactReveal(panel: panel) }
    }

    private func finishCompactReveal(panel: TranslationPanel) {
        resetCompactReveal()
        panel.invalidateShadow()
        scheduleResize()
    }

    private func resetCompactReveal() {
        revealDisplayLink?.invalidate()
        revealDisplayLink = nil
        revealFade = nil
        chrome.revealHeights = nil
        chrome.revealProgress = nil
    }

    // MARK: - Panel

    private func makeRootView() -> TranslationPopupView {
        TranslationPopupView(
            model: model,
            chrome: chrome,
            onNaturalHeight: { [weak self] height, compact, showing in
                self?.naturalHeightChanged(height, compact: compact, showing: showing)
            },
            onActivate: { [weak self] row in self?.perform(row) },
            onExpand: { [weak self] in self?.expandCompact() },
            onClose: { [weak self] in self?.dismiss() }
        )
    }

    // MARK: - Footer and keyboard

    /// Runs a footer row, whether it was clicked, chosen with Return, or its shortcut.
    private func perform(_ row: PopupFooterRow) {
        lastActivatedRow = row
        switch row {
        case .addToAnki:
            openAnki?()
        case .copyTranslation:
            guard model.state.hasTranslation else { return }
            SelectionCapture.writeToPasteboard(model.state.translationText)
            model.show(banner: "Translation copied.", level: .success)
        case .newExamples:
            Task { await model.refreshExamples() }
        case .history:
            openHistory?()
        }
    }

    private var footerRows: PopupFooterNavigation.Rows {
        PopupFooter.rows(for: model, compact: chrome.isCompact).map { ($0.row, $0.enabled) }
    }

    /// Keys the panel handles itself, since nothing inside it takes keyboard focus:
    /// Page Up/Down, Space, Home/End scroll a capped body; ↑/↓ move through the footer
    /// rows as through a menu (or scroll, when there is no footer); Return activates the
    /// highlighted row, or Add to Anki… when none is.
    private func handleKeyDown(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        switch event.keyCode {
        case KeyCode.pageDown where flags.isEmpty: return scrollBody(.page(1))
        case KeyCode.pageUp where flags.isEmpty: return scrollBody(.page(-1))
        case KeyCode.home where flags.isEmpty: return scrollBody(.top)
        case KeyCode.end where flags.isEmpty: return scrollBody(.bottom)
        case KeyCode.space where flags.isEmpty || flags == .shift:
            return scrollBody(.page(flags == .shift ? -1 : 1))
        case KeyCode.downArrow where flags.isEmpty, KeyCode.upArrow where flags.isEmpty:
            let step = event.keyCode == KeyCode.downArrow ? 1 : -1
            // A text selection in progress keeps the arrows for itself.
            if textHasFocus { return false }
            let rows = footerRows
            if rows.contains(where: \.enabled) {
                chrome.highlightedRow = PopupFooterNavigation.move(from: chrome.highlightedRow, step: step, rows: rows)
                return true
            }
            return scrollBody(.line(step))
        case KeyCode.returnKey where flags.isEmpty, KeyCode.enter where flags.isEmpty:
            guard let row = PopupFooterNavigation.activation(highlighted: chrome.highlightedRow, rows: footerRows)
            else { return false }
            perform(row)
            return true
        default:
            return false
        }
    }

    /// Whether a text view holds the keyboard (the user is selecting text).
    private var textHasFocus: Bool {
        guard let responder = panel?.firstResponder, responder !== panel else { return false }
        return responder is NSText
    }

    private enum BodyScroll {
        case page(Int)
        case line(Int)
        case top
        case bottom
    }

    /// Scrolls the body the way a key scrolls any Mac scroll view. False when the body
    /// is not capped, so there is nothing to scroll.
    private func scrollBody(_ how: BodyScroll) -> Bool {
        guard chrome.bodyScrolls, let scroll = bodyScrollView, let document = scroll.documentView else { return false }
        let clip = scroll.contentView
        let visible = clip.bounds.height
        // Offsets from the top of the content, whichever way the document is flipped.
        let lowest = -clip.contentInsets.top
        let highest = max(lowest, document.frame.height - visible + clip.contentInsets.bottom)
        var offset = document.isFlipped ? clip.bounds.minY : highest - (clip.bounds.minY - lowest)
        switch how {
        case let .page(direction): offset += CGFloat(direction) * max(visible - Self.lineScroll, Self.lineScroll)
        case let .line(direction): offset += CGFloat(direction) * Self.lineScroll
        case .top: offset = lowest
        case .bottom: offset = highest
        }
        offset = min(max(offset, lowest), highest)
        let y = document.isFlipped ? offset : highest - (offset - lowest)
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y))
        scroll.reflectScrolledClipView(clip)
        return true
    }

    private static let lineScroll: CGFloat = 32

    /// The body's scroll view: the one with the tallest document in the panel.
    var bodyScrollView: NSScrollView? {
        var best: NSScrollView?
        var stack = [panel?.contentView].compactMap { $0 }
        while let next = stack.popLast() {
            if let scroll = next as? NSScrollView,
               (scroll.documentView?.frame.height ?? 0) > (best?.documentView?.frame.height ?? 0) {
                best = scroll
            }
            stack.append(contentsOf: next.subviews)
        }
        return best
    }

    /// Whether the body is capped and scrolls, for the behaviour probes.
    var bodyScrolls: Bool { chrome.bodyScrolls }

    private enum KeyCode {
        static let returnKey: UInt16 = 36
        static let enter: UInt16 = 76
        static let space: UInt16 = 49
        static let pageUp: UInt16 = 116
        static let pageDown: UInt16 = 121
        static let home: UInt16 = 115
        static let end: UInt16 = 119
        static let downArrow: UInt16 = 125
        static let upArrow: UInt16 = 126
    }

    /// A hidden window does not redraw, and after a switch between light and dark it
    /// shows its old surface for a good part of a second once ordered front. A new window
    /// draws correctly from its first frame, so the panel is rebuilt instead.
    private func discardPanelIfAppearanceChanged() {
        guard let panel, !panel.isVisible, let shownAppearance, shownAppearance != Self.currentAppearance else { return }
        panel.onCancel = nil
        panel.onKeyDown = nil
        panel.close()
        self.panel = nil
        hosting = nil
        naturalHeightWidth = 0
    }

    private var shownAppearance: NSAppearance.Name?

    private static var currentAppearance: NSAppearance.Name? {
        // An appearance set on the app applies at once; the effective one follows later.
        (NSApp.appearance ?? NSApp.effectiveAppearance).bestMatch(from: [
            .aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua,
        ])
    }

    private func ensurePanel() -> TranslationPanel {
        if let panel { return panel }
        let panel = TranslationPanel()

        let hosting = NSHostingView(rootView: makeRootView())
        // One owner of the window size: this controller.
        hosting.sizingOptions = []
        hosting.autoresizingMask = [.width, .height]

        let bounds = NSRect(origin: .zero, size: panel.frame.size)
        let surface = Self.makeSurface(content: hosting, bounds: bounds)
        panel.contentView = surface
        // The window's root/parent view exists only after contentView is attached.
        Self.roundSurface(surface)

        panel.onCancel = { [weak self] in self?.dismiss() }
        panel.onKeyDown = { [weak self] event in self?.handleKeyDown(event) ?? false }
        self.panel = panel
        self.hosting = hosting
        return panel
    }

    /// Kept separate from ordering the panel so native appearance checks can construct
    /// the production surface without activating an app or displaying a window.
    static func makeSurface(content: NSView, bounds: NSRect) -> NSView {
        let container = NSView(frame: bounds)
        container.autoresizingMask = [.width, .height]
        let glass = NSGlassEffectView(frame: bounds)
        glass.style = .regular
        glass.cornerRadius = Self.cornerRadius
        glass.autoresizingMask = [.width, .height]
        content.frame = bounds
        // Content must belong to the glass: AppKit then adapts its foreground to the
        // sampled background, including a light page while the system is in dark mode.
        // Sibling content keeps the app's white text when the glass becomes light.
        glass.contentView = content
        container.addSubview(glass)
        Self.roundSurface(container)
        return container
    }

    /// Round both the content surface and the window's root layer after attachment.
    /// Otherwise the window server can draw a square shadow around the rounded glass.
    static func roundSurface(_ container: NSView) {
        // The window server takes the window's shape — and so its shadow and edge — from
        // the root layer; without a corner radius there it draws a square shadow edge
        // around the rounded glass.
        for view in [container, container.superview].compactMap({ $0 }) {
            view.wantsLayer = true
            view.layer?.cornerRadius = Self.cornerRadius
            view.layer?.cornerCurve = .continuous
            view.layer?.masksToBounds = true
        }

    }

    static let cornerRadius: CGFloat = 12
    /// A one-line headword with its paddings: the loading state, the usual first frame.
    static let headerOnlyHeight: CGFloat = 41

    private func screen(containing point: CGPoint) -> NSScreen {
        NSScreen.screens.first { NSMouseInRect(point, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens[0]
    }

    // MARK: - Dismissal

    /// Only the temporary announcement responds to a pointer click outside the app.
    func outsideMouseDown() {
        guard isVisible, showingAnnouncement, !suspendsAnnouncementOutsideClick else { return }
        dismiss()
    }

    private func installMonitors() {
        guard globalMonitor == nil else { return }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.outsideMouseDown() }
        }
    }

    private func removeMonitors() {
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        globalMonitor = nil
    }
}
