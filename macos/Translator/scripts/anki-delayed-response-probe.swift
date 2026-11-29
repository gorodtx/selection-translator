import AppKit

/// Included only in the standalone probe build. Draft mutations enter the existing form
/// actions, while selection capture is substituted via the app's snapshot hotkey hook.
@MainActor
enum AnkiDelayedResponseProbe {
    private struct Draft {
        let window: NSWindow
        let setDraft: (String, Data) -> Void
        let selection: () -> [String]
        let image: () -> URL?
        let apply: () async -> Void
    }

    private struct Failure: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }

    private static let wordA = "bank"
    private static let wordB = "went"
    private static let customB = "draft B value"
    private static var drafts: [String: Draft] = [:]

    static func register(word: String, setDraft: @escaping (String, Data) -> Void,
                         selection: @escaping () -> [String], image: @escaping () -> URL?,
                         apply: @escaping () async -> Void) {
        guard let directory = ProcessInfo.processInfo.environment["TRANSLATOR_ANKI_PROBE_DIR"],
              let delegate = NSApp.servicesProvider as? AppDelegate,
              let window = delegate.snapshotWindow(id: "anki"), drafts[word] == nil else { return }
        let draft = Draft(window: window, setDraft: setDraft, selection: selection, image: image, apply: apply)
        drafts[word] = draft
        if word == wordA {
            Task { await run(first: draft, delegate: delegate, directory: URL(fileURLWithPath: directory)) }
        }
    }

    private static func run(first: Draft, delegate: AppDelegate, directory: URL) async {
        func artifact(_ name: String) -> URL { directory.appendingPathComponent(name) }
        func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: artifact(name).path) }
        do {
            let dataA = try Data(contentsOf: artifact("A.png"))
            let dataB = try Data(contentsOf: artifact("B.png"))
            first.setDraft(wordB, dataA)
            try await wait("A image") { first.image() != nil }
            guard let imageA = first.image() else { throw Failure(reason: "A lost its staged image") }
            try require(first.window.isVisible && first.selection().last == wordB, "A was not filled")
            try require(try Data(contentsOf: imageA) == dataA, "A's staged bytes were wrong")
            try Data(imageA.path.utf8).write(to: artifact("path-A"), options: .atomic)
            let applyA = Task { await first.apply() }
            try await wait("transport holding A") { exists("held-A") }

            delegate.snapshotHotKeyPress { first.selection().last }
            try await wait("nested translation B") {
                let model = delegate.snapshotModel
                return model.state.originalText == wordB && !model.state.loading
            }
            delegate.snapshotOpenAnkiFromPopup()
            try await wait("B form ready") { drafts[wordB] != nil }
            guard let second = drafts[wordB] else { throw Failure(reason: "B form was not registered") }
            try require(first.window !== second.window && first.window.isVisible && second.window.isVisible,
                        "A and B were not open independently while A was held")

            second.setDraft(customB, dataB)
            try await wait("B image") { second.image() != nil }
            guard first.image() == imageA, let imageB = second.image() else {
                throw Failure(reason: "A or B lost its image while both windows were open")
            }
            let expectedSelection = second.selection()
            try require(imageA != imageB && expectedSelection.contains(customB), "B was not filled independently")
            try require(try Data(contentsOf: imageB) == dataB, "B's staged bytes were wrong before A's reply")
            try Data().write(to: artifact("release-A"), options: .atomic)
            await applyA.value
            try require(exists("verified-A") && !first.window.isVisible, "A did not complete its own apply")
            try require(second.window.isVisible && delegate.snapshotWindow(id: "anki") === second.window,
                        "A's response closed or replaced B")
            try require(second.selection() == expectedSelection && second.image() == imageB,
                        "A's response changed B's draft")
            try require(try Data(contentsOf: imageB) == dataB, "A's response changed B's staged bytes")
            print("PASS B stayed open with its own selected value and image after A completed")

            try Data(imageB.path.utf8).write(to: artifact("path-B"), options: .atomic)
            await second.apply()
            try require(exists("verified-B") && !second.window.isVisible, "B did not apply its own payload")
            print("PASS scoped transport verified both apply payloads and image bytes")
            exit(EXIT_SUCCESS)
        } catch {
            print("FAIL \(error.localizedDescription)")
            exit(EXIT_FAILURE)
        }
    }

    private static func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw Failure(reason: message) }
    }

    private static func wait(_ stage: String, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() {
            guard ContinuousClock.now < deadline else { throw Failure(reason: "Timed out waiting for \(stage)") }
            try await Task.sleep(for: .milliseconds(25))
        }
    }
}
