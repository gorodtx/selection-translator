import AppKit
import SwiftUI
import TranslatorCore

@main
struct TranslatorApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            MenuBarContent(model: delegate.model, delegate: delegate)
        } label: {
            Image(nsImage: MenuBarArtwork.image)
                .renderingMode(.template)
                .accessibilityLabel("Translator")
        }
        .menuBarExtraStyle(.menu)
        .commands { WindowCommands(delegate: delegate) }
    }
}

/// SwiftPM emits a bare executable. Both app builders pack these optical PNGs into
/// Contents/Resources/MenuBar before signing, without an Xcode asset catalog.
@MainActor
private enum MenuBarArtwork {
    static let image: NSImage = {
        let size = NSSize(width: 28, height: 18)
        let image = NSImage(size: size)
        for suffix in ["", "@2x", "@3x"] {
            guard let url = Bundle.main.url(
                forResource: "TranslatorMenuBar\(suffix)",
                withExtension: "png",
                subdirectory: "MenuBar"
            ), let data = try? Data(contentsOf: url),
               let representation = NSBitmapImageRep(data: data) else {
                // A bare development executable has no manually packed resources.
                // Keep its menu accessible and make the missing bundle asset visible.
                NSLog("Translator: missing menu artwork representation %@", suffix)
                let fallback = NSImage(systemSymbolName: "character.bubble", accessibilityDescription: "Translator")!
                fallback.isTemplate = true
                return fallback
            }
            // Each bitmap represents the same logical dimensions, including @3x.
            representation.size = size
            image.addRepresentation(representation)
        }
        image.isTemplate = true
        return image
    }()
}

/// File > Close (⌘W) and Edit > Find (⌘F) for every window of the app.
///
/// SwiftUI's main menu for a menu bar app has Edit and Window menus but no File menu, so
/// ⌘W reached no window: Settings answered it with an override of its own, History and
/// Add to Anki beeped. One menu item is the Mac's way and covers every window. It is
/// declared here rather than added to `NSApp.mainMenu` by hand because SwiftUI rebuilds
/// that menu and drops what it did not make. The menu is never on screen (an accessory
/// app shows no menu bar of its own) but answers key equivalents while our window is key.
private struct WindowCommands: Commands {
    let delegate: AppDelegate

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("Close") { NSApp.keyWindow?.performClose(nil) }
                .keyboardShortcut("w")
        }
        CommandGroup(after: .textEditing) {
            // The key window's toolbar search field (History's), as ⌘F does in any Mac
            // window with one; nothing elsewhere.
            Button("Find…") { delegate.focusSearch(nil) }
                .keyboardShortcut("f")
        }
    }
}

private struct MenuBarContent: View {
    @Bindable var model: AppModel
    let delegate: AppDelegate

    var body: some View {
        // Only while something is missing: a working app's menu starts with its commands.
        if let status = model.connectionSummary {
            Text(status)
            Divider()
        }
        translateItem
        // A verb, and no ellipsis: it opens a list and asks nothing.
        Button("Show History") { delegate.showHistory() }
        Button("Memory Palace") { delegate.showMemoryPalace() }
        Divider()
        // An accessory app never shows its app menu, so About has to live here.
        Button("About Translator") { delegate.showAbout() }
        Button("Settings…") { delegate.showSettingsFromMenu() }
            .keyboardShortcut(",")
        Divider()
        Button("Quit Translator") { NSApplication.shared.terminate(nil) }
            .keyboardShortcut("q")
    }

    /// The global shortcut in the menu's own shortcut column, where the menu can express
    /// it; a key it cannot (a function key) goes after the title instead.
    @ViewBuilder
    private var translateItem: some View {
        let action = { delegate.translateSelection() }
        if let combo = model.hotKey, let shortcut = combo.menuShortcut {
            Button("Translate Selection", action: action)
                .keyboardShortcut(shortcut)
        } else if let combo = model.hotKey {
            Button("Translate Selection \(combo.displayString)", action: action)
        } else {
            Button("Translate Selection", action: action)
        }
    }
}

private extension KeyCombo {
    /// The same combination as a SwiftUI shortcut, when the key has an equivalent there.
    var menuShortcut: KeyboardShortcut? {
        let key: KeyEquivalent
        switch keyCode {
        case 36: key = .return
        case 48: key = .tab
        case 49: key = .space
        case 51: key = .delete
        case 53: key = .escape
        case 117: key = .deleteForward
        case 115: key = .home
        case 119: key = .end
        case 116: key = .pageUp
        case 121: key = .pageDown
        case 123: key = .leftArrow
        case 124: key = .rightArrow
        case 125: key = .downArrow
        case 126: key = .upArrow
        default:
            let name = KeyCombo.keyName(for: keyCode)
            guard name.count == 1, let character = name.lowercased().first else { return nil }
            key = KeyEquivalent(character)
        }
        var flags: EventModifiers = []
        if modifiers & KeyCombo.commandMask != 0 { flags.insert(.command) }
        if modifiers & KeyCombo.optionMask != 0 { flags.insert(.option) }
        if modifiers & KeyCombo.controlMask != 0 { flags.insert(.control) }
        if modifiers & KeyCombo.shiftMask != 0 { flags.insert(.shift) }
        return KeyboardShortcut(key, modifiers: flags)
    }
}

/// Owns everything AppKit: hot key, Services entry, the floating popup, auxiliary windows.
///
/// Windows are plain `NSWindow`s hosting SwiftUI rather than SwiftUI `Window` scenes,
/// because an accessory (menu-bar) app opens them from AppKit callbacks — a hot key, a
/// Services invocation — where SwiftUI's `openWindow` action is not reachable.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model: AppModel
    private let client: IPCClient
    private let hotKeys = HotKeyManager()
    private let captureHotKeys = HotKeyManager(signature: 0x54525343) // 'TRSC'
    private var presentingScreenCapturePermission = false
    private var screenCaptureContextRevision = 0
    private var screenCaptureWorkspaceObservers: [NSObjectProtocol] = []
    private lazy var screenCapture = ScreenCaptureSession(
        translate: { [weak self] text, point, level in self?.present(text: text, at: point, level: level) },
        dismissTranslation: { [weak self] id in self?.translationPanels[id]?.dismiss() },
        translationWindow: { [weak self] id in self?.translationPanels[id]?.window },
        cancelPendingRecall: { [weak self] in self?.cancelCompactReopen() },
        reportFailure: { [weak self] error, point in self?.reportScreenCaptureFailure(error, at: point) }
    )
    private var announceDismissal: Task<Void, Never>?
    private lazy var announcementPanel = PopupPanelController(model: TranslationModel(app: model))
    // The ID also records the order in which the windows opened.
    private var nextTranslationID = 0
    private var translationPanels: [Int: PopupPanelController] = [:]
    private var translationOrder: [Int] = []
    private var translationMouseMonitors: [Any] = []
    private var lastSuccessfulTranslation: (windowID: Int, entryID: Int)?
    private var pendingCompactLookup: TranslationModel?
    private var windows: [String: NSWindow] = [:]
    /// Dialogs that follow their content's size (see `present(id:…)`).
    private var contentSizeObservers: [String: NSKeyValueObservation] = [:]
    /// Windows whose content is rebuilt on every open drop it on close; History tells the
    /// model it is no longer on screen.
    private var closeObservers: [String: NSObjectProtocol] = [:]

    override init() {
        let client = IPCClient(socketPath: IPCClient.defaultSocketPath())
        self.client = client
        self.model = AppModel(client: client)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)   // menu-bar app: no Dock icon
        if let file = NSApp.mainMenu?.items.first(where: { $0.submenu?.items.contains(where: {
            $0.action == #selector(NSWindow.performClose(_:))
        }) == true })?.submenu {
            let camera = NSMenuItem(title: "Import from iPhone or iPad", action: nil, keyEquivalent: "")
            camera.identifier = NSMenuItem.importFromDeviceIdentifier
            file.addItem(camera)
        }
        observeScreenCaptureWorkspace()
        BackendBootstrap.shared.onFailure = { [weak self] message in
            self?.model.backendFailure = message
            self?.model.show(banner: message, level: .error)
            self?.showSettings(pane: .general)
        }
        Task { await BackendBootstrap.shared.start(socketPath: IPCClient.defaultSocketPath()) }
        // Snapshot runs must not claim the hot key or the Services entry: the installed
        // app may be running beside them, and a clash would put a banner in every image.
        if let dir = ProcessInfo.processInfo.environment["TRANSLATOR_DEBUG_SNAPSHOT"], !dir.isEmpty {
            model.start()
            SnapshotRunner(delegate: self, output: URL(fileURLWithPath: dir)).run()
            return
        }
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()

        model.loadStoredHotKey()
        // Know our own permission state from the start: the setup stages read it, and it
        // is recorded where the installer report can see it.
        model.refreshAccessibilityTrust()
        applyHotKey(model.hotKey)
        SelectionCapture.requestInitialTrust()
        openSetupIfUnfinished()
        model.start()
        openDebugTargets()
    }

    /// Development hooks, so the UI can be driven without a real selection:
    /// `TRANSLATOR_DEBUG_TEXT` opens the popup on that text, `TRANSLATOR_DEBUG_WINDOW`
    /// (`settings` | `history` | `anki`) opens one auxiliary window,
    /// `TRANSLATOR_DEBUG_CAPTURE` runs the real capture path.
    private func openDebugTargets() {
        let environment = ProcessInfo.processInfo.environment
        if let text = environment["TRANSLATOR_DEBUG_TEXT"], !text.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                self?.present(text: text)
            }
        }
        // The capture path is the only one that raises the Accessibility request, and it
        // normally needs a hot key press. Without this hook the grant cannot be asked for
        // from a launch, which is exactly what an unattended check has to do.
        if environment["TRANSLATOR_DEBUG_CAPTURE"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                self?.translateSelection()
            }
        }
        // Registering as a login item is a one-press action in Settings, and an
        // unattended check has no way to press it. Same reason as the capture hook.
        if let wanted = environment["TRANSLATOR_DEBUG_LOGIN"] {
            NSLog("[translator] login item before: \(LoginItem.state)")
            switch wanted {
            case "register":
                do { try LoginItem.enable() } catch { NSLog("[translator] register failed: \(error)") }
            case "unregister":
                do { try LoginItem.disable() } catch { NSLog("[translator] unregister failed: \(error)") }
            default: break
            }
            NSLog("[translator] login item after: \(LoginItem.state)")
            NSLog("[translator] bundle: \(Bundle.main.bundleURL.path)")
        }
        switch environment["TRANSLATOR_DEBUG_WINDOW"] {
        case "settings": DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.showSettings() }
        case "history": DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in self?.showHistory() }
        case "anki": DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in self?.showAnkiSheet() }
        default: break
        }
    }

    /// Edit > Find (see `WindowCommands`): the key window's toolbar search field, as ⌘F
    /// does in any Mac window with one.
    @objc func focusSearch(_ sender: Any?) {
        searchItem(in: NSApp.keyWindow)?.beginSearchInteraction()
    }

    private func searchItem(in window: NSWindow?) -> NSSearchToolbarItem? {
        window?.toolbar?.items.lazy.compactMap { $0 as? NSSearchToolbarItem }.first
    }

    func applicationWillTerminate(_ notification: Notification) {
        screenCaptureWorkspaceObservers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        screenCapture.stop()
        stopMonitoringTranslationClicks()
        cancelCompactReopen()
        for panel in translationPanels.values { panel.model.close() }
        BackendBootstrap.shared.stop()
        hotKeys.unregister()
        captureHotKeys.unregister()
        model.stop()
    }

    func applicationDidChangeScreenParameters(_ notification: Notification) {
        screenCaptureContextRevision &+= 1
        screenCapture.screenParametersDidChange()
    }

    private func observeScreenCaptureWorkspace() {
        let changes: [Notification.Name] = [
            NSWorkspace.activeSpaceDidChangeNotification,
            NSWorkspace.sessionDidResignActiveNotification,
            NSWorkspace.willSleepNotification,
            NSWorkspace.screensDidSleepNotification,
        ]
        let center = NSWorkspace.shared.notificationCenter
        screenCaptureWorkspaceObservers = changes.map { name in
            center.addObserver(forName: name, object: NSWorkspace.shared, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.screenCaptureContextRevision &+= 1
                    self.screenCapture.stop()
                }
            }
        }
    }

    // MARK: - Hot key & selection

    /// Registers the shortcut, or with nil (the user cleared it) registers none.
    func applyHotKey(_ combo: KeyCombo?) {
        // Snapshot runs must not claim a combination on the user's Mac; the harness
        // records what would have been registered instead.
        if let snapshotHotKeys {
            snapshotHotKeys(combo)
            return
        }
        defer { applyCaptureHotKey() }
        guard let combo else {
            hotKeys.unregister()
            model.shortcutRegistered = false
            return
        }
        if captureHotKeys.current == combo { captureHotKeys.unregister() }
        let registered = hotKeys.register(combo) { [weak self] in
            MainActor.assumeIsolated { self?.translateSelection() }
        }
        model.shortcutRegistered = registered
        if !registered {
            announce("\(combo.displayString) is already taken by another app.", level: .warning)
        }
    }

    private func applyCaptureHotKey() {
        guard ProcessInfo.processInfo.environment["TRANSLATOR_DEBUG_SNAPSHOT"]?.isEmpty != false else { return }
        guard let combo = model.captureHotKey, combo != model.hotKey else {
            captureHotKeys.unregister()
            model.captureShortcutRegistered = false
            return
        }
        model.captureShortcutRegistered = captureHotKeys.current == combo || captureHotKeys.register(combo) { [weak self] in
            MainActor.assumeIsolated { self?.beginScreenCapture() }
        }
    }

    private func beginScreenCapture() {
        guard !presentingScreenCapturePermission else { return }
        screenCapture.start(at: NSEvent.mouseLocation)
    }

    private func reportScreenCaptureFailure(_ error: Error, at point: CGPoint) {
        guard let failure = error as? ScreenCaptureFailure, case .permissionDenied = failure else {
            announce(error.localizedDescription, level: .warning, at: point)
            return
        }
        guard !AppDefaults.isIsolated, !presentingScreenCapturePermission else { return }
        presentingScreenCapturePermission = true
        defer { presentingScreenCapturePermission = false }

        let context = screenCaptureContextRevision
        let step = ScreenCapturePermission.advance(defaults: AppDefaults.store, confirm: { alreadyRequested in
            let alert = ScreenCapturePermission.alert(alreadyRequested: alreadyRequested)
            NSApp.activate()
            let response = alert.runModal()
            return response == .alertFirstButtonReturn && context == screenCaptureContextRevision
        }, requestAccess: CGRequestScreenCaptureAccess)
        guard context == screenCaptureContextRevision else { return }

        switch step {
        case .openSettings:
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                NSWorkspace.shared.open(url)
            }
        case .retryCapture:
            screenCapture.start(at: point)
        case .none:
            break
        }
    }

    func translateSelection() {
        let pointer = NSEvent.mouseLocation
        let source = SelectionCapture.source
        Task {
            do {
                let text = try await SelectionCapture.currentSelection(from: source)
                translateSelection(text: text, from: source, at: pointer)
            } catch is CancellationError {
                // Source focus moved before the Accessibility query completed.
            } catch {
                announce(model.message(for: error), level: .warning, at: pointer)
            }
        }
    }

    /// The hot key's work, with the capture passed in so the snapshot probes can press
    /// the key without reading (or copying from) the user's real selection.
    ///
    /// Capture before a new panel takes focus from the source window.
    private func translateSelection(
        text: String?, from source: SelectionCapture.Source, refreshTrust: Bool = true, at pointer: CGPoint
    ) {
        if refreshTrust { model.refreshAccessibilityTrust() }
        if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            presentSelection(text, from: source, at: pointer)
            return
        }
        let visible = translationOrder.reversed().compactMap { id in
            translationPanels[id].flatMap { $0.isVisible ? $0 : nil }
        }
        if !visible.isEmpty {
            let compact = visible.first { $0.isKey && $0.isCompact } ?? visible.first(where: \.isCompact)
            compact?.expandCompact()
            return
        }
        if let lastSuccessfulTranslation {
            reopenCompact(entryID: lastSuccessfulTranslation.entryID, at: pointer, from: source)
        } else if model.accessibilityTrusted || NSApp.keyWindow?.isKeyWindow == true {
            announce("No text selected.", level: .info, at: pointer)
        } else {
            SelectionCapture.requestTrust()
            showSettings(pane: .general)
        }
    }

    private func reopenCompact(entryID: Int, at pointer: CGPoint, from source: SelectionCapture.Source) {
        guard pendingCompactLookup == nil else { return }
        let level = TranslationWindowLevel.lookup(from: source, at: pointer)
        let lookup = TranslationModel(app: model)
        pendingCompactLookup = lookup
        Task { [weak self] in
            guard let self, self.pendingCompactLookup === lookup else { return }
            do {
                try await lookup.selectHistory(entryID)
                if let waitToPresent = self.snapshotAwaitCompactPresentation { await waitToPresent() }
                guard self.pendingCompactLookup === lookup else { return }
                self.pendingCompactLookup = nil
                let id = self.showPopup(lookup, at: pointer, compact: true, level: level)
                self.screenCapture.includeTranslation(id, from: source)
                self.model.speak(PopupSpeech.summary(for: lookup.state, error: nil, result: lookup.popupResult))
            } catch {
                guard self.pendingCompactLookup === lookup else { return }
                self.cancelCompactReopen()
                self.announce("Couldn’t reopen the last translation.", level: .warning, at: pointer)
            }
        }
    }

    private func cancelCompactReopen() {
        let lookup = pendingCompactLookup
        pendingCompactLookup = nil
        lookup?.close()
    }

    /// Show Settings on a launch where setup is not finished.
    ///
    /// A menu bar app with nothing on screen gives a new user nowhere to start, and the
    /// steps that make it work — a permission, a language pair, Anki — are all in
    /// Settings. Once the required steps are done it stops appearing, so it never
    /// becomes a nag; the flag remembers that across launches.
    private func openSetupIfUnfinished() {
        guard !AppDefaults.store.bool(forKey: Self.setupSeenKey) else { return }
        Task { @MainActor in
            // Give the backend its retry burst, so the stages show real state and not
            // "unknown" for everything.
            try? await Task.sleep(for: .seconds(2))
            model.refreshAccessibilityTrust()
            model.refreshLoginItem()
            await model.refreshAll()
            if model.setupPlan.isReady {
                AppDefaults.store.set(true, forKey: Self.setupSeenKey)
            } else {
                // The checklist is on the General pane.
                showSettings(pane: .general)
            }
        }
    }

    static let setupSeenKey = "setupCompleted"

    /// Say something to the user when there is no popup on screen to say it in.
    ///
    /// Banners render inside the popup, so raising one from the hot key — nothing
    /// selected, or a combination another app already owns — used to set state that
    /// nobody displayed: the key did nothing and said nothing. The panel comes up with
    /// the message and closes itself, since there is no translation to keep it open for.
    ///
    /// It never takes keyboard focus: the user is typing somewhere, and a message must not
    /// swallow the next keystrokes. A click anywhere or its timer closes it.
    ///
    /// The message is the panel's own, not the model's: the lookup and its error stay as
    /// they are underneath. Add to Anki reads that lookup, and wiping it for a message
    /// would close the window and lose the user's choices in it.
    private func announce(_ message: String, level: NotificationLevel, at pointer: CGPoint? = nil) {
        let duration: Duration = level == .info ? .seconds(2.5) : .seconds(4)
        model.speak(message)
        announcementPanel.show(
            width: PopupLayout.announcementWidth, at: pointer ?? NSEvent.mouseLocation,
            announcement: AppModel.BannerMessage(text: message, level: level),
            openAnki: {}, onDismiss: {}
        )
        announceDismissal?.cancel()
        announceDismissal = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.announcementPanel.hide(reason: .announcementEnded)
        }
    }

    /// Services entry point (declared as `NSServices` in Info.plist): zero permissions.
    @objc func translateSelection(
        _ pasteboard: NSPasteboard,
        userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString>?
    ) {
        guard let text = pasteboard.string(forType: .string), !text.isEmpty else {
            error?.pointee = "No text to translate." as NSString
            return
        }
        presentSelection(text, from: SelectionCapture.source, at: NSEvent.mouseLocation)
    }

    private func presentSelection(_ text: String, from source: SelectionCapture.Source, at point: CGPoint) {
        let level = TranslationWindowLevel.lookup(from: source, at: point)
        if let id = present(text: text, at: point, level: level) {
            screenCapture.includeTranslation(id, from: source)
        }
    }

    @discardableResult
    private func present(text: String, at pointer: CGPoint? = nil, level: NSWindow.Level = .floating) -> Int? {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return nil }
        let lookup = TranslationModel(app: model, text: text)
        lookup.prepareConnection()
        let id = showPopup(lookup, at: pointer ?? NSEvent.mouseLocation, level: level)
        Task { await lookup.translate(text) }
        return id
    }

    @discardableResult
    private func showPopup(
        _ lookup: TranslationModel, at pointer: CGPoint, compact: Bool = false, level: NSWindow.Level = .floating
    ) -> Int {
        cancelCompactReopen()
        announceDismissal?.cancel()
        announcementPanel.hide(reason: .announcementEnded)
        nextTranslationID += 1
        let id = nextTranslationID
        let panel = PopupPanelController(model: lookup)
        let width = PopupLayout.width(forQuery: lookup.state.originalText)
        let position = PopupLayout.nextPointer(
            pointer, width: width,
            visible: (NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main)?.visibleFrame,
            occupied: translationOrder.reversed().compactMap {
                guard let panel = translationPanels[$0], panel.isVisible else { return nil }
                return panel.window?.frame
            }
        )
        translationPanels[id] = panel
        lookup.openMemory = { [weak self, weak lookup] in
            guard let self, let lookup else { return }
            self.showMemory(lookup.makeEditor(), state: lookup.state)
        }
        translationOrder.append(id)
        panel.show(
            width: width, at: position,
            compact: compact, lookupLevel: level,
            openAnki: { [weak self] in self?.showAnkiSheet(for: id) },
            openHistory: { [weak self] in self?.showHistory() },
            onDismiss: { [weak self] in self?.closePopup(id) }
        )
        startMonitoringTranslationClicks()
        return id
    }

    private func closePopup(_ id: Int) {
        guard let panel = translationPanels.removeValue(forKey: id) else { return }
        translationOrder.removeAll { $0 == id }
        let state = panel.model.state
        if id > (lastSuccessfulTranslation?.windowID ?? 0),
           !state.loading, panel.model.lastError == nil, !panel.model.popupResult.isEmpty, let entryID = state.entryId {
            lastSuccessfulTranslation = (id, entryID)
        }
        close(id: ankiWindowID(for: id))
        panel.model.close()
        if translationPanels.isEmpty { stopMonitoringTranslationClicks() }
        screenCapture.translationDidClose(id)
    }

    private func startMonitoringTranslationClicks() {
        guard translationMouseMonitors.isEmpty else { return }
        let mouseDown: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let monitor = NSEvent.addLocalMonitorForEvents(matching: mouseDown, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.dismissLatestTranslation(clickedWindow: event.window) }
            return event
        }) {
            translationMouseMonitors.append(monitor)
        }
        // Snapshot runs send their own local clicks. Work in another app should not
        // dismiss a fixture halfway through a capture or a behaviour probe.
        guard ProcessInfo.processInfo.environment["TRANSLATOR_DEBUG_SNAPSHOT"]?.isEmpty != false else { return }
        if let monitor = NSEvent.addGlobalMonitorForEvents(matching: mouseDown, handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.dismissLatestTranslation(clickedWindow: nil) }
        }) {
            translationMouseMonitors.append(monitor)
        }
    }

    private func stopMonitoringTranslationClicks() {
        for monitor in translationMouseMonitors { NSEvent.removeMonitor(monitor) }
        translationMouseMonitors.removeAll()
    }

    private func dismissLatestTranslation(clickedWindow: NSWindow?) {
        guard !screenCapture.isActive else { return }
        if let clickedWindow {
            // The user may be reading or selecting text in an earlier translation.
            guard !(clickedWindow is AnkiDialogWindow),
                  !translationPanels.values.contains(where: { $0.window === clickedWindow })
            else { return }
        }

        for id in translationOrder.reversed() {
            // Closing a translation also closes its Anki draft, so skip origins
            // with an open form as well as compact previews.
            guard let panel = translationPanels[id], panel.isVisible, !panel.isCompact,
                  windows[ankiWindowID(for: id)] == nil
            else { continue }
            panel.dismiss()
            return
        }
    }

    // MARK: - Windows

    func showHistory() {
        let reopening = windows["history"] != nil
        present(
            id: "history",
            title: "History",
            size: HistoryView.defaultSize,
            chrome: .document(autosaveName: "History", searchInToolbar: true),
            onReopen: .keepContent,
            view: HistoryView(
                model: model,
                onOpen: { [weak self] entryId in self?.showHistoryEntry(entryId) },
                scrollToTop: { [weak self] in self?.scrollHistoryToTop() },
                openScene: { [weak self] id in
                    guard let self else { return }
                    Task {
                        do {
                            let record = try await self.model.memory.archive.scene(id: id)
                            self.showMemory(MemoryEditorModel(encounter: record.encounter, library: self.model.memory,
                                                              location: MemoryLocation(), restored: record), state: ViewState())
                        } catch { self.model.memory.problem = error.localizedDescription }
                    }
                }
            )
        )
        // While it is on screen the list follows new lookups (see `AppModel.lookupSettled`).
        model.historyWindowOpen = true
        model.historyListAtTop = { [weak self] in self?.historyListIsAtTop() ?? true }
        if closeObservers["history"] == nil, let window = windows["history"] {
            closeObservers["history"] = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.model.historyWindowOpen = false }
            }
        }
        // The view is kept between opens, so its first-load task does not run again. The
        // count goes up once the list holds the new rows, which is when the view can put
        // the newest one at the top.
        if reopening {
            Task {
                await model.loadHistory()
                model.historyReopens += 1
            }
        }
    }

    /// Whether History's list shows its top edge (true when there is no list to ask).
    private func historyListIsAtTop() -> Bool {
        guard let scroll = historyTable()?.enclosingScrollView else { return true }
        return scroll.contentView.bounds.origin.y <= -scroll.contentInsets.top + 1
    }

    private func historyTable() -> NSTableView? {
        guard let root = windows["history"]?.contentView else { return nil }
        var stack = [root]
        while let view = stack.popLast() {
            if let table = view as? NSTableView { return table }
            stack.append(contentsOf: view.subviews)
        }
        return nil
    }

    /// Scrolls History's list to its top edge once the rows the reload just brought in are
    /// laid out (the list moves itself when they are inserted, so this waits for that).
    private func scrollHistoryToTop() {
        DispatchQueue.main.async { [weak self] in
            guard let scroll = self?.historyTable()?.enclosingScrollView else { return }
            let clip = scroll.contentView
            clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: -scroll.contentInsets.top))
            scroll.reflectScrolledClipView(clip)
        }
    }

    /// The standard About panel: the icon, name and version from the bundle (Info.plist's
    /// CFBundleIconFile, the version keys). `options` stand in for a bundle that is not
    /// there, as in snapshot runs of the bare binary.
    func showAbout(options: [NSApplication.AboutPanelOptionKey: Any] = [:]) {
        NSApp.activate()
        NSApp.orderFrontStandardAboutPanel(options: options)
    }

    /// Shows Settings on `pane`, or on the pane it was left on when nil. The window and
    /// its panes are made once and kept, like any Mac settings window.
    func showSettings(pane: SettingsPaneID? = nil) {
        settingsWindow.show(pane: pane)
    }

    func showSettingsFromMenu() {
        // Request activation during the user's menu action, while macOS can attribute
        // the request to that action. A dispatched block can run inside menu tracking;
        // order the window only when the run loop returns to its ordinary mode.
        NSApp.activate()
        RunLoop.main.perform(inModes: [.default]) { [weak self] in
            MainActor.assumeIsolated { self?.showSettings() }
        }
    }

    private lazy var settingsWindow = SettingsWindowController(
        model: model,
        applyHotKey: { [weak self] combo in self?.applyHotKey(combo) },
        // A recorder listening for a combination must hear it, not have the registered
        // shortcut fire a lookup instead.
        suspendHotKey: { [weak self] suspended in
            guard let self else { return }
            if let snapshotHotKeys {
                if suspended { snapshotHotKeys(nil) } else { applyHotKey(model.hotKey) }
                return
            }
            if suspended {
                hotKeys.unregister()
                captureHotKeys.unregister()
            } else {
                applyHotKey(model.hotKey)
            }
        },
        applyCaptureHotKey: { [weak self] in self?.applyCaptureHotKey() }
    )

    func showMemoryPalace() {
        present(id: "memory-palace", title: "Memory Palace", size: CGSize(width: 720, height: 590),
                view: MemoryPalace(library: model.memory) { [weak self] record in
                    guard let self else { return }
                    let editor = MemoryEditorModel(encounter: record.encounter, library: self.model.memory,
                                                   location: MemoryLocation(), restored: record)
                    self.showMemory(editor, state: ViewState())
                })
    }

    private func showMemory(_ editor: MemoryEditorModel, state: ViewState) {
        var chrome = WindowChrome.document()
        chrome.makeWindow = { rect, mask in
            MemoryEditorWindow(contentRect: rect, styleMask: mask, backing: .buffered, defer: false)
        }
        present(id: "memory-\(editor.encounter.id)", title: "Create Association", size: CGSize(width: 550, height: 730),
                chrome: chrome,
                view: MemoryWindow(editor: editor, lexical: state.apple, definitions: state.definitionsItems))
    }

    private func ankiWindowID(for id: Int) -> String { "anki-\(id)" }

    func showAnkiSheet() {
        guard let id = translationOrder.last else { return }
        showAnkiSheet(for: id)
    }

    private func showAnkiSheet(for id: Int) {
        guard let lookup = translationPanels[id]?.model else { return }
        let windowID = ankiWindowID(for: id)
        present(
            id: windowID,
            title: "Add to Anki",
            size: AnkiUpsertSheet.initialSize,
            chrome: .dialog,
            originLevel: translationPanels[id]?.window?.level,
            onReopen: .rebuildContent,
            onClose: {
                lookup.ankiNoteSource = nil
                lookup.abandonUpsertPreparation()
            },
            view: AnkiUpsertSheet(
                model: lookup,
                openSettings: { [weak self] in self?.showSettings(pane: .anki) },
                onFinished: { [weak self] _ in self?.close(id: windowID) }
            )
        )
    }

    func showHistoryEntry(_ entryId: Int) {
        cancelCompactReopen()
        let text = model.history.first { $0.entryId == entryId }?.text ?? ""
        let pointer = NSEvent.mouseLocation
        let lookup = TranslationModel(app: model)
        Task {
            do {
                try await lookup.selectHistory(entryId)
                showPopup(lookup, at: pointer)
            } catch {
                lookup.close()
                model.historyOpenFailure = AppModel.HistoryOpenFailure(word: text, message: model.message(for: error))
            }
        }
    }

    /// How one of the app's standard windows is framed.
    struct WindowChrome {
        var styleMask: NSWindow.StyleMask
        /// Remembers the frame between launches; nil centres the window on first open.
        var autosaveName: String?
        /// Bridge `.searchable` / `.toolbar` from the SwiftUI view into the window's toolbar.
        var searchInToolbar = false
        /// The window takes the content's own size and the user cannot resize it.
        var fitsContent = false
        var makeWindow: @MainActor (CGRect, NSWindow.StyleMask) -> NSWindow = { rect, styleMask in
            NSWindow(contentRect: rect, styleMask: styleMask, backing: .buffered, defer: false)
        }

        /// A resizable document-style window, such as History.
        static func document(autosaveName: String? = nil, searchInToolbar: Bool = false) -> WindowChrome {
            WindowChrome(
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                autosaveName: autosaveName,
                searchInToolbar: searchInToolbar
            )
        }

        /// A fixed-size dialog sized by its content: Add to Anki.
        static let dialog = WindowChrome(
            styleMask: [.titled, .closable], fitsContent: true, makeWindow: AnkiDialogWindow.init
        )
    }

    /// What closing a window does to its AppKit and SwiftUI state.
    enum ReopenBehaviour {
        /// Same view, same state (selection, search, scroll position).
        case keepContent
        /// Dispose of the draft. A new open builds fresh content and state.
        case rebuildContent
    }

    /// Shows one of the app's own windows, creating it on first use and reusing it after.
    ///
    /// Titled windows keep their content below the title bar, with system toolbars
    /// for document windows and the app's close control for Add to Anki.
    private func present(
        id: String,
        title: String,
        size: CGSize,
        chrome: WindowChrome = .document(),
        originLevel: NSWindow.Level? = nil,
        onReopen: ReopenBehaviour = .rebuildContent,
        onClose: (() -> Void)? = nil,
        view: some View
    ) {
        NSApp.activate()
        if let window = windows[id] {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let controller = NSHostingController(rootView: AnyView(view))
        // One owner of the size. A resizable window only takes its minimum from the
        // content and is otherwise the user's to size. A dialog follows its content, but
        // through `preferredContentSize` applied here rather than through constraints:
        // AppKit would keep the bottom edge and push the title bar up as it grows.
        controller.sizingOptions = chrome.fitsContent ? [.preferredContentSize] : [.minSize]
        if chrome.searchInToolbar { controller.sceneBridgingOptions = [.toolbars] }

        let window = chrome.makeWindow(CGRect(origin: .zero, size: size), chrome.styleMask)
        if let originLevel { window.level = max(window.level, originLevel) }
        window.contentViewController = controller
        window.title = title
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        if chrome.searchInToolbar { window.toolbarStyle = .unified }
        if chrome.fitsContent {
            let fitting = controller.view.fittingSize
            window.setContentSize(fitting.width > 0 && fitting.height > 0 ? fitting : size)
            contentSizeObservers[id] = controller.observe(\.preferredContentSize) { [weak window] controller, _ in
                MainActor.assumeIsolated {
                    window?.fitContent(to: controller.preferredContentSize)
                }
            }
        } else {
            window.setContentSize(size)
        }
        if onReopen == .rebuildContent {
            closeObservers[id] = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if let observer = self.closeObservers.removeValue(forKey: id) {
                        NotificationCenter.default.removeObserver(observer)
                    }
                    self.contentSizeObservers[id] = nil
                    self.windows[id] = nil
                    onClose?()
                }
            }
        }
        window.center()
        if let name = chrome.autosaveName, !AppDefaults.isIsolated {
            window.setFrameUsingName(name)
            window.setFrameAutosaveName(name)
        }
        windows[id] = window
        window.makeKeyAndOrderFront(nil)
    }

    private func close(id: String) {
        windows[id]?.close()
    }

    // MARK: - Snapshot hooks (see SnapshotHarness.swift)

    /// Where snapshot scenes open the panel: a fixed point, so every image is framed alike.
    var snapshotPointer: CGPoint {
        let visible = (NSScreen.main ?? NSScreen.screens[0]).visibleFrame
        return CGPoint(x: visible.minX + 160, y: visible.maxY - 40)
    }

    func snapshotPresent(text: String, keepingOthers: Bool = false) {
        if !keepingOthers {
            for id in translationOrder {
                translationPanels[id]?.hide()
                closePopup(id)
            }
        }
        present(text: text, at: snapshotPointer)
    }
    func snapshotHidePopup() {
        announcementPanel.hide()
        for panel in translationPanels.values { panel.hide() }
    }
    func snapshotOpenAnkiFromPopup() { showAnkiSheet() }
    private var latestPanel: PopupPanelController? {
        translationOrder.last.flatMap { translationPanels[$0] }
    }
    var snapshotModel: TranslationModel { latestPanel?.model ?? announcementPanel.model }
    var snapshotPopupWindow: NSWindow? { snapshotPopup.window }
    var snapshotPopup: PopupPanelController {
        if announcementPanel.isVisible { return announcementPanel }
        return latestPanel ?? announcementPanel
    }
    /// Show the panel again over whatever the model holds now, without a new lookup.
    func snapshotReshowPopup() {
        guard let id = translationOrder.last, let panel = translationPanels[id] else { return }
        panel.show(
            width: PopupLayout.width(forQuery: panel.model.state.originalText), at: snapshotPointer,
            compact: panel.isCompact, lookupLevel: panel.window?.level ?? .floating,
            openAnki: { [weak self] in self?.showAnkiSheet(for: id) },
            openHistory: { [weak self] in self?.showHistory() },
            onDismiss: { [weak self] in self?.closePopup(id) }
        )
    }
    /// Show an announcement, as the hot key does when nothing is selected.
    func snapshotAnnounce(_ message: String, level: NotificationLevel) {
        announce(message, level: level, at: snapshotPointer)
    }
    /// Press the hot key with `capture` standing in for the selection: the probes must
    /// neither read the user's selection nor post ⌘C into the user's apps.
    func snapshotHotKeyPress(capture: () -> String?) {
        translateSelection(text: capture(), from: SelectionCapture.source, refreshTrust: false, at: snapshotPointer)
    }
    func snapshotStartScreenCapture(_ frame: ScreenCaptureFrame, text: ScreenCaptureText) {
        screenCapture.showFixture(frame, text: text)
    }
    var snapshotScreenCaptureWindow: NSWindow? { screenCapture.window }
    var snapshotScreenCaptureTranslationCount: Int { screenCapture.translationIDs.count }
    func snapshotEndScreenCapture() { screenCapture.stop() }
    var snapshotPendingCompactLookup: TranslationModel? { pendingCompactLookup }
    var snapshotAwaitCompactPresentation: (() async -> Void)?
    var snapshotVisibleTranslationCount: Int { translationPanels.values.filter(\.isVisible).count }
    func snapshotWindow(id: String) -> NSWindow? {
        if id == "anki" {
            return translationOrder.reversed().lazy.compactMap { self.windows[self.ankiWindowID(for: $0)] }.first
        }
        return windows[id]
    }
    /// The Settings window's controller (made on first use): its window, and pane selection.
    var snapshotSettingsWindow: SettingsWindowController { settingsWindow }
    /// Set by the harness: every registration the app would make (nil: none) goes here
    /// instead of to Carbon, so a probe can see them and the user's Mac is left alone.
    var snapshotHotKeys: ((KeyCombo?) -> Void)?
}

extension NSWindow {
    /// Resizes the window to hold `size` of content with its title bar where it is, moving
    /// up only as far as needed to stay above the bottom of the screen.
    func fitContent(to size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        let content = contentRect(forFrameRect: frame)
        guard abs(content.width - size.width) >= 0.5 || abs(content.height - size.height) >= 0.5 else { return }
        var target = frameRect(forContentRect: CGRect(origin: content.origin, size: size))
        target.origin.y = frame.maxY - target.height
        if let visible = screen?.visibleFrame {
            target.origin.y = max(target.origin.y, visible.minY)
            target.origin.y = min(target.origin.y, visible.maxY - target.height)
        }
        setFrame(target, display: true)
    }
}
