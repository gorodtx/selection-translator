import AppKit
import TranslatorCore

/// Keeps the frame and the windows opened from it scoped to a single capture.
@MainActor
final class ScreenCaptureSession {
    private let translate: (String, CGPoint) -> Int?
    private let dismissTranslation: (Int) -> Void
    private let translationWindow: (Int) -> NSWindow?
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
        translate: @escaping (String, CGPoint) -> Int?,
        dismissTranslation: @escaping (Int) -> Void,
        translationWindow: @escaping (Int) -> NSWindow?,
        reportFailure: @escaping (Error, CGPoint) -> Void,
        freeze: @escaping @MainActor (CGPoint) async throws -> ScreenCaptureFrame = {
            try await ScreenCaptureService.freeze(at: $0)
        },
        recognize: @escaping @MainActor (ScreenCaptureFrame) async throws -> ScreenCaptureText = {
            try await ScreenCaptureService.recognize($0)
        }
    ) {
        self.translate = translate
        self.dismissTranslation = dismissTranslation
        self.translationWindow = translationWindow
        self.reportFailure = reportFailure
        self.freeze = freeze
        self.recognize = recognize
    }

    func start(at point: CGPoint) {
        guard !isActive else { return }
        let id = UUID()
        captureID = id
        task = Task { [weak self, freeze, recognize] in
            do {
                let frame = try await freeze(point)
                guard let self, self.captureID == id, !Task.isCancelled else { return }
                self.show(frame)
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
                if !(error is CancellationError) { self.reportFailure(error, point) }
            }
        }
    }

    /// Lets the native harness exercise the real overlay with a disposable frame.
    func showFixture(_ frame: ScreenCaptureFrame, text: ScreenCaptureText) {
        guard !isActive else { return }
        captureID = UUID()
        show(frame)
        display(text)
    }

    private func show(_ frame: ScreenCaptureFrame) {
        displayID = frame.displayID
        backingScale = frame.backingScale
        let overlay = ScreenCaptureOverlay(
            frame: frame,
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

    private func owns(_ window: NSWindow) -> Bool {
        overlay?.window === window || translationIDs.contains { translationWindow($0) === window }
    }

    private func display(_ text: ScreenCaptureText) {
        let message = text.tokens.contains(where: \.isTranslatable) ? "" : "No words in Latin script found."
        overlay?.setText(text, message: message)
    }

    private func translateSelection(_ text: String, at point: CGPoint) {
        guard overlay != nil, let id = translate(text, point) else { return }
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
