import AppKit
import Carbon.HIToolbox
import SwiftUI
import TranslatorCore
import UniformTypeIdentifiers

/// A SwiftUI background view isn't normally in the first-responder chain. The
/// window redirects Continuity Camera's image-only service to its visible editor.
@MainActor
class MemoryEditorWindow: NSWindow {
    override func validRequestor(forSendType sendType: NSPasteboard.PasteboardType?,
                                 returnType: NSPasteboard.PasteboardType?) -> Any? {
        if sendType == nil, let returnType, NSImage.imageTypes.contains(returnType.rawValue),
           let contentView, let receiver = findReceiver(in: contentView) { return receiver }
        return super.validRequestor(forSendType: sendType, returnType: returnType)
    }

    private func findReceiver(in view: NSView) -> AnkiImagePaste.MonitorView? {
        if let receiver = view as? AnkiImagePaste.MonitorView, receiver.receive != nil { return receiver }
        return view.subviews.lazy.compactMap { self.findReceiver(in: $0) }.first
    }
}

/// Keeps ⌘V local to the form's window. Editable fields still get native text paste.
struct AnkiImagePaste: NSViewRepresentable {
    var isEnabled: Bool
    var receive: (Data?) -> Void

    func makeNSView(context: Context) -> MonitorView { MonitorView() }

    func updateNSView(_ view: MonitorView, context: Context) {
        view.receive = isEnabled ? receive : nil
    }

    final class MonitorView: NSView {
        var receive: ((Data?) -> Void)?
        private var monitor: Any?

        override func validRequestor(forSendType sendType: NSPasteboard.PasteboardType?,
                                     returnType: NSPasteboard.PasteboardType?) -> Any? {
            if sendType == nil, receive != nil, let returnType, NSImage.imageTypes.contains(returnType.rawValue) { return self }
            return super.validRequestor(forSendType: sendType, returnType: returnType)
        }

        @objc(readSelectionFromPasteboard:)
        func readSelection(from pasteboard: NSPasteboard) -> Bool {
            let types = AnkiImageAttachment.formats.map { NSPasteboard.PasteboardType($0.identifier) }
            guard let receive, let type = pasteboard.availableType(from: types),
                  let data = pasteboard.data(forType: type) else { return false }
            receive(data)
            return true
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                let handled = MainActor.assumeIsolated { self?.handlePaste(event) == true }
                return handled ? nil : event
            }
        }

        private func handlePaste(_ event: NSEvent) -> Bool {
            let modifiers = event.modifierFlags.intersection([.command, .shift, .control, .option])
            guard let receive, let window, (event.window ?? NSApp.keyWindow) === window, window.isKeyWindow,
                  modifiers == .command, !event.isARepeat
            else { return false }
            let character = event.charactersIgnoringModifiers?.lowercased()
            // Match the typed shortcut on alternative Latin layouts, with a physical
            // key fallback when the active input source uses a non-Latin alphabet.
            let localizedV = event.keyCode == kVK_ANSI_V && character?.utf8.contains { $0 > 127 } == true
            guard character == "v" || localizedV else { return false }

            let pasteboard = NSPasteboard.general
            let editable = (window.firstResponder as? NSTextView)?.isEditable == true
            if editable, pasteboard.availableType(from: [.string, .rtf, .rtfd, .html]) != nil { return false }
            if readSelection(from: pasteboard) { return true }
            // Inputs can still use the system's normal paste handling.
            if editable { return false }
            receive(nil)
            return true
        }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
    }
}
