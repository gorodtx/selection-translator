import AppKit
import TranslatorCore

/// Opt-in snapshot scene. Keeps the real panel and IPC path, and samples only
/// this app's windows over a solid AppKit fixture.
@MainActor
enum PopupOpeningProbe {
    private struct Sample {
        let milliseconds: Double
        let image: CGImage
    }

    static func run(delegate: AppDelegate, appearance: String) async {
        let anchor = delegate.snapshotPointer
        let backdrop = NSWindow(
            contentRect: CGRect(x: anchor.x - 24, y: anchor.y - 650, width: 780, height: 674),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        backdrop.isReleasedWhenClosed = false
        backdrop.hasShadow = false
        backdrop.backgroundColor = NSColor(white: appearance == "dark" ? 0.2 : 0.9, alpha: 1)
        backdrop.orderFrontRegardless()
        defer { backdrop.close() }

        let readFrames = ProcessInfo.processInfo.environment["TRANSLATOR_DEBUG_POPUP_OPENING_VISUAL"] == "1"
        let cases = [("bank", "берег"), ("look up", "навестить")]
        for index in 0..<7 {
            let (query, expected) = cases[index % cases.count]
            await open(delegate: delegate, query: query, translation: expected, index: index,
                       appearance: appearance, readFrames: readFrames && index < 2)
        }
        delegate.snapshotPresent(text: "close while connecting")
        let cancelled = delegate.snapshotPopup
        cancelled.dismiss()
        try? await Task.sleep(for: .milliseconds(250))
        let stayedClosed = cancelled.model.isClosed && !cancelled.isVisible
            && cancelled.model.activeRequestId == 0 && delegate.snapshotVisibleTranslationCount == 0
        NSLog("PROBE popup-opening-%@-immediate-close %@", appearance, stayedClosed ? "PASS" : "FAIL")
    }

    private static func open(
        delegate: AppDelegate, query: String, translation: String, index: Int, appearance: String, readFrames: Bool
    ) async {
        let source = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let start = DispatchTime.now()
        func milliseconds() -> Double {
            Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
        }
        delegate.snapshotPresent(text: query)
        let show = milliseconds()
        let popup = delegate.snapshotPopup
        guard let window = popup.window else {
            NSLog("PROBE popup-opening-%@-%d FAIL no window", appearance, index)
            return
        }
        defer { popup.dismiss() }
        let initialHeadword = popup.model.state.originalText == query && popup.model.state.loading
        let focused = window.isKeyWindow && source == NSWorkspace.shared.frontmostApplication?.processIdentifier

        func sample() -> Sample? {
            WindowSnapshot.image(of: window).map { Sample(milliseconds: milliseconds(), image: $0) }
        }
        var visible: Double?
        while visible == nil && milliseconds() < 3_000 {
            if window.isVisible && NSWindow.windowNumbers(options: [])?.contains(NSNumber(value: window.windowNumber)) == true {
                visible = milliseconds()
            } else {
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        var initial: Sample?
        if readFrames, let visible {
            let deadline = visible + 90
            while initial == nil && !popup.model.state.hasTranslation && milliseconds() < deadline {
                initial = sample()
                if initial == nil { try? await Task.sleep(for: .milliseconds(4)) }
            }
        }
        while !popup.model.state.hasTranslation && popup.model.lastError == nil && milliseconds() < 3_000 {
            try? await Task.sleep(for: .milliseconds(2))
        }
        let first = milliseconds()
        let correct = popup.model.state.translationText.contains(translation)
        let passed = initialHeadword && focused && visible != nil && correct
        NSLog("PROBE popup-opening-%@-%d %@ show_ms=%.3f visible_ms=%.3f first_model_ms=%.3f headword=%d focus=%d start_ns=%llu",
              appearance, index, passed ? "PASS" : "FAIL", show, visible ?? -1, first,
              initialHeadword ? 1 : 0, focused ? 1 : 0, start.uptimeNanoseconds)
        if readFrames {
            var resultFrames: [Sample] = []
            for _ in 0..<16 {
                if let frame = sample() { resultFrames.append(frame) }
                try? await Task.sleep(for: .milliseconds(8))
            }
            await checkFrames(initial: initial, frames: resultFrames, query: query, translation: translation,
                              index: index, appearance: appearance, windowFrame: window.frame)
        }

        // Close through the native key path while the mock can still have more data.
        if let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                        context: nil, characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}",
                                        isARepeat: false, keyCode: TranslationPanel.escapeKeyCode) {
            window.sendEvent(escape)
        }
        let closed = !window.isVisible && popup.model.isClosed
        NSLog("PROBE popup-opening-%@-%d-close %@", appearance, index, closed ? "PASS" : "FAIL")
        try? await Task.sleep(for: .milliseconds(35))
    }

    private static func checkFrames(
        initial: Sample?, frames: [Sample], query: String, translation: String, index: Int,
        appearance: String, windowFrame: CGRect
    ) async {
        func words(_ sample: Sample) async -> String {
            let capture = ScreenCaptureFrame(displayID: 0, displayFrame: windowFrame, image: sample.image)
            let text = try? await ScreenCaptureService.recognize(capture)
            return text?.tokens.map { $0.text.lowercased() }.joined(separator: " ") ?? ""
        }
        let initialText = if let initial { await words(initial) } else { "" }
        var firstResultFrame: Double?
        for frame in frames {
            if await words(frame).contains(translation) {
                firstResultFrame = frame.milliseconds
                break
            }
        }
        let correct = initialText.contains(query) && !initialText.contains(translation) && firstResultFrame != nil
        let initialMs = initial?.milliseconds ?? -1.0
        let translationMs = firstResultFrame ?? -1.0
        NSLog("PROBE popup-opening-%@-%d-composite %@ initial_ms=%.3f first_translation_ms=%.3f initial=%@",
              appearance, index, correct ? "PASS" : "FAIL", initialMs, translationMs, initialText)
    }
}
