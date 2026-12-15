import AppKit
import TranslatorCore

/// Keeps the frame and the windows opened from it scoped to a single capture.
@MainActor
final class ScreenCaptureSession {
    private let translate: (String, CGPoint, NSWindow.Level) -> Int?
    private let dismissTranslation: (Int) -> Void
    private let translationWindow: (Int) -> NSWindow?
    private let cancelPendingRecall: () -> Void
    private let reportFailure: (Error, CGPoint) -> Void
    private let freeze: @MainActor (CGPoint) async throws -> ScreenCaptureFrame
    private let recognize: @MainActor (ScreenCaptureFrame) async throws -> ScreenCaptureText
    private var captureID: UUID?
    private var displayID: UInt32?
    private var backingScale: CGFloat?
    private var task: Task<Void, Never>?
    private var keyMonitor: Any?
    private var overlay: ScreenCaptureOverlay?
    private(set) var translationIDs: [Int] = []

    var isActive: Bool { captureID != nil }
    var window: NSWindow? { overlay?.window }

    init(
        translate: @escaping (String, CGPoint, NSWindow.Level) -> Int?,
        dismissTranslation: @escaping (Int) -> Void,
        translationWindow: @escaping (Int) -> NSWindow?,
        cancelPendingRecall: @escaping () -> Void = {},
        reportFailure: @escaping (Error, CGPoint) -> Void,
        freeze: @escaping @MainActor (CGPoint) async throws -> ScreenCaptureFrame = {
            try await ScreenCaptureService.freeze(at: $0)
        },
        recognize: @escaping @MainActor (ScreenCaptureFrame) async throws -> ScreenCaptureText = {
            try await ScreenCaptureService.recognize($0)
        }
    ) {
        self.cancelPendingRecall = cancelPendingRecall
        self.translate = translate
        self.dismissTranslation = dismissTranslation
        self.translationWindow = translationWindow
        self.reportFailure = reportFailure
        self.freeze = freeze
        self.recognize = recognize
    }

    /// WindowServer identifies the source without reading its title or pixels.
    /// Keep the original point even if the pointer subsequently moves.
    private struct AcquisitionSource: Equatable {
        let pid: pid_t?
        let windowNumber: Int

        init(at point: CGPoint) {
            pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
            windowNumber = NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0)
        }
    }

    func start(at point: CGPoint) {
        guard let id = begin() else { return }
        let source = AcquisitionSource(at: point)
        task = Task { [weak self, freeze, recognize] in
            do {
                let frame = try await freeze(point)
                guard let self, self.captureID == id, !Task.isCancelled else { return }
                guard AcquisitionSource(at: point) == source else {
                    self.stop()
                    return
                }
                self.show(frame, at: point, activePID: source.pid)
                do {
                    let text = try await recognize(frame)
                    guard self.captureID == id, !Task.isCancelled else { return }
                    self.display(text)
                } catch {
                    guard self.captureID == id, !Task.isCancelled else { return }
                    self.overlay?.setText(.init(tokens: []), message: "Couldn’t recognize text on this screen.")
                }
                if self.captureID == id { self.task = nil }
            } catch {
                guard let self, self.captureID == id, !Task.isCancelled else { return }
                self.stop()
                if !(error is CancellationError), AcquisitionSource(at: point) == source { self.reportFailure(error, point) }
            }
        }
    }

    /// Lets the native harness exercise the real overlay with a disposable frame.
    func showFixture(_ frame: ScreenCaptureFrame, text: ScreenCaptureText) {
        guard begin() != nil else { return }
        show(frame, at: CGPoint(x: frame.displayFrame.midX, y: frame.displayFrame.midY),
             activePID: NSWorkspace.shared.frontmostApplication?.processIdentifier)
        display(text)
    }

    private func begin() -> UUID? {
        guard !isActive else { return nil }
        cancelPendingRecall()
        let id = UUID()
        captureID = id
        return id
    }

    private func show(_ frame: ScreenCaptureFrame, at point: CGPoint, activePID: pid_t?) {
        displayID = frame.displayID
        backingScale = frame.backingScale
        let level = TranslationWindowLevel.capture(on: frame.displayFrame, at: point, activePID: activePID)
        let overlay = ScreenCaptureOverlay(
            frame: frame, level: level,
            onTranslate: { [weak self] in self?.translateSelection($0, at: $1) },
            onEscape: { [weak self] in self?.escape() }
        )
        self.overlay = overlay
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let handled = MainActor.assumeIsolated {
                guard event.keyCode == 53, let self,
                      let window = event.window ?? NSApp.keyWindow, self.owns(window) else { return false }
                if !event.isARepeat { self.escape() }
                return true
            }
            return handled ? nil : event
        }
        overlay.show()
    }

    func includeTranslation(_ id: Int, from source: SelectionCapture.Source) {
        guard case let .local(window) = source, owns(window) else { return }
        translationIDs.append(id)
    }

    private func owns(_ window: NSWindow) -> Bool {
        overlay?.window === window || translationIDs.contains { translationWindow($0) === window }
    }

    private func display(_ text: ScreenCaptureText) {
        let message = text.tokens.contains(where: \.isTranslatable) ? "" : "No words in Latin script found."
        overlay?.setText(text, message: message)
    }

    private func translateSelection(_ text: String, at point: CGPoint) {
        guard let overlay, let id = translate(text, point, overlay.window.level) else { return }
        translationIDs.append(id)
    }

    func translationDidClose(_ id: Int) {
        guard translationIDs.contains(id) else { return }
        translationIDs.removeAll { $0 == id }
        overlay?.restoreFocus(keepingBelow: translationIDs.compactMap(translationWindow))
    }

    func escape() {
        if let latest = translationIDs.last {
            dismissTranslation(latest)
        } else {
            stop()
        }
    }

    func screenParametersDidChange() {
        guard isActive else { return }
        if let displayID, let frame = overlay?.window.frame,
           ScreenCaptureService.displayIsCurrent(displayID, frame: frame, backingScale: backingScale) { return }
        stop()
    }

    func stop() {
        guard isActive else { return }
        cancelPendingRecall()
        captureID = nil
        displayID = nil
        backingScale = nil
        let pending = task
        task = nil
        let drain = pending.map { pending in
            Task.detached(priority: .userInitiated) {
                pending.cancel()
                await pending.value
            }
        }
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        let previousOverlay = overlay
        overlay = nil
        previousOverlay?.close(after: drain)
        let windowsToClose = translationIDs.reversed()
        translationIDs.removeAll()
        for id in windowsToClose { dismissTranslation(id) }
    }
}
