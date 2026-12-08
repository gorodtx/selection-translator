import Foundation
import Testing
@testable import TranslatorCore

/// The setup plan decides what a fresh install still has to do, so these cover the states
/// a user actually lands in: nothing running, permission missing, a shortcut another app
/// owns, no language pair, no Anki.
private func plan(
    connected: Bool = true,
    ping: PingInfo? = readyPing(),
    trusted: Bool = true,
    shortcutRegistered: Bool = true,
    shortcut: String = "⌥⌘T",
    loginItem: LoginItemState = .enabled,
    anki: AnkiStatus = readyAnki(),
    backendFailure: String? = nil
) -> SetupPlan {
    SetupPlanner.plan(
        connected: connected,
        ping: ping,
        accessibilityTrusted: trusted,
        shortcutRegistered: shortcutRegistered,
        shortcut: shortcut,
        loginItem: loginItem,
        anki: anki,
        backendFailure: backendFailure
    )
}

private func readyPing(
    primary: Bool = true,
    fallback: Bool = true,
    definitions: Bool = true,
    dictionary: Bool = true,
    translation: Bool = true,
    translationStatus: String = "installed",
    dictionaries: [String] = ["Oxford Russian Dictionary", "Apple Dictionary"],
    enabled: SourceSettings = SourceSettings(),
    pendingBytes: Int? = nil
) -> PingInfo {
    PingInfo(
        version: "0.3.0",
        pid: 1,
        platform: "darwin",
        db: PingInfo.Database(
            primary: primary, fallback: fallback, definitions: definitions,
            dir: "/db", pendingBytes: pendingBytes
        ),
        engines: PingInfo.Engines(
            appleDictionary: dictionary,
            appleTranslation: translation,
            translationStatus: translationStatus,
            dictionaries: dictionaries,
            enabled: enabled
        )
    )
}

private func readyAnki() -> AnkiStatus {
    AnkiStatus(modelStatus: "Model ready", deckStatus: "Selected", deckName: "Vocabulary", available: true)
}

private func step(_ plan: SetupPlan, _ id: SetupStepID) -> SetupStep {
    guard let found = plan.steps.first(where: { $0.id == id }) else {
        Issue.record("no step \(id)")
        return SetupStep(id: id, title: "", detail: "", state: .waiting, isOptional: true)
    }
    return found
}

@Suite struct SetupPlanTests {
    @Test func everyStepIsPresentAndOrdered() {
        #expect(plan().steps.map(\.id) == SetupStepID.allCases)
    }

    @Test func aFullySetUpMacHasNothingLeft() {
        let result = plan()
        #expect(result.isReady)
        #expect(result.blocking.isEmpty)
        #expect(result.suggested.isEmpty)
        #expect(result.summary == "Everything is set up.")
    }

    /// The first thing a fresh install sees: no backend yet, so nothing else is known.
    @Test func withoutABackendNothingIsClaimedAsWorking() {
        let result = plan(connected: false, ping: nil)
        #expect(!result.isReady)
        #expect(step(result, .backend).state == .waiting)
        // The app owns this backend and can retry a failed start.
        #expect(step(result, .backend).action == .startBackend)
        #expect(step(result, .databases).state == .waiting)
        #expect(step(result, .dictionary).state == .waiting)
        #expect(step(result, .translationPair).state == .waiting)
        // The permission and the shortcut do not depend on the backend.
        #expect(step(result, .accessibility).state == .done)
        #expect(step(result, .shortcut).state == .done)
    }

    @Test func backendFailureSaysWhyWithoutHidingTheRetry() {
        let reason = BackendCompatibility.failureMessage
        let result = plan(connected: false, ping: nil, backendFailure: reason)
        let backend = step(result, .backend)
        #expect(backend.detail == reason)
        #expect(backend.action == .startBackend)
        #expect(result.checklist.map(\.id) == [.backend])
        #expect(!result.isReady)
    }

    @Test func aConnectedBackendDoesNotKeepAnEarlierFailure() {
        let backend = step(plan(backendFailure: BackendCompatibility.failureMessage), .backend)
        #expect(backend.state == .done)
        #expect(!backend.detail.contains("incompatible"))
        #expect(backend.detail.contains("app"))
        #expect(!backend.detail.contains("login"))
        let absent = step(plan(connected: false, ping: nil, backendFailure: "  "), .backend)
        #expect(absent.detail.contains("open the app"))
        #expect(!absent.detail.contains("login"))
    }

    /// Opening at login starts the entire app, which owns its backend. Opening it by
    /// hand still works, so choosing no login item remains an optional setup step.
    @Test func openAtLoginIsAStageWithItsOwnStates() {
        let off = plan(loginItem: .notRegistered)
        #expect(step(off, .loginItem).state == .actionNeeded)
        #expect(step(off, .loginItem).action == .enableLoginItem)
        #expect(step(off, .loginItem).detail.contains("by hand"))
        // The app still works when opened by hand, so declining must not nag forever.
        #expect(off.isReady)

        let on = plan(loginItem: .enabled)
        #expect(step(on, .loginItem).state == .done)
        #expect(step(on, .loginItem).action == nil)
        #expect(on.suggested.isEmpty)
    }

    /// Registered but not yet allowed is a third answer: the remaining click is one only
    /// the user can make, so the button leads there instead of registering again.
    @Test func awaitingApprovalLeadsToSystemSettings() {
        let result = plan(loginItem: .requiresApproval)
        let stage = step(result, .loginItem)
        #expect(stage.state == .actionNeeded)
        #expect(stage.action == .openLoginItemsSettings)
        #expect(stage.detail.contains("Login Items"))
    }

    /// A copy the system cannot register is not something a button fixes.
    @Test func anUnregistrableCopyOffersNoAction() {
        let stage = step(plan(loginItem: .unavailable), .loginItem)
        #expect(stage.state == .waiting)
        #expect(stage.action == nil)
    }

    @Test func missingDatabasesOfferTheDownload() {
        let result = plan(ping: readyPing(primary: false))
        let databases = step(result, .databases)
        #expect(databases.state == .actionNeeded)
        #expect(databases.action == .downloadDatabases)
        #expect(databases.detail.contains("primary"))
        #expect(!databases.detail.contains("install_macos"), "no shell commands in the UI")
        // One missing file can be forty megabytes; naming the full set's size here would
        // overstate the cost by forty times.
        #expect(!databases.detail.contains("1.8 GB"))
    }

    /// Only "supported" means Apple will hand the pair over if asked. Offering a download
    /// for any other answer wastes the press and teaches the user the button does nothing.
    @Test func onlyASupportedPairOffersADownload() {
        for status in ["unknown", "unavailable", "something new"] {
            let result = plan(ping: readyPing(translation: false, translationStatus: status))
            let pair = step(result, .translationPair)
            #expect(pair.action == nil, "\(status) must not offer a download")
            #expect(pair.state == .waiting, "\(status)")
        }
        let supported = plan(ping: readyPing(translation: false, translationStatus: "supported"))
        #expect(step(supported, .translationPair).action == .downloadLanguagePair)
    }

    /// The backend sums only the missing files, so the stage can say what this press
    /// costs — 43 MB, not the 1.8 GB the full set weighs.
    @Test func aKnownSizeIsNamedInTheStage() {
        let result = plan(ping: readyPing(definitions: false, pendingBytes: 45_223_936))
        let databases = step(result, .databases)
        #expect(databases.detail.contains("Missing: definitions"))
        #expect(databases.detail.contains("MB to download") || databases.detail.contains("МБ"))
        #expect(!databases.detail.contains("1.8 GB"))
    }

    /// An unreadable lock is not "nothing to fetch". Both stay silent about cost, and
    /// neither may turn the stage into something that looks finished.
    @Test func anUnknownSizeClaimsNothingAndStillBlocks() {
        for bytes in [nil, 0] as [Int?] {
            let result = plan(ping: readyPing(definitions: false, pendingBytes: bytes))
            let databases = step(result, .databases)
            #expect(databases.state == .actionNeeded, "\(String(describing: bytes))")
            #expect(databases.action == .downloadDatabases)
            #expect(!databases.detail.contains("to download"))
            #expect(!databases.detail.contains("0 bytes"))
            #expect(!result.isReady)
        }
    }

    @Test func missingDatabasesBlockAndNameThemselves() {
        let result = plan(ping: readyPing(primary: false, definitions: false))
        let databases = step(result, .databases)
        #expect(databases.state == .actionNeeded)
        #expect(!databases.isOptional)
        #expect(databases.detail.contains("primary"))
        #expect(databases.detail.contains("definitions"))
        #expect(!databases.detail.contains("fallback"))
        #expect(!result.isReady)
        #expect(databases.action == .downloadDatabases)
    }

    @Test func missingPermissionBlocksAndOffersTheGrant() {
        let result = plan(trusted: false)
        let accessibility = step(result, .accessibility)
        #expect(accessibility.state == .actionNeeded)
        #expect(accessibility.action == .grantAccessibility)
        // Without it the shortcut is dead but Services is not, and the row says so.
        #expect(accessibility.detail.contains("Services"))
        #expect(accessibility.detail.contains("remove that entry and add Translator again"))
        #expect(result.blocking.map(\.id) == [.accessibility])
    }

    @Test func aTakenShortcutBlocksAndOffersToChangeIt() {
        let result = plan(shortcutRegistered: false, shortcut: "⌥⌘T")
        let shortcut = step(result, .shortcut)
        #expect(shortcut.state == .actionNeeded)
        #expect(shortcut.action == .recordShortcut)
        #expect(shortcut.detail.contains("⌥⌘T"))
        // The button focuses the recorder right below it and opens nothing: no "…".
        #expect(shortcut.actionLabel == "Change Shortcut")
        #expect(!result.isReady)
    }

    /// A missing language pair is a real gap, but the network covers it, so it must not
    /// read as "the app is broken".
    @Test func aMissingLanguagePairIsOptionalAndDownloadable() {
        let result = plan(ping: readyPing(translation: false, translationStatus: "supported"))
        let pair = step(result, .translationPair)
        #expect(pair.state == .actionNeeded)
        #expect(pair.isOptional)
        #expect(pair.action == .downloadLanguagePair)
        #expect(result.isReady)
        #expect(result.summary.hasPrefix("Ready. One optional step left"))
    }

    /// A pair the Mac does not offer is not something a button can fix.
    @Test func anUnsupportedPairOffersNoAction() {
        let result = plan(ping: readyPing(translation: false, translationStatus: "unsupported"))
        let pair = step(result, .translationPair)
        #expect(pair.state == .waiting)
        #expect(pair.action == nil)
        #expect(result.isReady)
    }

    @Test func noDictionaryPointsAtDictionarySettings() {
        let result = plan(ping: readyPing(dictionary: false, dictionaries: []))
        let dictionary = step(result, .dictionary)
        #expect(dictionary.state == .actionNeeded)
        #expect(dictionary.isOptional)
        #expect(dictionary.action == .openDictionarySettings)
    }

    @Test func manyDictionariesAreSummarisedNotListed() {
        let result = plan(ping: readyPing(dictionaries: ["A", "B", "C", "D"]))
        #expect(step(result, .dictionary).detail == "A, B and 2 more.")
    }

    @Test func ankiIsOptionalAndSaysWhatIsLeft() {
        let unreachable = plan(anki: AnkiStatus())
        #expect(step(unreachable, .anki).state == .actionNeeded)
        #expect(step(unreachable, .anki).isOptional)
        #expect(unreachable.isReady)

        let halfSetUp = plan(
            anki: AnkiStatus(modelStatus: "Model not found", deckStatus: "Not selected", deckName: "", available: true)
        )
        let step = step(halfSetUp, .anki)
        // Anki's own word for it; "model" is what AnkiConnect's API calls it.
        #expect(step.detail.contains("note type"))
        #expect(!step.detail.contains("model"))
        #expect(step.detail.contains("deck"))
    }

    /// The Setup checklist lists only what blocks the app. Optional steps are shown in
    /// their own panes, and listing them here too would show one state in two places.
    @Test func theChecklistHoldsOnlyBlockingSteps() {
        let result = plan(trusted: false, loginItem: .notRegistered, anki: AnkiStatus())
        #expect(result.checklist.map(\.id) == [.accessibility])
        #expect(result.checklist.allSatisfy { !$0.isOptional })
    }

    @Test func aReadyMacHasAnEmptyChecklist() {
        #expect(plan().checklist.isEmpty)
        #expect(plan(loginItem: .notRegistered, anki: AnkiStatus()).checklist.isEmpty)
    }

    /// With the backend down, the rest is unknown rather than wrong: one row, not two.
    @Test func aSilentBackendIsTheOnlyChecklistRow() {
        let result = plan(connected: false, ping: nil, trusted: false)
        #expect(result.checklist.map(\.id) == [.backend])
        #expect(result.checklist.first?.action == .startBackend)
    }

    /// Clearing the shortcut is a choice: Services still works, and the plan must not
    /// nag about it or call the app unready.
    @Test func aClearedShortcutIsSwitchedOffNotOutstanding() {
        let result = plan(shortcutRegistered: false, shortcut: "")
        let shortcut = step(result, .shortcut)
        #expect(shortcut.state == .switchedOff)
        #expect(shortcut.action == nil)
        #expect(shortcut.detail.contains("Services"))
        #expect(result.isReady)
        #expect(result.checklist.isEmpty)
    }

    @Test func blockingStepsAreNamedInTheSummary() {
        let result = plan(trusted: false, shortcutRegistered: false)
        #expect(result.blocking.count == 2)
        #expect(result.summary.hasPrefix("2 steps left:"))
        #expect(result.summary.contains("Accessibility"))
        #expect(result.summary.contains("Shortcut"))
    }

    @Test func oneBlockingStepReadsAsSingular() {
        #expect(plan(trusted: false).summary == "One step left: Accessibility")
    }

    /// With the backend down, the database stage is unknown rather than broken. Naming
    /// both would report two problems where fixing one resolves the other.
    @Test func aSilentBackendIsTheOnlyStepNamed() {
        let result = plan(connected: false, ping: nil)
        #expect(result.blocking.map(\.id) == [.backend, .databases])
        #expect(result.summary == "One step left: Backend")
        #expect(!result.isReady)
    }

    /// A source the user switched off is a decision. Reporting five installed
    /// dictionaries as working would promise an answer that will not arrive; reporting it
    /// as broken would send the user to fix something they chose.
    @Test func aDictionarySwitchedOffIsNeitherDoneNorOutstanding() {
        let result = plan(ping: readyPing(enabled: SourceSettings(appleDictionary: false)))
        let dictionary = step(result, .dictionary)
        #expect(dictionary.state == .switchedOff)
        #expect(dictionary.action == nil)
        #expect(dictionary.detail.contains("Sources"))
        #expect(!result.suggested.contains(where: { $0.id == .dictionary }))
        #expect(result.isReady)
        #expect(result.summary == "Everything is set up.")
    }

    /// Offering a download for a source the user turned off is worse than saying nothing.
    @Test func translationSwitchedOffOffersNoDownload() {
        let result = plan(
            ping: readyPing(
                translation: false,
                translationStatus: "supported",
                enabled: SourceSettings(appleTranslation: false)
            )
        )
        let pair = step(result, .translationPair)
        #expect(pair.state == .switchedOff)
        #expect(pair.action == nil)
        #expect(result.suggested.isEmpty)
    }

    /// Consent is checked before availability, so a switched-off source is not also told
    /// that no dictionary is enabled in system settings.
    @Test func consentIsReportedBeforeAvailability() {
        let result = plan(
            ping: readyPing(
                dictionary: false,
                dictionaries: [],
                enabled: SourceSettings(appleDictionary: false)
            )
        )
        #expect(step(result, .dictionary).state == .switchedOff)
    }
}

@Suite struct SourceSettingsCodingTests {
    /// Settings travel with keys kept verbatim; the ping travels through
    /// `convertFromSnakeCase`. Both must land, or a switched-off source silently reads as
    /// on and setup lies about it.
    @Test func bothKeySpellingsDecode() throws {
        let verbatim = #"{"apple_dictionary": false, "offline_examples": false}"#
        let a = try IPCCoding.plainDecoder.decode(SourceSettings.self, from: Data(verbatim.utf8))
        #expect(a.appleDictionary == false)
        #expect(a.offlineExamples == false)
        #expect(a.google, "a key that is absent stays on")

        let converted = #"{"appleDictionary": false, "offlineExamples": false}"#
        let b = try IPCCoding.decoder.decode(SourceSettings.self, from: Data(converted.utf8))
        #expect(b.appleDictionary == false)
        #expect(b.offlineExamples == false)
    }

    /// The ping is decoded by the snake_case coder, which is where the spellings meet.
    @Test func pingCarriesConsentThroughItsOwnCoder() throws {
        let json = #"""
        {"version": "0.3.0", "protocol": 1, "pid": 1, "platform": "darwin",
         "db": {"primary": true, "fallback": true, "definitions": true, "dir": "/db"},
         "engines": {"apple_dictionary": true, "apple_translation": true,
                     "translation_status": "installed", "dictionaries": ["A"],
                     "enabled": {"apple_dictionary": false, "google": false}}}
        """#
        let ping = try IPCCoding.decoder.decode(PingInfo.self, from: Data(json.utf8))
        #expect(ping.engines.appleDictionary, "the dictionary is installed")
        #expect(!ping.engines.enabled.appleDictionary, "and switched off")
        #expect(!ping.engines.enabled.google)
        #expect(ping.engines.enabled.cambridge, "absent keys stay on")
    }

    /// An older backend sends no consent at all; nothing must read as switched off.
    @Test func aPingWithoutConsentLeavesEverythingOn() throws {
        let json = #"""
        {"version": "0.3.0", "protocol": 1, "pid": 1, "platform": "darwin",
         "db": {"primary": true, "fallback": true, "definitions": true, "dir": "/db"},
         "engines": {"apple_dictionary": true, "apple_translation": true,
                     "translation_status": "installed", "dictionaries": []}}
        """#
        let ping = try IPCCoding.decoder.decode(PingInfo.self, from: Data(json.utf8))
        #expect(ping.engines.enabled == SourceSettings())
    }

    /// Saving must write the keys the backend reads, whatever the decoder did.
    @Test func savingKeepsTheBackendSpelling() throws {
        var settings = BackendSettings()
        settings.sources.cambridge = false
        let data = try IPCCoding.plainEncoder.encode(settings)
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.contains(#""cambridge":false"#))
        #expect(text.contains(#""apple_dictionary":true"#))
    }
}


/// How the switch in Settings reads each state. Waiting for approval is the one worth
/// pinning: the app is registered and the user asked for it, so showing the switch as off
/// would invite them to turn on what is already on.
@Suite struct LoginItemSwitchTests {
    @Test func approvalPendingReadsAsOn() {
        #expect(LoginItemState.requiresApproval.isOn)
        #expect(LoginItemState.enabled.isOn)
        #expect(!LoginItemState.notRegistered.isOn)
        #expect(!LoginItemState.unavailable.isOn)
    }

    /// The stage and the switch must agree, or the same window says two things.
    @Test func theStageAgreesWithTheSwitch() {
        for state in [LoginItemState.enabled, .requiresApproval, .notRegistered, .unavailable] {
            let stage = SetupPlanner.plan(
                connected: true,
                ping: nil,
                accessibilityTrusted: true,
                shortcutRegistered: true,
                shortcut: "⌥⌘T",
                loginItem: state,
                anki: AnkiStatus()
            ).steps.first { $0.id == .loginItem }
            #expect(stage != nil)
            // Done means on; anything the switch shows as off must not read as done.
            #expect((stage?.state == .done) == (state == .enabled), "\(state)")
            if !state.isOn { #expect(stage?.state != .done, "\(state)") }
        }
    }
}

/// The menu's status line: short, only while not connected, and steady between retries.
@Suite struct BackendConnectionSummaryTests {
    @Test func nothingIsSaidWhileConnected() {
        #expect(BackendConnectionSummary.text(connected: true, connecting: false, failedBefore: false) == nil)
        #expect(BackendConnectionSummary.text(connected: true, connecting: false, failedBefore: true) == nil)
    }

    @Test func theFirstAttemptsReadAsStarting() {
        #expect(BackendConnectionSummary.text(connected: false, connecting: true, failedBefore: false) == "Starting…")
    }

    @Test func aRetryAfterAFailedRoundStaysNotRunning() {
        #expect(BackendConnectionSummary.text(connected: false, connecting: true, failedBefore: true) == "Backend Isn’t Running")
        #expect(BackendConnectionSummary.text(connected: false, connecting: false, failedBefore: true) == "Backend Isn’t Running")
        #expect(BackendConnectionSummary.text(connected: false, connecting: false, failedBefore: false) == "Backend Isn’t Running")
    }

    @Test func noLineCarriesAPathOrACounter() {
        for connecting in [false, true] {
            for failed in [false, true] {
                let line = BackendConnectionSummary.text(connected: false, connecting: connecting, failedBefore: failed) ?? ""
                #expect(!line.contains("/"))
                #expect(line.rangeOfCharacter(from: .decimalDigits) == nil)
            }
        }
    }
}
