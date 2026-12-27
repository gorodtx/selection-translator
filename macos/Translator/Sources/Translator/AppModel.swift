import AppKit
import Observation
import SwiftUI
import TranslatorCore

/// Shared backend connection, history, settings and Anki availability.
/// Each popup's lookup and draft belong to its TranslationModel.
@MainActor
@Observable
final class AppModel {
    let memory = MemoryLibrary()
    // Connection
    var connection: IPCClient.ConnectionState = .idle
    var ping: PingInfo?
    /// Last startup/connection failure for Settings, retained between IPC retries.
    /// A successful connection clears it; a popup banner alone is not visible there.
    var backendFailure: String?

    // Ambient
    var banner: BannerMessage?
    /// Whether the app opens itself at login. Read from the system, never remembered:
    /// the user can change it in System Settings without the app hearing about it.
    var loginItem: LoginItemState = .notRegistered
    /// The note type's real field names, and why they could not be read. Empty with no
    /// error means nothing can be concluded, which is not the same as a mismatch.
    var ankiModelFields: [String] = []
    var ankiModelFieldsError: String?
    /// Progress per database file while a download runs; empty when none is.
    var databaseDownloads: [String: DatabaseProgressEvent] = [:]
    var history: [HistoryItem] = []
    /// Why the last load of the history failed; nil once one succeeds. The History window
    /// says so instead of claiming there is no history.
    var historyLoadError: String?
    /// Why an entry could not be opened, for the History window to report.
    var historyOpenFailure: HistoryOpenFailure?
    /// Counts the History window's reopenings, each after its list has been reloaded.
    var historyReopens = 0
    /// Goes up after a reload of an open History window that should keep the list at its
    /// top edge: it was there when the reload started (see `reloadOpenHistory`).
    var historyTopReloads = 0
    /// Set by the app: whether History's list shows its top edge right now. Asked before a
    /// reload inserts rows, since the list moves itself once they are in.
    @ObservationIgnored var historyListAtTop: () -> Bool = { true }
    /// Set by the History window's owner. While it is open, the list follows new lookups
    /// and a reconnected backend; while it is closed, nobody would see a reload.
    @ObservationIgnored var historyWindowOpen = false
    @ObservationIgnored private var historyReloadTask: Task<Void, Never>?
    @ObservationIgnored private var historyChangedWhileReloading = false
    var ankiStatus = AnkiStatus()
    var ankiDecks: [String] = []
    /// The collection's note types, once Anki has listed them.
    var ankiNoteTypes: [String] = []
    /// False against a backend that predates `anki.model_names`: Settings then shows the
    /// note type as text, as it did before there was a list to choose from.
    var ankiNoteTypesSupported = true
    /// What went wrong in Settings, by where it is shown. Settings has no popup banner to
    /// say it in, so each pane shows its own; a success clears the entry.
    var settingsProblems: [SettingsProblem: String] = [:]
    /// What the backend runs with. Settings apply as they change, as a Mac settings window
    /// does: every change schedules a save (see `scheduleSettingsSave`), whoever made it —
    /// a Settings pane, or the deck pop-up of Add to Anki.
    var settings = BackendSettings() {
        didSet { scheduleSettingsSave() }
    }
    /// The global shortcut; nil when the user cleared it (Services still works).
    var hotKey: KeyCombo? = KeyCombo.defaultCombo
    private(set) var captureShortcut = ScreenCaptureShortcut.automatic
    var captureShortcutResolution: ScreenCaptureShortcut.Resolution {
        captureShortcut.resolve(translationShortcut: hotKey)
    }
    var captureHotKey: KeyCombo? { captureShortcutResolution.combo }
    /// Nil until the app has tried to register the capture shortcut.
    private(set) var captureShortcutRegistration: Bool?
    /// Whether Carbon actually registered the resolved capture shortcut.
    var captureShortcutRegistered: Bool {
        get { captureShortcutRegistration == true }
        set { captureShortcutRegistration = newValue }
    }
    var accessibilityTrusted: Bool = SelectionCapture.isTrusted
    /// Whether the current combination actually registered; another app may own it.
    var shortcutRegistered = true
    var appleTranslationReady = false

    /// Where a Settings failure is shown.
    enum SettingsProblem: Hashable {
        /// General > Startup.
        case loginItem
        /// The Sources and Anki panes: a change the backend did not take.
        case save
        /// Advanced > Databases and the Setup row for them.
        case databases
        /// Anki > Connection: decks, note types, the deck or note type chosen.
        case anki
        /// The Sources and Anki panes: the backend's settings could not be read, so the
        /// panes stay disabled; said with a Try Again instead of a spinner that never ends.
        case load
    }

    private let client: IPCClient
    /// What the backend is known to hold, and whether the last save of a change failed.
    private(set) var settingsSync = SettingsSync<BackendSettings>()
    /// The debounced save of a change, while it waits.
    @ObservationIgnored private var pendingSettingsSave: Task<Void, Never>?
    /// Saves sent and not answered yet; a load meanwhile would bring back the old values.
    @ObservationIgnored private var settingsSavesInFlight = 0
    @ObservationIgnored private var translationAnkiStatusInFlight = false
    private var bannerDismissTask: Task<Void, Never>?
    struct BannerMessage: Equatable, Identifiable {
        let id = UUID()
        var text: String
        var level: NotificationLevel
    }

    struct HistoryOpenFailure: Equatable, Identifiable {
        let id = UUID()
        var word: String
        var message: String
    }

    init(client: IPCClient) {
        self.client = client
        client.onEvent = { [weak self] event in self?.handle(event) }
        client.onStateChange = { [weak self] state in self?.handle(connection: state) }
    }

    var isConnected: Bool { connection == .connected }

    /// Whether a round of connection attempts has failed since the backend last answered.
    /// The client goes back to connecting after every failed round, and the menu must not
    /// flip between "starting" and "not running" every few seconds.
    private var connectionRoundFailed = false

    /// The state of the backend in a few words for the menu bar menu; nil while it is
    /// connected, when there is nothing to say. The socket path and the retry count the
    /// client reports go to the log, not to the user.
    var connectionSummary: String? {
        BackendConnectionSummary.text(
            connected: isConnected,
            connecting: { if case .connecting = connection { return true } else { return false } }(),
            failedBefore: connectionRoundFailed
        )
    }

    // MARK: - Lifecycle

    func start() {
        client.start()
    }

    func stop() {
        client.stop()
    }

    private func handle(connection state: IPCClient.ConnectionState) {
        switch state {
        case .connected:
            connectionRoundFailed = false
            backendFailure = nil
        case let .failed(message):
            if !connectionRoundFailed { NSLog("[translator] \(message)") }
            connectionRoundFailed = true
            // A generic retry must not replace the bootstrap's specific diagnosis.
            if backendFailure == nil || message == BackendCompatibility.failureMessage {
                backendFailure = message
            }
        case .idle, .connecting: break
        }
        connection = state
        guard state == .connected else { return }
        Task { await refreshAll() }
        // "Can’t Load History" said while the backend was away is no longer true.
        scheduleOpenHistoryReload()
    }

    func refreshAll() async {
        async let ping: Void = refreshPing()
        async let settings: Void = refreshSettings()
        async let anki: Void = refreshAnkiStatus()
        _ = await (ping, settings, anki)
    }

    // MARK: - Events

    private func handle(_ event: IPCEvent) {
        switch event.name {
        case IPCEventName.notification:
            guard let payload = try? event.decode(NotificationEvent.self) else { return }
            show(banner: payload.message, level: payload.level)
        case IPCEventName.dbProgress:
            guard let payload = try? event.decode(DatabaseProgressEvent.self) else { return }
            apply(databaseProgress: payload)
        case IPCEventName.ankiAvailability:
            guard let payload = try? event.decode(AnkiAvailabilityEvent.self) else { return }
            ankiStatus.available = payload.available
        default:
            break
        }
    }

    /// Shows a banner under the lookup in the panel and says it to VoiceOver: 3 s, 6 s
    /// for errors. (An announcement is not a banner: it is the panel's own message, and
    /// leaves the lookup and its banner alone; see `AppDelegate.announce`.)
    func show(banner text: String, level: NotificationLevel) {
        bannerDismissTask?.cancel()
        withAnimation(Motion.stateChange) { banner = BannerMessage(text: text, level: level) }
        speak(text)
        let duration = Self.bannerDuration(for: level)
        bannerDismissTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            await MainActor.run { withAnimation(Motion.stateChange) { self?.banner = nil } }
        }
    }

    static func bannerDuration(for level: NotificationLevel) -> Duration {
        level == .error ? .seconds(6) : .seconds(3)
    }

    // MARK: - VoiceOver

    /// What was last said to VoiceOver, newest last; read by the snapshot probes.
    @ObservationIgnored private(set) var spokenAnnouncements: [String] = []

    /// The panel is non-activating, so VoiceOver's cursor stays in the user's app and
    /// never reads it: results, banners and announcements are said instead.
    func speak(_ text: String) {
        guard !text.isEmpty else { return }
        spokenAnnouncements = Array((spokenAnnouncements + [text]).suffix(20))
        NSAccessibility.post(
            element: NSApp.mainWindow ?? NSApp as Any,
            notification: .announcementRequested,
            userInfo: [
                .announcement: text,
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ]
        )
    }

    // MARK: - Requests

    func refreshPing() async {
        ping = try? await client.send(IPCMethod.ping, as: PingInfo.self)
        if let ping { appleTranslationReady = ping.engines.appleTranslation }
    }

    /// The engine snapshot is cached for five minutes, so straight after a language pair
    /// finishes downloading the ping still reports it as merely supported and the setup
    /// stage keeps offering a download for a pair already on disk. This asks the backend
    /// to look again and answer in the same call.
    func refreshEngines() async {
        guard let engines = try? await client.send(
            IPCMethod.enginesRefresh, as: PingInfo.Engines.self
        ) else { return }
        ping?.engines = engines
        appleTranslationReady = engines.appleTranslation
    }

    /// Read the note type's fields, so a name that Anki does not have can be shown as
    /// wrong while the user is still looking at it, rather than failing at the moment a
    /// card is added.
    func loadModelFields() async {
        let answer: AnkiModelFields
        do {
            answer = try await client.send(IPCMethod.ankiModelFields, as: AnkiModelFields.self)
        } catch {
            ankiModelFields = []
            ankiModelFieldsError = "Couldn’t read the note type’s fields: \(message(for: error))"
            return
        }
        ankiModelFields = answer.fields
        ankiModelFieldsError = answer.error
    }

    /// Configured names the note type does not have. Empty while nothing is known.
    var ankiFieldIssues: [AnkiFieldIssue] {
        AnkiFieldCheck.issues(
            configured: [
                settings.anki.fields.word,
                settings.anki.fields.translation,
                settings.anki.fields.exampleEn,
                settings.anki.fields.definitionsEn,
                settings.anki.fields.image,
            ],
            modelFields: ankiModelFields
        )
    }

    /// Whether the backend's settings have been read. Until then the panes hold defaults,
    /// and a change made to them could not be saved.
    var settingsLoaded: Bool { settingsSync.isLoaded }

    // MARK: - Open at login

    func refreshLoginItem() {
        loginItem = LoginItem.state
    }

    /// Turning it on asks the system for the registration; macOS may then want the user
    /// to approve it, which is a different state and not a failure.
    func setLoginItem(_ on: Bool) {
        do {
            if on { try LoginItem.enable() } else { try LoginItem.disable() }
            settingsProblems[.loginItem] = nil
        } catch {
            settingsProblems[.loginItem] = on
                ? "Couldn’t turn on opening at login: \(message(for: error))"
                : "Couldn’t turn off opening at login: \(message(for: error))"
        }
        // Ask the system what it now thinks rather than assuming the call decided it.
        refreshLoginItem()
    }

    // MARK: - Offline databases

    /// Only the app can ask for the 1.8 GB the offline sources need; until now the answer
    /// was "run a shell script", which is not something a setup stage can offer.
    func downloadDatabases() async {
        let start: DatabaseDownloadStart
        do {
            start = try await client.send(IPCMethod.dbDownload, as: DatabaseDownloadStart.self)
        } catch {
            settingsProblems[.databases] = "Couldn’t start the download. \(message(for: error))"
            return
        }
        settingsProblems[.databases] = nil
        guard start.started else {
            // Nothing missing: the ping was stale. Once it is fresh the row that offered
            // the download reads complete, which says it better than a message would.
            await refreshPing()
            return
        }
        databaseDownloads = start.files.reduce(into: [:]) { out, file in
            out[file] = DatabaseProgressEvent(file: file, state: .downloading)
        }
    }

    func cancelDatabaseDownload() async {
        _ = try? await client.send(IPCMethod.dbCancel)
    }

    private func apply(databaseProgress payload: DatabaseProgressEvent) {
        guard !payload.file.isEmpty else {
            // An empty file name is the whole operation ending, not one download.
            databaseDownloads = [:]
            if let error = payload.error { settingsProblems[.databases] = error }
            Task { await refreshPing() }
            return
        }
        databaseDownloads[payload.file] = payload
        switch payload.state {
        case .failed:
            settingsProblems[.databases] = payload.error ?? "\(payload.file) failed to download."
        case .done, .present:
            // Ask what the backend now sees rather than assuming the store is complete:
            // the other two files may still be arriving.
            Task { await refreshPing() }
        default:
            break
        }
        if databaseDownloads.values.allSatisfy({ $0.state == .done || $0.state == .present }) {
            databaseDownloads = [:]
        }
    }

    /// Reloads the rows of an open History window. A list that showed its top edge keeps
    /// showing it: the newest lookup lands there, and SwiftUI would otherwise keep the old
    /// first row in place and leave the new one half under the toolbar.
    func translationSettled() {
        scheduleOpenHistoryReload()
    }

    private func scheduleOpenHistoryReload() {
        guard historyWindowOpen else { return }
        historyChangedWhileReloading = true
        guard historyReloadTask == nil else { return }
        historyReloadTask = Task {
            defer { historyReloadTask = nil }
            while historyWindowOpen && historyChangedWhileReloading {
                // A completion during the request needs one newer snapshot.
                historyChangedWhileReloading = false
                await reloadOpenHistory()
            }
        }
    }

    private func reloadOpenHistory() async {
        let atTop = historyListAtTop()
        guard await loadHistory(), atTop else { return }
        historyTopReloads += 1
    }

    /// Reloads the history. A failure is kept in `historyLoadError` for the History window
    /// to show: a banner would go to the popup, which is not on screen.
    @discardableResult
    func loadHistory() async -> Bool {
        do {
            history = try await client.send(IPCMethod.historyList, as: HistoryListResponse.self).items
            historyLoadError = nil
            return true
        } catch {
            historyLoadFailed(error)
            return false
        }
    }

    /// Records why the history could not be read, in the words the rest of the app uses
    /// for that failure. Rows already shown stay; the window says they may be out of date.
    func historyLoadFailed(_ error: Error) {
        historyLoadError = message(for: error)
    }

    // MARK: - Anki

    func refreshAnkiStatus() async {
        guard let status = try? await client.send(IPCMethod.ankiStatus, as: AnkiStatus.self) else { return }
        ankiStatus = status
    }

    func refreshAnkiStatusForTranslation() async {
        // A burst of popups shares the settings connection. Keep its serial
        // request queue free while an earlier window's status probe is waiting.
        guard !translationAnkiStatusInFlight else { return }
        translationAnkiStatusInFlight = true
        defer { translationAnkiStatusInFlight = false }
        await refreshAnkiStatus()
    }

    func loadDecks() async {
        do {
            let response = try await client.send(IPCMethod.ankiDecks, as: AnkiDecksResponse.self)
            ankiDecks = response.decks
            // "Anki isn't running" is said by the Connection row already.
            let error = response.error.flatMap { $0.isEmpty ? nil : $0 }
            settingsProblems[.anki] = ankiStatus.available ? error : nil
        } catch {
            settingsProblems[.anki] = message(for: error)
        }
    }

    /// Asks Anki for its note types. A backend without the method leaves the list empty
    /// and says so through `ankiNoteTypesSupported`.
    func loadNoteTypes() async {
        do {
            let response = try await client.send(IPCMethod.ankiModelNames, as: AnkiModelNames.self)
            ankiNoteTypesSupported = true
            ankiNoteTypes = response.models
        } catch let error as IPCError where error.code == "unknown_method" {
            ankiNoteTypesSupported = false
            ankiNoteTypes = []
        } catch {
            ankiNoteTypes = []
        }
    }

    /// Makes `name` the note type cards are added with: saved at once rather than after the
    /// usual pause, because the field list that follows is the backend's for its saved
    /// note type.
    func selectNoteType(_ name: String) async {
        // A pop-up sets it already, so its title changes with the click.
        if settings.anki.model != name { settings.anki.model = name }
        await saveSettingsNow()
        async let fields: Void = loadModelFields()
        async let status: Void = refreshAnkiStatus()
        _ = await (fields, status)
    }

    func selectDeck(_ deck: String) async {
        guard let result = await runAction(IPCMethod.ankiSelectDeck, params: ["deck": deck]) else { return }
        // The backend answers with a message whatever happened; the deck it reports says
        // whether the choice took.
        settingsProblems[.anki] = result.deckName == deck || result.message.isEmpty ? nil : result.message
    }

    func createModel() async {
        guard let result = await runAction(IPCMethod.ankiCreateModel) else { return }
        let ready = result.modelStatus?.localizedCaseInsensitiveContains("ready") ?? false
        settingsProblems[.anki] = ready || result.message.isEmpty ? nil : result.message
    }

    /// Nil when the request itself failed; that failure is already recorded for the Anki
    /// pane.
    func createMemoryModel() async -> Bool {
        do {
            try await client.send(IPCMethod.ankiCreateMemoryModel)
            await loadNoteTypes()
            return true
        } catch {
            show(banner: message(for: error), level: .error)
            return false
        }
    }

    private func runAction(_ method: String, params: [String: Any] = [:]) async -> ActionResult? {
        do {
            let result = try await client.send(method, params: params, as: ActionResult.self)
            apply(result)
            return result
        } catch {
            settingsProblems[.anki] = message(for: error)
            return nil
        }
    }

    private func apply(_ result: ActionResult) {
        if let model = result.modelStatus { ankiStatus.modelStatus = model }
        if let deck = result.deckStatus { ankiStatus.deckStatus = deck }
        if let name = result.deckName { ankiStatus.deckName = name }
    }

    /// Anki's own words plus what they mean here.
    ///
    /// A mistyped field name makes Anki answer "cannot create note because it is empty",
    /// which sends the user looking at the card — the note is not empty, the name is
    /// wrong. The app knows both halves and can say so, so it does.
    func explain(ankiFailure message: String) async -> String {
        // The field list may never have been read: nobody has to open the mapping
        // section for this to be the cause.
        if ankiModelFields.isEmpty, ankiModelFieldsError == nil { await loadModelFields() }
        return AnkiFieldCheck.explain(failure: message, issues: ankiFieldIssues)
    }

    // MARK: - Settings

    /// How long a change waits for the next one before it is saved: long enough that
    /// typing a field name is one save, short enough to feel immediate.
    private static let settingsSaveDelay: Duration = .milliseconds(400)

    func refreshSettings() async {
        let loaded: BackendSettings
        do {
            let data = try await client.send(IPCMethod.settingsGet)
            loaded = try BackendSettings.decode(from: data)
        } catch {
            NSLog("[translator] settings.get failed: \(error)")
            // Once read, the panes hold the backend's values and a failed re-read changes
            // nothing; before that they are disabled, and the failure is why.
            if !settingsSync.isLoaded {
                settingsProblems[.load] = "Couldn’t read the settings: \(message(for: error))"
            }
            return
        }
        settingsProblems[.load] = nil
        // A change still waiting to be saved, or one the backend refused, is newer than
        // what the backend has; it wins. A refused one is sent again now.
        let saving = pendingSettingsSave != nil || settingsSavesInFlight > 0
        switch settingsSync.loaded(loaded, local: settings, saveInProgress: saving) {
        case .adopt:
            // What the backend holds is by definition saved, so taking it must not
            // schedule a save of its own.
            if settings != loaded { settings = loaded }
        case .keepLocal:
            break
        case .retrySave:
            await saveSettings()
        }
    }

    /// Sends a waiting change now instead of after the pause.
    func saveSettingsNow() async {
        pendingSettingsSave?.cancel()
        pendingSettingsSave = nil
        guard settingsSync.needsSave(settings) else { return }
        await saveSettings()
    }

    /// Called on every change to `settings`. Loading from the backend does not count as a
    /// change: `settingsSync` knows what the backend has, and equal values are not sent.
    private func scheduleSettingsSave() {
        // Before the first load `settings` holds defaults, and saving them would overwrite
        // the user's real configuration. The panes are disabled until then.
        guard settingsSync.isLoaded else { return }
        guard settingsSync.needsSave(settings) else {
            pendingSettingsSave?.cancel()
            pendingSettingsSave = nil
            // Changed back to what the backend holds: nothing is unsaved any more.
            if let synced = settingsSync.synced, settingsSync.saveFailed {
                settingsSync.saved(synced)
                settingsProblems[.save] = nil
            }
            return
        }
        pendingSettingsSave?.cancel()
        pendingSettingsSave = Task { [weak self] in
            try? await Task.sleep(for: Self.settingsSaveDelay)
            guard !Task.isCancelled, let self else { return }
            self.pendingSettingsSave = nil
            await self.saveSettings()
        }
    }

    /// Sends the current settings. Silent when it works — the change is visible where it
    /// was made — and says so only when it did not.
    func saveSettings() async {
        let sent = settings
        settingsSavesInFlight += 1
        defer { settingsSavesInFlight -= 1 }
        do {
            let payload = try sent.jsonObject()
            let result = try await client.send(IPCMethod.settingsSave, params: ["config": payload], as: ActionResult.self)
            settingsSync.saved(sent)
            settingsProblems[.save] = nil
            apply(result)
            // The engines report which sources are on; setup reads it from there.
            await refreshPing()
        } catch {
            settingsSync.saveDidFail()
            settingsProblems[.save] = "Changes weren’t saved: \(message(for: error)) They are sent again when the backend is back."
        }
    }

    /// Records a new shortcut, or nil for none.
    func updateHotKey(_ combo: KeyCombo?) {
        hotKey = combo
        AppDefaults.store.set(combo?.storageString ?? Self.noHotKey, forKey: "hotKey")
    }

    func loadStoredHotKey() {
        captureShortcut = ScreenCaptureShortcut(storageString: AppDefaults.store.string(forKey: Self.captureShortcutKey))
        guard let raw = AppDefaults.store.string(forKey: "hotKey") else { return }
        if raw == Self.noHotKey {
            hotKey = nil
        } else if let combo = KeyCombo(storageString: raw) {
            hotKey = combo
        }
    }

    /// A duplicate choice leaves the current capture preference intact.
    func updateCaptureShortcut(_ shortcut: ScreenCaptureShortcut) -> Bool {
        if case .sameAsTranslation = shortcut.resolve(translationShortcut: hotKey) { return false }
        captureShortcut = shortcut
        if let stored = shortcut.storageString {
            AppDefaults.store.set(stored, forKey: Self.captureShortcutKey)
        } else {
            AppDefaults.store.removeObject(forKey: Self.captureShortcutKey)
        }
        return true
    }

    private static let captureShortcutKey = "captureHotKey"
    /// Stored for a shortcut the user cleared, so the default does not come back.
    private static let noHotKey = "none"

    func refreshAccessibilityTrust() {
        accessibilityTrusted = SelectionCapture.isTrusted
        // Written so scripts can read it: asking from a script answers for the script's
        // own parent process, never for this app.
        AppDefaults.store.set(accessibilityTrusted, forKey: "accessibilityTrusted")
    }

    /// The one place a failed request becomes a sentence for the user (see
    /// `ErrorWording`). The raw error goes to the log, where it is useful.
    func message(for error: Error) -> String {
        if let ipc = error as? IPCError {
            NSLog("[translator] request failed: %@ %@", ipc.code, ipc.message)
            return ErrorWording.sentence(code: ipc.code, message: ipc.message)
        }
        NSLog("[translator] request failed: %@", String(describing: error))
        if error is DecodingError { return "Translator’s backend sent an answer the app couldn’t read." }
        return error.localizedDescription
    }
}
