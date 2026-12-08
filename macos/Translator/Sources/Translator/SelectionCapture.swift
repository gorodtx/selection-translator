import AppKit
import ApplicationServices
import TranslatorCore

/// Reads the text the user has selected in whatever app is frontmost.
///
/// Two paths, in order of politeness:
/// 1. Accessibility — ask the focused element for `AXSelectedText`. Needs the Accessibility
///    grant, reads nothing else, and never touches the pasteboard.
/// 2. Synthetic ⌘C — save the pasteboard, copy, wait for `changeCount` to move, read, then
///    put the user's own pasteboard back. Also needs the Accessibility grant to post events.
@MainActor
enum SelectionCapture {
    static let copySettleTimeout: TimeInterval = 0.3

    static var isTrusted: Bool {
        // macOS's trust check is authoritative. Some AX requests can succeed without
        // this app's grant (for example when inspecting itself); that is not permission
        // to read another app's selection or post a copy keystroke.
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: false] as CFDictionary
        let granted = AXIsProcessTrustedWithOptions(options)
        let report = "granted=\(granted)"
        if report != lastTrustReport {
            lastTrustReport = report
            NSLog("[translator] accessibility %@ bundle=%@", report, Bundle.main.bundleURL.path)
        }
        return granted
    }

    private static var lastTrustReport: String?

    /// Ask macOS from an explicit setup or shortcut action.
    @discardableResult
    static func requestTrust() -> Bool {
        guard !AppDefaults.isIsolated else { return false }
        if isTrusted { return true }
        PermissionPrompt.accessibility.record(in: AppDefaults.store)
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    /// Request the only system permission required for the shortcut on the first normal
    /// launch. Isolated tests must never raise a host permission dialog; a refusal must
    /// not produce a new prompt on every launch. Explicit setup/shortcut actions can
    /// still request it later.
    static func requestInitialTrust() {
        guard !AppDefaults.isIsolated,
              !PermissionPrompt.accessibility.wasRequested(in: AppDefaults.store) else { return }
        requestTrust()
    }

    static func openAccessibilitySettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        NSWorkspace.shared.open(url)
    }

    enum Source {
        case local(NSWindow)
        case external(pid_t?)
    }

    /// Pin the source during the hot-key callback, before the task can suspend.
    static var source: Source {
        if let window = NSApp.keyWindow, window.isKeyWindow { return .local(window) }
        return .external(NSWorkspace.shared.frontmostApplication?.processIdentifier)
    }

    static func currentSelection(from source: Source) async throws -> String? {
        try Task.checkCancellation()
        guard !copying else { throw CancellationError() }
        switch source {
        case let .local(window):
            guard window.isKeyWindow else { throw CancellationError() }
            let text = await localSelection(in: window, valid: { window.isKeyWindow })
            guard window.isKeyWindow else { throw CancellationError() }
            try Task.checkCancellation()
            return text
        case let .external(pid):
            guard let pid, isTrusted else { return nil }
            let text = await accessibilitySelection(from: pid)
            // Focus can change while a source is answering AX or supplying pasteboard data.
            func stillFocused() -> Bool {
                NSWorkspace.shared.frontmostApplication?.processIdentifier == pid && NSApp.keyWindow?.isKeyWindow != true
            }
            try Task.checkCancellation()
            guard stillFocused(), !copying else { throw CancellationError() }
            if let text { return text }
            let copied = await captureCopy(valid: stillFocused) { sendCommandC() }
            try Task.checkCancellation()
            guard stillFocused() else { throw CancellationError() }
            return copied
        }
    }

    static func localSelection(in window: NSWindow, valid: () -> Bool = { true }) async -> String? {
        guard let responder = window.firstResponder else { return nil }
        if let view = responder as? NSTextView {
            let text = view.string as NSString
            let selected = view.selectedRange()
            guard selected.length > 0, selected.location <= text.length,
                  selected.length <= text.length - selected.location else { return nil }
            let value = text.substring(with: selected).trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        }
        // SwiftUI selectable text and List copy use the responder chain. They don't
        // require Accessibility or a synthetic event when the window belongs to us.
        return await captureCopy(valid: valid) { responder.tryToPerform(#selector(NSText.copy(_:)), with: window) }
    }

    // MARK: - Accessibility

    @concurrent
    nonisolated private static func accessibilitySelection(from pid: pid_t) async -> String? {
        let system = AXUIElementCreateSystemWide()
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let element = focused, CFGetTypeID(element) == AXUIElementGetTypeID()
        else { return nil }
        let focusedElement = unsafeDowncast(element as AnyObject, to: AXUIElement.self)
        var owner: pid_t = 0
        guard AXUIElementGetPid(focusedElement, &owner) == .success, owner == pid else { return nil }
        var selected: CFTypeRef?
        guard AXUIElementCopyAttributeValue(focusedElement, kAXSelectedTextAttribute as CFString, &selected) == .success,
              let value = selected as? String
        else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: - Pasteboard fallback

    private static var copying = false

    static func captureCopy(on pasteboard: NSPasteboard = .general, valid: () -> Bool = { true },
                            _ copy: () -> Bool) async -> String? {
        guard !copying, !Task.isCancelled, valid() else { return nil }
        copying = true
        defer { copying = false }
        let before = pasteboard.changeCount
        let saved = snapshot(pasteboard)
        guard !Task.isCancelled, valid(), pasteboard.changeCount == before, copy() else { return nil }

        var captured: String?
        let deadline = ContinuousClock.now.advanced(by: .seconds(copySettleTimeout))
        while !Task.isCancelled && valid() {
            let copied = pasteboard.changeCount
            if copied != before {
                captured = pasteboard.string(forType: .string)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !Task.isCancelled, valid(), pasteboard.changeCount == copied else { return nil }
                restore(saved, to: pasteboard)
                break
            }
            guard ContinuousClock.now < deadline else { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        guard let captured, !captured.isEmpty else { return nil }
        return captured
    }

    private static func sendCommandC() -> Bool {
        guard let source = CGEventSource(stateID: .combinedSessionState) else { return false }
        // 8 == kVK_ANSI_C
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 8, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 8, keyDown: false)
        else { return false }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
        return true
    }

    private struct PasteboardSnapshot {
        var items: [[NSPasteboard.PasteboardType: Data]]
    }

    private static func snapshot(_ pasteboard: NSPasteboard) -> PasteboardSnapshot {
        var items: [[NSPasteboard.PasteboardType: Data]] = []
        for item in pasteboard.pasteboardItems ?? [] {
            var contents: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) { contents[type] = data }
            }
            if !contents.isEmpty { items.append(contents) }
        }
        return PasteboardSnapshot(items: items)
    }

    private static func restore(_ snapshot: PasteboardSnapshot, to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        guard !snapshot.items.isEmpty else { return }
        let items: [NSPasteboardItem] = snapshot.items.map { contents in
            let item = NSPasteboardItem()
            for (type, data) in contents { item.setData(data, forType: type) }
            return item
        }
        pasteboard.writeObjects(items)
    }

    /// Puts text on the general pasteboard (used by Copy all).
    static func writeToPasteboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
}
