import CoreGraphics
import Foundation
import Testing
import TranslatorCore

@Suite struct MemorySceneTests {
    private func picture(_ title: String, _ color: CGColor) throws -> MemoryPicture {
        let context = try #require(CGContext(data: nil, width: 30, height: 20, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(color)
        context.fill(CGRect(x: 0, y: 0, width: 30, height: 20))
        let image = try #require(context.makeImage())
        return MemoryPicture(title: title, data: try MemoryRenderer.encode(image))
    }

    @Test func replacingOneLayerRetainsPosesAndIndependentHistory() throws {
        let foreground = try picture("goose", CGColor(gray: 1, alpha: 1))
        let background = try picture("cafe", CGColor(gray: 0, alpha: 1))
        var draft = MemoryDraft(encounter: UUID())
        draft.update { $0.choose(background, place: true) }
        draft.update { $0.choose(foreground, place: false) }
        draft.update { $0.editSelected { $0.pose.angle = 40; $0.pose.scale = 0.79; $0.pose.x = 0.73 } }
        let first = draft.scene
        let firstRevision = draft.revision
        draft.update { $0.choose(background, place: false) }
        #expect(draft.scene.objects.first?.pose == first.objects.first?.pose)
        #expect(draft.scene.place == first.place)
        draft.step(back: true)
        #expect(draft.scene == first)
        #expect(draft.revision > firstRevision)
        draft.step(back: false)
        #expect(draft.scene.objects.first?.picture == background)
        draft.update { $0.choose(foreground, place: false, adding: true) }
        let last = draft.scene.objects.last?.id
        draft.update { $0.reorder(by: -1) }
        #expect(draft.scene.objects.first?.id == last)
        draft.update { $0.mode = .place }
        #expect(draft.scene.visible.count == 1)
        draft.update { $0.mode = .object }
        #expect(draft.scene.visible.count == 2)
        draft.update { $0.mode = .text }
        #expect(try MemoryRenderer.render(draft.scene) == nil)
    }

    @Test func sceneBytesSurviveReopenAndTemporaryUploadRemoval() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let archive = MemoryArchive(directory: directory)
        let image = try picture("window", CGColor(gray: 0.4, alpha: 1))
        let place = MemoryPlace(name: "Cafe", city: "London", perspectives: [image])
        try await archive.save(place)
        var scene = MemoryScene()
        scene.choose(image, place: true)
        scene.choose(try picture("goose", CGColor(gray: 0.8, alpha: 1)), place: false)
        scene.placeName = place.name
        let output = try MemoryRenderer.render(scene)
        let render = try #require(output)
        let pixels = try MemoryRenderer.image(render)
        #expect(pixels.width == 1600 && pixels.height == 1200)
        #expect(render.count <= AnkiImageAttachment.maxBytes)
        let first = MemoryEncounter(id: UUID(), entryId: 7, word: "bank", translation: "берег")
        let second = MemoryEncounter(id: UUID(), entryId: 7, word: "bank", translation: "банк")
        try await archive.save(MemoryRecord(encounter: first, scene: scene, render: render, creationSeconds: 4, revision: 1))
        scene.placeName = "Library"
        try await archive.save(MemoryRecord(encounter: second, scene: scene, render: render, creationSeconds: 8, revision: 2))
        let uploaded = try AnkiImageAttachment(data: render)
        var staged: AnkiStagedImage? = try uploaded.stageForUpload(in: directory)
        let url = try #require(staged?.file)
        #expect(try Data(contentsOf: url) == render)
        staged = nil
        #expect(!FileManager.default.fileExists(atPath: url.path))
        let restarted = MemoryArchive(directory: directory)
        let restored = try await restarted.scene(id: first.id)
        #expect(restored.scene.placeName == "Cafe")
        #expect(restored.render == render)
        #expect(try MemoryRenderer.render(restored.scene) == render)
        let catalog = try await restarted.catalog()
        #expect(catalog.scenes(for: 7, word: " BANK ").map(\.id) == [second.id, first.id])
        #expect(catalog.scenes(for: 7, word: "goose").isEmpty)
        #expect(try await restarted.place(id: place.id).perspectives.first == image)
        try await restarted.remove(first.id)
        #expect(try await restarted.catalog().scenes.map(\.id) == [second.id])
        try await restarted.clear()
        #expect(try await restarted.catalog().scenes.isEmpty)
    }

    @Test func concurrentEditorsCannotReplaceANewerSceneOrReviveADeletion() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let archive = MemoryArchive(directory: directory)
        let encounter = MemoryEncounter(id: UUID(), entryId: 7, word: "bank", translation: "банк")
        func record(_ revision: UInt64, _ name: String) -> MemoryRecord {
            var scene = MemoryScene()
            scene.placeName = name
            return MemoryRecord(encounter: encounter, scene: scene, render: nil, creationSeconds: 1, revision: revision)
        }
        try await archive.save(record(0, "Home"))
        await #expect(throws: MemoryArchive.Conflict.changed) {
            try await archive.save(record(1, "Other window"))
        }
        try await archive.save(record(1, "Station"), replacing: 0)
        await #expect(throws: MemoryArchive.Conflict.changed) {
            try await archive.save(record(2, "Cafe"), replacing: 0)
        }
        #expect(try await archive.scene(id: encounter.id).scene.placeName == "Station")
        try await archive.remove(encounter.id)
        await #expect(throws: MemoryArchive.Conflict.changed) {
            try await archive.save(record(2, "Cafe"), replacing: 1)
        }
        #expect(try await archive.catalog().scenes.isEmpty)
        try await archive.clear()
    }

    @Test func selectedSceneRefreshesOnEditButNotWhenLoggingPractice() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = MemoryArchive(directory: directory)
        let encounter = MemoryEncounter(id: UUID(), entryId: 7, word: "bank", translation: "берег")
        var scene = MemoryScene()
        try await archive.save(MemoryRecord(encounter: encounter, scene: scene, render: nil,
                                            creationSeconds: 4, revision: 1))
        let original = try await archive.catalog().scenes.first?.contentID
        #expect(original != nil)
        try await archive.record(MemoryAttempt(encounter: encounter.id, mode: .text, intervalDays: 0,
                                               elapsed: 2, hints: 1, success: true))
        #expect(try await archive.catalog().scenes.first?.contentID == original)
        scene.action = "Walk along the river"
        try await archive.save(MemoryRecord(encounter: encounter, scene: scene, render: nil,
                                            creationSeconds: 4, revision: 2), replacing: 1)
        let catalog = try await archive.catalog()
        #expect(catalog.scenes.first?.id == encounter.id)
        #expect(catalog.scenes.first?.contentID != original)
        #expect(catalog.scenes.first?.action == scene.action)
        #expect(catalog.attempts.count == 1)
    }

    @Test func onlyAnUnambiguousSavedPlaceCanSupplyAnAutomaticView() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let archive = MemoryArchive(directory: directory)
        var image = try picture("personal-file.png", CGColor(gray: 1, alpha: 1))
        #expect(image.viewLabel == nil)
        image.viewLabel = "By the window"
        let first = MemoryPlace(name: "Book Cafe", city: "London", perspectives: [image])
        try await archive.save(first)
        let restored = try await archive.place(named: " book   cafe ", city: "")
        #expect(restored?.perspectives.first?.viewLabel == "By the window")
        #expect(try await archive.place(named: "", city: "London") == nil)
        try await archive.save(MemoryPlace(name: "Book Cafe", city: "Paris", perspectives: [image]))
        #expect(try await archive.place(named: "Book Cafe", city: "") == nil)
        #expect(try await archive.place(named: "Book Cafe", city: "Madrid") == nil)
        #expect(try await archive.place(named: "BOOK CAFE", city: "london")?.id == first.id)
        try await archive.clear()
    }

    @Test func dueDatesUseRealElapsedTimeAndRecordedAttempts() {
        let now = Date()
        let start = now.addingTimeInterval(-8 * 86400)
        let first = MemoryAttempt(encounter: UUID(), mode: .object, intervalDays: 1, elapsed: 3, hints: 1, success: true)
        #expect(MemoryAttempt.due(since: now, attempts: [], now: now) == nil)
        #expect(MemoryAttempt.due(since: start, attempts: [], now: now) == 1)
        #expect(MemoryAttempt.due(since: start, attempts: [first], now: now) == 7)
        #expect(MemoryAttempt.due(since: start, attempts: [first], now: now.addingTimeInterval(-7 * 86400)) == nil)
    }

    @Test func identityAndLicensedProvenanceSurviveEncoding() throws {
        let wire = Data(#"{"original":"bank","encounter_id":"35885995-B052-49EA-97C0-751AB7CA62F1"}"#.utf8)
        let value = try IPCCoding.decoder.decode(ViewState.self, from: wire)
        #expect(value.encounterId?.uuidString == "35885995-B052-49EA-97C0-751AB7CA62F1")
        let first = AnkiNoteSource(text: "bank", requestId: 7, closedSessions: 0, encounter: UUID())
        let second = AnkiNoteSource(text: "bank", requestId: 7, closedSessions: 0, encounter: UUID())
        #expect(!first.isSameLookup(as: second))
        #expect(AnkiSheetFollowUp.after(preparedFrom: first, now: second, loading: false, canAdd: true) == .prepare)
        let source = try IPCCoding.decoder.decode(MemorySource.self, from: Data(
            #"{"id":"id","title":"Goose","source":"https://commons.wikimedia.org/file","author":"A","license":"CC BY 4.0"}"#.utf8))
        var image = try picture("goose", CGColor(gray: 1, alpha: 1))
        image.source = source
        var scene = MemoryScene()
        scene.choose(image, place: false)
        #expect(scene.credits.contains("A · CC BY 4.0"))
        scene.mode = .place
        #expect(scene.credits.isEmpty)
    }
}
