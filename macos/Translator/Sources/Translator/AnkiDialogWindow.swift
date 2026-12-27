import AppKit

@MainActor
final class AnkiDialogWindow: MemoryEditorWindow {
    init(contentRect: CGRect, styleMask: NSWindow.StyleMask) {
        super.init(contentRect: contentRect, styleMask: styleMask, backing: .buffered, defer: false)
        level = .floating
        hidesOnDeactivate = false

        standardWindowButton(.closeButton)?.isHidden = true
        standardWindowButton(.miniaturizeButton)?.isHidden = true
        standardWindowButton(.zoomButton)?.isHidden = true

        let closeButton = NSButton(frame: CGRect(x: 4, y: 0, width: 24, height: 24))
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))
        closeButton.imagePosition = .imageOnly
        closeButton.contentTintColor = .secondaryLabelColor
        closeButton.isBordered = false
        closeButton.target = self
        closeButton.action = #selector(performClose(_:))
        closeButton.setAccessibilityLabel("Close Add to Anki")
        closeButton.toolTip = "Close Add to Anki (⌘W)"

        let accessory = NSTitlebarAccessoryViewController()
        accessory.view = NSView(frame: CGRect(x: 0, y: 0, width: 36, height: 24))
        accessory.view.addSubview(closeButton)
        accessory.layoutAttribute = .right
        addTitlebarAccessoryViewController(accessory)
    }

    // File > Close and the title bar button share the same action even though the
    // standard close button is hidden.
    override func performClose(_ sender: Any?) {
        guard delegate?.windowShouldClose?(self) != false else { return }
        close()
    }

    override func sendEvent(_ event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if event.type == .keyDown, event.keyCode == 53, modifiers.isEmpty, attachedSheet == nil {
            performClose(self)
            return
        }
        super.sendEvent(event)
    }
}
