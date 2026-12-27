import AppKit
import Observation
import SwiftUI
import TranslatorCore

/// State and IPC lifetime of a single translation and its Add to Anki window.
@MainActor
@Observable
final class TranslationModel {
    let app: AppModel
    let memoryLocation = MemoryLocation()
    @ObservationIgnored var openMemory: (() -> Void)?
    private(set) var restoredMemory: MemoryRecord?
    private var memoryLookup = UUID()
    private var memoryStart = Date()
    private let client: IPCClient
    private var ready: CheckedContinuation<Void, Error>?
    private var connectionError: IPCError?
    private(set) var isClosed = false
    private var lastEventRequestId = 0
    private var pendingNotice: NotificationEvent?
    private var bannerDismissTask: Task<Void, Never>?

    @ObservationIgnored private var cachedResult: PopupResult?
    var state = ViewState() {
        didSet { cachedResult = nil }
    }

    /// Layout, footer navigation and compact reveal share the current lookup's formatting.
    var popupResult: PopupResult {
        let current = state  // Register the observation even when the cached value is used.
        if let cachedResult { return cachedResult }
        let result = PopupResult(current)
        cachedResult = result
        return result
    }
    private(set) var activeRequestId = 0
    var lastError: String?
    var lastErrorLevel: NotificationLevel = .error
    var banner: AppModel.BannerMessage?
    var ankiNoteSource: AnkiNoteSource?
    private(set) var upsertPreview: UpsertPreview?
    private(set) var isPreparingUpsert = false
    private(set) var draftFieldIssues: [AnkiFieldIssue] = []
    private var upsertPreparation = 0

    init(app: AppModel, text: String = "") {
        self.app = app
        client = IPCClient(socketPath: IPCClient.defaultSocketPath(), windowSession: true)
        state = ViewState(
            original: text.trimmingCharacters(in: .whitespacesAndNewlines),
            originalRaw: text,
            loading: !text.isEmpty
        )
        client.onEvent = { [weak self] event in self?.handle(event) }
        client.onStateChange = { [weak self] state in self?.connectionChanged(state) }
    }

    private func connectionChanged(_ status: IPCClient.ConnectionState) {
        switch status {
        case .connected:
            let waiting = ready
            self.ready = nil
            waiting?.resume()
        case let .failed(message):
            let code = message == BackendCompatibility.failureMessage ? "incompatible" : "disconnected"
            let error = IPCError(code: code, message: message)
            connectionError = error
            let waiting = ready
            self.ready = nil
            waiting?.resume(throwing: error)
        case .idle, .connecting:
            break
        }
    }

    /// Begin the scoped handshake on the socket thread while AppKit builds the panel.
    func prepareConnection() {
        guard !isClosed else { return }
        client.start()
    }

    private func connect() async throws {
        guard !isClosed else { throw CancellationError() }
        if client.isConnected { return }
        if let connectionError { throw connectionError }
        try await withCheckedThrowingContinuation { continuation in
            ready = continuation
            client.start()
        }
    }

    func close() {
        isClosed = true
        memoryLocation.cancel()
        abandonUpsertPreparation()
        bannerDismissTask?.cancel()
        let waiting = ready
        ready = nil
        waiting?.resume(throwing: CancellationError())
        // EOF releases the backend session, including while its request is awaiting Anki.
        client.stop()
    }

    func translate(_ text: String) async {
        memoryLookup = UUID()
        memoryStart = Date()
        restoredMemory = nil
        memoryLocation.cancel()
        if app.memory.location == .translation { memoryLocation.request() }
        Task { await app.refreshAnkiStatusForTranslation() }
        do {
            try await connect()
            guard !isClosed else { return }
            let response = try await client.send(IPCMethod.translate, params: ["text": text], as: TranslateResponse.self)
            apply(response)
        } catch {
            guard !isClosed, state.loading else { return }
            fail(app.message(for: error))
        }
    }

    func selectHistory(_ entryId: Int) async throws {
        let lookup = UUID()
        memoryLookup = lookup
        memoryStart = Date()
        restoredMemory = nil
        memoryLocation.cancel()
        try await connect()
        guard !isClosed, lookup == memoryLookup else { throw CancellationError() }
        let response = try await client.send(
            IPCMethod.historySelect, params: ["entry_id": entryId], as: TranslateResponse.self
        )
        guard !isClosed, lookup == memoryLookup else { throw CancellationError() }
        apply(response)
        let word = response.state.originalText
        if let item = try? await app.memory.archive.catalog().scenes(for: entryId, word: word).first {
            let saved = try? await app.memory.archive.scene(id: item.id)
            guard !isClosed, lookup == memoryLookup, state.entryId == entryId,
                  state.encounterId == response.state.encounterId else { throw CancellationError() }
            restoredMemory = saved
        }
        Task { await app.refreshAnkiStatusForTranslation() }
    }

    func makeEditor() -> MemoryEditorModel {
        let encounter = restoredMemory?.encounter ?? MemoryEncounter(
            id: state.encounterId ?? UUID(), entryId: state.entryId,
            word: state.originalText, translation: state.translationText, started: memoryStart
        )
        let editor = MemoryEditorModel(encounter: encounter, library: app.memory, location: memoryLocation, restored: restoredMemory)
        let request = activeRequestId
        let encounterID = state.encounterId
        editor.onSave = { [weak self] record in
            guard let self, self.activeRequestId == request, self.state.encounterId == encounterID else { return }
            self.restoredMemory = record
        }
        return editor
    }

    private func apply(_ response: TranslateResponse) {
        // The event stream may already contain a newer snapshot of this request.
        guard !isClosed, ReplyOrdering.replyApplies(
            request: response.requestId, active: activeRequestId, lastEvent: lastEventRequestId
        ) else { return }
        activeRequestId = response.requestId
        updateState(response.state)
    }

    private func handle(_ event: IPCEvent) {
        guard !isClosed else { return }
        switch event.name {
        case IPCEventName.translationState:
            guard let payload = try? event.decode(TranslationStateEvent.self),
                  payload.requestId >= activeRequestId else { return }
            lastEventRequestId = payload.requestId
            activeRequestId = payload.requestId
            if payload.phase == .error {
                lastError = pendingNotice?.message ?? "Translation failed."
                lastErrorLevel = pendingNotice?.level ?? .error
            }
            pendingNotice = nil
            updateState(payload.state)
        case IPCEventName.notification:
            guard let payload = try? event.decode(NotificationEvent.self) else { return }
            if payload.level != .info { pendingNotice = payload }
            show(banner: payload.message, level: payload.level)
        case IPCEventName.ankiAvailability:
            guard let payload = try? event.decode(AnkiAvailabilityEvent.self) else { return }
            app.ankiStatus.available = payload.available
        case IPCEventName.disconnected:
            if state.loading { fail(ErrorWording.backendStopped) }
        default:
            break
        }
    }

    private func fail(_ message: String) {
        lastError = message
        lastErrorLevel = .error
        var stopped = state
        stopped.loading = false
        updateState(stopped)
    }

    private func updateState(_ next: ViewState) {
        let wasLoading = state.loading
        withAnimation(Motion.stateChange) { state = next }
        guard wasLoading, !state.loading, !state.originalText.isEmpty else { return }
        app.translationSettled()
        if let lastError, banner?.text == lastError { return }
        app.speak(PopupSpeech.summary(for: state, error: lastError, result: popupResult))
    }

    func show(banner text: String, level: NotificationLevel) {
        guard !isClosed else { return }
        bannerDismissTask?.cancel()
        withAnimation(Motion.stateChange) { banner = AppModel.BannerMessage(text: text, level: level) }
        app.speak(text)
        bannerDismissTask = Task { [weak self] in
            try? await Task.sleep(for: AppModel.bannerDuration(for: level))
            guard !Task.isCancelled else { return }
            withAnimation(Motion.stateChange) { self?.banner = nil }
        }
    }

    func refreshExamples() async {
        guard !isClosed, state.canRefreshExamples, !state.refreshingExamples else { return }
        state.refreshingExamples = true
        do {
            let response = try await client.send(IPCMethod.examplesRefresh, as: ExamplesRefreshResponse.self)
            guard !isClosed else { return }
            withAnimation(Motion.stateChange) { state = response.state }
            if !response.changed {
                let found = response.state.examples.isEmpty ? "No examples found." : "No other examples found."
                show(banner: found, level: .info)
            }
        } catch {
            guard !isClosed else { return }
            state.refreshingExamples = false
            show(banner: app.message(for: error), level: .error)
        }
    }

    func prepareUpsert(deck: String?, noteType: String?) async {
        guard !isClosed else { return }
        upsertPreparation += 1
        let preparation = upsertPreparation
        isPreparingUpsert = true
        defer { if preparation == upsertPreparation { isPreparingUpsert = false } }
        await app.saveSettingsNow()
        guard preparation == upsertPreparation else { return }
        async let fields: Void = app.loadModelFields()
        let result: Result<UpsertPreviewResponse, Error>
        do {
            var params: [String: String] = [:]
            params["deck"] = deck
            params["note_type"] = noteType
            result = .success(try await client.send(IPCMethod.ankiPrepareUpsert, params: params, as: UpsertPreviewResponse.self))
        } catch {
            result = .failure(error)
        }
        await fields
        guard preparation == upsertPreparation else { return }
        draftFieldIssues = noteType == app.settings.anki.model && noteType != "Translator Memory" ? app.ankiFieldIssues : []
        switch result {
        case let .success(response):
            upsertPreview = response.preview
        case let .failure(error):
            upsertPreview = nil
            show(banner: app.message(for: error), level: .error)
        }
    }

    func abandonUpsertPreparation() {
        upsertPreparation += 1
        isPreparingUpsert = false
        upsertPreview = nil
        draftFieldIssues = []
    }

    func applyUpsert(_ decision: UpsertDecision) async -> Bool {
        guard !isClosed else { return false }
        do {
            let outcome = try await client.send(
                IPCMethod.ankiApplyUpsert, params: ["decision": try decision.jsonObject()], as: UpsertOutcome.self
            )
            guard !isClosed else { return false }
            if outcome.isSuccess {
                show(banner: outcome.message, level: .success)
            } else {
                show(banner: await app.explain(ankiFailure: outcome.message), level: .warning)
            }
            await app.refreshAnkiStatus()
            return outcome.isSuccess
        } catch let error as IPCError where error.code == "timeout" || error.code == "disconnected" {
            show(banner: "Couldn’t confirm the result. Check Anki before trying again.", level: .error)
            return false
        } catch {
            show(banner: app.message(for: error), level: .error)
            return false
        }
    }
}
