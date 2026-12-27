import AppKit
import SwiftUI
import TranslatorCore

/// Renders the app's own windows to PNG, so the UI can be looked at without the Screen
/// Recording grant.
///
/// Capturing another app's window needs that grant; capturing one of our own does not.
/// `CGWindowListCreateImage` is obsoleted in the macOS 15 SDK but still answers at runtime
/// for the calling process's windows, composited — real corners, real materials — so it is
/// looked up by name instead of being linked.
@MainActor
enum WindowSnapshot {
    private typealias CaptureFunction = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?

    private static let capture: CaptureFunction? = {
        guard let symbol = dlsym(dlopen(nil, RTLD_NOW), "CGWindowListCreateImage") else { return nil }
        return unsafeBitCast(symbol, to: CaptureFunction.self)
    }()

    @discardableResult
    static func write(_ window: NSWindow, to url: URL) -> Bool {
        guard let image = image(of: window),
              let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
        else {
            NSLog("[snapshot] could not capture window \(window.windowNumber)")
            return false
        }
        do {
            try data.write(to: url)
            NSLog("[snapshot] wrote \(url.lastPathComponent) \(image.width)x\(image.height)")
            return true
        } catch {
            NSLog("[snapshot] write failed: \(error)")
            return false
        }
    }

    static func image(of window: NSWindow) -> CGImage? {
        // kCGWindowListOptionIncludingWindow, kCGWindowImageBoundsIgnoreFraming
        capture?(.null, 1 << 3, UInt32(window.windowNumber), 1 << 0)?.takeRetainedValue()
    }
}

/// Drives the real app through a fixed set of scenes and writes one PNG per scene.
///
/// Started by `TRANSLATOR_DEBUG_SNAPSHOT=<dir>` (see `scripts/snapshot.sh`, which also
/// brings up an isolated backend so real lookups can run without touching the user's
/// history). Nothing here draws anything of its own: every image is the production view
/// in the production window, fed by the production backend.
///
/// - `TRANSLATOR_DEBUG_SNAPSHOT_TEXTS` — lookups to run, separated by `|`.
/// - `TRANSLATOR_DEBUG_APPEARANCE` — `light`, `dark` or `both` (default).
/// - `TRANSLATOR_DEBUG_SNAPSHOT_SCENES` — any of `popup,settings,history,anki,probes,compact,popup-opening`.
/// - `TRANSLATOR_DEBUG_COMPACT_REVEAL_FRAMES=1` — captures the live compact reveal into a fixed crop.
/// - `TRANSLATOR_DEBUG_ANKI_TEXT` — the lookup the `anki` scene opens Add to Anki for.
/// - `TRANSLATOR_DEBUG_ANKI_BROWSER_PID` — PID of a browser in a disposable test profile.
@MainActor
final class SnapshotRunner {
    private weak var delegate: AppDelegate?
    private let output: URL
    private let environment = ProcessInfo.processInfo.environment

    init(delegate: AppDelegate, output: URL) {
        self.delegate = delegate
        self.output = output
    }

    static let defaultTexts = [
        "serendipity",
        "look up",
        "bank",
        "went",
        "The committee postponed its decision until the auditors had reviewed every account.",
        "qwzxv",
    ]

    private var texts: [String] {
        guard let raw = environment["TRANSLATOR_DEBUG_SNAPSHOT_TEXTS"], !raw.isEmpty else {
            return Self.defaultTexts
        }
        return raw.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private var appearances: [(String, NSAppearance.Name)] {
        switch environment["TRANSLATOR_DEBUG_APPEARANCE"] {
        case "light": return [("light", .aqua)]
        case "dark": return [("dark", .darkAqua)]
        default: return [("light", .aqua), ("dark", .darkAqua)]
        }
    }

    private var scenes: Set<String> {
        let raw = environment["TRANSLATOR_DEBUG_SNAPSHOT_SCENES"] ?? "popup,settings,history,anki,probes"
        return Set(raw.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) })
    }

    /// Exit status of a run the locked screen made worthless (see `stopIfScreenLocked`).
    static let screenLockedStatus: Int32 = 3

    /// Whether the login window is in front of the session. While it is, none of our
    /// windows can become key and every capture comes back blank, so a run would report
    /// dozens of failures that say nothing about the app.
    static var screenIsLocked: Bool {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return (session?["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }

    /// Ends the run, saying why, the moment the screen locks.
    private func stopIfScreenLocked(_ place: String) {
        guard Self.screenIsLocked else { return }
        NSLog("[snapshot] the screen is locked (\(place)): windows cannot become key and captures are blank; unlock it and run again")
        BackendBootstrap.shared.stop()
        exit(Self.screenLockedStatus)
    }

    func run() {
        try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        stopIfScreenLocked("at start")
        Task { @MainActor in
            // The backend's retry burst: give the client a moment to connect.
            await waitUntil(timeout: 20) { self.delegate?.model.isConnected == true }
            for (name, appearance) in appearances {
                NSApp.appearance = NSAppearance(named: appearance)
                if scenes.contains("popup-opening"), let delegate {
                    await PopupOpeningProbe.run(delegate: delegate, appearance: name)
                }
                if scenes.contains("popup") { await popupScenes(appearance: name) }
                if scenes.contains("compact") { await compactScene(appearance: name) }
                if scenes.contains("viewer-layering") { await viewerLayeringProbe() }
                if scenes.contains("screen-capture") { await screenCaptureScene(appearance: name) }
                if scenes.contains("settings") { await settingsScene(appearance: name) }
                if scenes.contains("window") { await settingsReopenScene(appearance: name) }
                if scenes.contains("history") { await historyScene(appearance: name) }
                #if DEBUG
                if scenes.contains("memory"), let delegate {
                    await MemoryProbe.run(app: delegate.model, output: output, appearance: name)
                }
                #endif
                if scenes.contains("anki") { await ankiScene(appearance: name) }
                if scenes.contains("probes") { await popupProbes() }
            }
            if scenes.contains("screen-capture") { await screenCaptureSettingsProbe() }
            if scenes.contains("probes") || scenes.contains("screen-capture") { await responsivenessProbes() }
            NSLog("[snapshot] done")
            BackendBootstrap.shared.stop()
            exit(0)
        }
    }

    // MARK: - Scenes

    /// Runs against the separate viewer-layering-fixture process; reads only the
    /// synthetic window's public ID, PID and level. No screen grab or real selection.
    private func viewerLayeringProbe() async {
        guard AppDefaults.isIsolated, let delegate, let screen = NSScreen.main,
              let fixture = Self.screenCaptureFixture(for: screen),
              let number = environment["TRANSLATOR_DEBUG_VIEWER_WINDOW"].flatMap(UInt32.init),
              let row = (CGWindowListCopyWindowInfo(.optionIncludingWindow, number) as? [[String: Any]])?.first,
              let pid = row[kCGWindowOwnerPID as String] as? Int32,
              let source = NSRunningApplication(processIdentifier: pid), let sourceURL = source.bundleURL,
              source.bundleIdentifier?.hasPrefix("test.translator.viewer.") == true,
              let rawLevel = row[kCGWindowLayer as String] as? Int else {
            NSLog("PROBE viewer-layering FAIL missing external fixture or isolated defaults")
            return
        }
        let expected = max(NSWindow.Level.floating.rawValue, rawLevel + 1)
        func above(_ window: NSWindow?, _ lower: Int) -> Bool {
            guard let window, window.isVisible,
                  let order = NSWindow.windowNumbers(options: .allApplications),
                  let front = order.firstIndex(of: NSNumber(value: window.windowNumber)),
                  let back = order.firstIndex(of: NSNumber(value: lower)) else { return false }
            return front < back
        }
        func check(_ name: String, _ pass: Bool) {
            NSLog("PROBE viewer-%@ %@ sourceLevel=%d", name, pass ? "PASS" : "FAIL", rawLevel)
        }
        func escape(_ window: NSWindow) {
            NSApp.postEvent(Self.key(53, "\u{1B}", in: window), atStart: false)
        }
        defer {
            delegate.snapshotEndScreenCapture()
            delegate.snapshotHidePopup()
        }
        // The helper and the fixture launch independently. Give the fixture the
        // foreground through Launch Services before invoking the nonactivating popup.
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
            _ = try? await NSWorkspace.shared.openApplication(at: sourceURL, configuration: .init())
        }
        await waitUntil(timeout: 3) { NSWorkspace.shared.frontmostApplication?.processIdentifier == pid }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            check("source-frontmost", false)
            return
        }
        let secondDisplay = CGRect(x: -1280, y: 1080, width: 1280, height: 960)
        check("display-above-left", TranslationWindowLevel.quartzRect(secondDisplay, primaryTop: 1080)
            == CGRect(x: -1280, y: -960, width: 1280, height: 960))
        let outside = CGPoint(x: screen.frame.minX - 20, y: screen.frame.minY - 20)
        check("display-scope", TranslationWindowLevel.lookup(from: .external(pid), at: outside) == .floating)
        if rawLevel > NSWindow.Level.popUpMenu.rawValue {
            check("upper-bound", TranslationWindowLevel.lookup(from: .external(pid), at: delegate.snapshotPointer) == .floating)
            return
        }
        check("background-source", TranslationWindowLevel.capture(on: screen.frame, at: delegate.snapshotPointer,
                                                                 activePID: nil).rawValue == expected)
        await probeAcquisitionSourceChange(frame: fixture.frame, text: fixture.text, at: delegate.snapshotPointer)
        delegate.snapshotHotKeyPress { "bank" }
        let ordinary = delegate.snapshotPopup
        guard let full = ordinary.window else { check("selection", false); return }
        check("selection", full.level.rawValue == expected && above(full, Int(number)) && full.isKeyWindow)
        await waitUntil(timeout: 4) { !ordinary.model.state.loading && ordinary.model.state.entryId != nil }
        ordinary.dismiss()
        check("selection-close", !full.isVisible && full.level == .floating)
        delegate.snapshotHotKeyPress { nil }
        await waitUntil(timeout: 4) { delegate.snapshotPopup.isCompact }
        guard let compact = delegate.snapshotPopupWindow, delegate.snapshotPopup.isCompact else {
            check("compact", false)
            return
        }
        check("compact", compact.level.rawValue == expected && above(compact, Int(number)))
        delegate.snapshotStartScreenCapture(fixture.frame, text: fixture.text)
        guard let cover = delegate.snapshotScreenCaptureWindow else { check("cover", false); return }
        check("cover", cover.frame == screen.frame && cover.isKeyWindow && cover.level.rawValue == expected
            && above(cover, Int(number)) && above(cover, compact.windowNumber))
        let token = fixture.text.tokens[0].bounds
        Self.postClick(at: CGPoint(x: cover.frame.width * token.midX, y: cover.frame.height * (1 - token.midY)),
                       count: 1, in: cover)
        await waitUntil(timeout: 2) { delegate.snapshotScreenCaptureTranslationCount == 1 }
        guard let word = delegate.snapshotPopupWindow, word !== compact else { check("capture-word", false); return }
        check("capture-word", word.isKeyWindow && above(word, cover.windowNumber))
        delegate.snapshotHotKeyPress { "up" }
        guard let nested = delegate.snapshotPopupWindow, nested !== word else { check("nested", false); return }
        check("nested", nested.level == word.level && above(nested, word.windowNumber))
        escape(nested)
        await waitUntil(timeout: 2) { !nested.isVisible }
        check("nested-escape", !nested.isVisible && word.isVisible && cover.isKeyWindow && above(word, cover.windowNumber))
        escape(cover)
        await waitUntil(timeout: 2) { !word.isVisible }
        check("word-escape", !word.isVisible && cover.isKeyWindow && above(cover, Int(number)))
        escape(cover)
        await waitUntil(timeout: 2) { delegate.snapshotScreenCaptureWindow == nil }
        check("cover-escape", !cover.isVisible && above(compact, Int(number))
            && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid)
        delegate.snapshotPopup.dismiss()
        delegate.snapshotStartScreenCapture(fixture.frame, text: fixture.text)
        guard let nextCover = delegate.snapshotScreenCaptureWindow else { check("restart", false); return }
        delegate.snapshotHotKeyPress { nil }
        await waitUntil(timeout: 4) { delegate.snapshotPopup.isCompact }
        guard let recalled = delegate.snapshotPopupWindow, delegate.snapshotPopup.isCompact else {
            check("capture-compact", false)
            return
        }
        check("capture-compact", above(recalled, nextCover.windowNumber) && delegate.snapshotScreenCaptureTranslationCount == 1)
        delegate.snapshotHotKeyPress { nil }
        check("capture-expand", !delegate.snapshotPopup.isCompact && above(recalled, nextCover.windowNumber))
        escape(recalled)
        await waitUntil(timeout: 2) { !recalled.isVisible }
        check("capture-compact-escape", !recalled.isVisible && nextCover.isKeyWindow)
        escape(nextCover)
        await waitUntil(timeout: 2) { delegate.snapshotScreenCaptureWindow == nil }
        check("restart-exit", !nextCover.isVisible && delegate.snapshotScreenCaptureTranslationCount == 0)
        delegate.snapshotStartScreenCapture(fixture.frame, text: fixture.text)
        let oldCover = delegate.snapshotScreenCaptureWindow
        let gate = CompactPresentationGate()
        delegate.snapshotAwaitCompactPresentation = { await gate.pause() }
        defer {
            delegate.snapshotAwaitCompactPresentation = nil
            gate.release()
        }
        delegate.snapshotHotKeyPress { nil }
        await waitUntil(timeout: 3) { gate.isWaiting }
        guard gate.isWaiting, let pending = delegate.snapshotPendingCompactLookup, let oldCover else {
            check("late-recall", false)
            return
        }
        delegate.snapshotStartScreenCapture(fixture.frame, text: fixture.text)
        check("duplicate-start", delegate.snapshotScreenCaptureWindow === oldCover && !pending.isClosed)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: NSWorkspace.shared)
        delegate.snapshotStartScreenCapture(fixture.frame, text: fixture.text)
        gate.release()
        await Task.yield()
        guard let latest = delegate.snapshotScreenCaptureWindow else { check("restart-cover", false); return }
        check("late-recall", !oldCover.isVisible && pending.isClosed && latest !== oldCover && latest.isKeyWindow
            && delegate.snapshotPendingCompactLookup == nil && delegate.snapshotVisibleTranslationCount == 0)
        Self.postClick(at: CGPoint(x: latest.frame.width * token.midX, y: latest.frame.height * (1 - token.midY)),
                       count: 1, in: latest)
        await waitUntil(timeout: 3) { delegate.snapshotPopup.model.state.entryId != nil }
        guard let origin = delegate.snapshotPopupWindow else { check("draft-origin", false); return }
        delegate.snapshotOpenAnkiFromPopup()
        guard let draft = delegate.snapshotWindow(id: "anki") else { check("draft", false); return }
        await waitUntil(timeout: 2) { draft.isKeyWindow }
        check("draft", draft.isKeyWindow && draft.level == origin.level
            && above(draft, origin.windowNumber) && above(draft, latest.windowNumber))
        draft.close()
    }

    private func probeAcquisitionSourceChange(frame: ScreenCaptureFrame, text: ScreenCaptureText, at point: CGPoint) async {
        var pending: CheckedContinuation<ScreenCaptureFrame, Never>?
        var recognized = false
        var failed = false
        let session = ScreenCaptureSession(
            translate: { _, _, _ in nil }, dismissTranslation: { _ in }, translationWindow: { _ in nil },
            reportFailure: { _, _ in failed = true },
            freeze: { _ in await withCheckedContinuation { pending = $0 } },
            recognize: { _ in recognized = true; return text }
        )
        let before = NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0)
        let active = NSWorkspace.shared.frontmostApplication?.processIdentifier
        session.start(at: point)
        await waitUntil(timeout: 2) { pending != nil }
        guard let acquisition = pending else { NSLog("PROBE viewer-acquisition-change FAIL acquisition did not start"); return }
        let rect = CGRect(x: point.x - 16, y: point.y - 16, width: 32, height: 32)
        let other = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        other.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 1)
        other.isReleasedWhenClosed = false
        other.orderFrontRegardless()
        defer { session.stop(); other.close() }
        await waitUntil(timeout: 1) { NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0) == other.windowNumber }
        let switchedWindow = NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0) != before
        acquisition.resume(returning: frame)
        await waitUntil(timeout: 1) { !session.isActive || recognized }
        let discarded = switchedWindow && NSWorkspace.shared.frontmostApplication?.processIdentifier == active
            && !session.isActive && session.window == nil && !recognized && !failed
        NSLog("PROBE viewer-acquisition-change %@", discarded ? "PASS" : "FAIL")
    }

    private func screenCaptureScene(appearance: String) async {
        guard let delegate, let screen = NSScreen.main,
              let fixture = Self.screenCaptureFixture(for: screen) else {
            NSLog("PROBE screen-capture-%@ FAIL no fixture", appearance)
            return
        }
        defer {
            delegate.snapshotEndScreenCapture()
            delegate.snapshotHidePopup()
        }
        await screenCaptureVisualProbe(on: screen, appearance: appearance)
        await screenCaptureImageReleaseProbe(on: screen, appearance: appearance, inFlight: false)
        await screenCaptureImageReleaseProbe(on: screen, appearance: appearance, inFlight: true)
        if appearance == "light" {
            await screenCaptureRestartProbe(fixture.frame, text: fixture.text)
            screenCaptureWorkspaceProbe(fixture.frame, text: fixture.text, screen: screen)
        }

        delegate.snapshotPresent(text: "bank")
        guard let previousWindow = delegate.snapshotPopupWindow else {
            NSLog("PROBE screen-capture-%@ FAIL original window missing", appearance)
            return
        }
        await screenCaptureImmediateEscape(fixture.frame, keeping: previousWindow, appearance: appearance)

        let recognized = try? await ScreenCaptureService.recognize(fixture.frame)
        let found = recognized?.tokens.map { $0.text.lowercased() } ?? []
        let recognizedFixture = found == fixture.text.tokens.map(\.text)
        NSLog("PROBE screen-capture-%@-ocr %@ words=%@", appearance,
              recognizedFixture ? "PASS" : "FAIL", found.joined(separator: " "))
        let aligned = recognizedFixture && zip(recognized?.tokens ?? [], fixture.text.tokens).allSatisfy { actual, expected in
            let actualBounds = actual.bounds
            let tolerance = expected.bounds.insetBy(dx: -0.003, dy: -0.003)
            let intersection = tolerance.intersection(actualBounds)
            return actual.line == expected.line && !actualBounds.isEmpty && !intersection.isEmpty
                && intersection.width * intersection.height >= 0.8 * actualBounds.width * actualBounds.height
                && tolerance.contains(CGPoint(x: actualBounds.midX, y: actualBounds.midY))
        }
        NSLog("PROBE screen-capture-%@-ocr-geometry %@", appearance, aligned ? "PASS" : "FAIL")
        if !recognizedFixture {
            NSLog("[snapshot] screen-capture-%@ AppKit checks use expected fixture tokens after failed OCR", appearance)
        }
        let selectionText = recognizedFixture ? (recognized ?? fixture.text) : fixture.text
        if let font = NSFont(name: "Menlo", size: 26), let sample = Self.screenCaptureFixture(for: screen, font: font),
           let text = try? await ScreenCaptureService.recognize(sample.frame) {
            let words = text.tokens.map(\.text).joined(separator: " ")
            NSLog("[snapshot] mixed-script OCR comparison (%@, Menlo): %@", appearance, words)
        }

        delegate.snapshotStartScreenCapture(fixture.frame, text: .init(tokens: []))
        var buttonExited = false
        if let emptyOverlay = delegate.snapshotScreenCaptureWindow,
           let escapeButton = emptyOverlay.contentView?.subviews.compactMap({ $0 as? NSButton }).first {
            await waitUntil(timeout: 3) { emptyOverlay.isKeyWindow }
            Self.postClick(at: escapeButton.convert(
                CGPoint(x: escapeButton.bounds.midX, y: escapeButton.bounds.midY), to: nil
            ), count: 1, in: emptyOverlay)
            await waitUntil(timeout: 3) { delegate.snapshotScreenCaptureWindow == nil }
            buttonExited = delegate.snapshotScreenCaptureWindow == nil && previousWindow.isVisible
        }
        NSLog("PROBE screen-capture-%@-escape-button %@", appearance, buttonExited ? "PASS" : "FAIL")
        if !buttonExited { delegate.snapshotEndScreenCapture() }

        delegate.snapshotStartScreenCapture(fixture.frame, text: selectionText)
        guard let overlay = delegate.snapshotScreenCaptureWindow else {
            NSLog("PROBE screen-capture-%@ FAIL no overlay", appearance)
            return
        }
        await waitUntil(timeout: 3) { overlay.isKeyWindow }
        try? await Task.sleep(for: .milliseconds(260))
        let imageWritten = WindowSnapshot.write(overlay, to: output.appendingPathComponent("screen-capture-\(appearance).png"))
        NSLog("PROBE screen-capture-%@-overlay %@ key=%d", appearance,
              imageWritten && overlay.isKeyWindow ? "PASS" : "FAIL", overlay.isKeyWindow ? 1 : 0)
        let coverAboveOld = overlay.frame == screen.frame && Self.screenCaptureWindow(overlay, isAbove: previousWindow)
        NSLog("PROBE screen-capture-%@-layer-entry %@", appearance, coverAboveOld ? "PASS" : "FAIL")

        func point(_ index: Int) -> CGPoint {
            let bounds = selectionText.tokens[index].bounds
            return CGPoint(x: overlay.frame.width * bounds.midX, y: overlay.frame.height * (1 - bounds.midY))
        }
        Self.postClick(at: point(1), count: 1, in: overlay)
        Self.postClick(at: CGPoint(x: overlay.frame.width * 0.8, y: overlay.frame.height * 0.5), count: 1, in: overlay)
        try? await Task.sleep(for: .milliseconds(90))
        let ignoredEmpty = delegate.snapshotScreenCaptureTranslationCount == 0
        NSLog("PROBE screen-capture-%@-cyrillic-and-blank %@", appearance, ignoredEmpty ? "PASS" : "FAIL")
        Self.postClick(at: point(0), count: 1, in: overlay)
        await waitUntil(timeout: 3) { delegate.snapshotScreenCaptureTranslationCount == 1 }
        let wordWindow = delegate.snapshotPopupWindow
        let clicked = delegate.snapshotModel.state.originalText == "look" && overlay.isVisible
        NSLog("PROBE screen-capture-%@-click %@", appearance, clicked ? "PASS" : "FAIL")
        Self.postClick(at: point(0), count: 2, in: overlay)
        try? await Task.sleep(for: .milliseconds(120))
        let stayedSingle = clicked && delegate.snapshotScreenCaptureTranslationCount == 1
            && delegate.snapshotPopupWindow === wordWindow
        NSLog("PROBE screen-capture-%@-double-click %@", appearance, stayedSingle ? "PASS" : "FAIL")

        Self.postDrag(from: point(0), to: point(2), in: overlay)
        await waitUntil(timeout: 3) { delegate.snapshotScreenCaptureTranslationCount == 2 }
        let phraseWindow = delegate.snapshotPopupWindow
        let dragged = delegate.snapshotModel.state.originalText == "look up"
            && wordWindow?.isVisible == true && phraseWindow !== wordWindow
        NSLog("PROBE screen-capture-%@-phrase %@", appearance, dragged ? "PASS" : "FAIL")

        Self.postDrag(from: point(3), to: point(2), in: overlay)
        await waitUntil(timeout: 3) { delegate.snapshotScreenCaptureTranslationCount == 3 }
        let multilineWindow = delegate.snapshotPopupWindow
        let multiline = delegate.snapshotModel.state.originalText == "up with"
            && phraseWindow?.isVisible == true && multilineWindow !== phraseWindow
        NSLog("PROBE screen-capture-%@-multiline-reverse %@", appearance, multiline ? "PASS" : "FAIL")
        let newWindowsAbove = [wordWindow, phraseWindow, multilineWindow].allSatisfy {
            guard let window = $0 else { return false }
            return Self.screenCaptureWindow(window, isAbove: overlay)
        }
        NSLog("PROBE screen-capture-%@-layer-translations %@", appearance, newWindowsAbove ? "PASS" : "FAIL")

        await screenCaptureCancelLookup(at: point(4), in: overlay, appearance: appearance)

        NSApp.postEvent(Self.key(53, "\u{1B}", in: wordWindow ?? overlay), atStart: false)
        await waitUntil(timeout: 3) { delegate.snapshotScreenCaptureTranslationCount == 2 }
        let closedLatestFirst = multilineWindow?.isVisible == false && phraseWindow?.isVisible == true
        let keptOrder = [wordWindow, phraseWindow].allSatisfy {
            guard let window = $0 else { return false }
            return Self.screenCaptureWindow(window, isAbove: overlay)
        }
        NSLog("PROBE screen-capture-%@-layer-restore %@ key=%d order=%d appActive=%d",
              appearance, overlay.isKeyWindow && keptOrder ? "PASS" : "FAIL",
              overlay.isKeyWindow ? 1 : 0, keptOrder ? 1 : 0, NSApp.isActive ? 1 : 0)
        if let button = overlay.contentView?.subviews.compactMap({ $0 as? NSButton }).first {
            Self.postClick(at: button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil),
                           count: 1, in: overlay)
        }
        await waitUntil(timeout: 3) { delegate.snapshotScreenCaptureTranslationCount == 1 }
        let closedPhraseSecond = phraseWindow?.isVisible == false && wordWindow?.isVisible == true
        NSApp.postEvent(Self.key(53, "\u{1B}", in: overlay), atStart: false)
        await waitUntil(timeout: 3) { delegate.snapshotScreenCaptureTranslationCount == 0 }
        let keptCapture = overlay.isVisible && wordWindow?.isVisible == false
        NSApp.postEvent(Self.key(53, "\u{1B}", in: overlay), atStart: false)
        await waitUntil(timeout: 3) { delegate.snapshotScreenCaptureWindow == nil }
        let exited = closedLatestFirst && closedPhraseSecond && keptCapture
            && delegate.snapshotScreenCaptureWindow == nil && previousWindow.isVisible
        NSLog("PROBE screen-capture-%@-escape %@", appearance, exited ? "PASS" : "FAIL")
    }

    private func screenCaptureImmediateEscape(
        _ frame: ScreenCaptureFrame, keeping previousWindow: NSWindow, appearance: String
    ) async {
        guard let delegate else { return }
        let sourcePID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let appPID = ProcessInfo.processInfo.processIdentifier
        delegate.snapshotStartScreenCapture(frame, text: .init(tokens: []))
        guard let window = delegate.snapshotScreenCaptureWindow else {
            NSLog("PROBE screen-capture-%@-immediate-escape FAIL no overlay", appearance)
            return
        }
        let tookKeyImmediately = window.isKeyWindow
        let keptSource = sourcePID == NSWorkspace.shared.frontmostApplication?.processIdentifier
        NSApp.postEvent(Self.key(53, "\u{1B}", in: window), atStart: false)
        await waitUntil(timeout: 1) { delegate.snapshotScreenCaptureWindow == nil }
        let exited = tookKeyImmediately && delegate.snapshotScreenCaptureWindow == nil
            && !window.isKeyWindow && !window.isVisible && previousWindow.isVisible
        NSLog("PROBE screen-capture-%@-immediate-escape %@", appearance, exited ? "PASS" : "FAIL")
        if let sourcePID, sourcePID != appPID {
            let frontmost = keptSource && sourcePID == NSWorkspace.shared.frontmostApplication?.processIdentifier
            NSLog("PROBE screen-capture-%@-source-frontmost %@", appearance, exited && frontmost ? "PASS" : "FAIL")
        } else {
            NSLog("PROBE screen-capture-%@-source-frontmost SKIP no external source app", appearance)
        }
        if !exited { delegate.snapshotEndScreenCapture() }
    }

    private func screenCaptureCancelLookup(at point: CGPoint, in overlay: NSWindow, appearance: String) async {
        guard let delegate else { return }
        let before = delegate.snapshotScreenCaptureTranslationCount
        Self.postClick(at: point, count: 1, in: overlay)
        await waitUntil(timeout: 2) {
            delegate.snapshotScreenCaptureTranslationCount == before + 1
                && delegate.snapshotModel.state.originalText == "care" && delegate.snapshotModel.activeRequestId != 0
        }
        let window = delegate.snapshotPopupWindow
        let model = delegate.snapshotModel
        guard delegate.snapshotScreenCaptureTranslationCount == before + 1,
              model.state.originalText == "care", model.activeRequestId != 0,
              let window else {
            NSLog("PROBE screen-capture-%@-cancel-in-flight FAIL fixture lookup did not open", appearance)
            return
        }
        let wasPending = model.state.loading
        NSApp.postEvent(Self.key(53, "\u{1B}", in: window), atStart: false)
        await waitUntil(timeout: 2) { delegate.snapshotScreenCaptureTranslationCount == before }
        try? await Task.sleep(for: .milliseconds(850))
        let cancelled = model.isClosed && !window.isVisible && overlay.isVisible
            && delegate.snapshotScreenCaptureTranslationCount == before
        if wasPending || !cancelled {
            NSLog("PROBE screen-capture-%@-cancel-in-flight %@", appearance, cancelled ? "PASS" : "FAIL")
        } else {
            // A real offline backend can finish before the harness gets a turn.
            // Still close this window so the following Escape tests start with three.
            NSLog("PROBE screen-capture-%@-cancel-in-flight SKIP lookup already completed", appearance)
        }
    }

    private static func screenCaptureWindow(_ above: NSWindow, isAbove below: NSWindow) -> Bool {
        guard let order = NSWindow.windowNumbers(options: []),
              let frontIndex = order.firstIndex(of: NSNumber(value: above.windowNumber)),
              let backIndex = order.firstIndex(of: NSNumber(value: below.windowNumber))
        else { return false }
        return frontIndex < backIndex
    }

    private func screenCaptureVisualProbe(on screen: NSScreen, appearance: String) async {
        let visible = screen.visibleFrame
        let frame = CGRect(x: visible.midX - 240, y: visible.midY - 150, width: 480, height: 300)
        guard let fixture = Self.screenCaptureFixture(for: screen, displayFrame: frame, drawsBands: true) else {
            NSLog("PROBE screen-capture-%@-reveal FAIL no visual fixture", appearance)
            return
        }
        let left = CGPoint(x: frame.width * 0.15, y: frame.height * 0.6)
        let right = CGPoint(x: frame.width * 0.8, y: left.y)
        func point(in token: ScreenCaptureText.Token) -> CGPoint {
            CGPoint(x: (token.bounds.maxX * frame.width) - 1, y: (1 - token.bounds.midY) * frame.height)
        }
        let word = point(in: fixture.text.tokens[0])
        let cyrillic = point(in: fixture.text.tokens[1])
        func sample(_ window: NSWindow) -> [CGFloat] {
            guard let view = window.contentView,
                  let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)
            else { return [] }
            view.cacheDisplay(in: view.bounds, to: bitmap)
            return [left, right, word, cyrillic].compactMap { point in
                let x = Int(point.x / frame.width * CGFloat(bitmap.pixelsWide))
                let y = Int((1 - point.y / frame.height) * CGFloat(bitmap.pixelsHigh))
                return bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB)?.redComponent
            }
        }

        let empty = ScreenCaptureOverlay(frame: fixture.frame, onTranslate: { _, _ in }, onEscape: {})
        empty.show()
        try? await Task.sleep(for: .milliseconds(260))
        let pending = sample(empty.window)
        let showsStatus = empty.window.contentView?.accessibilityChildren()?.contains {
            ($0 as? NSTextField)?.stringValue == "Recognizing text…"
        } == true
        let black = pending.count == 4 && pending.allSatisfy { $0 < 0.02 } && showsStatus
        NSLog("PROBE screen-capture-%@-pending-black %@", appearance, black ? "PASS" : "FAIL")

        empty.setText(.init(tokens: []))
        empty.showMessage("No words in Latin script found.")
        try? await Task.sleep(for: .milliseconds(280))
        let noWords = sample(empty.window)
        let noWordsStatus = empty.window.contentView?.accessibilityChildren()?.contains {
            ($0 as? NSTextField)?.stringValue == "No words in Latin script found."
        } == true
        let revealed = noWords.count == 4 && noWords[0] - noWords[1] > 0.15
            && noWords[0] < 0.72 && noWordsStatus
        NSLog("PROBE screen-capture-%@-empty-reveal %@", appearance, revealed ? "PASS" : "FAIL")
        empty.close()

        let marked = ScreenCaptureOverlay(frame: fixture.frame, onTranslate: { _, _ in }, onEscape: {})
        marked.show()
        marked.setText(fixture.text)
        try? await Task.sleep(for: .milliseconds(80))
        let duringReveal = sample(marked.window)
        try? await Task.sleep(for: .milliseconds(200))
        let afterReveal = sample(marked.window)
        marked.close()
        let markerOnWord = revealed && afterReveal.count == 4
            && abs(afterReveal[0] - noWords[0]) < 0.025 && abs(afterReveal[1] - noWords[1]) < 0.025
            && afterReveal[2] > noWords[2] + 0.025 && abs(afterReveal[3] - noWords[3]) < 0.025
        let together = revealed && duringReveal.count == 4 && (duringReveal[0] < 0.04
            || duringReveal[2] > noWords[2] * duringReveal[0] / noWords[0] + 0.01)
        NSLog("PROBE screen-capture-%@-marked-reveal %@ pending=%@ early=%@ empty=%@ marked=%@",
              appearance, markerOnWord && together ? "PASS" : "FAIL",
              String(describing: pending), String(describing: duringReveal),
              String(describing: noWords), String(describing: afterReveal))
    }

    private func screenCaptureImageReleaseProbe(on screen: NSScreen, appearance: String, inFlight: Bool) async {
        final class Pixels {
            let bytes = UnsafeMutableRawPointer.allocate(byteCount: 16, alignment: 4)

            init() { bytes.initializeMemory(as: UInt8.self, repeating: 127, count: 16) }
            deinit { bytes.deallocate() }
        }

        weak var pixels: Pixels?
        let overlay = autoreleasepool { () -> ScreenCaptureOverlay? in
            let buffer = Pixels()
            pixels = buffer
            let owner = Unmanaged.passRetained(buffer)
            guard let provider = CGDataProvider(dataInfo: owner.toOpaque(), data: buffer.bytes, size: 16,
                                                releaseData: { info, _, _ in
                if let info { Unmanaged<Pixels>.fromOpaque(info).release() }
            }) else {
                owner.release()
                return nil
            }
            guard let image = CGImage(width: 2, height: 2, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 8,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: .init(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                      provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
            else { return nil }
            let rect = CGRect(x: screen.visibleFrame.midX - 120, y: screen.visibleFrame.midY - 80,
                              width: 240, height: 160)
            let frame = ScreenCaptureFrame(displayID: 0, displayFrame: rect, image: image)
            let overlay = ScreenCaptureOverlay(frame: frame, onTranslate: { _, _ in }, onEscape: {})
            overlay.show()
            overlay.setText(.init(tokens: []))
            return overlay
        }
        guard let overlay, pixels != nil else {
            NSLog("PROBE screen-capture-%@-image-release FAIL missing live image", appearance)
            return
        }
        let retainedWindow = overlay.window
        let pending: Task<Void, Never>? = inFlight ? Task { try? await Task.sleep(for: .milliseconds(50)) } : nil
        autoreleasepool { overlay.close(after: pending) }
        let drainedImage = pixels == nil
        let hiddenImmediately = !retainedWindow.isVisible && retainedWindow.contentView == nil
        await pending?.value
        if inFlight { await waitUntil(timeout: 1) { !retainedWindow.isVisible } }
        let released = drainedImage && hiddenImmediately && !retainedWindow.isVisible && retainedWindow.contentView == nil
        let name = inFlight ? "pending-image-release" : "image-release"
        NSLog("PROBE screen-capture-%@-%@ %@", appearance, name, released ? "PASS" : "FAIL")
    }

    private func screenCaptureRestartProbe(_ fixture: ScreenCaptureFrame, text: ScreenCaptureText) async {
        var oldAcquisition: CheckedContinuation<ScreenCaptureFrame, Never>?
        var oldRecognition: CheckedContinuation<ScreenCaptureText, Never>?
        var recognizedDisplays: [UInt32] = []
        var failures = 0
        func frame(_ id: UInt32) -> ScreenCaptureFrame {
            ScreenCaptureFrame(displayID: id, displayFrame: fixture.displayFrame, image: fixture.image)
        }
        let session = ScreenCaptureSession(
            translate: { _, _, _ in nil }, dismissTranslation: { _ in }, translationWindow: { _ in nil },
            reportFailure: { _, _ in failures += 1 },
            freeze: { point in
                if point.x == 1 { return await withCheckedContinuation { oldAcquisition = $0 } }
                return frame(UInt32(point.x))
            },
            recognize: { frame in
                recognizedDisplays.append(frame.displayID)
                if frame.displayID == 3 { return await withCheckedContinuation { oldRecognition = $0 } }
                return text
            }
        )
        defer {
            oldAcquisition?.resume(returning: frame(1))
            oldRecognition?.resume(returning: text)
            session.stop()
        }

        session.start(at: CGPoint(x: 1, y: 0))
        await waitUntil(timeout: 1) { oldAcquisition != nil }
        guard let acquisition = oldAcquisition else {
            NSLog("PROBE screen-capture-late-acquisition FAIL initial capture did not begin")
            return
        }
        session.screenParametersDidChange()
        session.start(at: CGPoint(x: 2, y: 0))
        await waitUntil(timeout: 1) { session.window?.isVisible == true && recognizedDisplays.contains(2) }
        let second = session.window
        oldAcquisition = nil
        acquisition.resume(returning: frame(1))
        try? await Task.sleep(for: .milliseconds(50))
        let acquiredSafely = second?.isVisible == true && session.window === second
            && recognizedDisplays == [2] && failures == 0
        NSLog("PROBE screen-capture-late-acquisition %@", acquiredSafely ? "PASS" : "FAIL")
        session.stop()

        session.start(at: CGPoint(x: 3, y: 0))
        await waitUntil(timeout: 1) { oldRecognition != nil }
        guard let recognition = oldRecognition, let third = session.window else {
            NSLog("PROBE screen-capture-late-recognition FAIL initial OCR did not begin")
            return
        }
        session.escape()
        let retired = !third.isVisible && third.contentView == nil
        session.start(at: CGPoint(x: 4, y: 0))
        await waitUntil(timeout: 1) { session.window?.isVisible == true && recognizedDisplays.contains(4) }
        let fourth = session.window
        oldRecognition = nil
        recognition.resume(returning: .init(tokens: []))
        try? await Task.sleep(for: .milliseconds(50))
        let recognizedSafely = retired && !third.isVisible && fourth?.isVisible == true && session.window === fourth
            && recognizedDisplays == [2, 3, 4] && failures == 0
        NSLog("PROBE screen-capture-late-recognition %@", recognizedSafely ? "PASS" : "FAIL")
    }

    private func screenCaptureWorkspaceProbe(_ fixture: ScreenCaptureFrame, text: ScreenCaptureText, screen: NSScreen) {
        guard let delegate else { return }
        let workspace = NSWorkspace.shared
        for (name, label) in [
            (NSWorkspace.activeSpaceDidChangeNotification, "space"),
            (NSWorkspace.sessionDidResignActiveNotification, "session"),
            (NSWorkspace.willSleepNotification, "sleep"),
            (NSWorkspace.screensDidSleepNotification, "display-sleep"),
        ] {
            delegate.snapshotStartScreenCapture(fixture, text: text)
            let window = delegate.snapshotScreenCaptureWindow
            workspace.notificationCenter.post(name: name, object: workspace)
            let dismissed = window?.isVisible == false && delegate.snapshotScreenCaptureWindow == nil
            NSLog("PROBE screen-capture-interrupt-%@ %@", label, dismissed ? "PASS" : "FAIL")
            if !dismissed { delegate.snapshotEndScreenCapture() }
        }

        let expectsDifferentScale = ScreenCaptureFrame(displayID: fixture.displayID, displayFrame: fixture.displayFrame,
                                                        backingScale: screen.backingScaleFactor + 0.5, image: fixture.image)
        delegate.snapshotStartScreenCapture(expectsDifferentScale, text: text)
        let window = delegate.snapshotScreenCaptureWindow
        delegate.applicationDidChangeScreenParameters(Notification(name: NSApplication.didChangeScreenParametersNotification))
        let dismissed = window?.isVisible == false && delegate.snapshotScreenCaptureWindow == nil
        NSLog("PROBE screen-capture-interrupt-scale %@", dismissed ? "PASS" : "FAIL")
        if !dismissed { delegate.snapshotEndScreenCapture() }
    }

    private func responsivenessProbes() async {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("original", forType: .string)
        let copied = await SelectionCapture.captureCopy(on: board) {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(30))
                board.clearContents()
                board.setString("  selected phrase  ", forType: .string)
            }
            return true
        }
        let restored = board.string(forType: .string) == "original"
        NSLog("PROBE delayed-private-pasteboard \(copied == "selected phrase" && restored ? "PASS" : "FAIL")")
        var focused = true
        let interrupted = await SelectionCapture.captureCopy(on: board, valid: { focused }) {
            Task { @MainActor in
                focused = false
                board.clearContents()
                board.setString("new clipboard owner", forType: .string)
            }
            return true
        }
        let kept = interrupted == nil && board.string(forType: .string) == "new clipboard owner"
        NSLog("PROBE copy-focus-change \(kept ? "PASS" : "FAIL")")
        let cancelled = Task { @MainActor in
            await SelectionCapture.captureCopy(on: board) {
                board.clearContents()
                board.setString("unexpected", forType: .string)
                return true
            }
        }
        cancelled.cancel()
        let noCopy = await cancelled.value == nil && board.string(forType: .string) == "new clipboard owner"
        NSLog("PROBE cancelled-copy \(noCopy ? "PASS" : "FAIL")")
        guard let delegate else { return }
        let lookup = TranslationModel(app: delegate.model)
        lookup.state = ViewState(original: "look", translationRaw: "смотреть",
                                examples: [ExampleItem(en: "Look at this.")])
        let first = lookup.popupResult
        let compact = CompactTranslation(result: lookup.popupResult)
        lookup.state.examples = [ExampleItem(en: "Look up.")]
        let changed = lookup.popupResult
        let valid = first.examples.first?.en == "Look at this." && compact.example == first.examples.first?.en
            && changed.examples.first?.en == "Look up." && changed.translations == first.translations
        NSLog("PROBE popup-display-content-invalidation \(valid ? "PASS" : "FAIL")")
    }

    private func screenCaptureSettingsProbe() async {
        guard let delegate, AppDefaults.isIsolated else {
            NSLog("PROBE screen-capture-settings SKIP requires isolated defaults")
            return
        }
        let first = ScreenCapturePermission.alert(alreadyRequested: false)
        let retry = ScreenCapturePermission.alert(alreadyRequested: true)
        let explained = first.buttons.map(\.title) == ["Continue", "Cancel"]
            && retry.buttons.first?.title == "Open System Settings"
            && first.informativeText.contains("one screenshot")
            && first.informativeText.contains("in memory until you exit")
            && first.informativeText.contains("Screen & System Audio Recording")
        NSLog("PROBE screen-capture-permission-explanation %@", explained ? "PASS" : "FAIL")
        screenCapturePermissionFlowProbe()
        delegate.snapshotHotKeys = { _ in }
        let previousHotKey = delegate.model.hotKey
        let previousCaptureShortcut = delegate.model.captureShortcut
        defer {
            delegate.snapshotSettingsWindow.window?.close()
            delegate.snapshotHotKeys = nil
            delegate.model.updateHotKey(previousHotKey)
            _ = delegate.model.updateCaptureShortcut(previousCaptureShortcut)
        }
        let main = KeyCombo(keyCode: 14, modifiers: KeyCombo.controlMask)
        let custom = KeyCombo(keyCode: 40, modifiers: KeyCombo.controlMask | KeyCombo.optionMask)
        let automatic = KeyCombo(keyCode: 14, modifiers: KeyCombo.controlMask | KeyCombo.shiftMask)
        delegate.model.updateHotKey(main)
        _ = delegate.model.updateCaptureShortcut(.automatic)
        delegate.showSettings(pane: .general)
        guard let window = delegate.snapshotSettingsWindow.window, await makeKey(window) else {
            NSLog("PROBE screen-capture-settings SKIP settings never became key")
            return
        }
        func search(_ view: NSView) -> ShortcutRecorderField? {
            if let field = view as? ShortcutRecorderField,
               field.accessibilityLabel() == "Screen Capture Shortcut" { return field }
            return view.subviews.lazy.compactMap(search).first
        }
        await waitUntil(timeout: 2) { window.contentView.flatMap(search) != nil }
        guard let field = window.contentView.flatMap(search) else {
            NSLog("PROBE screen-capture-settings FAIL no capture shortcut field")
            return
        }
        NSLog("PROBE screen-capture-settings-automatic %@", field.combo == automatic ? "PASS" : "FAIL")
        func enter(_ letter: String, code: UInt16, modifiers: NSEvent.ModifierFlags) {
            field.beginRecording()
            if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                            context: nil, characters: letter, charactersIgnoringModifiers: letter,
                                            isARepeat: false, keyCode: code) {
                NSApp.postEvent(event, atStart: false)
            }
        }
        enter("k", code: 40, modifiers: [.control, .option])
        await waitUntil(timeout: 2) { delegate.model.captureShortcut == .custom(custom) }
        delegate.model.loadStoredHotKey()
        let saved = delegate.model.hotKey == main && delegate.model.captureShortcut == .custom(custom) && field.combo == custom
        NSLog("PROBE screen-capture-settings-custom %@", saved ? "PASS" : "FAIL")
        enter("e", code: 14, modifiers: .control)
        await waitUntil(timeout: 2) { !field.isRecording }
        let keptCustom = !field.isRecording && delegate.model.hotKey == main && field.combo == custom
            && delegate.model.captureShortcut == .custom(custom)
        NSLog("PROBE screen-capture-settings-conflict %@", keptCustom ? "PASS" : "FAIL")
        if !Self.pressButton(titled: "Use Automatic", in: window) {
            // SwiftUI can leave the in-process accessibility tree unbuilt. The
            // button sits immediately after the recorder in the same HStack.
            let point = field.convert(CGPoint(x: field.bounds.maxX + 36, y: field.bounds.midY), to: nil)
            Self.postClick(at: point, count: 1, in: window)
        }
        await waitUntil(timeout: 2) { field.combo == automatic }
        NSLog("PROBE screen-capture-settings-reset %@", field.combo == automatic
              && delegate.model.captureShortcut == .automatic ? "PASS" : "FAIL")
    }

    private func screenCapturePermissionFlowProbe() {
        let suite = "Translator.ScreenCapturePermissionProbe.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            NSLog("PROBE screen-capture-permission-flow FAIL no private defaults")
            return
        }
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: PermissionPrompt.accessibility.rawValue)
        defaults.set(true, forKey: PermissionPrompt.screenCapture.rawValue)
        let initialBuild = "build:initial"
        let updatedBuild = "build:updated"
        let accessibility = PermissionPrompt.accessibility
        let legacyAccessibilityIgnored = !accessibility.wasRequested(in: defaults, build: initialBuild)
        accessibility.record(in: defaults, build: initialBuild)
        var attempts = 0
        var previouslyRequested: [Bool] = []
        func advance(build: String, confirmed: Bool, granted: Bool) -> ScreenCapturePermission.NextStep {
            ScreenCapturePermission.advance(defaults: defaults, build: build, confirm: { alreadyRequested in
                previouslyRequested.append(alreadyRequested)
                return confirmed
            }, requestAccess: {
                attempts += 1
                return granted
            })
        }
        let cancelled = advance(build: initialBuild, confirmed: false, granted: false)
        let denied = advance(build: initialBuild, confirmed: true, granted: false)
        let retry = advance(build: initialBuild, confirmed: true, granted: false)
        let granted = advance(build: updatedBuild, confirmed: true, granted: true)
        let matches = cancelled == .none && denied == .none && retry == .openSettings && granted == .retryCapture
            && attempts == 2 && previouslyRequested == [false, false, true, false]
            && legacyAccessibilityIgnored && accessibility.wasRequested(in: defaults, build: initialBuild)
            && !accessibility.wasRequested(in: defaults, build: updatedBuild)
        NSLog("PROBE screen-capture-permission-flow %@", matches ? "PASS" : "FAIL")
    }

    private static func screenCaptureFixture(
        for screen: NSScreen,
        font: NSFont = .systemFont(ofSize: 26),
        displayFrame: CGRect? = nil,
        drawsBands: Bool = false
    ) -> (frame: ScreenCaptureFrame, text: ScreenCaptureText)? {
        let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        guard let id else { return nil }
        let frame = displayFrame ?? screen.frame
        let size = frame.size
        let style: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: NSColor.labelColor,
        ]
        let rows = [["look", "это", "up"], ["with", "care"]]
        var drawings: [(NSAttributedString, CGRect)] = []
        var tokens: [ScreenCaptureText.Token] = []
        for (line, row) in rows.enumerated() {
            var x = size.width * 0.32
            let y = size.height * 0.32 + CGFloat(line) * 58
            for word in row {
                let label = NSAttributedString(string: word, attributes: style)
                let labelSize = label.size()
                let box = CGRect(origin: CGPoint(x: x, y: y), size: labelSize)
                drawings.append((label, box))
                tokens.append(.init(text: word, bounds: CGRect(
                    x: box.minX / size.width, y: box.minY / size.height,
                    width: box.width / size.width, height: box.height / size.height
                ), line: line))
                x += labelSize.width + 12
            }
        }
        let image = NSImage(size: size, flipped: true) { rect in
            if drawsBands {
                NSColor(white: 0.78, alpha: 1).setFill()
                rect.fill()
                NSColor(white: 0.23, alpha: 1).setFill()
                CGRect(x: rect.midX, y: rect.minY, width: rect.width / 2, height: rect.height).fill()
            } else {
                NSColor.windowBackgroundColor.setFill()
                rect.fill()
            }
            for (label, box) in drawings { label.draw(in: box) }
            return true
        }
        guard let bitmap = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        return (ScreenCaptureFrame(displayID: id, displayFrame: frame, image: bitmap),
                ScreenCaptureText(tokens: tokens))
    }

    private static func postDrag(from start: CGPoint, to end: CGPoint, in window: NSWindow) {
        let events: [(NSEvent.EventType, CGPoint)] = [
            (.leftMouseDown, start), (.leftMouseDragged, end), (.leftMouseUp, end),
        ]
        for (type, point) in events {
            if let event = NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ) {
                NSApp.postEvent(event, atStart: false)
            }
        }
    }

    private func compactScene(appearance: String) async {
        guard let delegate else { return }
        defer {
            delegate.snapshotWindow(id: "history")?.close()
            delegate.snapshotHidePopup()
        }
        backdrop.cover(topLeft: delegate.snapshotPointer)
        delegate.snapshotPresent(text: "bank")
        let initial = delegate.snapshotPopup
        await waitUntil(timeout: 25) { !initial.model.state.loading }
        guard let entryID = initial.model.state.entryId, PopupContent.hasResult(initial.model.state) else {
            NSLog("PROBE compact-\(appearance)-fixture FAIL no completed result")
            return
        }

        func reopen(after previous: PopupPanelController) async -> PopupPanelController? {
            previous.dismiss()
            delegate.snapshotHotKeyPress { nil }
            await waitUntil(timeout: 5) { delegate.snapshotPopup.isVisible && delegate.snapshotPopup.isCompact }
            let popup = delegate.snapshotPopup
            guard previous.model.isClosed, !previous.isVisible, !previous.snapshotRevealing,
                  popup.isVisible, popup.isCompact,
                  delegate.snapshotModel !== previous.model, delegate.snapshotModel.state.entryId == entryID
            else { return nil }
            return popup
        }

        let reopened = await reopen(after: initial)
        NSLog("PROBE compact-\(appearance)-reopen \(reopened != nil ? "PASS" : "FAIL") matching entry on a fresh model")
        guard let compact = reopened, let compactWindow = delegate.snapshotPopupWindow else { return }

        let preview = CompactTranslation(delegate.snapshotModel.state)
        let rows = PopupFooter.rows(for: delegate.snapshotModel, compact: true)
        let standardRows = PopupFooter.rows(for: delegate.snapshotModel)
        let limits = preview.translations.count == 3 && preview.example != nil && preview.remainder != nil
            && rows.map(\.row) == standardRows.map(\.row) + [.history]
        NSLog("PROBE compact-\(appearance)-content \(limits ? "PASS" : "FAIL") translations=\(preview.translations.count) example=\(preview.example != nil) remainder=\(preview.remainder != nil) rows=\(rows.map(\.row))")
        try? await Task.sleep(for: .milliseconds(350))
        await capturePopup("compact-\(appearance)")
        compact.snapshotReduceCompactTransparency(true)
        await capturePopup("compact-\(appearance)-reduced-transparency")
        compact.snapshotReduceCompactTransparency(nil)
        if compactWindow.isKeyWindow {
            let bodySize = NSFont.preferredFont(forTextStyle: .body, options: [:]).pointSize
            let font = NSFont.systemFont(ofSize: bodySize + 1)
            let prefixWidth = ("We sat on the river " as NSString).size(withAttributes: [.font: font]).width
            let point = NSPoint(x: PopupMetrics.textInset + prefixWidth + 12, y: compactWindow.frame.height - 94)
            Self.postClick(at: point, count: 2, in: compactWindow)
            try? await Task.sleep(for: .milliseconds(200))
            let selected = await SelectionCapture.localSelection(in: compactWindow)
            NSLog("PROBE compact-\(appearance)-highlight-selection \(selected == "bank" ? "PASS" : "FAIL") selected=\(selected ?? "-")")
            compactWindow.makeFirstResponder(nil)
        } else {
            NSLog("PROBE compact-\(appearance)-highlight-selection SKIP panel not key")
        }

        let compactHeight = compactWindow.frame.height
        let requestID = compact.model.activeRequestId
        await probeCompactReveal(appearance: appearance, popup: compact, window: compactWindow) {
            delegate.snapshotHotKeyPress { "  " }
        }
        let expanded = compact.isVisible && !compact.isCompact && delegate.snapshotPopupWindow === compactWindow
            && delegate.snapshotModel === compact.model && compact.model.state.entryId == entryID
            && compact.model.activeRequestId == requestID && compactWindow.frame.height > compactHeight
        NSLog("PROBE compact-\(appearance)-hotkey-expand \(expanded ? "PASS" : "FAIL") compact=\(compactHeight) expanded=\(compactWindow.frame.height)")
        delegate.snapshotHotKeyPress { nil }
        let stayedOpen = compact.isVisible && !compact.isCompact && delegate.snapshotVisibleTranslationCount == 1
            && delegate.snapshotPopupWindow === compactWindow && compact.model.activeRequestId == requestID
        NSLog("PROBE compact-\(appearance)-expanded-kept \(stayedOpen ? "PASS" : "FAIL")")

        guard let blurred = await reopen(after: compact), let blurWindow = delegate.snapshotPopupWindow else {
            NSLog("PROBE compact-\(appearance)-blur-click FAIL compact did not reopen")
            return
        }
        try? await Task.sleep(for: .milliseconds(300))
        let footerHeight = PopupMetrics.rowHeight * CGFloat(rows.count) + PopupMetrics.rowInset
            + PopupMetrics.separatorInset + 1
        // Aim at the blurred field outside the label, using native window coordinates.
        let blurPoint = NSPoint(
            x: blurWindow.frame.width - PopupMetrics.textInset - 8,
            y: footerHeight + PopupMetrics.rowInset + PopupMetrics.compactRemainderHeight / 2
        )
        Self.click(at: blurPoint, count: 1, in: blurWindow)
        await waitUntil(timeout: 2) { !blurred.isCompact }
        let clicked = !blurred.isCompact && blurred.isVisible && delegate.snapshotPopupWindow === blurWindow
            && delegate.snapshotModel.state.entryId == entryID
        NSLog("PROBE compact-\(appearance)-blur-click \(clicked ? "PASS" : "FAIL")")

        guard let historySource = await reopen(after: blurred), let historySourceWindow = delegate.snapshotPopupWindow else {
            NSLog("PROBE compact-\(appearance)-history FAIL compact did not reopen")
            return
        }
        try? await Task.sleep(for: .milliseconds(300))
        Self.click(
            at: NSPoint(x: PopupMetrics.textInset + 10, y: PopupMetrics.rowInset + PopupMetrics.rowHeight / 2),
            count: 1, in: historySourceWindow
        )
        await waitUntil(timeout: 3) { delegate.snapshotWindow(id: "history")?.isVisible == true }
        let historyOpened = delegate.snapshotWindow(id: "history")?.isVisible == true
            && historySource.lastActivatedRow == .history && historySource.isVisible && historySource.isCompact
            && historySource.model.state.entryId == entryID
        NSLog("PROBE compact-\(appearance)-history \(historyOpened ? "PASS" : "FAIL")")
        delegate.snapshotWindow(id: "history")?.close()

        delegate.snapshotHotKeyPress { "look up" }
        let selected = delegate.snapshotPopup
        await waitUntil(timeout: 25) { !selected.model.state.loading }
        let selectedEntryID = selected.model.state.entryId
        let precedence = historySource.isVisible && historySource.isCompact && selected.isVisible && !selected.isCompact
            && selected !== historySource && selected.model.state.originalText == "look up"
            && selectedEntryID != nil && selectedEntryID != entryID && delegate.snapshotVisibleTranslationCount == 2
        NSLog("PROBE compact-\(appearance)-selection-precedence \(precedence ? "PASS" : "FAIL") independent full and compact windows")

        selected.dismiss()
        historySource.dismiss()
        await probeCompactReopenCancellation(appearance: appearance, expectedEntryID: selectedEntryID)
    }

    private func probeCompactReveal(
        appearance: String,
        popup: PopupPanelController,
        window: NSWindow,
        expand: () -> Void
    ) async {
        let start = window.frame
        let crop = CGRect(
            x: start.minX, y: start.maxY - PopupLayout.maxHeight,
            width: start.width, height: PopupLayout.maxHeight
        )
        let framesDirectory = environment["TRANSLATOR_DEBUG_COMPACT_REVEAL_FRAMES"] == "1"
            ? output.appendingPathComponent("reveal-\(appearance)") : nil
        if let framesDirectory {
            try? FileManager.default.createDirectory(at: framesDirectory, withIntermediateDirectories: true)
        }
        let resizeSamples = WindowResizeSamples(window)
        let notifications = NotificationCenter.default
        notifications.addObserver(resizeSamples, selector: #selector(WindowResizeSamples.record(_:)),
                                  name: NSWindow.didResizeNotification, object: window)
        defer { notifications.removeObserver(resizeSamples) }
        var captured: [(Int, CGImage)] = []
        func captureFrame(_ index: Int) {
            guard framesDirectory != nil, let image = backdrop.composite(panel: window, framing: crop) else { return }
            captured.append((index, image))
        }

        captureFrame(0)
        expand()
        if framesDirectory != nil {
            for index in stride(from: 2, through: 34, by: 2) {
                try? await Task.sleep(for: .milliseconds(34))
                captureFrame(index)
            }
        }
        await waitUntil(timeout: 2) { !popup.snapshotRevealing }
        captureFrame(36)
        var usableCaptures = 0
        if let framesDirectory {
            for (index, image) in captured {
                let url = framesDirectory.appendingPathComponent(String(format: "frame-%03d.png", index))
                let bitmap = NSBitmapImageRep(cgImage: image)
                // The compositor can return a blank image while the window changes size.
                guard !PopupBackdrop.isBlank(bitmap),
                      let data = bitmap.representation(using: .png, properties: [:]) else { continue }
                do {
                    try data.write(to: url)
                    usableCaptures += 1
                } catch {
                    NSLog("[snapshot] write failed: \(error)")
                }
            }
        }

        let end = window.frame
        let frames = resizeSamples.frames + [end]
        let intermediate = Set(frames.filter { $0.height > start.height + 2 && $0.height < end.height - 2 }.map {
            $0.height.rounded()
        })
        let ordered = zip(frames, frames.dropFirst()).allSatisfy { $0.height <= $1.height + 0.5 }
        let anchored = frames.allSatisfy { abs($0.maxY - start.maxY) < 1.5 }
        let movesGradually = Motion.reduceMotion || intermediate.count >= 4
        let passed = !popup.snapshotRevealing && end.height > start.height && movesGradually && ordered && anchored
        NSLog("PROBE compact-\(appearance)-reveal \(passed ? "PASS" : "FAIL") intermediate=\(intermediate.count) anchored=\(anchored) ordered=\(ordered) captured=\(usableCaptures)")
    }

    /// Hold a real scoped History response at the final boundary before opening a window.
    /// This forces cancellation after a successful reply without a timing guess or a live Anki action.
    private func probeCompactReopenCancellation(appearance: String, expectedEntryID: Int?) async {
        guard let delegate else { return }
        let gate = CompactPresentationGate()
        delegate.snapshotAwaitCompactPresentation = { await gate.pause() }
        defer {
            delegate.snapshotAwaitCompactPresentation = nil
            gate.release()
        }
        delegate.snapshotHotKeyPress { nil }
        await waitUntil(timeout: 5) { gate.isWaiting }
        let temporary = delegate.snapshotPendingCompactLookup
        let recoveredNewest = gate.isWaiting && expectedEntryID != nil
            && temporary?.state.entryId == expectedEntryID && delegate.snapshotVisibleTranslationCount == 0
        NSLog("PROBE compact-\(appearance)-opening-order \(recoveredNewest ? "PASS" : "FAIL") newest result after older window closed last")

        delegate.snapshotHotKeyPress { "went" }
        let replacement = delegate.snapshotPopup
        let cancelled = temporary?.isClosed == true && delegate.snapshotPendingCompactLookup == nil
        gate.release()
        await waitUntil(timeout: 25) { !replacement.model.state.loading }
        let kept = recoveredNewest && cancelled && delegate.snapshotPopup === replacement
            && replacement.isVisible && !replacement.isCompact && !replacement.model.isClosed
            && replacement.model.state.originalText == "went" && delegate.snapshotVisibleTranslationCount == 1
        NSLog("PROBE compact-\(appearance)-pending-reopen-cancelled \(kept ? "PASS" : "FAIL") closedTemporary=\(cancelled) visible=\(delegate.snapshotVisibleTranslationCount)")
    }

    /// Exercise the menu's actual deferred Settings action with an already-open window
    /// hidden behind another application. No user window, permission or data is changed.
    private func settingsReopenScene(appearance: String) async {
        guard let delegate else { return }
        delegate.showSettings(pane: .sources)
        try? await Task.sleep(for: .milliseconds(600))
        let settings = delegate.snapshotSettingsWindow
        guard let window = settings.window else { return }
        let originalNumber = window.windowNumber
        NSApp.hide(nil)
        try? await Task.sleep(for: .milliseconds(300))
        let wasHidden = NSApp.isHidden
        delegate.showSettingsFromMenu()
        await waitUntil(timeout: 3) { !NSApp.isHidden && window.isVisible }
        try? await Task.sleep(for: .milliseconds(200))
        // Window-server order is the acceptance for bringing Settings above other apps.
        // An unattended action is not a physical menu click: macOS may deny activation.
        let onScreen = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        let frontWindow = onScreen.first { ($0[kCGWindowLayer as String] as? Int) == 0 }
        let frontNumber = frontWindow?[kCGWindowNumber as String] as? Int
        let passed = wasHidden && !NSApp.isHidden && window.isVisible && frontNumber == originalNumber
            && settings.window?.windowNumber == originalNumber
            && settings.selectedPane == .sources
        NSLog("[snapshot] PROBE settings-menu-reopen \(passed ? "PASS" : "FAIL") front=\(frontNumber == originalNumber) hiddenBefore=\(wasHidden) hiddenAfter=\(NSApp.isHidden) reused=\(settings.window?.windowNumber == originalNumber) pane=\(settings.selectedPane?.rawValue ?? "nil")")
        if NSApp.isActive && window.isKeyWindow {
            NSLog("[snapshot] PROBE settings-menu-focus PASS active=true key=true")
        } else {
            NSLog("[snapshot] PROBE settings-menu-focus SKIP activation request not granted without physical user input; active=\(NSApp.isActive) key=\(window.isKeyWindow)")
        }
        write(window, "window-settings-reopen-\(appearance)")
        window.close()
    }

    /// Beyond the defaults: a word too long for any line, and an entry with dozens of senses.
    private static let popupExtraTexts = ["pneumonoultramicroscopicsilicovolcanoconiosis", "set"]

    private func popupScenes(appearance: String) async {
        guard let delegate else { return }
        // The backdrop goes up before the first panel, so the glass adapts to it from its
        // first frame instead of to whatever happened to be on screen.
        backdrop.cover(topLeft: delegate.snapshotPointer)
        var texts = self.texts
        if environment["TRANSLATOR_DEBUG_SNAPSHOT_TEXTS"]?.isEmpty ?? true {
            texts += Self.popupExtraTexts
        }
        // The first frame, before any answer: what the user sees while waiting. A word
        // this run has not looked up yet, so no cached answer beats the capture.
        let waiting = appearance == "dark" ? "ephemeral" : "quintessential"
        delegate.snapshotPresent(text: waiting)
        try? await Task.sleep(for: .milliseconds(16))
        await capturePopup("popup-loading-\(appearance)", settle: false)
        await waitUntil(timeout: 25) { !delegate.snapshotModel.state.loading }
        for (index, text) in texts.enumerated() {
            let slug = Self.slug(text)
            delegate.snapshotPresent(text: text)
            await waitUntil(timeout: 25) { !delegate.snapshotModel.state.loading }
            // The resize is event-driven: one turn to measure, 0.2 s of animation.
            try? await Task.sleep(for: .milliseconds(450))
            await capturePopup("popup-\(index)-\(slug)-\(appearance)")
            if text == "who" {
                await probeFullPopupAnki(delegate.snapshotPopup, appearance: appearance)
            }
            // A capped entry: the body scrolled, to show it stays clipped between the
            // header and the footer.
            if text == "set", let window = delegate.snapshotPopupWindow,
               let scroll = Self.largestScrollView(in: window.contentView),
               let document = scroll.documentView {
                let visible = scroll.contentView.bounds.height
                let y = document.isFlipped
                    ? document.frame.height * 0.4
                    : max(0, document.frame.height * 0.6 - visible)
                scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
                scroll.reflectScrolledClipView(scroll.contentView)
                try? await Task.sleep(for: .milliseconds(300))
                await capturePopup("popup-\(index)-\(slug)-scrolled-\(appearance)")
            }
        }
        // A banner over a finished card.
        delegate.snapshotPresent(text: "serendipity")
        await waitUntil(timeout: 25) { !delegate.snapshotModel.state.loading }
        delegate.snapshotModel.show(banner: "Added to Anki: English::Vocabulary", level: .success)
        try? await Task.sleep(for: .milliseconds(450))
        await capturePopup("popup-banner-\(appearance)")
        // A footer row under the pointer.
        delegate.snapshotPresent(text: "look up")
        await waitUntil(timeout: 25) { !delegate.snapshotModel.state.loading }
        let popup = delegate.snapshotPopup
        popup.highlightedRow = .copyTranslation
        try? await Task.sleep(for: .milliseconds(450))
        await capturePopup("popup-hover-\(appearance)")
        popup.highlightedRow = nil
        // A lookup that failed: its reason once, as the body, and no banner repeating it.
        delegate.snapshotPresent(text: "qwzxv")
        await waitUntil(timeout: 25) { !delegate.snapshotModel.state.loading }
        delegate.snapshotModel.lastError = ErrorWording.backendStopped
        delegate.snapshotModel.lastErrorLevel = .error
        delegate.snapshotModel.show(banner: ErrorWording.backendStopped, level: .error)
        try? await Task.sleep(for: .milliseconds(450))
        await capturePopup("popup-error-\(appearance)")
        // The announcement path: a bare message, no lookup behind it.
        delegate.snapshotAnnounce("No text selected.", level: .info)
        try? await Task.sleep(for: .milliseconds(400))
        await capturePopup("popup-announce-\(appearance)")
        delegate.snapshotHidePopup()
        backdrop.close()
        try? await Task.sleep(for: .milliseconds(300))
    }

    private func probeFullPopupAnki(_ popup: PopupPanelController, appearance: String) async {
        guard ankiStandIn, let delegate else { return }
        let result = PopupResult(popup.model.state)
        let standardRows = PopupFooter.rows(for: popup.model).map(\.row)
        let full = !popup.isCompact && result.translations.count > 3 && result.examples.count > 2
            && standardRows == [.addToAnki, .copyTranslation, .newExamples]
        NSLog("PROBE full-popup-content-\(appearance) \(full ? "PASS" : "FAIL") translations=\(result.translations.count) examples=\(result.examples.count)")
        await configureAnkiStandIn()
        delegate.snapshotOpenAnkiFromPopup()
        await waitUntil(timeout: 5) { popup.model.upsertPreview != nil }
        let offered = popup.model.upsertPreview?.values.translations ?? []
        let draftMatches = full && Set(result.translations).isSubset(of: Set(offered))
        NSLog("PROBE full-popup-anki-\(appearance) \(draftMatches ? "PASS" : "FAIL") shown=\(result.translations.count) offered=\(offered.count)")
        delegate.snapshotWindow(id: "anki")?.close()
    }

    /// One image per pane, each selected the way the toolbar selects it, plus General with
    /// its Setup checklist showing (a shortcut another app owns, simulated in the model),
    /// the panes' own error rows, the panes before the backend's settings are read, and
    /// probes of the shortcut recorder and of ⌘W / ⌘F through the main menu.
    private func settingsScene(appearance: String) async {
        guard let delegate else { return }
        // Registrations go to the log, never to Carbon: the user's Mac keeps its shortcuts.
        delegate.snapshotHotKeys = { [weak self] combo in self?.hotKeyLog.append(combo) }
        defer { delegate.snapshotHotKeys = nil }
        logMainMenu()
        let settings = delegate.snapshotSettingsWindow
        let windowBefore = settings.window
        delegate.showSettings(pane: .general)
        // The window refreshes ping, settings and Anki when it becomes key.
        try? await Task.sleep(for: .seconds(3))
        guard let window = settings.window, window.isVisible else {
            NSLog("[snapshot] settings window not visible")
            return
        }
        NSLog("[snapshot] settings window reused=\(windowBefore === window) key=\(window.isKeyWindow) active=\(NSApp.isActive)")
        for pane in SettingsPaneID.allCases {
            settings.select(pane)
            // The pane switch animates the frame over 0.25 s; Anki asks AnkiConnect.
            try? await Task.sleep(for: .milliseconds(pane == .anki ? 1500 : 700))
            logControls(in: window, name: "settings-\(pane.rawValue)-\(appearance)")
            write(window, "settings-\(pane.rawValue)-\(appearance)")
            if pane == .anki { probeAnkiPopUps(in: window, appearance: appearance) }
            if pane == .sources, appearance == appearances.first?.0 {
                await probeAutoSave(in: window)
            }
            if pane == .anki, appearance == appearances.first?.0 {
                await probeAnkiFollowsConnection()
            }
            // "What runs here?" opened: the pane grows, and the window with it.
            if pane == .advanced {
                let closedHeight = window.frame.height
                let top = window.frame.maxY
                NotificationCenter.default.post(name: AdvancedSettingsPane.snapshotDisclosure, object: true)
                try? await Task.sleep(for: .milliseconds(900))
                NSLog("[snapshot] advanced disclosure: window height \(closedHeight) -> \(window.frame.height), top kept=\(window.frame.maxY == top)")
                write(window, "settings-advanced-open-\(appearance)")
                NotificationCenter.default.post(name: AdvancedSettingsPane.snapshotDisclosure, object: false)
                try? await Task.sleep(for: .milliseconds(700))
            }
        }
        // The checklist appears only while setup is unfinished, which the isolated
        // backend never is; a taken shortcut is the one gap the model can stand in for.
        let registered = delegate.model.shortcutRegistered
        delegate.model.shortcutRegistered = false
        settings.select(.general)
        try? await Task.sleep(for: .milliseconds(900))
        logControls(in: window, name: "settings-general-setup-\(appearance)")
        write(window, "settings-general-setup-\(appearance)")
        delegate.model.shortcutRegistered = registered
        try? await Task.sleep(for: .milliseconds(500))

        await captureProblems(in: settings, window: window, appearance: appearance)
        // The focus probes need the app active with the window key; a sibling run may hold
        // the focus, so one that could not run (SKIP) is tried again in the next appearance.
        if unsettled.contains("recorder"), await probeRecorder(in: window) { unsettled.remove("recorder") }
        if appearance == appearances.first?.0 {
            await probeErrorsStayInSettings()
            probeShortcutRules()
            await probeMenuStatusLine()
        }
        await captureUnloaded(appearance: appearance)
        await captureAbout(appearance: appearance)

        // Closed the way a user closes it from the keyboard, through the main menu. History
        // and Add to Anki first, while the app is still active with Settings open: an
        // accessory app with no window left is deactivated, and cannot take focus back.
        if unsettled.contains("history"), await probeHistoryKeys() { unsettled.remove("history") }
        if unsettled.contains("anki"), await probeAnkiCommandW() { unsettled.remove("anki") }
        await probeCommandW("settings", window: window)
        logMainMenu("end")
        window.close()
        try? await Task.sleep(for: .milliseconds(300))
    }

    /// Every combination the app asked to register while the settings scene ran; nil is
    /// "none" (a suspension, or a cleared shortcut).
    private var hotKeyLog: [KeyCombo?] = []
    /// Focus probes that have not reached a verdict yet.
    private var unsettled: Set<String> = ["recorder", "history", "anki"]

    private func logMainMenu(_ when: String = "start") {
        NSLog("[snapshot] main menu (\(when)): \(Self.menuSummary())")
        let close = ShortcutAvailability.menuItems(in: NSApp.mainMenu)
            .contains { $0.key == "w" && $0.modifiers == KeyCombo.commandMask }
        NSLog("PROBE main-menu-has-close-\(when) \(close ? "PASS" : "FAIL") File > Close ⌘W \(close ? "present" : "missing")")
    }

    private static func menuSummary() -> String {
        (NSApp.mainMenu?.items ?? []).map { item in
            let keys = (item.submenu?.items ?? [])
                .filter { !$0.keyEquivalent.isEmpty }
                .map { "\($0.title)=\($0.keyEquivalent)" }
            return "\(item.title)[\(keys.joined(separator: ","))]"
        }.joined(separator: " ")
    }

    /// A key-down with ⌘, posted to the app's queue: it goes where a real one goes, through
    /// the key window and then the main menu's key equivalents.
    private static func post(command character: String, keyCode: UInt16, to window: NSWindow) {
        guard let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: character, charactersIgnoringModifiers: character,
            isARepeat: false, keyCode: keyCode
        ) else { return }
        NSApp.postEvent(event, atStart: false)
    }

    /// Brings `window` forward and reports whether it became key; the menu path needs a
    /// key window, and a sibling run may hold the focus.
    private func makeKey(_ window: NSWindow) async -> Bool {
        // Key equivalents reach the main menu only while the app is active; a window can
        // be key in an inactive app and then ⌘W goes nowhere, as it would for a user.
        for _ in 0..<6 {
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            try? await Task.sleep(for: .milliseconds(500))
            if window.isKeyWindow, NSApp.isActive { return true }
        }
        NSLog("[snapshot] could not make \(window.title) key: active=\(NSApp.isActive) key=\(NSApp.keyWindow?.title ?? "nil") same=\(NSApp.keyWindow === window) canBecomeKey=\(window.canBecomeKey) visible=\(window.isVisible) keyClass=\(NSApp.keyWindow.map { String(describing: Swift.type(of: $0)) } ?? "nil") windows=\(NSApp.windows.filter(\.isVisible).map { "\($0.title)#\($0.windowNumber)" })")
        return false
    }

    /// Whether it reached a verdict (PASS or FAIL) rather than SKIP.
    @discardableResult
    private func probeCommandW(_ name: String, window: NSWindow) async -> Bool {
        guard window.isVisible else {
            NSLog("PROBE \(name)-close-command-w FAIL window not visible before ⌘W")
            return true
        }
        guard await makeKey(window) else {
            NSLog("PROBE \(name)-close-command-w SKIP window never became key (another app holds focus)")
            return false
        }
        Self.post(command: "w", keyCode: 13, to: window)
        await waitUntil(timeout: 2) { !window.isVisible }
        let state = "active=\(NSApp.isActive) key=\(window.isKeyWindow) responder=\(window.firstResponder.map { String(describing: Swift.type(of: $0)) } ?? "nil")"
        if window.isVisible {
            let target = NSApp.target(forAction: #selector(NSWindow.performClose(_:))).map { String(describing: Swift.type(of: $0)) } ?? "nil"
            let closeItem = NSApp.mainMenu?.items.compactMap(\.submenu).flatMap(\.items).first { $0.keyEquivalent == "w" }
            NSLog("[snapshot] \(name) ⌘W diagnostics: target=\(target) closeItem=\(closeItem?.title ?? "nil") enabled=\(closeItem?.isEnabled ?? false) keyWindow=\(NSApp.keyWindow?.title ?? "nil") sheet=\(window.attachedSheet != nil) modal=\(NSApp.modalWindow?.title ?? "nil") menu=\(Self.menuSummary())")
        }
        if window.isVisible, !NSApp.isActive {
            NSLog("PROBE \(name)-close-command-w SKIP the app lost activation before the key arrived (\(state))")
            return false
        }
        NSLog("PROBE \(name)-close-command-w \(window.isVisible ? "FAIL still visible" : "PASS closed through File > Close") \(state)")
        return true
    }

    /// ⌘F in History reaches the toolbar's search field, and ⌘W closes the window.
    private func probeHistoryKeys() async -> Bool {
        guard let delegate else { return true }
        delegate.showHistory()
        try? await Task.sleep(for: .seconds(1))
        guard let window = delegate.snapshotWindow(id: "history") else {
            NSLog("PROBE history-command-f FAIL no history window")
            return true
        }
        let keyed = await makeKey(window)
        if keyed {
            window.makeFirstResponder(nil)
            Self.post(command: "f", keyCode: 3, to: window)
            try? await Task.sleep(for: .milliseconds(600))
            let field = Self.searchField(in: window)
            let editing = field.map { field in
                (window.firstResponder as? NSText)?.delegate as? NSSearchField === field
                    || window.firstResponder === field
            } ?? false
            NSLog("PROBE history-command-f \(editing ? "PASS" : "FAIL") search field focused=\(editing) responder=\(window.firstResponder.map { String(describing: Swift.type(of: $0)) } ?? "nil")")
            window.makeFirstResponder(nil)
        } else {
            NSLog("PROBE history-command-f SKIP window never became key")
        }
        let closed = await probeCommandW("history", window: window)
        window.close()
        return keyed && closed
    }

    private func probeAnkiCommandW() async -> Bool {
        guard let delegate else { return true }
        delegate.snapshotPresent(text: ankiText)
        await waitUntil(timeout: 25) { !delegate.snapshotModel.state.loading }
        delegate.snapshotOpenAnkiFromPopup()
        try? await Task.sleep(for: .milliseconds(1500))
        logMainMenu("anki-open")
        guard let window = delegate.snapshotWindow(id: "anki") else {
            NSLog("PROBE anki-close-command-w FAIL no Add to Anki window")
            return true
        }
        let settled = await probeCommandW("anki", window: window)
        window.close()
        await waitUntil(timeout: 10) { !delegate.snapshotModel.isPreparingUpsert }
        return settled
    }

    /// The recorder refuses ⌘C (Edit > Copy) with an alert naming it, and a new
    /// combination is registered once, without the old one coming back in between.
    private func probeRecorder(in window: NSWindow) async -> Bool {
        guard let delegate else { return true }
        settingsSelect(.general)
        try? await Task.sleep(for: .milliseconds(700))
        guard let field = ShortcutRecorderField.current, field.window === window else {
            NSLog("PROBE recorder-refuses-menu-shortcut FAIL no recorder in the window")
            return true
        }
        let storedRaw = AppDefaults.store.string(forKey: "hotKey")
        let before = delegate.model.hotKey
        defer {
            delegate.model.updateHotKey(before)
            if let storedRaw {
                AppDefaults.store.set(storedRaw, forKey: "hotKey")
            } else {
                AppDefaults.store.removeObject(forKey: "hotKey")
            }
        }

        // Keys reach the recorder only in the key window, as for a user.
        guard await makeKey(window) else {
            NSLog("PROBE recorder-explicit-focus SKIP window never became key")
            return false
        }
        // An explicit request (the Setup button, VoiceOver's press) starts listening even
        // though the last event was no click in the field.
        window.makeFirstResponder(nil)
        field.beginRecording()
        let responder = window.firstResponder.map { String(describing: Swift.type(of: $0)) } ?? "nil"
        NSLog("PROBE recorder-explicit-focus \(field.isRecording ? "PASS" : "FAIL") listening=\(field.isRecording) responder=\(responder) currentEvent=\(NSApp.currentEvent.map { String(describing: $0.type) } ?? "nil")")
        guard field.isRecording else { return true }

        Self.post(command: "c", keyCode: 8, to: window)
        await waitUntil(timeout: 2) { window.attachedSheet != nil }
        let refusal = ShortcutRecorderField.lastRefusal
        let refused = delegate.model.hotKey == before && refusal?.conflict == .menuItem("Copy") && window.attachedSheet != nil
        NSLog("PROBE recorder-refuses-menu-shortcut \(refused ? "PASS" : "FAIL") hotKey=\(delegate.model.hotKey?.displayString ?? "none") refusal=\(refusal.map { "\($0.combo.displayString) \($0.conflict)" } ?? "none") sheet=\(window.attachedSheet != nil)")
        try? await Task.sleep(for: .milliseconds(300))
        let appearanceName = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? "dark" : "light"
        write(window, "settings-general-refused-\(appearanceName)")
        if let sheet = window.attachedSheet { write(sheet, "settings-general-refused-alert-\(appearanceName)") }
        if let sheet = window.attachedSheet { window.endSheet(sheet) }
        try? await Task.sleep(for: .milliseconds(400))

        // ⌘W while listening is refused too, rather than recorded as the global shortcut.
        field.beginRecording()
        Self.post(command: "w", keyCode: 13, to: window)
        await waitUntil(timeout: 2) { window.attachedSheet != nil }
        let closeRefused = delegate.model.hotKey == before && window.attachedSheet != nil && window.isVisible
        NSLog("PROBE recorder-refuses-command-w \(closeRefused ? "PASS" : "FAIL") refusal=\(ShortcutRecorderField.lastRefusal.map { "\($0.combo.displayString) \($0.conflict)" } ?? "none")")
        if let sheet = window.attachedSheet { window.endSheet(sheet) }
        try? await Task.sleep(for: .milliseconds(400))

        // ⌃⌥K: suspended once, then the new combination, and never the old one again.
        hotKeyLog = []
        field.beginRecording()
        guard let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.control, .option],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: "k", charactersIgnoringModifiers: "k", isARepeat: false, keyCode: 40
        ) else { return true }
        NSApp.postEvent(event, atStart: false)
        try? await Task.sleep(for: .milliseconds(600))
        let wanted = KeyCombo(keyCode: 40, modifiers: KeyCombo.controlMask | KeyCombo.optionMask)
        let log = hotKeyLog.map { $0?.displayString ?? "none" }
        let once = hotKeyLog == [nil, wanted] && delegate.model.hotKey == wanted
        NSLog("PROBE recorder-registers-once \(once ? "PASS" : "FAIL") registrations=\(log) hotKey=\(delegate.model.hotKey?.displayString ?? "none")")
        return true
    }

    private func settingsSelect(_ pane: SettingsPaneID) {
        delegate?.snapshotSettingsWindow.select(pane)
    }

    /// The panes' own error rows, which is where a failure in Settings is said now that
    /// no popup banner is on screen to say it. The failures are stood in for in the model;
    /// `probeErrorsStayInSettings` raises real ones.
    private func captureProblems(in settings: SettingsWindowController, window: NSWindow, appearance: String) async {
        guard let delegate else { return }
        let saved = delegate.model.settingsProblems
        delegate.model.settingsProblems = [
            .loginItem: "Couldn’t turn on opening at login: The operation couldn’t be completed.",
            .save: "Changes weren’t saved: Backend is not connected. They are sent again when the backend is back.",
            .databases: "Couldn’t start the download: Backend is not connected.",
        ]
        for pane in [SettingsPaneID.general, .sources, .advanced] {
            settings.select(pane)
            try? await Task.sleep(for: .milliseconds(800))
            write(window, "settings-\(pane.rawValue)-problem-\(appearance)")
        }
        delegate.model.settingsProblems = saved
        try? await Task.sleep(for: .milliseconds(300))
    }

    /// Real failures from Settings' own requests, raised on a model whose backend is not
    /// there: each lands in its pane's row, and none in the popup's banner.
    private func probeErrorsStayInSettings() async {
        let offline = AppModel(client: IPCClient(socketPath: "/nonexistent/translator.sock"))
        await offline.downloadDatabases()
        await offline.saveSettings()
        await offline.createModel()
        let areas: [AppModel.SettingsProblem] = [.databases, .save, .anki]
        let landed = areas.allSatisfy { offline.settingsProblems[$0] != nil }
        let passed = landed && offline.banner == nil
        let detail = areas.map { "\($0)=\(offline.settingsProblems[$0] ?? "nil")" }.joined(separator: "; ")
        NSLog("PROBE settings-errors-stay-in-settings \(passed ? "PASS" : "FAIL") banner=\(offline.banner?.text ?? "nil") \(detail)")
    }

    /// Sources and Anki before the backend's settings are read: disabled, and saying why.
    private func captureUnloaded(appearance: String) async {
        let offline = AppModel(client: IPCClient(socketPath: "/nonexistent/translator.sock"))
        // Connected, but the read of the settings failed: said, with Try Again, instead of
        // "Reading the settings…" for as long as the window stays key. The failure is a
        // real one (no backend behind this client); the connection is stood in for.
        let unread = AppModel(client: IPCClient(socketPath: "/nonexistent/translator.sock"))
        await unread.refreshSettings()
        unread.connection = .connected
        if appearance == appearances.first?.0 {
            let said = unread.settingsProblems[.load]
            NSLog("PROBE settings-load-failure-said \(said != nil && !unread.settingsLoaded ? "PASS" : "FAIL") problem=\(said ?? "nil")")
        }
        for (name, view) in [
            ("sources", AnyView(SourcesSettingsPane(model: offline))),
            ("anki", AnyView(AnkiSettingsPane(model: offline))),
            ("sources-unread", AnyView(SourcesSettingsPane(model: unread))),
        ] {
            let controller = NSHostingController(rootView: view.fixedSize())
            let window = NSWindow(contentViewController: controller)
            window.styleMask = [.titled, .closable]
            window.title = name.hasPrefix("sources") ? "Sources" : "Anki"
            window.isReleasedWhenClosed = false
            window.setContentSize(controller.view.fittingSize)
            window.center()
            window.orderFrontRegardless()
            try? await Task.sleep(for: .milliseconds(700))
            write(window, "settings-\(name)-unloaded-\(appearance)")
            if name == "sources", appearance == appearances.first?.0 {
                let boxes = Self.checkboxes(in: window)
                let disabled = !boxes.isEmpty && boxes.allSatisfy { !$0.isEnabled }
                // A click on one must not change anything either.
                let before = offline.settings.sources
                if let first = boxes.first {
                    Self.click(at: NSPoint(x: first.convert(first.bounds, to: nil).midX, y: first.convert(first.bounds, to: nil).midY), in: window)
                    try? await Task.sleep(for: .milliseconds(500))
                }
                let unchanged = offline.settings.sources == before
                NSLog("PROBE settings-disabled-before-load \(disabled && unchanged ? "PASS" : "FAIL") loaded=\(offline.settingsLoaded) checkboxes=\(boxes.count) allDisabled=\(disabled) unchangedByClick=\(unchanged)")
            }
            window.close()
        }
    }

    /// The Anki pane reads decks again when Anki comes back, without Check Again. Stood in
    /// for by marking Anki gone in the model; the pane's own check then asks AnkiConnect.
    private func probeAnkiFollowsConnection() async {
        guard let delegate else { return }
        let model = delegate.model
        guard model.ankiStatus.available else {
            NSLog("PROBE anki-decks-follow-connection SKIP Anki is not reachable in this run")
            return
        }
        model.ankiDecks = []
        model.ankiNoteTypes = []
        model.ankiStatus.available = false
        try? await Task.sleep(for: .milliseconds(1500))
        await waitUntil(timeout: 5) { !model.ankiDecks.isEmpty && model.ankiStatus.available }
        let passed = model.ankiStatus.available && !model.ankiDecks.isEmpty
        NSLog("PROBE anki-decks-follow-connection \(passed ? "PASS" : "FAIL") available=\(model.ankiStatus.available) decks=\(model.ankiDecks.count) noteTypes=\(model.ankiNoteTypes.count)")
        await probeNoteTypeChoice()
    }

    /// A note type picked from the pop-up is saved and survives the backend's next status
    /// check, which used to put the app's own note type back; and a field the note type
    /// does not have stays visible in its pop-up, marked.
    private func probeNoteTypeChoice() async {
        guard let delegate, let window = delegate.snapshotSettingsWindow.window else { return }
        let model = delegate.model
        guard model.ankiNoteTypesSupported, let other = model.ankiNoteTypes.first(where: { $0 != model.settings.anki.model }) else {
            NSLog("PROBE anki-note-type-choice-kept SKIP supported=\(model.ankiNoteTypesSupported) noteTypes=\(model.ankiNoteTypes)")
            return
        }
        let original = model.settings.anki.model
        await model.selectNoteType(other)
        // What the backend does next: a status check, then the settings read back.
        await model.refreshAnkiStatus()
        try? await Task.sleep(for: .milliseconds(800))
        await model.refreshSettings()
        let config = output.appendingPathComponent(".backend/cfg/desktop_config.json")
        let stored = (try? Data(contentsOf: config))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            .flatMap { $0["anki"] as? [String: Any] }?["model"] as? String
        let kept = model.settings.anki.model == other && stored == other
        NSLog("PROBE anki-note-type-choice-kept \(kept ? "PASS" : "FAIL") chose=\(other) model=\(model.settings.anki.model) file=\(stored ?? "nil")")
        write(window, "settings-anki-other-note-type-light")

        let word = model.settings.anki.fields.word
        model.settings.anki.fields.word = "Woord"
        try? await Task.sleep(for: .milliseconds(700))
        write(window, "settings-anki-field-missing-light")
        model.settings.anki.fields.word = word
        await model.selectNoteType(original)
        await model.refreshSettings()
        NSLog("[snapshot] note type restored to \(model.settings.anki.model), word field \(model.settings.anki.fields.word)")
    }

    /// A click on a source's checkbox reaches the backend's config file with no Save
    /// button, and a second click puts it back. The config lives where `snapshot.sh`
    /// points the isolated backend.
    private func probeAutoSave(in window: NSWindow) async {
        guard let delegate else { return }
        let config = output.appendingPathComponent(".backend/cfg/desktop_config.json")
        func stored() -> Bool? {
            guard let data = try? Data(contentsOf: config),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let sources = json["sources"] as? [String: Any]
            else { return nil }
            return sources["cambridge"] as? Bool
        }
        // The fourth checkbox from the top is Cambridge.
        let boxes = Self.checkboxes(in: window)
        guard boxes.count == 6 else {
            NSLog("PROBE settings-autosave FAIL found \(boxes.count) checkboxes, expected 6")
            return
        }
        // SwiftUI's checkbox is drawn by an NSButton that has no action of its own, so the
        // probe clicks the way the mouse does.
        let box = boxes[3].convert(boxes[3].bounds, to: nil)
        let before = delegate.model.settings.sources.cambridge
        var results: [String] = []
        var passed = true
        // Off, then on again; with the window key the second click goes on the title.
        // A window that is not key takes a first click on text only to come forward (the
        // checkbox itself accepts it), and the harness cannot activate the app while
        // another one is in front, so then both clicks go on the box.
        for (step, expected) in [(0, !before), (1, before)] {
            let onTitle = step == 1 && window.isKeyWindow
            let point = onTitle ? NSPoint(x: box.maxX + 24, y: box.midY) : NSPoint(x: box.midX, y: box.midY)
            Self.click(at: point, in: window)
            try? await Task.sleep(for: .milliseconds(1500))
            let model = delegate.model.settings.sources.cambridge
            let file = stored()
            passed = passed && model == expected && file == expected
            results.append("\(onTitle ? "title" : "box") click: model=\(model) file=\(file.map(String.init) ?? "nil") expected=\(expected)")
        }
        NSLog("PROBE settings-autosave \(passed ? "PASS" : "FAIL") \(results.joined(separator: "; "))")
        if delegate.model.settings.sources.cambridge != before {
            // Never leave the run's backend with a source switched off.
            delegate.model.settings.sources.cambridge = before
            try? await Task.sleep(for: .milliseconds(1000))
        }
    }

    /// A left click at a point in window coordinates. The mouse-up is queued first: a
    /// button tracks the mouse in a loop of its own and would wait for it forever.
    private static func click(at point: NSPoint, in window: NSWindow) {
        func event(_ type: NSEvent.EventType) -> NSEvent? {
            NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0
            )
        }
        guard let down = event(.leftMouseDown), let up = event(.leftMouseUp) else { return }
        NSApp.postEvent(up, atStart: false)
        window.sendEvent(down)
    }

    /// The window's checkboxes, top to bottom.
    private static func checkboxes(in window: NSWindow) -> [NSButton] {
        var stack = [window.contentView].compactMap { $0 }
        var found: [(CGFloat, NSButton)] = []
        while let view = stack.popLast() {
            if let button = view as? NSButton, button.frame.width < 30,
               !(button.cell is NSSearchFieldCell), button.accessibilityRole() != .button {
                found.append((button.convert(button.bounds, to: nil).maxY, button))
            }
            stack.append(contentsOf: view.subviews)
        }
        return found.sorted { $0.0 > $1.0 }.map(\.1)
    }

    /// Where every checkbox and button of a window sits, in points from the content's
    /// left edge, so alignment can be checked against the image.
    private func logControls(in window: NSWindow, name: String) {
        var stack = [window.contentView].compactMap { $0 }
        var lines: [String] = []
        while let view = stack.popLast() {
            if view.accessibilityRole() == .checkBox || view is NSButton {
                let frame = view.convert(view.bounds, to: nil)
                let top = window.contentLayoutRect.maxY - frame.maxY
                let role = view.accessibilityRole()?.rawValue ?? "?"
                let label = view.accessibilityLabel() ?? (view as? NSButton)?.title ?? ""
                lines.append(String(format: "%@ x=%.1f y=%.1f w=%.1f '%@'", role, frame.minX, top, frame.width, label))
            }
            stack.append(contentsOf: view.subviews)
        }
        NSLog("[snapshot] controls \(name): \(lines.sorted().joined(separator: " | "))")
    }

    /// The Anki pane's pop-ups: every one shows an item (an unset deck says so instead of
    /// drawing an empty bezel), and the field pop-ups of the Fields column share one
    /// leading edge. The fields are text fields while Anki is closed, so that half only
    /// applies when Anki listed them.
    private func probeAnkiPopUps(in window: NSWindow, appearance: String) {
        var stack = [window.contentView].compactMap { $0 }
        var popUps: [(x: CGFloat, y: CGFloat, title: String)] = []
        while let view = stack.popLast() {
            if let popUp = view as? NSPopUpButton {
                let frame = popUp.convert(popUp.bounds, to: nil)
                popUps.append((frame.minX, window.contentLayoutRect.maxY - frame.maxY, popUp.titleOfSelectedItem ?? ""))
            }
            stack.append(contentsOf: view.subviews)
        }
        popUps.sort { $0.y < $1.y }
        guard !popUps.isEmpty else {
            NSLog("PROBE anki-popups SKIP no pop-up buttons in the pane (\(appearance))")
            return
        }
        let untitled = popUps.filter { $0.title.isEmpty }
        // Deck and Note Type come first; anything below them is the Fields column.
        let fields = popUps.dropFirst(2)
        let edges = Set(fields.map { ($0.x * 2).rounded() / 2 })
        let aligned = edges.count <= 1
        let detail = popUps.map { String(format: "'%@'@x=%.1f", $0.title, $0.x) }.joined(separator: " ")
        NSLog("PROBE anki-popups \(untitled.isEmpty && aligned ? "PASS" : "FAIL") (\(appearance)) untitled=\(untitled.count) fieldEdges=\(edges.sorted()) \(detail)")
    }

    /// The recorder's refusals, asked of the same function the recorder asks: what a menu,
    /// the popup or typing already owns is refused; an ordinary global shortcut is not.
    private func probeShortcutRules() {
        let command = KeyCombo.commandMask, shift = KeyCombo.shiftMask, option = KeyCombo.optionMask
        let cases: [(String, KeyCombo, Bool)] = [
            ("⌘C", KeyCombo(keyCode: 8, modifiers: command), true),
            ("⌘Q", KeyCombo(keyCode: 12, modifiers: command), true),
            ("⇧⌘C", KeyCombo(keyCode: 8, modifiers: command | shift), true),
            ("⌥T", KeyCombo(keyCode: 17, modifiers: option), true),
            ("⌥⇧T", KeyCombo(keyCode: 17, modifiers: option | shift), true),
            ("⌥⌘T", KeyCombo(keyCode: 17, modifiers: option | command), false),
        ]
        var wrong: [String] = []
        let seen = cases.map { name, combo, refused -> String in
            let conflict = ShortcutAvailability.conflict(for: combo)
            if (conflict != nil) != refused { wrong.append(name) }
            return "\(name)=\(conflict.map { "\($0)" } ?? "free")"
        }
        NSLog("PROBE shortcut-rules \(wrong.isEmpty ? "PASS" : "FAIL") \(seen.joined(separator: " "))\(wrong.isEmpty ? "" : " wrong=\(wrong)")")
    }

    /// The menu's first line: nothing while connected, a few words otherwise — never the
    /// socket path or a retry count.
    private func probeMenuStatusLine() async {
        guard let model = delegate?.model else { return }
        let lines = [
            BackendConnectionSummary.text(connected: false, connecting: true, failedBefore: false),
            BackendConnectionSummary.text(connected: false, connecting: true, failedBefore: true),
            BackendConnectionSummary.text(connected: false, connecting: false, failedBefore: true),
        ].compactMap { $0 }
        let leaks = lines.filter { $0.contains("/") || $0.rangeOfCharacter(from: .decimalDigits) != nil }
        let connectedLine = model.isConnected ? model.connectionSummary : nil
        let passed = leaks.isEmpty && lines.count == 3 && connectedLine == nil
        NSLog("PROBE menu-status-line \(passed ? "PASS" : "FAIL") connected=\(model.isConnected) connectedLine=\(connectedLine ?? "none") lines=\(lines)")
    }

    /// The standard About panel, with the icon the bundle names. The snapshot binary runs
    /// outside a bundle, so the icon is handed over from the source tree.
    private func captureAbout(appearance: String) async {
        guard let delegate else { return }
        let before = Set(NSApp.windows.map(\.windowNumber))
        let icon = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/AppIcon.icns")
        var options: [NSApplication.AboutPanelOptionKey: Any] = [:]
        if let image = NSImage(contentsOf: icon) { options[.applicationIcon] = image }
        delegate.showAbout(options: options)
        try? await Task.sleep(for: .milliseconds(700))
        guard let panel = NSApp.windows.first(where: { $0.isVisible && !before.contains($0.windowNumber) })
            ?? NSApp.windows.first(where: { $0.isVisible && $0 is NSPanel && $0 !== delegate.snapshotPopupWindow })
        else {
            NSLog("[snapshot] about panel not visible")
            return
        }
        write(panel, "about-\(appearance)")
        panel.close()
        try? await Task.sleep(for: .milliseconds(200))
    }

    /// The list as the popup scenes left it (or its empty state on a fresh backend), then
    /// the no-match state, reached by typing into the toolbar's own search field.
    private func historyScene(appearance: String) async {
        guard let delegate else { return }
        delegate.showHistory()
        try? await Task.sleep(for: .seconds(2))
        guard let window = delegate.snapshotWindow(id: "history") else { return }
        let reopened = firstOpened["history"] != nil
        probeReuse("history", window)
        // The frame is autosaved; a size left by an earlier run must not change the image.
        window.setContentSize(HistoryView.defaultSize)
        if reopened, !delegate.model.history.isEmpty {
            // The popup scenes of this appearance added a row at the top while the window
            // was closed: the newest row must still open fully below the toolbar.
            try? await Task.sleep(for: .milliseconds(300))
            Self.probeFirstRow("history-first-row-on-reopen", in: window)
        }
        // Activation is left to the system: forcing it would take the keyboard from
        // whoever is typing on this Mac while the run is on screen. So a window may be
        // captured in its inactive look.
        try? await Task.sleep(for: .milliseconds(300))
        if delegate.model.history.isEmpty {
            write(window, "history-empty-\(appearance)")
        } else {
            write(window, "history-\(appearance)")
            if let table = Self.firstView(ofType: NSTableView.self, in: window.contentView), table.numberOfRows > 1 {
                // The second row selected, the way a click or an arrow key leaves it.
                window.makeFirstResponder(table)
                table.selectRowIndexes([1], byExtendingSelection: false)
                try? await Task.sleep(for: .milliseconds(300))
                write(window, "history-selected-\(appearance)")
                // Return on the selection, then a double-click on another row, must each
                // open that entry in the popup.
                let entry = delegate.model.history[1]
                await probeOpens("history-selected-entry", expecting: entry.text) {
                    delegate.showHistoryEntry(entry.entryId)
                }
                await probeOpens("history-return-opens", expecting: entry.text, needsActiveApp: true) {
                    guard await self.makeKey(window) else { return }
                    window.makeFirstResponder(table)
                    table.selectRowIndexes([1], byExtendingSelection: false)
                    window.sendEvent(Self.key(36, "\r", in: window))
                }
                // Not the newest row: in a default run that is the no-result lookup, and a
                // rich entry followed by an empty one is exactly the resize the old popup
                // crashes on — a popup fault this probe is not about.
                let target = table.numberOfRows > 2 ? 2 : 0
                await probeOpens(
                    "history-double-click-opens",
                    expecting: delegate.model.history[target].text,
                    needsActiveApp: true
                ) {
                    guard await self.makeKey(window) else { return }
                    await Self.doubleClick(row: target, of: table, in: window)
                }
                table.deselectAll(nil)
            }
            if let field = Self.searchField(in: window) {
                // A field that grows on focus has run out of room and pushes the title into
                // the toolbar's overflow menu.
                let idle = field.frame.width
                Self.type("qwzxvq", into: field, of: window)
                try? await Task.sleep(for: .milliseconds(500))
                let verdict = field.frame.width == idle ? "PASS" : "FAIL"
                NSLog("[snapshot] PROBE history-search-width \(verdict) \(idle) -> \(field.frame.width) in \(window.frame.width)")
                write(window, "history-nomatch-\(appearance)")
                Self.type("", into: field, of: window)
                // Leave the keyboard with the list, where the next open expects it.
                window.makeFirstResponder(Self.firstView(ofType: NSTableView.self, in: window.contentView))
                try? await Task.sleep(for: .milliseconds(200))
            } else {
                NSLog("[snapshot] history search field not found in the toolbar")
            }
            await probeHistoryCopy(window)
            await historyLiveUpdate(window, appearance: appearance)
            await historyReopenAfterLookup(window, appearance: appearance)
            await historyFailures(window, appearance: appearance)
        }
        window.close()
        try? await Task.sleep(for: .milliseconds(300))
    }

    /// Edit > Copy (⌘C) with a row selected copies its word. The user's clipboard is put
    /// back afterwards, every type of every item.
    private func probeHistoryCopy(_ window: NSWindow) async {
        guard let delegate, let table = Self.firstView(ofType: NSTableView.self, in: window.contentView),
              table.numberOfRows > 0 else { return }
        let pasteboard = NSPasteboard.general
        let saved = (pasteboard.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
        }
        let expected = delegate.model.history[0].text
        window.makeFirstResponder(table)
        table.selectRowIndexes([0], byExtendingSelection: false)
        try? await Task.sleep(for: .milliseconds(300))
        pasteboard.clearContents()
        // Up the responder chain from the list, as Edit > Copy sends it when the list has
        // the keyboard; the window need not be key for that (the run takes no focus).
        let handled = (window.firstResponder ?? table).tryToPerform(#selector(NSText.copy(_:)), with: nil)
        try? await Task.sleep(for: .milliseconds(200))
        let copied = pasteboard.string(forType: .string)
        pasteboard.clearContents()
        pasteboard.writeObjects(saved.map { types in
            let item = NSPasteboardItem()
            for (type, data) in types { item.setData(data, forType: type) }
            return item
        })
        table.deselectAll(nil)
        let ok = handled && copied == expected
        NSLog("[snapshot] PROBE history-copy-command \(ok ? "PASS" : "FAIL") copy: \(handled ? "handled" : "not handled"), pasteboard “\(copied ?? "-")”, wanted “\(expected)”")
    }

    /// History left open beside the user's work: a word looked up meanwhile appears at the
    /// top without the window being closed and opened again.
    private func historyLiveUpdate(_ window: NSWindow, appearance: String) async {
        guard let delegate else { return }
        let model = delegate.model
        let word = appearance == "dark" ? "ubiquitous" : "ephemeral"
        let rows = model.history.count
        delegate.snapshotPresent(text: word)
        await waitUntil(timeout: 25) { !delegate.snapshotModel.state.loading }
        await waitUntil(timeout: 5) { model.history.first?.text == word }
        delegate.snapshotHidePopup()
        try? await Task.sleep(for: .milliseconds(500))
        let table = Self.firstView(ofType: NSTableView.self, in: window.contentView)
        let shown = table?.numberOfRows ?? 0
        let ok = window.isVisible && model.history.first?.text == word && shown == model.history.count
        NSLog("[snapshot] PROBE history-live-update \(ok ? "PASS" : "FAIL") window \(window.isVisible ? "open" : "closed"), first row “\(model.history.first?.text ?? "-")”, wanted “\(word)”, rows \(rows) -> \(model.history.count), list shows \(shown)")
        // The list was at its top: the new row is there in full, not half under the toolbar.
        Self.probeFirstRow("history-first-row-live", in: window)
        write(window, "history-live-\(appearance)")
    }

    /// What a user does between two looks at History: close it, look a new word up, open
    /// it again. The new word is the first row, fully in view below the toolbar.
    private func historyReopenAfterLookup(_ window: NSWindow, appearance: String) async {
        guard let delegate else { return }
        window.close()
        try? await Task.sleep(for: .milliseconds(300))
        let word = appearance == "dark" ? "gregarious" : "meticulous"
        delegate.snapshotPresent(text: word)
        await waitUntil(timeout: 25) { !delegate.snapshotModel.state.loading }
        delegate.snapshotHidePopup()
        try? await Task.sleep(for: .milliseconds(300))
        delegate.showHistory()
        Self.probeFirstRow("history-scroll-at-show", in: window, log: false)
        await waitUntil(timeout: 5) { delegate.model.history.first?.text == word }
        Self.probeFirstRow("history-scroll-after-load", in: window, log: false)
        try? await Task.sleep(for: .milliseconds(700))
        let newest = delegate.model.history.first?.text == word
        Self.probeFirstRow(
            "history-first-row-after-lookup", in: window,
            problem: newest ? nil : "the newest row is not “\(word)”"
        )
        write(window, "history-reopened-\(appearance)")
    }

    /// History when the backend lets it down.
    ///
    /// Opening an entry the backend refuses is real: no entry has id -1, and the backend
    /// answers "No history entry -1.". A failed load cannot be had from a running backend,
    /// so its state (no rows, the client's own "not connected" words) is set on the model;
    /// the Try Again that follows is a real reload.
    private func historyFailures(_ window: NSWindow, appearance: String) async {
        guard let delegate else { return }
        let model = delegate.model

        // An entry that cannot be opened: no popup over the previous lookup, the reason
        // in this window.
        delegate.snapshotHidePopup()
        model.historyOpenFailure = nil
        let before = delegate.snapshotModel.state.originalText
        delegate.showHistoryEntry(-1)
        await waitUntil(timeout: 4) { model.historyOpenFailure != nil }
        try? await Task.sleep(for: .milliseconds(500))
        let popupShown = delegate.snapshotPopupWindow?.isVisible == true
        let alert = window.attachedSheet
        let opened = model.historyOpenFailure != nil && !popupShown && alert != nil
        NSLog("[snapshot] PROBE history-open-failure \(opened ? "PASS" : "FAIL") popup \(popupShown ? "shown" : "hidden"), alert \(alert == nil ? "none" : "shown"), message “\(model.historyOpenFailure?.message ?? "-")”, state still “\(delegate.snapshotModel.state.originalText)” (was “\(before)”)")
        if let alert {
            write(alert, "history-open-failed-\(appearance)")
            // Return is the alert's default button.
            alert.sendEvent(Self.key(36, "\r", in: alert))
            await waitUntil(timeout: 3) { window.attachedSheet == nil && model.historyOpenFailure == nil }
            let gone = window.attachedSheet == nil && model.historyOpenFailure == nil
            NSLog("[snapshot] PROBE history-open-failure-dismissed \(gone ? "PASS" : "FAIL") sheet \(window.attachedSheet == nil ? "gone" : "still shown")")
        }
        model.historyOpenFailure = nil

        // The client's own failure for a backend that is away, in the words the app puts
        // on it.
        let away = IPCError(code: "disconnected", message: "Backend is not connected.")

        // A reload that failed over rows already shown: they stay, marked out of date.
        model.historyLoadFailed(away)
        try? await Task.sleep(for: .milliseconds(500))
        write(window, "history-stale-\(appearance)")
        await waitForAccessibility(in: window) { Self.hasText("Can’t update History", in: window) }
        if let unseen = Self.accessibilityUnbuilt(window) {
            NSLog("[snapshot] PROBE history-stale-error SKIP \(unseen); the state is in history-stale-\(appearance).png")
            await model.loadHistory()
        } else {
            let noticed = Self.hasText("Can’t update History", in: window)
            let retried = Self.pressButton(titled: "Try Again", in: window)
            await waitUntil(timeout: 5) { model.historyLoadError == nil }
            try? await Task.sleep(for: .milliseconds(300))
            let cleared = model.historyLoadError == nil && !Self.hasText("Can’t update History", in: window)
            NSLog("[snapshot] PROBE history-stale-error \(noticed && retried && cleared ? "PASS" : "FAIL") notice \(noticed ? "shown" : "missing") over \(model.history.count) rows, Try Again \(retried ? "pressed" : "missing"), after it \(cleared ? "gone" : "still shown")")
            if !cleared { await model.loadHistory() }
        }

        // A load that failed with nothing to show: not "No History".
        let rows = model.history.count
        model.history = []
        model.historyLoadFailed(away)
        try? await Task.sleep(for: .milliseconds(500))
        write(window, "history-error-\(appearance)")
        await waitForAccessibility(in: window) { Self.accessibilityButton(titled: "Try Again", in: window) != nil }
        // Pressed the way VoiceOver presses it: SwiftUI's button is no NSButton.
        let unseen = Self.accessibilityUnbuilt(window)
        let pressed = unseen == nil && Self.pressButton(titled: "Try Again", in: window)
        await waitUntil(timeout: 5) { !model.history.isEmpty }
        let recovered = pressed && model.history.count == rows && model.historyLoadError == nil
        if let unseen {
            NSLog("[snapshot] PROBE history-load-error-retry SKIP \(unseen); the state is in history-error-\(appearance).png")
        } else {
            NSLog("[snapshot] PROBE history-load-error-retry \(recovered ? "PASS" : "FAIL") button \(pressed ? "pressed" : "missing"), rows \(model.history.count) of \(rows), error \(model.historyLoadError ?? "none")")
        }
        if !recovered {
            model.historyLoadError = nil
            await model.loadHistory()
        }
        try? await Task.sleep(for: .milliseconds(300))
    }

    /// Finds a button by its accessibility title and presses it through accessibility.
    private static func pressButton(titled title: String, in window: NSWindow) -> Bool {
        accessibilityButton(titled: title, in: window)?.accessibilityPerformPress?() ?? false
    }

    /// The first accessibility element of the window that `matches`.
    ///
    /// SwiftUI's own elements are not declared as NSAccessibility conformers, so they are
    /// asked by message rather than by protocol.
    private static func accessibilityElement(in window: NSWindow, _ matches: (AnyObject) -> Bool) -> AnyObject? {
        var stack: [AnyObject] = [window.contentView].compactMap { $0 }
        var visited = 0
        while let element = stack.popLast(), visited < 5000 {
            visited += 1
            if matches(element) { return element }
            let children = element.accessibilityChildren?() ?? nil
            stack.append(contentsOf: (children ?? []).map { $0 as AnyObject })
        }
        return nil
    }

    private static func accessibilityButton(titled title: String, in window: NSWindow) -> AnyObject? {
        accessibilityElement(in: window) { element in
            let role = element.accessibilityRole?() ?? nil
            let names = [element.accessibilityTitle?() ?? nil, element.accessibilityLabel?() ?? nil]
            return role == .button && names.contains(title)
        }
    }

    /// Whether any text of the window, as accessibility reads it, contains `text`.
    private static func hasText(_ text: String, in window: NSWindow) -> Bool {
        accessibilityElement(in: window) { element in
            // `accessibilityValue` has overloads a message to AnyObject cannot choose from.
            let selector = NSSelectorFromString("accessibilityValue")
            let object = element as? NSObject
            let value = object?.responds(to: selector) == true
                ? object?.perform(selector)?.takeUnretainedValue() as? String
                : nil
            let names = [element.accessibilityTitle?() ?? nil, element.accessibilityLabel?() ?? nil, value]
            return names.contains { $0?.contains(text) == true }
        } != nil
    }

    /// Every button of the window as accessibility names it, in tree order. SwiftUI draws
    /// its push buttons itself, so there is no NSButton (or key equivalent) to look at.
    private static func buttonTitles(in window: NSWindow) -> [String] {
        var titles: [String] = []
        _ = accessibilityElement(in: window) { element in
            let role = element.accessibilityRole?() ?? nil
            if role == .button, let title = (element.accessibilityTitle?() ?? nil) ?? (element.accessibilityLabel?() ?? nil) {
                titles.append(title)
            }
            return false
        }
        return titles
    }

    /// Why the window's SwiftUI accessibility tree cannot be read, or nil when it can.
    /// SwiftUI builds it for an assistive client; asked from inside the app, it may have
    /// none at all even for the key window of the active app (measured), and then a probe
    /// that reads it cannot tell a missing button from an unbuilt tree.
    private static func accessibilityUnbuilt(_ window: NSWindow) -> String? {
        guard buttonTitles(in: window).isEmpty else { return nil }
        return "accessibility tree not built (window key=\(window.isKeyWindow), app active=\(NSApp.isActive))"
    }

    /// SwiftUI builds a window's accessibility tree when it is first asked for, so the
    /// first look can come back with none of it: ask until `condition` holds or time is up.
    private func waitForAccessibility(in window: NSWindow, _ condition: () -> Bool) async {
        _ = window.contentView?.accessibilityChildren()
        await waitUntil(timeout: 3, condition)
    }

    /// Whether the list's first row is fully visible below the toolbar with the list at its
    /// top. With `log: false` it records the geometry only, for diagnosis.
    private static func probeFirstRow(_ name: String, in window: NSWindow, log: Bool = true, problem: String? = nil) {
        guard let table = firstView(ofType: NSTableView.self, in: window.contentView),
              let scroll = table.enclosingScrollView else {
            NSLog("[snapshot] PROBE \(name) FAIL no list in the window")
            return
        }
        guard table.numberOfRows > 0 else {
            NSLog("[snapshot] PROBE \(name) FAIL the list is empty")
            return
        }
        let row = table.convert(table.rect(ofRow: 0), to: nil)
        let clip = scroll.contentView
        let visibleTop = clip.convert(clip.bounds, to: nil).maxY
        let insetTop = scroll.contentInsets.top
        let atTop = clip.bounds.origin.y <= -insetTop + 0.5
        let inView = row.maxY <= min(visibleTop - insetTop, window.contentLayoutRect.maxY) + 0.5
        let geometry = "row0 top \(row.maxY), clip top \(visibleTop), layout top \(window.contentLayoutRect.maxY), "
            + "clip y \(clip.bounds.origin.y), inset \(insetTop), rows \(table.numberOfRows)"
        guard log else {
            NSLog("[snapshot] \(name): \(geometry)")
            return
        }
        let ok = atTop && inView && problem == nil
        NSLog("[snapshot] PROBE \(name) \(ok ? "PASS" : "FAIL") \(problem.map { $0 + "; " } ?? "")\(geometry)")
    }

    /// Add to Anki after a real lookup. Whatever the isolated backend answers — usually
    /// "not set up", since its configuration is fresh — is what gets captured.
    private func ankiScene(appearance: String) async {
        guard let delegate else { return }
        await configureAnkiStandIn()
        delegate.snapshotPresent(text: ankiText)
        await waitUntil(timeout: 25) { !delegate.snapshotModel.state.loading }
        try? await Task.sleep(for: .milliseconds(400))
        delegate.snapshotOpenAnkiFromPopup()
        let opened = delegate.snapshotWindow(id: "anki")?.frame
        // The sheet starts preparing from its own task; let that begin, then finish.
        try? await Task.sleep(for: .milliseconds(500))
        await waitUntil(timeout: 20) { Self.ankiSettled(delegate.snapshotModel) }
        // The deck list and the form's own measuring pass.
        try? await Task.sleep(for: .milliseconds(1200))
        if let window = delegate.snapshotWindow(id: "anki"), window.isVisible {
            // Growing from the placeholder to the form must keep the title bar where the
            // user saw it appear, and must not run off the screen.
            if let opened {
                let fixed = abs(opened.maxY - window.frame.maxY) < 1
                let visible = window.screen.map { $0.visibleFrame.contains(window.frame) } ?? false
                NSLog("[snapshot] PROBE anki-top-edge-fixed \(fixed ? "PASS" : "FAIL") \(opened) -> \(window.frame)")
                NSLog("[snapshot] PROBE anki-on-screen \(visible ? "PASS" : "FAIL") \(window.frame) in \(window.screen?.visibleFrame ?? .zero)")
            }
            write(window, "anki-\(appearance)")
            logControls(in: window, name: "anki-\(appearance)")
            if !ankiStandIn { await probeAnkiNotRunning(window) }
            await probeAnkiWindowChrome(window)
            window.sendEvent(Self.key(53, "\u{1b}", in: window))
            try? await Task.sleep(for: .milliseconds(300))
            NSLog("[snapshot] PROBE anki-escape-cancels \(window.isVisible ? "FAIL still visible" : "PASS")")
            window.close()
            await probeAnkiStyledClose()
            await probeAnkiCancel()
            if unsettled.contains("anki"), await probeAnkiCommandW() { unsettled.remove("anki") }
        } else {
            NSLog("[snapshot] anki window not visible")
        }
        delegate.snapshotHidePopup()
        try? await Task.sleep(for: .milliseconds(300))
        await ankiFollowsNewLookup(appearance: appearance)
        if ankiStandIn { await ankiFieldMismatch(appearance: appearance) }
    }

    private func probeAnkiWindowChrome(_ window: NSWindow) async {
        let trafficLights: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
        let hasNoTrafficLights = trafficLights.allSatisfy { window.standardWindowButton($0)?.isHidden != false }
        window.performMiniaturize(nil)
        let isFixed = !window.styleMask.contains(.miniaturizable) && !window.isMiniaturized
        let keepsLevel = window.level == .floating && !window.hidesOnDeactivate
        NSLog("PROBE anki-window-chrome \(hasNoTrafficLights && isFixed && keepsLevel ? "PASS" : "FAIL") trafficLightsHidden=\(hasNoTrafficLights) cannotMinimize=\(isFixed) floating=\(keepsLevel)")

        await probeAnkiOutsideClick(window)
        await probeAnkiBrowserFocus(window)
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    private func probeAnkiOutsideClick(_ window: NSWindow) async {
        let normal = NSWindow(
            contentRect: window.frame.offsetBy(dx: 50, dy: -50),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        normal.isReleasedWhenClosed = false
        normal.title = "Outside-click probe"
        let target = ProbeOutsideClickView()
        normal.contentView = target
        defer { normal.close() }

        func clickedOutside() -> Bool {
            guard let location = target.mouseDownLocation else { return false }
            return !window.frame.contains(location)
        }
        func windowOrder() -> (anki: Int?, normal: Int?) {
            let visible = (CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]]) ?? []
            let ordered = visible.compactMap { $0[kCGWindowNumber as String] as? Int }
            return (ordered.firstIndex(of: window.windowNumber), ordered.firstIndex(of: normal.windowNumber))
        }

        let fixtureReady = await makeKey(normal)
        if fixtureReady && !clickedOutside() {
            let point = target.convert(NSPoint(x: target.bounds.maxX - 15, y: 15), to: nil)
            Self.click(at: point, in: normal)
        }
        if fixtureReady || clickedOutside() {
            NSLog("[snapshot] anki outside-click dispatched clickedOutside=\(clickedOutside())")
            let observeUntil = ProcessInfo.processInfo.systemUptime + 0.25
            await waitUntil(timeout: 2) {
                let order = windowOrder()
                return !window.isVisible || (clickedOutside() && order.anki != nil && order.normal != nil
                    && ProcessInfo.processInfo.systemUptime >= observeUntil)
            }
        }

        // The receiving view proves the click landed outside Anki. Key focus can then
        // change independently of whether the floating window survived the click.
        let clickReceived = clickedOutside()
        let ankiVisible = window.isVisible
        let order = windowOrder()
        let staysAbove = if let anki = order.anki, let normal = order.normal { anki < normal } else { false }
        let verdict = if !ankiVisible || (clickReceived && !staysAbove) || (fixtureReady && !clickReceived) {
            "FAIL"
        } else if clickReceived {
            "PASS"
        } else {
            "SKIP"
        }
        NSLog(
            "PROBE anki-outside-click \(verdict) fixtureReady=\(fixtureReady) clickedOutside=\(clickReceived)"
                + " ankiVisible=\(ankiVisible) ankiOnScreen=\(order.anki != nil) normalOnScreen=\(order.normal != nil)"
                + " aboveNormalWindow=\(staysAbove) normalKey=\(normal.isKeyWindow) ankiKey=\(window.isKeyWindow)"
                + " appActive=\(NSApp.isActive)"
        )
    }

    private func probeAnkiBrowserFocus(_ window: NSWindow) async {
        guard let rawPID = environment["TRANSLATOR_DEBUG_ANKI_BROWSER_PID"] else { return }
        guard let pid = pid_t(rawPID), let browser = NSRunningApplication(processIdentifier: pid) else {
            NSLog("PROBE anki-browser-focus FAIL test browser was not running")
            return
        }
        browser.activate()
        func windowOrder() -> (anki: Int?, browser: Int?) {
            let visible = (CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]]) ?? []
            return (
                visible.firstIndex { $0[kCGWindowNumber as String] as? Int == window.windowNumber },
                visible.firstIndex {
                    $0[kCGWindowOwnerPID as String] as? pid_t == pid && $0[kCGWindowLayer as String] as? Int == 0
                }
            )
        }
        await waitUntil(timeout: 4) {
            let order = windowOrder()
            return NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
                && order.anki != nil && order.browser != nil
        }
        try? await Task.sleep(for: .milliseconds(200))
        let order = windowOrder()
        let staysAbove = if let anki = order.anki, let browser = order.browser { anki < browser } else { false }
        let browserIsFrontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
        let passed = browserIsFrontmost && window.isVisible && !window.isKeyWindow && staysAbove
        NSLog("PROBE anki-browser-focus \(passed ? "PASS" : "FAIL") browserFrontmost=\(browserIsFrontmost) ankiVisible=\(window.isVisible) aboveBrowser=\(staysAbove)")
    }

    private func probeAnkiStyledClose() async {
        guard let delegate else { return }
        delegate.snapshotOpenAnkiFromPopup()
        guard let window = delegate.snapshotWindow(id: "anki"), window.isVisible else {
            NSLog("PROBE anki-styled-close FAIL could not reopen the window")
            return
        }
        let button = window.titlebarAccessoryViewControllers.flatMap { $0.view.subviews }
            .compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == "Close Add to Anki" }
        button?.performClick(nil)
        try? await Task.sleep(for: .milliseconds(200))
        NSLog("PROBE anki-styled-close \(button != nil && !window.isVisible ? "PASS" : "FAIL")")
        window.close()
    }

    private func probeAnkiCancel() async {
        guard let delegate else { return }
        delegate.snapshotOpenAnkiFromPopup()
        guard let window = delegate.snapshotWindow(id: "anki"), window.isVisible else {
            NSLog("PROBE anki-cancel FAIL could not reopen the window")
            return
        }
        await waitForAccessibility(in: window) { Self.buttonTitles(in: window).contains("Cancel") }
        if let unseen = Self.accessibilityUnbuilt(window) {
            NSLog("PROBE anki-cancel SKIP \(unseen)")
        } else {
            let pressed = Self.pressButton(titled: "Cancel", in: window)
            await waitUntil(timeout: 2) { !window.isVisible }
            NSLog("PROBE anki-cancel \(pressed && !window.isVisible ? "PASS" : "FAIL")")
        }
        window.close()
    }

    /// With AnkiConnect not answering (the run points it at a closed port), the window
    /// names that as the reason — not "not set up", which sent the user to a Settings
    /// pane that cannot list decks either — and its default button tries again.
    private func probeAnkiNotRunning(_ window: NSWindow) async {
        guard let delegate else { return }
        let model = delegate.model
        await waitForAccessibility(in: window) { Self.hasText("Anki Isn’t Running", in: window) }
        if let unseen = Self.accessibilityUnbuilt(window) {
            NSLog("[snapshot] PROBE anki-not-running SKIP \(unseen); available \(model.ankiStatus.available), the state is in anki-*.png")
            return
        }
        let named = Self.hasText("Anki Isn’t Running", in: window)
        let notSetUp = Self.hasText("Anki Isn’t Set Up", in: window)
        // Two buttons, Cancel and the default one; Try Again must be that one.
        let buttons = Self.buttonTitles(in: window)
        // Pressed the way VoiceOver presses it; Anki is still closed, so the window must
        // come back to the same state after a real preparation.
        let pressed = Self.pressButton(titled: "Try Again", in: window)
        try? await Task.sleep(for: .milliseconds(300))
        await waitUntil(timeout: 20) { Self.ankiSettled(delegate.snapshotModel) }
        await waitForAccessibility(in: window) { Self.hasText("Anki Isn’t Running", in: window) }
        let again = Self.hasText("Anki Isn’t Running", in: window)
        let ok = !model.ankiStatus.available && named && !notSetUp && Set(buttons) == ["Cancel", "Try Again"]
            && pressed && again
        NSLog("[snapshot] PROBE anki-not-running \(ok ? "PASS" : "FAIL") available \(model.ankiStatus.available), “Anki Isn’t Running” \(named ? "shown" : "missing"), “Anki Isn’t Set Up” \(notSetUp ? "shown" : "absent"), buttons \(buttons), Try Again \(pressed ? "pressed" : "missing"), after it \(again ? "same state" : "changed")")
    }

    /// A field mapping the note type does not have: Anki would drop those fields and
    /// refuse the note as empty. The window says which names are wrong before Add, and
    /// offers Settings instead of an Add that must fail. Needs the stand-in, whose note
    /// type has capitalised fields.
    private func ankiFieldMismatch(appearance: String) async {
        guard let delegate else { return }
        let model = delegate.model
        let saved = model.settings.anki.fields
        model.settings.anki.fields.word = saved.word.lowercased()
        model.settings.anki.fields.translation = "Meaning"
        delegate.snapshotPresent(text: ankiText)
        await waitUntil(timeout: 25) { !delegate.snapshotModel.state.loading }
        delegate.snapshotOpenAnkiFromPopup()
        try? await Task.sleep(for: .milliseconds(500))
        await waitUntil(timeout: 20) { Self.ankiSettled(delegate.snapshotModel) }
        try? await Task.sleep(for: .milliseconds(1000))
        guard let window = delegate.snapshotWindow(id: "anki"), window.isVisible else {
            NSLog("[snapshot] PROBE anki-field-mismatch FAIL the window did not open")
            model.settings.anki.fields = saved
            return
        }
        write(window, "anki-fields-mismatch-\(appearance)")
        let warning = { Self.hasText("isn’t a field of", in: window) || Self.hasText("aren’t fields of", in: window) }
        await waitForAccessibility(in: window, warning)
        let issues = model.ankiFieldIssues.map(\.configured)
        let warned = warning()
        let buttons = Self.buttonTitles(in: window)
        // Return is the default button's key: it must open Settings, not add.
        let settings = delegate.snapshotSettingsWindow.window
        let settingsWasOpen = settings?.isVisible == true
        window.sendEvent(Self.key(36, "\r", in: window))
        await waitUntil(timeout: 3) { delegate.snapshotSettingsWindow.window?.isVisible == true }
        let openedSettings = delegate.snapshotSettingsWindow.window?.isVisible == true
        let added = delegate.snapshotModel.banner?.level == .success
        if !settingsWasOpen { delegate.snapshotSettingsWindow.window?.close() }
        // Return and its outcome are observable either way; the warning and the button
        // titles only through the accessibility tree, and then from the image otherwise.
        let unseen = Self.accessibilityUnbuilt(window)
        let read = unseen != nil || (warned && !buttons.contains("Add") && buttons.contains("Open Settings…"))
        let blocked = read && !issues.isEmpty && openedSettings && !added && window.isVisible
        let seen = unseen.map { "\($0), warning and buttons are in anki-fields-mismatch-\(appearance).png" }
            ?? "warning \(warned ? "shown" : "missing"), buttons \(buttons)"
        NSLog("[snapshot] PROBE anki-field-mismatch \(blocked ? "PASS" : "FAIL") issues \(issues), \(seen), Return \(openedSettings ? "opened Settings" : "did not open Settings")\(added ? ", added a note" : ""), window \(window.isVisible ? "open" : "closed")")

        // Fixed while the window is open, as in Settings: Add comes back by itself.
        model.settings.anki.fields = saved
        if let unseen {
            await waitUntil(timeout: 20) { Self.ankiSettled(delegate.snapshotModel) && model.ankiFieldIssues.isEmpty }
            NSLog("[snapshot] PROBE anki-field-mismatch-fixed SKIP \(unseen); issues now \(model.ankiFieldIssues.map(\.configured))")
        } else {
            let primaryTitles = Set(["Add", "Update"])
            await waitUntil(timeout: 20) {
                Self.ankiSettled(delegate.snapshotModel)
                    && !primaryTitles.isDisjoint(with: Self.buttonTitles(in: window))
            }
            try? await Task.sleep(for: .milliseconds(500))
            let restored = Self.buttonTitles(in: window)
            let cleared = !warning()
            let primaryRestored = !primaryTitles.isDisjoint(with: restored)
            NSLog("[snapshot] PROBE anki-field-mismatch-fixed \(primaryRestored && cleared ? "PASS" : "FAIL") buttons \(restored), warning \(cleared ? "gone" : "still shown")")
        }
        window.close()
        delegate.snapshotHidePopup()
        try? await Task.sleep(for: .milliseconds(300))
    }

    private var ankiText: String { environment["TRANSLATOR_DEBUG_ANKI_TEXT"] ?? "serendipity" }

    /// Add to Anki has nothing left to do: no preparation out, and not waiting on a lookup.
    private static func ankiSettled(_ model: TranslationModel) -> Bool {
        !model.isPreparingUpsert && model.ankiNoteSource?.finished != false
    }

    /// `TRANSLATOR_DEBUG_ANKI_STUB=1`: an AnkiConnect stand-in answers at `ANKI_CONNECT_URL`
    /// with a deck "English::Vocabulary" and a note type "Translator". The isolated
    /// backend is pointed at both, so the sheet shows its form and Add really adds.
    private var ankiStandIn: Bool { environment["TRANSLATOR_DEBUG_ANKI_STUB"] == "1" }

    private func configureAnkiStandIn() async {
        guard ankiStandIn, let model = delegate?.model else { return }
        // The stand-in's note type spells its fields with capitals; the defaults do not.
        let fields = AnkiFieldMapping(
            word: "Word", translation: "Translation", exampleEn: "Example", definitionsEn: "Definitions", image: "Image"
        )
        if model.settings.anki.fields != fields { model.settings.anki.fields = fields }
        guard model.settings.anki.deck.isEmpty || model.settings.anki.model.isEmpty else { return }
        model.settings.anki.deck = "English::Vocabulary"
        model.settings.anki.model = "Translator"
        // The debounced save, then the backend's own status check.
        try? await Task.sleep(for: .milliseconds(1200))
        await model.refreshAnkiStatus()
    }

    /// A second translation and draft leave the first window tied to its own lookup.
    private func ankiFollowsNewLookup(appearance: String) async {
        guard let delegate else { return }
        delegate.snapshotPresent(text: ankiText)
        let first = delegate.snapshotPopup
        await waitUntil(timeout: 25) { !first.model.state.loading }
        delegate.snapshotOpenAnkiFromPopup()
        guard let firstAnki = delegate.snapshotWindow(id: "anki") else {
            NSLog("PROBE anki-origin-isolated FAIL first draft did not open")
            return
        }
        try? await Task.sleep(for: .milliseconds(500))
        await waitUntil(timeout: 20) { Self.ankiSettled(first.model) }
        let firstSource = first.model.ankiNoteSource
        let firstPreview = first.model.upsertPreview
        firstAnki.makeKeyAndOrderFront(nil)
        try? await Task.sleep(for: .milliseconds(180))
        if ankiStandIn {
            Self.click(at: NSPoint(x: 130, y: firstAnki.frame.height - 60), count: 2, in: firstAnki)
            try? await Task.sleep(for: .milliseconds(200))
            if let text = await SelectionCapture.localSelection(in: firstAnki) {
                delegate.snapshotHotKeyPress { text }
                let nested = delegate.snapshotPopup
                await waitUntil(timeout: 10) { !nested.model.state.loading }
                let passed = nested !== first && nested.model.state.originalText == text
                    && firstAnki.isVisible && first.model.ankiNoteSource == firstSource
                NSLog("PROBE anki-nested-selection \(passed ? "PASS" : "FAIL")")
                if nested !== first { nested.dismiss() }
            } else {
                NSLog("PROBE anki-nested-selection SKIP synthetic word selection was not available")
            }
        } else {
            NSLog("PROBE anki-nested-selection SKIP Anki stand-in unavailable")
        }
        let secondText = ankiText == "bank" ? "went" : "bank"
        delegate.snapshotPresent(text: secondText, keepingOthers: true)
        let second = delegate.snapshotPopup
        await waitUntil(timeout: 25) { !second.model.state.loading }
        delegate.snapshotOpenAnkiFromPopup()
        let secondAnki = delegate.snapshotWindow(id: "anki")
        try? await Task.sleep(for: .milliseconds(500))
        await waitUntil(timeout: 20) { Self.ankiSettled(second.model) }
        let origins = firstSource?.text == ankiText && first.model.ankiNoteSource == firstSource
            && second.model.ankiNoteSource?.text == secondText
        let windows = first.isVisible && second.isVisible && firstAnki.isVisible
            && secondAnki?.isVisible == true && secondAnki !== firstAnki
        let drafts = !ankiStandIn || (firstPreview != nil && first.model.upsertPreview == firstPreview
            && second.model.upsertPreview != nil)
        NSLog("PROBE anki-origin-isolated \(origins && windows && drafts ? "PASS" : "FAIL") origins=\(origins) windows=\(windows) drafts=\(drafts)")
        if firstAnki.isVisible { write(firstAnki, "anki-new-lookup-\(appearance)") }

        if ankiStandIn, firstAnki.isVisible {
            firstAnki.makeKeyAndOrderFront(nil)
            // The nested lookup left a selected word in the form. Click the primary
            // button explicitly so its NSTextView cannot consume Return.
            let pressed = Self.pressButton(titled: "Update", in: firstAnki)
                || Self.pressButton(titled: "Add", in: firstAnki)
            if !pressed {
                Self.click(at: NSPoint(x: firstAnki.frame.width - 65, y: 31), count: 1, in: firstAnki)
            }
            await waitUntil(timeout: 10) { !firstAnki.isVisible }
            let applied = !firstAnki.isVisible && first.model.banner?.level == .success
                && secondAnki?.isVisible == true && second.model.ankiNoteSource?.text == secondText
            NSLog("PROBE anki-original-draft-applies \(applied ? "PASS" : "FAIL") first=\(first.model.banner?.level.rawValue ?? "-") firstVisible=\(firstAnki.isVisible) secondVisible=\(secondAnki?.isVisible == true)")
        }

        second.dismiss()
        let isolated = second.model.isClosed && secondAnki?.isVisible == false
            && first.isVisible && !first.model.isClosed
        NSLog("PROBE anki-session-close-isolated \(isolated ? "PASS" : "FAIL")")
        firstAnki.close()
        delegate.snapshotHidePopup()
    }

    /// Window and controller identity from the first open of each window, so the second
    /// appearance can show that reopening reuses both.
    private var firstOpened: [String: (window: ObjectIdentifier, controller: ObjectIdentifier?)] = [:]

    private func probeReuse(_ id: String, _ window: NSWindow) {
        let now = (window: ObjectIdentifier(window), controller: window.contentViewController.map(ObjectIdentifier.init))
        guard let first = firstOpened[id] else {
            firstOpened[id] = now
            return
        }
        let same = first.window == now.window && first.controller == now.controller
        NSLog("[snapshot] PROBE \(id)-reuse \(same ? "PASS" : "FAIL") same window and controller on reopen")
    }

    /// Runs `action` with the popup hidden and reports whether it came up on `text`.
    ///
    /// Up to three attempts: a sibling run or the user may take focus in the middle of a
    /// synthetic click, which says nothing about the list.
    ///
    /// `needsActiveApp`: synthetic clicks on a window of an app the system declined to
    /// activate only ask for activation and never reach the list (a real click activates
    /// the app first). With the app never active, such a probe proves nothing either way
    /// and reports SKIP.
    private func probeOpens(
        _ name: String,
        expecting text: String,
        needsActiveApp: Bool = false,
        _ action: () async -> Void
    ) async {
        guard let delegate else { return }
        var shown = false
        var attempt = 0
        var everActive = false
        while attempt < 3, !(shown && delegate.snapshotModel.state.originalText == text) {
            attempt += 1
            delegate.snapshotHidePopup()
            try? await Task.sleep(for: .milliseconds(300))
            await action()
            everActive = everActive || NSApp.isActive
            await waitUntil(timeout: 4) {
                delegate.snapshotPopupWindow?.isVisible == true && delegate.snapshotModel.state.originalText == text
            }
            shown = delegate.snapshotPopupWindow?.isVisible == true
        }
        let opened = shown && delegate.snapshotModel.state.originalText == text
        let verdict = opened ? "PASS" : (needsActiveApp && !everActive ? "SKIP app never active" : "FAIL")
        NSLog("[snapshot] PROBE \(name) \(verdict) popup \(shown ? "shown" : "hidden") on “\(delegate.snapshotModel.state.originalText)”, wanted “\(text)”, attempt \(attempt)")
        delegate.snapshotHidePopup()
        try? await Task.sleep(for: .milliseconds(200))
    }

    private static func key(_ code: UInt16, _ characters: String, in window: NSWindow) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: characters, charactersIgnoringModifiers: characters,
            isARepeat: false, keyCode: code
        )!
    }

    /// A double-click on a row, delivered the way the window server would: each mouse-up
    /// is queued before its mouse-down is sent, because the table tracks the press in a
    /// loop that reads the up from the queue.
    ///
    /// A lone click goes first, a double-click interval earlier: when the window was not
    /// key, its first click only makes it key, and a double-click that starts with that
    /// click never reaches the list.
    private static func doubleClick(row: Int, of table: NSTableView, in window: NSWindow) async {
        let rect = table.rect(ofRow: row)
        let point = table.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
        click(at: point, count: 1, in: window)
        try? await Task.sleep(for: .seconds(NSEvent.doubleClickInterval + 0.2))
        click(at: point, count: 1, in: window)
        click(at: point, count: 2, in: window)
    }

    private static func click(at point: NSPoint, count: Int, in window: NSWindow) {
        for type in [NSEvent.EventType.leftMouseUp, .leftMouseDown] {
            guard let event = NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: count, pressure: type == .leftMouseDown ? 1 : 0
            ) else { continue }
            if type == .leftMouseUp { NSApp.postEvent(event, atStart: false) } else { window.sendEvent(event) }
        }
    }

    // MARK: - Capture

    private let backdrop = PopupBackdrop()

    /// The panel composited over a backdrop of our own, so its glass has something to
    /// show: what a user sees over a real document.
    private func capturePopup(_ name: String, settle: Bool = true) async {
        guard let window = delegate?.snapshotPopupWindow, window.isVisible else {
            NSLog("[snapshot] popup not visible for \(name)")
            return
        }
        if !backdrop.covers(window.frame) {
            backdrop.place(around: window)
            // Let the glass sample (and adapt to) the new backdrop.
            try? await Task.sleep(for: .milliseconds(400))
        } else if settle {
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard window.isVisible else {
            NSLog("[snapshot] popup not visible for \(name)")
            return
        }
        if let state = delegate?.snapshotModel.state {
            NSLog("[snapshot] state for \(name): original='\(state.originalText.prefix(20))' loading=\(state.loading) translation=\(state.hasTranslation) canAnki=\(state.canAddAnki) banner=\(delegate?.snapshotModel.banner?.text ?? "-")")
        }
        let url = output.appendingPathComponent("\(name).png")
        // The window server now and then answers a composite with a blank image (neither
        // window in it); that is the capture failing, so it is taken again.
        for attempt in 1...3 {
            if backdrop.write(panel: window, to: url) != .blank { return }
            NSLog("[snapshot] blank composite for \(name), attempt \(attempt)")
            try? await Task.sleep(for: .milliseconds(150))
        }
    }

    // MARK: - Behaviour probes

    private var probesRan = false

    /// Exercises the real panels without clicking or typing into other applications.
    private func popupProbes() async {
        guard !probesRan, let delegate else { return }
        probesRan = true
        backdrop.close()
        delegate.snapshotPresent(text: "bank")
        let first = delegate.snapshotPopup
        await waitUntil(timeout: 25) { !first.model.state.loading }
        let before = first.model.state
        guard let firstWindow = first.window else {
            NSLog("PROBE two-translation-windows FAIL first panel unavailable")
            return
        }

        var captured: String?
        if firstWindow.isKeyWindow {
            let point = NSPoint(x: 30, y: firstWindow.frame.height - 22)
            Self.postClick(at: point, count: 2, in: firstWindow)
            try? await Task.sleep(for: .milliseconds(200))
            captured = await SelectionCapture.localSelection(in: firstWindow)
            NSLog("PROBE popup-content-selectable \(captured == "bank" ? "PASS" : "SKIP") synthetic double-click, selected=\(captured ?? "-")")
        } else {
            NSLog("PROBE popup-content-selectable SKIP panel not key")
        }

        // Some window servers don't deliver synthetic mouse clicks. The selected text
        // of an AppKit responder still exercises the same capture and hot-key path.
        if captured != "bank" {
            let originalContent = firstWindow.contentView
            let selection = NSTextView(frame: firstWindow.contentLayoutRect)
            selection.string = "went elsewhere"
            firstWindow.contentView = selection
            firstWindow.makeFirstResponder(selection)
            selection.setSelectedRange(NSRange(location: 0, length: 4))
            captured = await SelectionCapture.localSelection(in: firstWindow)
            firstWindow.contentView = originalContent
        }
        delegate.snapshotHotKeyPress { captured }
        let second = delegate.snapshotPopup
        await waitUntil(timeout: 25) { !second.model.state.loading }
        let independent = first.isVisible && second.isVisible && first !== second
            && first.model.state == before && second.model.state.originalText == captured
            && second.model.state.entryId != nil
        NSLog("PROBE two-translation-windows \(independent ? "PASS" : "FAIL") first=\(first.model.state.originalText) second=\(second.model.state.originalText) firstVisible=\(first.isVisible) secondVisible=\(second.isVisible) distinct=\(first !== second) secondLoading=\(second.model.state.loading) secondEntry=\(second.model.state.entryId.map(String.init) ?? "-") error=\(second.model.lastError ?? "-")")
        NSLog("PROBE nested-selection-responder \(captured != nil && independent ? "PASS" : "FAIL") native selected text routed to hot key")

        let minimizable = [first.window, second.window].compactMap { $0 }.contains {
            $0.styleMask.contains(.miniaturizable) || $0.standardWindowButton(.miniaturizeButton) != nil
        }
        NSLog("PROBE translation-no-minimize \(!minimizable ? "PASS" : "FAIL")")

        if let secondWindow = second.window {
            secondWindow.makeKey()
            if secondWindow.isKeyWindow {
                // An event delivered to the background window must leave it open.
                firstWindow.sendEvent(Self.escape(for: firstWindow))
                let key = NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: .command,
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: secondWindow.windowNumber, context: nil, characters: "w",
                    charactersIgnoringModifiers: "w", isARepeat: false, keyCode: 13
                )
                let handled = key.map { secondWindow.performKeyEquivalent(with: $0) } ?? false
                let closed = handled && second.model.isClosed && !second.isVisible && first.isVisible
                NSLog("PROBE command-w-active-only \(closed ? "PASS" : "FAIL")")
            } else {
                NSLog("PROBE command-w-active-only SKIP second panel could not take key focus")
            }
        }
        firstWindow.makeKey()
        if firstWindow.isKeyWindow {
            firstWindow.sendEvent(Self.escape(for: firstWindow))
            let closed = !first.isVisible && first.model.isClosed
            NSLog("PROBE escape-active-window \(closed ? "PASS" : "FAIL")")
        } else {
            NSLog("PROBE escape-active-window SKIP first panel could not take key focus")
        }

        delegate.snapshotPresent(text: "went")
        let explicit = delegate.snapshotPopup
        await waitUntil(timeout: 10) { !explicit.model.state.loading }
        try? await Task.sleep(for: .milliseconds(350))
        if let window = explicit.window {
            window.makeKey()
            let point = NSPoint(x: window.frame.width - 27, y: window.frame.height - 24)
            Self.postClick(at: point, count: 1, in: window)
            await waitUntil(timeout: 3) { explicit.model.isClosed }
            let closed = !explicit.isVisible && explicit.model.isClosed
            NSLog("PROBE styled-close-button \(closed ? "PASS" : "FAIL")")
        }

        await probeTranslationOutsideClicks()
        await probeHistoryNestedSelection()
        delegate.snapshotPresent(text: "set")
        await waitUntil(timeout: 25) { !delegate.snapshotModel.state.loading }
        try? await Task.sleep(for: .milliseconds(400))
        await probeKeyboardScroll()
        await probeFooterArrows()
        await probeFooterAccessibility()
        await probeNoEmptyGlass()
        probeSpoken()
        await probeAnnouncementOverAnki()
    }

    private func probeTranslationOutsideClicks() async {
        guard let delegate else { return }
        delegate.snapshotPresent(text: "bank")
        let original = delegate.snapshotPopup
        await waitUntil(timeout: 10) { !original.model.state.loading }
        let other = ProbeKeyPanel()
        other.makeKeyAndOrderFront(nil)
        let remainsAbove = original.window?.level == .floating
        let survivesFocusChange = original.isVisible && !original.model.isClosed
        other.close()
        NSLog("PROBE translation-stays-open-on-focus-change \(remainsAbove && survivesFocusChange ? "PASS" : "FAIL")")

        delegate.snapshotHotKeyPress { "went" }
        let latest = delegate.snapshotPopup
        await waitUntil(timeout: 10) { !latest.model.state.loading }
        if let window = original.window {
            window.makeKey()
            let point = NSPoint(x: 30, y: window.frame.height - 22)
            let clicked = Self.sendMouseDown(to: window, at: point)
            let preserved = clicked && original.isVisible && latest.isVisible
                && !original.model.isClosed && !latest.model.isClosed
            NSLog("PROBE inside-click-keeps-both-translations \(preserved ? "PASS" : "FAIL") click delivered=\(clicked)")
        } else {
            NSLog("PROBE inside-click-keeps-both-translations FAIL original window unavailable")
        }

        let firstClick = await clickOutsideTranslations(original, latest)
        let latestClosed = firstClick && !latest.isVisible && latest.model.isClosed && latest.sessionsEnded == 1
            && original.isVisible && !original.model.isClosed
        NSLog("PROBE outside-click-closes-latest-only \(latestClosed ? "PASS" : "FAIL") click delivered=\(firstClick)")
        let secondClick = await clickOutsideTranslations(original)
        let originalClosed = secondClick && !original.isVisible && original.model.isClosed && original.sessionsEnded == 1
        NSLog("PROBE next-outside-click-closes-previous \(originalClosed ? "PASS" : "FAIL") click delivered=\(secondClick)")

        delegate.snapshotHotKeyPress { nil }
        await waitUntil(timeout: 10) { delegate.snapshotPopup.isCompact }
        let compact = delegate.snapshotPopup
        let compactClick = await clickOutsideTranslations(compact)
        let recalled = compactClick && compact.isCompact && compact.isVisible && compact.model.state.originalText == "went"
        NSLog("PROBE outside-click-preserves-compact \(recalled ? "PASS" : "FAIL") click delivered=\(compactClick) compact visible=\(compact.isVisible)")

        delegate.snapshotPresent(text: "bank")
        let free = delegate.snapshotPopup
        await waitUntil(timeout: 10) { !free.model.state.loading }
        delegate.snapshotPresent(text: "went", keepingOthers: true)
        let origin = delegate.snapshotPopup
        await waitUntil(timeout: 10) { !origin.model.state.loading }
        delegate.snapshotOpenAnkiFromPopup()
        guard let anki = delegate.snapshotWindow(id: "anki"), anki.isVisible else {
            NSLog("PROBE outside-click-preserves-anki-origin FAIL Add to Anki did not open")
            return
        }
        let insideAnki = Self.sendMouseDown(to: anki, at: NSPoint(x: 10, y: 10))
            && free.isVisible && !free.model.isClosed && origin.isVisible && anki.isVisible
        let ankiClick = await clickOutsideTranslations(free, origin)
        let protected = insideAnki && ankiClick && !free.isVisible && free.model.isClosed && free.sessionsEnded == 1
            && origin.isVisible && !origin.model.isClosed && anki.isVisible
            && anki.level == .floating && !anki.hidesOnDeactivate
        NSLog("PROBE outside-click-preserves-anki-origin \(protected ? "PASS" : "FAIL") click delivered=\(ankiClick) origin visible=\(origin.isVisible) Anki visible=\(anki.isVisible)")
        anki.close()
        let afterAnki = await clickOutsideTranslations(origin)
        let released = afterAnki && !origin.isVisible && origin.model.isClosed && origin.sessionsEnded == 1
        NSLog("PROBE outside-click-dismisses-after-anki-closes \(released ? "PASS" : "FAIL") click delivered=\(afterAnki)")
    }

    /// Send through NSApplication so the local monitor sees the event before the receiver.
    private func clickOutsideTranslations(_ panels: PopupPanelController...) async -> Bool {
        guard let visible = NSScreen.main?.visibleFrame else { return false }
        let other = NSWindow(
            contentRect: NSRect(x: visible.maxX - 140, y: visible.minY + 30, width: 120, height: 60),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        other.isReleasedWhenClosed = false
        other.title = "Translation outside-click probe"
        let receiver = ProbeOutsideClickView()
        other.contentView = receiver
        defer { other.close() }
        _ = await makeKey(other)
        let point = receiver.convert(NSPoint(x: 20, y: 20), to: nil)
        guard Self.sendMouseDown(to: other, at: point),
              let position = receiver.mouseDownLocation else { return false }
        return panels.compactMap(\.window).allSatisfy { !$0.frame.contains(position) }
    }

    private static func sendMouseDown(to window: NSWindow, at point: NSPoint) -> Bool {
        func mouseEvent(_ type: NSEvent.EventType) -> NSEvent? {
            NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0
            )
        }
        guard let down = mouseEvent(.leftMouseDown), down.window === window,
              let up = mouseEvent(.leftMouseUp) else { return false }
        NSApp.postEvent(up, atStart: false)
        NSApp.sendEvent(down)
        return true
    }

    private func probeHistoryNestedSelection() async {
        guard let delegate else { return }
        delegate.showHistory()
        guard let window = delegate.snapshotWindow(id: "history") else { return }
        defer { window.close() }
        await waitUntil(timeout: 5) { !delegate.model.history.isEmpty }
        window.makeKeyAndOrderFront(nil)
        try? await Task.sleep(for: .milliseconds(180))
        guard let table = Self.firstView(ofType: NSTableView.self, in: window.contentView),
              table.numberOfRows > 0
        else {
            NSLog("PROBE history-nested-selection SKIP no History rows")
            return
        }
        defer { table.deselectAll(nil) }
        let row = table.rect(ofRow: 0)
        let topLine = NSPoint(x: row.minX + 24, y: table.isFlipped ? row.minY + 10 : row.maxY - 10)
        Self.click(at: table.convert(topLine, to: nil), count: 2, in: window)
        try? await Task.sleep(for: .milliseconds(200))
        guard let text = await SelectionCapture.localSelection(in: window) else {
            NSLog("PROBE history-nested-selection SKIP synthetic word selection was not available")
            return
        }
        let previous = delegate.snapshotPopup
        delegate.snapshotHotKeyPress { text }
        let nested = delegate.snapshotPopup
        await waitUntil(timeout: 10) { !nested.model.state.loading }
        let passed = nested !== previous && nested.model.state.originalText == text && window.isVisible
        NSLog("PROBE history-nested-selection \(passed ? "PASS" : "FAIL")")
        if nested !== previous { nested.dismiss() }
    }

    private static func postClick(at point: NSPoint, count: Int, in window: NSWindow) {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            if let event = NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: count, pressure: 1
            ) {
                NSApp.postEvent(event, atStart: false)
            }
        }
    }

    /// Page Down, End, Space and Home on a capped body, sent to the panel as the window
    /// server would deliver them to the key window.
    private func probeKeyboardScroll() async {
        // The Esc probes before this one closed the session, and a lookup still running
        // then was cancelled with its state frozen at "loading": look it up afresh, so the
        // body is the finished, capped entry this probe needs.
        if let delegate, delegate.snapshotModel.state.loading || !delegate.snapshotModel.state.hasTranslation {
            delegate.snapshotPresent(text: "bank")
            await waitUntil(timeout: 45) { !delegate.snapshotModel.state.loading }
            try? await Task.sleep(for: .milliseconds(400))
        }
        await probe("keyboard-scroll") { panel in
            guard let delegate = self.delegate else { return (false, "no delegate") }
            let popup = delegate.snapshotPopup
            guard popup.bodyScrolls, let scroll = popup.bodyScrollView else {
                let s = delegate.snapshotModel.state
                return (false, "body not capped (bodyScrolls=\(popup.bodyScrolls)); nothing to scroll; state “\(s.originalText)” loading=\(s.loading) translation=\(s.hasTranslation) error=\(delegate.snapshotModel.lastError ?? "-") frame=\(panel.frame)")
            }
            // Scrolling is under test, not dismissal: focus taken from outside (a sibling
            // run, the user) during the key presses must not hide the panel.
            @MainActor func offset() -> CGFloat { scroll.contentView.bounds.minY }
            @MainActor func press(_ code: UInt16, _ characters: String) async {
                panel.sendEvent(Self.key(code, characters, in: panel))
                try? await Task.sleep(for: .milliseconds(120))
            }
            let top = offset()
            await press(121, "\u{F72D}")  // Page Down
            let paged = offset()
            let indicatorVisible = scroll.hasVerticalScroller && scroll.verticalScroller?.isHidden == false
            await press(119, "\u{F72B}")  // End
            let end = offset()
            await press(115, "\u{F729}")  // Home
            let home = offset()
            await press(49, " ")  // Space
            let spaced = offset()
            await press(115, "\u{F729}")
            let flipped = scroll.documentView?.isFlipped ?? true
            let down: (CGFloat, CGFloat) -> Bool = { flipped ? $1 > $0 + 1 : $1 < $0 - 1 }
            let passed = down(top, paged) && (down(paged, end) || abs(paged - end) < 1) && abs(home - top) < 1
                && down(top, spaced) && panel.isVisible && !indicatorVisible
            return (
                passed,
                String(format: "top=%.0f pageDown=%.0f end=%.0f home=%.0f space=%.0f flipped=%@ visible=%@ indicatorVisible=%@",
                       top, paged, end, home, spaced, "\(flipped)", "\(panel.isVisible)", "\(indicatorVisible)")
            )
        }
    }

    /// ↑/↓ move the highlight through the enabled footer rows; Return runs the highlighted
    /// one. Return is pressed only on New Examples: Copy Translation would write to the
    /// user's real pasteboard.
    private func probeFooterArrows() async {
        await probe("footer-arrow-keys") { panel in
            guard let delegate = self.delegate else { return (false, "no delegate") }
            let popup = delegate.snapshotPopup
            let rows = PopupFooter.rows(for: delegate.snapshotModel).map { ($0.row, $0.enabled) }
            @MainActor func press(_ code: UInt16, _ characters: String) async -> PopupFooterRow? {
                panel.sendEvent(Self.key(code, characters, in: panel))
                try? await Task.sleep(for: .milliseconds(80))
                return popup.highlightedRow
            }
            var expected: PopupFooterRow? = nil
            var trail: [String] = []
            var passed = popup.highlightedRow == nil
            for (code, chars, step) in [(125, "\u{F701}", 1), (125, "\u{F701}", 1), (126, "\u{F700}", -1), (125, "\u{F701}", 1)] {
                expected = PopupFooterNavigation.move(from: expected, step: step, rows: rows)
                let got = await press(UInt16(code), chars)
                trail.append(got?.rawValue ?? "none")
                passed = passed && got == expected
            }
            let skipsDisabled = rows.filter { !$0.1 }.allSatisfy { disabled in !trail.contains(disabled.0.rawValue) }
            passed = passed && skipsDisabled && expected != nil
            var activated = "not pressed"
            if popup.highlightedRow == .newExamples {
                panel.sendEvent(Self.key(36, "\r", in: panel))
                try? await Task.sleep(for: .milliseconds(150))
                activated = popup.lastActivatedRow?.rawValue ?? "none"
                passed = passed && popup.lastActivatedRow == .newExamples
            }
            let enabled = rows.map { "\($0.0.rawValue)=\($0.1 ? "on" : "off")" }.joined(separator: ",")
            return (passed, "rows[\(enabled)] highlight ↓↓↑↓ → \(trail.joined(separator: "→")) return→\(activated)")
        }
    }

    /// VoiceOver hears each footer row's shortcut: the glyphs are hidden from it, so the
    /// row's hint carries the shortcut in words (or why the row is disabled).
    ///
    /// SwiftUI builds its accessibility elements only for a connected assistive client;
    /// without one the walk finds no rows and the probe says SKIP (the words themselves
    /// are covered by `PopupSpeechTests.shortcutsAreSpokenAsWords`).
    private func probeFooterAccessibility() async {
        guard let delegate else { return }
        delegate.snapshotHidePopup()
        delegate.snapshotReshowPopup()
        try? await Task.sleep(for: .milliseconds(300))
        guard let panel = delegate.snapshotPopupWindow else { return }
        var found: [String: String] = [:]
        let titles = PopupFooter.rows(for: delegate.snapshotModel).map(\.title)
        // From the window down, through AppKit views and SwiftUI's own elements.
        var stack: [Any] = [panel]
        var visited = 0
        while let next = stack.popLast(), visited < 4000 {
            visited += 1
            if let view = next as? NSView { stack.append(contentsOf: view.subviews) }
            guard let element = next as? NSAccessibilityProtocol else { continue }
            if let label = element.accessibilityLabel(), titles.contains(label) {
                found[label] = element.accessibilityHelp() ?? ""
            }
            stack.append(contentsOf: element.accessibilityChildren() ?? [])
        }
        guard !found.isEmpty else {
            NSLog("PROBE footer-accessibility-hints SKIP no SwiftUI accessibility elements without an assistive client (\(visited) AppKit elements walked)")
            return
        }
        let copy = found[PopupFooterRow.copyTranslation.title]
        let examples = found[PopupFooterRow.newExamples.title] ?? found["Find Examples"]
        let passed = copy == "Shift-Command-C" && (examples == nil || examples == "Command-R")
        let listed = found.sorted { $0.key < $1.key }.map { "\($0.key)=“\($0.value)”" }.joined(separator: ", ")
        NSLog("PROBE footer-accessibility-hints \(passed ? "PASS" : "FAIL") \(listed)")
    }

    /// An empty hotkey and a separate announcement both leave an open Anki draft and its
    /// originating translation alone. The announcement never takes key focus.
    private func probeAnnouncementOverAnki() async {
        guard let delegate else { return }
        delegate.snapshotPresent(text: "serendipity")
        let popup = delegate.snapshotPopup
        await waitUntil(timeout: 25) { !popup.model.state.loading }
        delegate.snapshotOpenAnkiFromPopup()
        try? await Task.sleep(for: .milliseconds(450))
        await waitUntil(timeout: 20) { Self.ankiSettled(popup.model) }
        guard let window = delegate.snapshotWindow(id: "anki"), window.isVisible else {
            NSLog("PROBE announcement-keeps-lookup FAIL Add to Anki did not open")
            return
        }
        let original = popup.model.state
        let draft = popup.model.ankiNoteSource
        var captures = 0
        delegate.snapshotHotKeyPress { captures += 1; return nil }
        let keptExpanded = delegate.snapshotPopup === popup && popup.isVisible && !popup.isCompact
        delegate.snapshotAnnounce("No text selected.", level: .info)
        let announcement = delegate.snapshotPopup
        let held = captures == 1 && keptExpanded && announcement.showingAnnouncement && announcement.isVisible
            && !announcement.isKey && window.isVisible && popup.isVisible
            && popup.model.state == original && popup.model.ankiNoteSource == draft
        NSLog("PROBE announcement-keeps-lookup \(held ? "PASS" : "FAIL")")
        window.close()
        delegate.snapshotHidePopup()
    }

    /// A warning announcement (4 s) never shows an empty panel: sampled every 100 ms, the
    /// panel is never on screen without its banner. Then the guard itself: a banner that
    /// goes away early takes the panel with it.
    private func probeNoEmptyGlass() async {
        guard let delegate else { return }
        // Only the announcement's own timer and the empty-panel guard may end it here: a
        // click anywhere on the screen (the user, a sibling run) would dismiss it early.
        delegate.snapshotHidePopup()
        delegate.snapshotAnnounce("⌥⌘T is already taken by another app.", level: .warning)
        let popup = delegate.snapshotPopup
        popup.suspendsAnnouncementOutsideClick = true
        defer { popup.suspendsAnnouncementOutsideClick = false }
        let start = Date()
        var emptySamples = 0
        var samples = 0
        while Date().timeIntervalSince(start) < 5 {
            try? await Task.sleep(for: .milliseconds(100))
            let visible = delegate.snapshotPopupWindow?.isVisible ?? false
            if !visible { break }
            samples += 1
            if popup.announcement == nil { emptySamples += 1 }
        }
        let lasted = Date().timeIntervalSince(start)
        let timed = emptySamples == 0 && popup.lastHideReason == .announcementEnded && lasted > 3.5
        NSLog("PROBE announcement-no-empty-glass \(timed ? "PASS" : "FAIL") warning shown %.1fs, samples=\(samples) emptySamples=\(emptySamples) reason=\(Self.name(popup.lastHideReason))", lasted)

        delegate.snapshotAnnounce("No text selected.", level: .info)
        try? await Task.sleep(for: .milliseconds(300))
        popup.announcement = nil
        try? await Task.sleep(for: .milliseconds(300))
        let visible = delegate.snapshotPopupWindow?.isVisible ?? false
        let guarded = !visible && popup.lastHideReason == .announcementEnded
        NSLog("PROBE empty-panel-hides \(guarded ? "PASS" : "FAIL") announcement cleared early → visible=\(visible) reason=\(Self.name(popup.lastHideReason))")
        delegate.snapshotHidePopup()
    }

    /// Results and banners are posted to VoiceOver (whether it speaks them needs VoiceOver
    /// running; the post is what the app controls).
    private func probeSpoken() {
        guard let delegate else { return }
        let spoken = delegate.model.spokenAnnouncements
        let lookup = spoken.contains { $0.hasPrefix("bank: ") }
        let announced = spoken.contains("No text selected.")
        let last = spoken.suffix(4).map { "“\($0.prefix(40))”" }.joined(separator: ", ")
        NSLog("PROBE voiceover-announcements \(lookup && announced ? "PASS" : "FAIL") lookup=\(lookup) announcement=\(announced) last: \(last)")
    }

    /// Show the panel again, wait for it to be key, run `check`; retry when an outside
    /// focus change got in the way.
    private func probe(_ name: String, _ check: (NSWindow) async -> (Bool, String)) async {
        guard let delegate else { return }
        var detail = ""
        for attempt in 1...3 {
            delegate.snapshotHidePopup()
            delegate.snapshotReshowPopup()
            try? await Task.sleep(for: .milliseconds(250))
            guard let panel = delegate.snapshotPopupWindow else { break }
            guard panel.isKeyWindow else {
                detail = "attempt=\(attempt) panel not key before the probe (focus taken from outside)"
                NSLog("[snapshot] probe \(name) retry: \(detail)")
                continue
            }
            let (passed, result) = await check(panel)
            detail = "\(result) attempt=\(attempt)"
            if passed {
                NSLog("PROBE \(name) PASS \(detail)")
                return
            }
            NSLog("[snapshot] probe \(name) retry: \(detail)")
        }
        NSLog("PROBE \(name) FAIL \(detail)")
    }

    private static func escape(for window: NSWindow) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: TranslationPanel.escapeKeyCode
        )!
    }

    private static func name(_ reason: PopupHideReason?) -> String { reason?.rawValue ?? "none" }

    private func write(_ window: NSWindow, _ name: String) {
        stopIfScreenLocked("before \(name)")
        WindowSnapshot.write(window, to: output.appendingPathComponent("\(name).png"))
    }

    static func largestScrollView(in view: NSView?) -> NSScrollView? {
        guard let view else { return nil }
        var best: NSScrollView?
        var stack = [view]
        while let next = stack.popLast() {
            if let scroll = next as? NSScrollView,
               (scroll.documentView?.frame.height ?? 0) > (best?.documentView?.frame.height ?? 0) {
                best = scroll
            }
            stack.append(contentsOf: next.subviews)
        }
        return best
    }

    private static func firstView<T: NSView>(ofType type: T.Type, in root: NSView?) -> T? {
        var stack = [root].compactMap { $0 }
        while !stack.isEmpty {
            let next = stack.removeFirst()
            if let match = next as? T { return match }
            stack.append(contentsOf: next.subviews)
        }
        return nil
    }

    /// The search field SwiftUI's `.searchable` put into the window's toolbar.
    private static func searchField(in window: NSWindow) -> NSSearchField? {
        if let item = window.toolbar?.items.lazy.compactMap({ $0 as? NSSearchToolbarItem }).first {
            return item.searchField
        }
        var stack = [window.contentView?.superview].compactMap { $0 }
        while let next = stack.popLast() {
            if let field = next as? NSSearchField { return field }
            stack.append(contentsOf: next.subviews)
        }
        return nil
    }

    /// Replaces the field's text through its field editor, the way typing does, so the
    /// view hears about it exactly as it would from the keyboard.
    private static func type(_ text: String, into field: NSSearchField, of window: NSWindow) {
        window.makeFirstResponder(field)
        guard let editor = field.currentEditor() as? NSTextView else { return }
        editor.selectAll(nil)
        if text.isEmpty {
            editor.deleteBackward(nil)
        } else {
            editor.insertText(text, replacementRange: editor.selectedRange())
        }
    }

    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        // Let a state change that was just requested land before testing it.
        try? await Task.sleep(for: .milliseconds(150))
        while !condition() && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    static func slug(_ text: String) -> String {
        let cleaned = text.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" }
        return String(String(cleaned).split(separator: "-").joined(separator: "-").prefix(24))
    }
}

@MainActor
private final class WindowResizeSamples: NSObject {
    private(set) var frames: [NSRect]

    init(_ window: NSWindow) {
        frames = [window.frame]
    }

    @objc func record(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        frames.append(window.frame)
    }
}

@MainActor
private final class CompactPresentationGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false

    var isWaiting: Bool { continuation != nil }

    func pause() async {
        guard !released else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

private final class ProbeOutsideClickView: NSView {
    private(set) var mouseDownLocation: NSPoint?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        mouseDownLocation = window?.convertPoint(toScreen: event.locationInWindow)
    }
}

/// Another window of ours that takes key focus without activating the app, standing in
/// for Add to Anki / History / Settings in the focus-rule probe.
private final class ProbeKeyPanel: NSPanel {
    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 120, height: 60),
            styleMask: [.nonactivatingPanel, .titled],
            backing: .buffered,
            defer: false
        )
        level = .popUpMenu
        isReleasedWhenClosed = false
    }

    override var canBecomeKey: Bool { true }
}

/// A window of our own behind the translation panel during popup scenes: a desktop
/// picture with a document page on it, so the captured glass shows what it would over a
/// real screen. It is captured together with the panel as one composited image.
@MainActor
final class PopupBackdrop {
    private var window: NSWindow?
    private static let margin: CGFloat = 44
    private static let captureMargin: CGFloat = 28

    private typealias ArrayCapture = @convention(c) (CGRect, CFArray, UInt32) -> Unmanaged<CGImage>?

    /// `CGWindowListCreateImageFromArray`, obsoleted in the SDK like its sibling but
    /// still answering at runtime for the calling process's own windows.
    private static let capture: ArrayCapture? = {
        guard let symbol = dlsym(dlopen(nil, RTLD_NOW), "CGWindowListCreateImageFromArray") else { return nil }
        return unsafeBitCast(symbol, to: ArrayCapture.self)
    }()

    /// Cover the largest panel that can open with its top-left corner at `topLeft`.
    func cover(topLeft: CGPoint) {
        let size = CGSize(width: PopupLayout.wideWidth, height: PopupLayout.maxHeight)
        let panelArea = CGRect(x: topLeft.x, y: topLeft.y - size.height, width: size.width, height: size.height)
        show(frame: panelArea.insetBy(dx: -Self.margin, dy: -Self.margin), panel: nil)
    }

    func place(around panel: NSWindow) {
        show(frame: panel.frame.insetBy(dx: -Self.margin, dy: -Self.margin), panel: panel)
    }

    func covers(_ frame: CGRect) -> Bool {
        guard let window, window.isVisible else { return false }
        return window.frame.contains(frame.insetBy(dx: -Self.captureMargin, dy: -Self.captureMargin))
    }

    private func show(frame: CGRect, panel: NSWindow?) {
        let window = self.window ?? makeWindow()
        window.appearance = NSApp.appearance
        window.setFrame(frame, display: true)
        window.contentView = NSHostingView(
            rootView: BackdropView(documentWidth: Self.margin + PopupLayout.narrowWidth * 0.62)
        )
        if let panel {
            window.order(.below, relativeTo: panel.windowNumber)
        } else {
            window.orderFrontRegardless()
        }
    }

    func close() {
        window?.orderOut(nil)
    }

    enum WriteResult { case written, blank, failed }

    @discardableResult
    func write(panel: NSWindow, to url: URL) -> WriteResult {
        guard window != nil, Self.capture != nil else {
            NSLog("[snapshot] no composited capture for \(url.lastPathComponent); panel alone")
            return WindowSnapshot.write(panel, to: url) ? .written : .failed
        }
        guard let image = composite(panel: panel, framing: panel.frame) else {
            NSLog("[snapshot] could not capture \(url.lastPathComponent)")
            return .failed
        }
        let bitmap = NSBitmapImageRep(cgImage: image)
        if Self.isBlank(bitmap) { return .blank }
        guard let data = bitmap.representation(using: .png, properties: [:]) else {
            NSLog("[snapshot] could not encode \(url.lastPathComponent)")
            return .failed
        }
        do {
            try data.write(to: url)
            NSLog("[snapshot] wrote \(url.lastPathComponent) \(image.width)x\(image.height) panel \(Int(panel.frame.width))x\(Int(panel.frame.height))")
            return .written
        } catch {
            NSLog("[snapshot] write failed: \(error)")
            return .failed
        }
    }

    func composite(panel: NSWindow, framing: CGRect) -> CGImage? {
        guard let window, let capture = Self.capture else { return nil }
        // Global display coordinates: origin at the top-left of the primary screen.
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let area = framing.insetBy(dx: -Self.captureMargin, dy: -Self.captureMargin)
        let rect = CGRect(x: area.minX, y: primaryHeight - area.maxY, width: area.width, height: area.height)
        // Front to back.
        var ids: [UnsafeRawPointer?] = [panel.windowNumber, window.windowNumber].map {
            UnsafeRawPointer(bitPattern: UInt($0))
        }
        guard let array = CFArrayCreate(nil, &ids, ids.count, nil) else { return nil }
        return capture(rect, array, 0)?.takeRetainedValue()
    }

    /// One colour at the centre, the corners and the text column: nothing was composited.
    fileprivate static func isBlank(_ bitmap: NSBitmapImageRep) -> Bool {
        let w = bitmap.pixelsWide, h = bitmap.pixelsHigh
        guard w > 4, h > 4 else { return true }
        let points = [(w / 2, h / 2), (2, 2), (w - 3, h - 3), (w / 4, h / 2), (w / 2, h / 4), (3 * w / 4, 3 * h / 4)]
        let colors = points.compactMap { bitmap.colorAt(x: $0.0, y: $0.1) }
        guard let first = colors.first else { return true }
        return colors.allSatisfy { $0 == first }
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        window.level = .popUpMenu
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.hasShadow = false
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]
        self.window = window
        return window
    }
}

private struct BackdropView: View {
    let documentWidth: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    private var picture: NSImage? {
        let folder = "/System/Library/Desktop Pictures/.thumbnails/"
        let names = colorScheme == .dark
            ? ["Sonoma Dark.heic", "Big Sur Dark.heic", "Big Sur Coastline.heic"]
            : ["Sonoma Light.heic", "Big Sur Coastline.heic"]
        return names.lazy.compactMap { NSImage(contentsOfFile: folder + $0) }.first
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let picture {
                Image(nsImage: picture).resizable().aspectRatio(contentMode: .fill)
            } else {
                LinearGradient(colors: [.blue, .purple], startPoint: .top, endPoint: .bottom)
            }
            VStack(alignment: .leading, spacing: 12) {
                Text("Quarterly Review").font(.title2.weight(.semibold))
                ForEach(0..<8, id: \.self) { index in
                    Text(Self.paragraphs[index % Self.paragraphs.count]).font(.body)
                }
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 24)
            .padding(.top, 18)
            .frame(width: documentWidth, alignment: .topLeading)
            .frame(maxHeight: .infinity, alignment: .top)
            .background(Color(nsColor: .textBackgroundColor))
            .clipped()
        }
        .clipped()
    }

    private static let paragraphs = [
        "The committee postponed its decision until the auditors had reviewed every account. Several members asked for the figures to be restated before the next meeting.",
        "Revenue grew in every region except the north, where the new warehouse opened late. The board expects the gap to close by the end of the year.",
        "A chance find in the archive turned up the original contracts, which settles the question of who owns the river bank.",
        "Staff went through the ledgers line by line; nothing was set aside without a note explaining why.",
    ]
}
