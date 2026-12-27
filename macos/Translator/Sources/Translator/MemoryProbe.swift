#if DEBUG
import AppKit
import SwiftUI
import TranslatorCore
import UniformTypeIdentifiers

@MainActor
enum MemoryProbe {
    private static func wait(timeout: Int = 6, _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        while !condition() && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    private static func verify(_ name: String, _ condition: Bool) {
        NSLog("PROBE memory-%@ %@", name, condition ? "PASS" : "FAIL")
    }

    static func run(app: AppModel, output: URL, appearance: String) async {
        guard AppDefaults.isIsolated, let path = ProcessInfo.processInfo.environment["TRANSLATOR_MEMORY_DOWNLOADS"] else {
            verify("isolated", false)
            return
        }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        if ProcessInfo.processInfo.environment["TRANSLATOR_MEMORY_LIVE_IMAGES"] == "1" {
            await live(app: app, output: output, root: root)
            return
        }
        let expectedHosts = ["www.google.com", "yandex.com", "www.bing.com"]
        let links = ImageSearchProvider.allCases.compactMap { $0.url(query: "goose + café") }
        verify("browser-urls", links.map(\.host) == expectedHosts &&
               links.allSatisfy { $0.scheme == "https" && $0.absoluteString.contains("%2B") })
        let location = MemoryLocation()
        location.request()
        verify("manual-location", location.current == nil && location.message != nil)
        let entry = MemoryEncounter(id: UUID(), entryId: 7, word: "bank", translation: "берег")
        let editor = MemoryEditorModel(encounter: entry, library: app.memory, location: location)
        editor.setPlace(NearbyPlace(name: "Cafe", city: "London"))
        let window = MemoryEditorWindow(contentRect: CGRect(x: 0, y: 0, width: 540, height: 720),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: MemoryWindow(editor: editor, lexical: nil, definitions: []))
        window.center()
        window.makeKeyAndOrderFront(nil)
        defer { window.close(); editor.close() }
        let loaded = await wait { editor.draft.scene.objects.count == 1 && editor.draft.scene.place != nil }
        verify("pair", loaded)
        guard loaded else { return }
        let initial = editor.draft.scene
        let browser = Task {
            try await AnkiImageSearch.start(provider: .google, query: "bank", waiting: {
                editor.objects.message = "waiting"
            }, offer: { editor.objects.candidates.append($0) })
        }
        defer { browser.cancel() }
        _ = await wait { editor.objects.message == "waiting" }
        do {
            let data = try Data(contentsOf: root.appendingPathComponent("fixture.bin"))
            if ProcessInfo.processInfo.environment["TRANSLATOR_MEMORY_BROWSER_PROBE"] != nil {
                try Data().write(to: root.appendingPathComponent("ready-\(appearance)"))
            } else {
                try data.write(to: root.appendingPathComponent("unrelated-\(appearance).png"))
            }
            let offered = await wait(timeout: 25) { !editor.objects.candidates.isEmpty }
            verify("download-offer", offered && editor.draft.scene == initial)
            browser.cancel()
            if let offered = editor.objects.candidates.first {
                editor.choose(editor.objects) { MemoryPicture(title: offered.name, data: offered.imageData) }
                let selected = await wait { editor.draft.scene.objects.first?.picture.title == offered.name }
                verify("download-select", selected && editor.draft.scene.objects.first?.picture.data == data)
            }
            let item = NSItemProvider()
            item.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .ownProcess) { completion in
                completion(initial.objects[0].picture.data, nil)
                return nil
            }
            let dropped = MemoryShelfView(editor: editor, row: editor.objects).drop([item])
            let changedByDrop = await wait { editor.draft.scene.objects.first?.picture.data == initial.objects[0].picture.data }
            verify("drop", dropped && changedByDrop)
            let board = NSPasteboard(name: NSPasteboard.Name("org.translator.memory.probe.\(UUID().uuidString)"))
            defer { board.releaseGlobally() }
            board.clearContents()
            board.setData(data, forType: .png)
            let input = AnkiImagePaste.MonitorView()
            input.receive = { editor.paste($0, row: editor.objects) }
            let receiver = input.validRequestor(forSendType: nil, returnType: .png) as? AnkiImagePaste.MonitorView
            let windowReceiver = window.validRequestor(forSendType: nil, returnType: .png) as? AnkiImagePaste.MonitorView
            verify("camera-receiver", receiver === input && windowReceiver != nil)
            let accepted = input.readSelection(from: board)
            let pasted = await wait { editor.draft.scene.objects.first?.picture.data == data }
            verify("paste", accepted && pasted)
            editor.draft.update { $0.editSelected { $0.pose.angle = 39; $0.pose.x = 0.57 } }
            let pose = editor.draft.scene.objects.first?.pose
            editor.choose(editor.objects, id: "A") {
                try? await Task.sleep(for: .milliseconds(200))
                return MemoryPicture(title: "late A", data: data)
            }
            await Task.yield()
            editor.choose(editor.objects, id: "B") { MemoryPicture(title: "B", data: data) }
            editor.choose(editor.objects, id: "A") { MemoryPicture(title: "new A", data: data) }
            verify("pending-choice", !editor.canConfirm)
            _ = await wait { editor.draft.scene.objects.first?.picture.title == "new A" }
            try await Task.sleep(for: .milliseconds(300))
            verify("stale", editor.draft.scene.objects.first?.picture.title == "new A" &&
                   editor.draft.scene.objects.first?.pose == pose && editor.draft.scene.place == initial.place)
            let saved = try await editor.save()
            guard let render = saved.render else { verify("render", false); return }
            try render.write(to: output.appendingPathComponent("render-\(appearance).jpg"))
            let restored = try await MemoryArchive(directory: root.deletingLastPathComponent()
                .appendingPathComponent("Memory")).scene(id: entry.id)
            verify("reopen", restored.render == saved.render && restored.scene == saved.scene)
            verify("snapshot", WindowSnapshot.write(window, to: output.appendingPathComponent("memory-\(appearance).png")))
            editor.changeMeaning("банк", pos: "noun")
            let changed = await wait { editor.objects.query == "cash" && editor.draft.scene.objects.first?.picture.title == "cash" }
            verify("sense", changed)
            editor.isolate()
            editor.changeMeaning("берег", pos: "noun")
            let changedAgain = await wait { editor.objects.query == "riverbank" && editor.draft.scene.objects.first?.picture.title == "riverbank" }
            verify("vision-stale", changedAgain && editor.draft.scene.objects.first?.cutout == nil)
            let privateImage = MemoryPicture(title: "private-name-\(appearance).png", data: data)
            let savedPlace = MemoryPlace(name: "Station \(appearance)", city: "Paris", perspectives: [privateImage])
            try await app.memory.archive.save(savedPlace)
            let next = MemoryEditorModel(encounter: entry, library: app.memory, location: MemoryLocation())
            defer { next.close() }
            next.places.query = "Manual choice"
            next.suggestPlace(NearbyPlace(name: "Wrong place", city: "London"))
            verify("keep-manual-place", next.places.query == "Manual choice")
            next.setPlace(NearbyPlace(name: savedPlace.name, city: savedPlace.city))
            let matched = await wait { next.places.savedPlace?.id == savedPlace.id &&
                next.draft.scene.place?.picture.id == privateImage.id && !next.places.sources.isEmpty }
            verify("saved-place", matched)
            next.use(savedPlace, picture: privateImage)
            verify("private-filename", next.placeQuery == "Station \(appearance) Paris" && !next.places.query.contains(".png"))

            let fresh = MemoryEncounter(id: UUID(), entryId: 8, word: "bank", translation: "банк")
            let frozen = MemoryEditorModel(encounter: fresh, library: app.memory, location: MemoryLocation())
            defer { frozen.close() }
            frozen.draft.update { $0.choose(privateImage, place: false) }
            frozen.isolate()
            frozen.choose(frozen.places, id: "late-place", automatic: true) {
                await Task.yield()
                return MemoryPicture(title: "Late place", data: data)
            }
            let inFlight = frozen.places.choiceTask
            let before = frozen.draft.scene
            let ready = frozen.canConfirm
            let confirmed = try await frozen.save()
            await inFlight?.value
            frozen.suggestPlace(NearbyPlace(name: "Too late", city: "London"))
            let archive = try await app.memory.archive.scene(id: fresh.id)
            verify("confirm-visible", ready && frozen.canConfirm && !frozen.findingObjects &&
                   frozen.draft.scene == before && confirmed.scene == before && archive.scene == before)
            let reopened = MemoryEditorModel(encounter: fresh, library: app.memory, location: MemoryLocation(),
                                             restored: archive)
            defer { reopened.close() }
            reopened.draft.update { $0.action = "An edited scene" }
            let edited = try await reopened.save()
            verify("creation-time", edited.creationSeconds == archive.creationSeconds &&
                   edited.saved == archive.saved && edited.scene.action != archive.scene.action)

            let previous = MemoryPicture(title: "Previous cutout", data: data)
            reopened.draft.update {
                $0.editSelected { $0.cutout = previous }
                $0.choose(privateImage, place: true)
            }
            let originalPose = reopened.draft.scene.objects.first?.pose
            let background = reopened.draft.scene.place
            reopened.choose(reopened.objects) { MemoryPicture(title: "First replacement", data: data) }
            await reopened.objects.choiceTask?.value
            let started = reopened.findingObjects
            reopened.choose(reopened.objects) { MemoryPicture(title: "Second replacement", data: data) }
            await reopened.objects.choiceTask?.value
            reopened.setMask(previous)
            let replacement = reopened.draft.scene.objects.first
            verify("replace-cutout", started && reopened.findingObjects && replacement?.cutout == nil &&
                   replacement?.picture.title == "Second replacement" && replacement?.pose == originalPose &&
                   reopened.draft.scene.place == background)
            reopened.setMask(nil)
            reopened.choose(reopened.objects) { MemoryPicture(title: "Keep background", data: data) }
            await reopened.objects.choiceTask?.value
            verify("keep-original", !reopened.findingObjects && reopened.draft.scene.objects.first?.cutout == nil)
        } catch { verify("fixture", false) }
    }

    /// Explicit debug-only smoke through the regular IPC client. No system
    /// clipboard, location, user downloads, personal history or Anki calls.
    private static func live(app: AppModel, output: URL, root: URL) async {
        let entry = MemoryEncounter(id: UUID(), entryId: 7, word: "goose", translation: "гусь")
        let editor = MemoryEditorModel(encounter: entry, library: app.memory, location: MemoryLocation())
        editor.draft.update { $0.placeName = "cafe interior" }
        editor.places.query = editor.placeQuery
        let window = MemoryEditorWindow(contentRect: CGRect(x: 0, y: 0, width: 550, height: 730),
                                        styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let start = ContinuousClock.now
        window.contentViewController = NSHostingController(rootView: MemoryWindow(editor: editor, lexical: nil, definitions: []))
        window.center()
        window.makeKeyAndOrderFront(nil)
        defer { window.close(); editor.close() }
        let form = start.duration(to: .now)
        let paired = await wait(timeout: 35) {
            !editor.draft.scene.objects.isEmpty && editor.draft.scene.place != nil
        }
        let elapsed = start.duration(to: .now)
        verify("live-pair", paired)
        guard paired else {
            NSLog("MEMORY_TIMING no pair. object=%@ place=%@", editor.objects.message ?? "", editor.places.message ?? "")
            return
        }
        _ = await wait(timeout: 8) { !editor.findingObjects }
        if editor.masks.count > 1 { editor.setMask(editor.masks.first) }
        let first = editor.draft.scene
        let licensed = first.visible.allSatisfy {
            guard let source = $0.picture.source else { return false }
            return URL(string: source.source)?.host == "commons.wikimedia.org" && !source.license.isEmpty
        }
        verify("live-sources", licensed && first.visible.count == 2 && editor.suggestions != nil)
        do {
            let renderStart = ContinuousClock.now
            let initial = try await Task.detached { try MemoryRenderer.render(first) }.value
            let renderTime = renderStart.duration(to: .now)
            verify("live-first-render", initial != nil)
            NSLog("MEMORY_TIMING form=%@ pair=%@ render=%@ mask=%@", "\(form)", "\(elapsed)", "\(renderTime)",
                  first.objects.first?.cutout == nil ? "no" : "yes")
            _ = await wait(timeout: 18) {
                (editor.places.previews.count >= 7 || !editor.places.searching) &&
                (editor.objects.previews.count >= 7 || !editor.objects.searching)
            }
            guard let other = editor.places.sources.first(where: {
                editor.places.previews[$0.id] != nil && $0.id != first.place?.picture.source?.id
            }) else { verify("live-swap", false); return }
            editor.selectLayer(first.objects[0].id)
            editor.draft.update {
                $0.editSelected { $0.pose.x = 0.62; $0.pose.y = 0.54; $0.pose.angle = -8; $0.pose.mirrored = true }
            }
            let placed = editor.draft.scene.objects
            let replacementStart = ContinuousClock.now
            editor.select(other, row: editor.places)
            let replaced = await wait(timeout: 15) { editor.draft.scene.place?.picture.source?.id == other.id }
            NSLog("MEMORY_TIMING cached-place=%@", "\(replacementStart.duration(to: .now))")
            verify("live-swap", replaced && editor.draft.scene.objects == placed)
            let record = try await editor.save()
            let archive = MemoryArchive(directory: root.deletingLastPathComponent().appendingPathComponent("Memory"))
            let reopened = try await archive.scene(id: entry.id)
            guard let render = reopened.render else { verify("live-reopen", false); return }
            verify("live-reopen", reopened.scene == editor.draft.scene && render == record.render && render != initial)
            try render.write(to: output.appendingPathComponent("scene.jpg"))
            try reopened.scene.credits.write(to: output.appendingPathComponent("credits.txt"), atomically: true, encoding: .utf8)
            try await Task.sleep(for: .milliseconds(350))
            verify("live-snapshot", WindowSnapshot.write(window, to: output.appendingPathComponent("editor.png")))
        } catch { verify("live-save", false) }
    }
}
#endif
