import AppKit
import TranslatorCore

/// Displays one frozen frame and reports only the user's completed selections.
@MainActor
final class ScreenCaptureOverlay {
    private let panel: ScreenCapturePanel
    private let content: ScreenCaptureView

    var window: NSWindow { panel }

    init(
        frame: ScreenCaptureFrame,
        onTranslate: @escaping (String, CGPoint) -> Void,
        onEscape: @escaping () -> Void
    ) {
        panel = ScreenCapturePanel(displayFrame: frame.displayFrame)
        content = ScreenCaptureView(
            image: frame.image,
            size: frame.displayFrame.size,
            onTranslate: onTranslate,
            onEscape: onEscape
        )
        panel.contentView = content
        panel.initialFirstResponder = content
        panel.onEscape = { [weak content] in content?.requestEscape() }
    }

    func show() {
        if let screen = panel.screen {
            content.positionControls(in: screen.visibleFrame.intersection(panel.frame))
        }
        content.layoutSubtreeIfNeeded()
        panel.displayIfNeeded()
        panel.orderFrontRegardless()
        restoreFocus()
        content.revealIfReady()
    }

    func restoreFocus(keepingBelow translations: [NSWindow] = []) {
        guard panel.isVisible else { return }
        panel.makeKey()
        guard !translations.isEmpty, let order = NSWindow.windowNumbers(options: []) else { return }
        let popupNumbers = Set(translations.map(\.windowNumber))
        // AppKit can raise the new key window when Translator itself is active.
        // Keep the entire remaining capture stack readable above the frozen frame.
        guard let cover = order.firstIndex(of: NSNumber(value: panel.windowNumber)),
              let bottomPopup = order.lastIndex(where: { popupNumbers.contains($0.intValue) }),
              cover < bottomPopup
        else { return }
        panel.order(.below, relativeTo: order[bottomPopup].intValue)
    }

    func close(after pending: Task<Void, Never>? = nil) {
        // Restore the desktop before waiting for Vision. The old window and
        // its view are detached, so the drain cannot affect a newer capture.
        panel.orderOut(nil)
        content.clear()
        panel.initialFirstResponder = nil
        panel.contentView = nil
        if let pending {
            Task {
                await pending.value
                panel.close()
            }
        } else {
            panel.close()
        }
    }

    func setText(_ text: ScreenCaptureText, message: String = "") {
        content.setText(text, message: message)
    }

    func showMessage(_ text: String) {
        content.showMessage(text)
    }
}

private final class ScreenCapturePanel: NSPanel {
    var onEscape: (() -> Void)?

    init(displayFrame: CGRect) {
        super.init(
            contentRect: displayFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        // Entry covers existing translations. New panels are ordered above this
        // one at the same level, so restoring key focus must leave the order alone.
        level = .floating
        becomesKeyOnlyIfNeeded = false
        collectionBehavior = [.auxiliary, .stationary, .moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]
        hidesOnDeactivate = false
        animationBehavior = .none
        hasShadow = false
        isMovable = false
        isReleasedWhenClosed = false
        setFrame(displayFrame, display: false)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        // Use the entire supplied display, including the menu bar and Dock regions.
        frameRect
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, isKeyWindow, event.keyCode == TranslationPanel.escapeKeyCode {
            if !event.isARepeat { onEscape?() }
            return
        }
        super.sendEvent(event)
    }
}

private final class ScreenCaptureView: NSView {
    private struct Line {
        let indices: [Int]
        let bounds: CGRect
    }

    private struct Gesture {
        let point: CGPoint
        var dragStart: Int?
    }

    private let backdrop = NSView()
    private let screenshot = NSImageView()
    private let markers = ScreenCaptureMarkers()
    private let escapeButton = ScreenCaptureEscapeButton(title: "Esc", target: nil, action: nil)
    private let statusBackground = NSView()
    private let status = NSTextField(labelWithString: "Recognizing text…")
    private lazy var escapeLeading = escapeButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16)
    private lazy var escapeTop = escapeButton.topAnchor.constraint(equalTo: topAnchor, constant: 14)
    private let onTranslate: (String, CGPoint) -> Void
    private let onEscape: () -> Void
    private var text = ScreenCaptureText(tokens: [])
    private var tokenRects: [CGRect] = []
    private var lines: [Line] = []
    private var textBounds = CGRect.null
    private var gesture: Gesture?
    private var lastClickedToken: Int?
    private var tokenElements: [ScreenCaptureWordElement] = []
    private var recognitionFinished = false
    private var hasRevealed = false

    init(
        image: CGImage,
        size: CGSize,
        onTranslate: @escaping (String, CGPoint) -> Void,
        onEscape: @escaping () -> Void
    ) {
        self.onTranslate = onTranslate
        self.onEscape = onEscape
        super.init(frame: CGRect(origin: .zero, size: size))
        configureBackdrop(image: image)
        configureControls()
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Screen translation")
        updateAccessibilityChildren()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func configureBackdrop(image: CGImage) {
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        backdrop.wantsLayer = true
        backdrop.alphaValue = 0
        backdrop.frame = bounds
        backdrop.autoresizingMask = [.width, .height]
        addSubview(backdrop)

        screenshot.image = NSImage(cgImage: image, size: bounds.size)
        screenshot.imageScaling = .scaleAxesIndependently
        let scrim = NSView()
        scrim.wantsLayer = true
        scrim.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.42).cgColor
        for layerView in [screenshot, scrim, markers] {
            layerView.frame = backdrop.bounds
            layerView.autoresizingMask = [.width, .height]
            backdrop.addSubview(layerView)
        }
    }

    private func configureControls() {
        appearance = NSAppearance(named: .darkAqua)
        escapeButton.target = self
        escapeButton.action = #selector(requestEscape)
        escapeButton.bezelStyle = .push
        escapeButton.controlSize = .small
        escapeButton.setAccessibilityHelp("Closes the latest screen translation or exits screen translation.")

        status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        status.textColor = .white
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusBackground.wantsLayer = true
        statusBackground.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.72).cgColor
        statusBackground.layer?.cornerRadius = PopupMetrics.rowRadius
        statusBackground.layer?.cornerCurve = .continuous

        escapeButton.translatesAutoresizingMaskIntoConstraints = false
        statusBackground.translatesAutoresizingMaskIntoConstraints = false
        status.translatesAutoresizingMaskIntoConstraints = false
        addSubview(escapeButton)
        addSubview(statusBackground)
        statusBackground.addSubview(status)
        status.setAccessibilityParent(self)
        NSLayoutConstraint.activate([
            escapeLeading,
            escapeTop,
            escapeButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 40),
            statusBackground.leadingAnchor.constraint(equalTo: escapeButton.trailingAnchor, constant: PopupMetrics.rowGap),
            statusBackground.centerYAnchor.constraint(equalTo: escapeButton.centerYAnchor),
            statusBackground.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -16),
            status.leadingAnchor.constraint(equalTo: statusBackground.leadingAnchor, constant: 8),
            status.trailingAnchor.constraint(equalTo: statusBackground.trailingAnchor, constant: -8),
            status.topAnchor.constraint(equalTo: statusBackground.topAnchor, constant: 4),
            status.bottomAnchor.constraint(equalTo: statusBackground.bottomAnchor, constant: -4),
        ])
    }

    func positionControls(in visibleFrame: CGRect) {
        // The snapshot includes the entire display. Keep the controls clear of
        // system chrome that can still sit above our floating window.
        guard let window, !visibleFrame.isEmpty else { return }
        escapeLeading.constant = visibleFrame.minX - window.frame.minX + 16
        escapeTop.constant = window.frame.maxY - visibleFrame.maxY + 14
    }

    func revealIfReady() {
        guard recognitionFinished, !hasRevealed, window?.isVisible == true else { return }
        hasRevealed = true
        // The first visible pixels already include both the scrim and the markers.
        // Their shared container is the only layer whose opacity changes.
        backdrop.displayIfNeeded()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Motion.reduceMotion ? 0.12 : 0.24
            backdrop.animator().alphaValue = 1
        }
    }

    func setText(_ text: ScreenCaptureText, message: String) {
        resetGesture()
        lastClickedToken = nil
        self.text = text
        tokenRects = text.tokens.map { token in
            let rect = token.bounds
            // OCR measures from the top left. The unflipped view uses bottom left
            // and points on the captured display, independent of image pixel dimensions.
            return CGRect(
                x: rect.minX * bounds.width,
                y: (1 - rect.maxY) * bounds.height,
                width: rect.width * bounds.width,
                height: rect.height * bounds.height
            ).intersection(bounds)
        }
        let visible = tokenRects.indices.filter { !tokenRects[$0].isEmpty }
        let groups = Dictionary(grouping: visible) { text.tokens[$0].line }
        lines = groups.values.map { indices in
            Line(indices: indices, bounds: indices.reduce(.null) { $0.union(tokenRects[$1]) })
        }.sorted { $0.indices[0] < $1.indices[0] }
        textBounds = lines.reduce(.null) { $0.union($1.bounds) }

        let eligible = visible.filter { text.tokens[$0].isTranslatable }
        markers.rects = eligible.map { ScreenCaptureMarkers.Marker(index: $0, bounds: tokenRects[$0]) }
        window?.invalidateCursorRects(for: self)
        for element in tokenElements { element.onPress = nil }
        tokenElements = eligible.map { index in
            let token = text.tokens[index]
            let element = ScreenCaptureWordElement()
            element.setAccessibilityElement(true)
            element.setAccessibilityRole(.button)
            element.setAccessibilityLabel(token.text)
            element.setAccessibilityHelp("Translate this word.")
            element.setAccessibilityParent(self)
            element.setAccessibilityFrameInParentSpace(tokenRects[index])
            element.onPress = { [weak self] in
                self?.submit(from: index, through: index) ?? false
            }
            return element
        }
        showMessage(message)
        recognitionFinished = true
        revealIfReady()
    }

    func showMessage(_ message: String) {
        status.stringValue = message
        statusBackground.isHidden = message.isEmpty
        updateAccessibilityChildren()
        guard window?.isVisible == true, !message.isEmpty else { return }
        NSAccessibility.post(
            element: NSApplication.shared,
            notification: .announcementRequested,
            userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue]
        )
    }

    private func updateAccessibilityChildren() {
        var children: [Any] = [escapeButton]
        if !statusBackground.isHidden { children.append(status) }
        children.append(contentsOf: tokenElements)
        setAccessibilityChildren(children)
        if window?.isVisible == true {
            NSAccessibility.post(element: self, notification: .layoutChanged)
        }
    }

    func clear() {
        // Tear down the image without going through the path that prepares a reveal.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backdrop.layer?.removeAllAnimations()
        screenshot.layer?.removeAllAnimations()
        screenshot.image = nil
        screenshot.layer?.contents = nil
        backdrop.removeFromSuperview()
        CATransaction.commit()

        text = ScreenCaptureText(tokens: [])
        tokenRects.removeAll()
        lines.removeAll()
        markers.rects.removeAll()
        resetGesture()
        for element in tokenElements { element.onPress = nil }
        tokenElements.removeAll()
        setAccessibilityChildren([])
    }

    @objc func requestEscape() {
        resetGesture()
        onEscape()
    }

    override var acceptsFirstResponder: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return hit === escapeButton ? hit : self
    }

    override func resetCursorRects() {
        for marker in markers.rects {
            addCursorRect(marker.bounds, cursor: .iBeam)
        }
        addCursorRect(escapeButton.frame, cursor: .arrow)
    }

    override func mouseDown(with event: NSEvent) {
        NSApp.preventWindowOrdering()
        window?.makeKey()
        resetGesture()
        guard !lines.isEmpty else { return }
        let point = convert(event.locationInWindow, from: nil)
        if event.clickCount > 1, let lastClickedToken, token(at: point) == lastClickedToken {
            return
        }
        gesture = Gesture(point: point)
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        markers.selection = dragRange(to: point).map { min($0.start, $0.end)...max($0.start, $0.end) }
    }

    override func mouseUp(with event: NSEvent) {
        guard let gesture else { return }
        let point = convert(event.locationInWindow, from: nil)
        let drag = dragRange(to: point)
        resetGesture()
        lastClickedToken = nil

        if let drag {
            submit(from: drag.start, through: drag.end)
        } else if let index = token(at: gesture.point), tokenRects[index].contains(point),
                  text.tokens[index].isTranslatable {
            lastClickedToken = index
            submit(from: index, through: index)
        }
    }

    private func resetGesture() {
        gesture = nil
        markers.selection = nil
    }

    private func dragRange(to point: CGPoint) -> (start: Int, end: Int)? {
        guard let gesture else { return nil }
        if let start = gesture.dragStart, let end = nearestToken(to: point) {
            return (start, end)
        }
        let dx = point.x - gesture.point.x
        let dy = point.y - gesture.point.y
        guard dx * dx + dy * dy >= 9, let start = nearestToken(to: gesture.point),
              let end = nearestToken(to: point) else { return nil }
        self.gesture?.dragStart = start
        return (start, end)
    }

    private func token(at point: CGPoint) -> Int? {
        tokenRects.firstIndex { $0.contains(point) }
    }

    private func nearestToken(to point: CGPoint) -> Int? {
        if let hit = token(at: point) { return hit }
        if point.y > textBounds.maxY { return lines.first?.indices.first }
        if point.y < textBounds.minY { return lines.last?.indices.last }

        // Snap bare space to the nearest text line, then to the nearest word on it.
        func proximity(to rect: CGRect) -> (CGFloat, CGFloat, CGFloat) {
            let vertical = max(rect.minY - point.y, point.y - rect.maxY, 0)
            let horizontal = max(rect.minX - point.x, point.x - rect.maxX, 0)
            return (vertical, horizontal, abs(rect.midY - point.y))
        }
        let line = lines.min { proximity(to: $0.bounds) < proximity(to: $1.bounds) }
        return line?.indices.min { proximity(to: tokenRects[$0]) < proximity(to: tokenRects[$1]) }
    }

    @discardableResult
    private func submit(from start: Int, through end: Int) -> Bool {
        guard let window, window.isVisible, let query = text.query(from: start, through: end) else {
            return false
        }
        let rect = tokenRects[end]
        let anchor = CGPoint(x: rect.midX, y: max(bounds.minY + 1, rect.minY - 5))
        onTranslate(query, window.convertPoint(toScreen: convert(anchor, to: nil)))
        return true
    }
}

final class ScreenCaptureMarkers: NSView {
    struct Marker {
        let index: Int
        let bounds: CGRect
        let drawingBounds: CGRect
        let outline: CGPath

        init(index: Int, bounds: CGRect) {
            self.index = index
            self.bounds = bounds
            let rect = bounds.insetBy(dx: -1, dy: -1)
            // Leave room for both the stroke and the larger selected shadow.
            drawingBounds = rect.insetBy(dx: -12, dy: -12)
            let radius = min(rect.height * 0.23, 4)
            outline = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        }
    }

    var rects: [Marker] = [] {
        didSet { needsDisplay = true }
    }
    var selection: ClosedRange<Int>? {
        didSet {
            guard selection != oldValue else { return }
            for marker in rects where (selection?.contains(marker.index) ?? false)
                != (oldValue?.contains(marker.index) ?? false) {
                setNeedsDisplay(marker.drawingBounds)
            }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        for marker in rects where needsToDraw(marker.drawingBounds) {
            let selected = selection?.contains(marker.index) == true
            context.saveGState()
            context.setShadow(
                offset: .zero,
                blur: selected ? 4 : 3,
                color: NSColor.white.withAlphaComponent(selected ? 0.45 : 0.23).cgColor
            )
            context.setFillColor(NSColor.white.withAlphaComponent(selected ? 0.23 : 0.12).cgColor)
            context.setStrokeColor(NSColor.white.withAlphaComponent(selected ? 0.84 : 0.39).cgColor)
            context.setLineWidth(selected ? 1 : 0.75)
            context.addPath(marker.outline)
            context.drawPath(using: .fillStroke)
            context.restoreGState()
        }
    }
}

private final class ScreenCaptureEscapeButton: NSButton {
    override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        NSApp.preventWindowOrdering()
        super.mouseDown(with: event)
    }
}

private final class ScreenCaptureWordElement: NSAccessibilityElement {
    var onPress: (() -> Bool)?

    override func accessibilityPerformPress() -> Bool {
        onPress?() ?? false
    }
}
