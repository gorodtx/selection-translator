import AppKit
import Observation
import TranslatorCore

@MainActor
@Observable
final class MemoryShelf {
    let place: Bool
    var query = ""
    var submitted = ""
    var savedPlace: MemoryPlace?
    var sources: [MemorySource] = []
    var previews: [String: CGImage] = [:]
    var page = 0
    var more = false
    var message: String?
    var searching = false
    var fetching: String?
    var candidates: [AnkiImageAttachment] = []
    var generation = UUID()
    var choice = UUID()
    var searchTask: Task<Void, Never>?
    var choiceTask: Task<Void, Never>?
    var browserTask: Task<Void, Never>?
    var auto = true
    var pendingManualChoice = false

    init(place: Bool) { self.place = place }

    func stopChoice() {
        choice = UUID()
        choiceTask?.cancel()
        pendingManualChoice = false
        fetching = nil
    }

    func cancel() {
        generation = UUID()
        searchTask?.cancel()
        stopChoice()
        browserTask?.cancel()
        searching = false
        candidates = []
    }
}

@MainActor
@Observable
final class MemoryEditorModel {
    let encounter: MemoryEncounter
    let library: MemoryLibrary
    let location: MemoryLocation
    let objects = MemoryShelf(place: false)
    let places = MemoryShelf(place: true)
    var draft: MemoryDraft
    var suggestions: MemorySuggestions?
    var message: String?
    var snap = true
    var addLayer = false
    private var maskOptions: [MemoryPicture] = []
    private var maskSource: UUID?
    var masks: [MemoryPicture] {
        guard let maskSource, draft.scene.selectedLayer?.picture.id == maskSource else { return [] }
        return maskOptions
    }
    var findingObjects = false
    var applying = false
    private(set) var savingScene = false
    var canConfirm: Bool {
        !savingScene && !objects.pendingManualChoice && !places.pendingManualChoice
    }
    var savedRecord: MemoryRecord?
    var onSave: ((MemoryRecord) -> Void)?
    private var suggestionsTask: Task<Void, Never>?
    private var visionTask: Task<Void, Never>?
    private var token = UUID()
    private var visionID = UUID()
    private var opened = false
    private var started = Date()

    init(encounter: MemoryEncounter, library: MemoryLibrary, location: MemoryLocation, restored: MemoryRecord? = nil) {
        self.encounter = encounter
        self.library = library
        self.location = location
        var scene = restored?.scene ?? MemoryScene()
        if restored == nil { scene.meaning = encounter.translation }
        draft = MemoryDraft(encounter: encounter.id, scene: scene, revision: restored?.revision ?? 0)
        savedRecord = restored
        objects.query = encounter.word
        places.query = placeQuery
    }

    var placeQuery: String {
        [draft.scene.placeName, draft.scene.city, draft.scene.perspective].filter { !$0.isEmpty }.joined(separator: " ")
    }

    func open() {
        guard !opened else { return }
        opened = true
        started = Date()
        if library.location == .editor, savedRecord == nil { location.request() }
        if library.location != .manual, let current = location.current { suggestPlace(current) }
        // Looking up local synonyms should never delay the first network request.
        // A later explicit change of meaning gets its own, sense-specific query.
        search(objects)
        suggest(refineSearch: false)
        if !places.query.isEmpty && !places.searching { search(places) }
    }

    func close() {
        opened = false
        token = UUID()
        objects.cancel()
        places.cancel()
        suggestionsTask?.cancel()
        cancelVision()
        if library.location == .editor { location.cancel() }
    }

    private func suggest(refineSearch: Bool) {
        suggestionsTask?.cancel()
        let scene = draft.scene
        let query = objects.query
        let generation = objects.generation
        let choice = objects.choice
        suggestionsTask = Task {
            do {
                let value = try await MemoryTransport.suggest(word: encounter.word, meaning: scene.meaning,
                                                               pos: scene.partOfSpeech)
                guard !Task.isCancelled else { return }
                suggestions = value
                guard refineSearch, objects.query == query, objects.generation == generation, objects.choice == choice else { return }
                let terms = value.synonyms + value.related
                if let cue = terms.first(where: { $0.localizedCaseInsensitiveContains(encounter.word) }) ?? terms.first {
                    objects.query = cue
                }
                search(objects)
            } catch {
                guard !Task.isCancelled else { return }
                message = "Suggestions unavailable. You can still search or use a photo."
                if refineSearch, objects.query == query, objects.generation == generation, objects.choice == choice { search(objects) }
            }
        }
    }

    func changeMeaning(_ meaning: String, pos: String) {
        guard draft.scene.meaning != meaning || draft.scene.partOfSpeech != pos else { return }
        token = UUID()
        cancelVision()
        objects.cancel()
        places.cancel()
        draft.update {
            $0.meaning = meaning
            $0.partOfSpeech = pos
            $0.objects = []
            $0.selected = $0.place?.id
            $0.action = ""
        }
        suggestions = nil
        objects.query = String([encounter.word, meaning, pos].joined(separator: " ").prefix(200))
        objects.auto = true
        suggest(refineSearch: true)
        if !places.query.isEmpty { search(places) }
    }

    func suggestPlace(_ choice: NearbyPlace) {
        guard draft.scene.placeName.isEmpty, draft.scene.place == nil, places.query.isEmpty,
              places.auto, places.fetching == nil else { return }
        setPlace(choice)
    }

    func setPlace(_ choice: NearbyPlace) {
        draft.update { $0.placeName = choice.name; $0.city = choice.city }
        places.query = placeQuery
        search(places)
    }

    func use(_ place: MemoryPlace, picture: MemoryPicture) {
        draft.update {
            $0.placeName = place.name
            $0.city = place.city
            $0.perspective = picture.viewLabel ?? ""
            $0.choose(picture, place: true)
        }
        places.query = placeQuery
        let samePlace = places.savedPlace?.id == place.id
        places.cancel()
        if !samePlace {
            places.sources = []
            places.previews = [:]
            places.more = false
            places.submitted = ""
        }
        places.savedPlace = place
        places.auto = false
        var recent = place
        recent.used = Date()
        Task { await library.change { try await library.archive.save(recent) } }
    }

    func search(_ row: MemoryShelf, next: Bool = false) {
        let query = row.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, query.count <= 200 else {
            row.message = row.place ? "Enter a place or choose a saved view." : "Enter an image search."
            return
        }
        guard !next || (!row.searching && row.page < 50) else { return }
        if !next {
            row.cancel()
            row.submitted = query
            row.savedPlace = nil
            row.sources = []
            row.previews = [:]
            row.page = 0
            row.more = false
            row.auto = row.place ? draft.scene.place == nil : draft.scene.objects.isEmpty
        }
        let generation = row.generation
        let requestedPage = row.page + 1
        row.searching = true
        row.message = nil
        let structured = row.place && query == placeQuery
        let placeName = structured ? draft.scene.placeName : query
        let city = structured ? draft.scene.city : ""
        let view = structured ? draft.scene.perspective : ""
        row.searchTask = Task {
            defer { if row.generation == generation { row.searching = false } }
            if row.place, !next, let saved = try? await library.archive.place(named: placeName, city: city) {
                guard row.generation == generation, !Task.isCancelled else { return }
                row.savedPlace = saved
                let preferred = saved.perspectives.first {
                    view.isEmpty || $0.viewLabel?.caseInsensitiveCompare(view) == .orderedSame
                }
                if let preferred, row.auto, row.fetching == nil, !applying, draft.scene.place == nil {
                    choose(row, id: "saved", automatic: true, submitted: query) { preferred }
                }
            }
            do {
                let result = try await MemoryTransport.search(query, place: row.place, page: requestedPage)
                guard !Task.isCancelled, row.generation == generation else { return }
                row.page = requestedPage
                row.more = result.more
                let existing = Set(row.sources.map(\.source))
                let added = result.items.filter { !existing.contains($0.source) }
                row.sources.append(contentsOf: added)
                // Retain a bounded strip of thumbnails even after repeated pagination.
                if row.sources.count > 96 {
                    let obsolete = row.sources.prefix(row.sources.count - 96)
                    for item in obsolete { row.previews[item.id] = nil }
                    row.sources.removeFirst(obsolete.count)
                }
                if row.sources.isEmpty { row.message = "No images found. Try another search or choose a file." }
                for source in added {
                    guard !Task.isCancelled, row.generation == generation else { return }
                    do {
                        let data = try await MemoryTransport.media(source, thumbnail: true)
                        let image = try await Task.detached { try MemoryRenderer.image(data, side: 240) }.value
                        guard row.generation == generation, !Task.isCancelled else { return }
                        row.previews[source.id] = image
                        if row.auto && row.fetching == nil { select(source, row: row, automatic: true) }
                    } catch {
                        guard row.generation == generation, !Task.isCancelled else { return }
                        row.sources.removeAll { $0.id == source.id }
                        if row.sources.isEmpty { row.message = "Couldn’t load the images. Try again." }
                    }
                }
            } catch {
                if !Task.isCancelled && row.generation == generation { row.message = error.localizedDescription }
            }
        }
    }

    func select(_ source: MemorySource, row: MemoryShelf, automatic: Bool = false) {
        let addition = !automatic && addLayer && !row.place
        choose(row, id: source.id, automatic: automatic, adding: addition, submitted: row.submitted) {
            let data = try await MemoryTransport.media(source, thumbnail: false)
            return MemoryPicture(title: source.title, data: data, source: source)
        }
    }

    func choose(_ row: MemoryShelf, id: String = "local", automatic: Bool = false, adding: Bool = false,
                submitted: String = "",
                load: @escaping () async throws -> MemoryPicture) {
        row.choiceTask?.cancel()
        let choice = UUID()
        row.choice = choice
        row.fetching = id
        row.pendingManualChoice = !automatic
        row.message = nil
        if !automatic { row.auto = false }
        let objectID = draft.scene.selectedLayer?.id
        row.choiceTask = Task {
            defer {
                if row.choice == choice {
                    row.fetching = nil
                    row.pendingManualChoice = false
                }
            }
            do {
                let picture = try await load()
                guard !Task.isCancelled, row.choice == choice, !applying else { return }
                if automatic && (!row.auto || (row.place ? draft.scene.place != nil : !draft.scene.objects.isEmpty)) {
                    return
                }
                let selected = draft.scene.selected
                let newPlace = row.place && !submitted.isEmpty && submitted != placeQuery
                // Choosing a photo while the background is selected replaces
                // the last object. Follow that object's cutout preference,
                // including a replacement still waiting for Vision.
                let target = draft.scene.objects.first { $0.id == objectID } ?? draft.scene.objects.last
                let repeatCutout = !row.place && !adding && target.map {
                    $0.cutout != nil || (findingObjects && maskSource == $0.picture.id)
                } == true
                if !row.place { cancelVision() }
                draft.update {
                    if newPlace {
                        $0.placeName = submitted
                        $0.city = ""
                        $0.perspective = ""
                    }
                    if !row.place && !adding { $0.selected = objectID }
                    $0.choose(picture, place: row.place, adding: adding)
                    if (automatic || objectID != selected) && selected != nil &&
                        (row.place || selected != $0.place?.id) { $0.selected = selected }
                    if !automatic && row.place && $0.mode == .object { $0.mode = .together }
                    if !automatic && !row.place && $0.mode == .place { $0.mode = .together }
                    if !automatic && $0.mode == .text { $0.mode = .together }
                }
                row.auto = false
                if repeatCutout, draft.scene.selectedLayer?.picture.id == picture.id {
                    isolate(afterReplacement: true)
                } else if automatic, draft.scene.place != nil, let object = draft.scene.objects.first,
                          object.id == draft.scene.selected, object.cutout == nil, !findingObjects {
                    isolate()
                }
                if adding { addLayer = false }
            } catch {
                guard !Task.isCancelled, row.choice == choice else { return }
                row.message = error.localizedDescription
                if automatic {
                    row.fetching = nil
                    if let next = row.sources.first(where: { $0.id != id && row.previews[$0.id] != nil }) {
                        row.sources.removeAll { $0.id == id }
                        select(next, row: row, automatic: true)
                    }
                }
            }
        }
    }

    func useFile(_ url: URL, row: MemoryShelf) {
        choose(row, adding: addLayer && !row.place) {
            try await Task.detached(priority: .userInitiated) {
                let image = try AnkiImageAttachment(file: url)
                return MemoryPicture(title: image.name, data: image.imageData)
            }.value
        }
    }

    func paste(_ data: Data?, row: MemoryShelf) {
        guard let data else { row.message = "Copy an image or choose a file."; return }
        choose(row, adding: addLayer && !row.place) {
            try await Task.detached(priority: .userInitiated) {
                let image = try AnkiImageAttachment(data: data)
                return MemoryPicture(title: image.name, data: image.imageData)
            }.value
        }
    }

    func selectLayer(_ id: UUID) {
        if id != draft.scene.selected { cancelVision() }
        draft.update({ $0.selected = id }, recording: false)
    }

    func cancelVision() {
        visionID = UUID()
        visionTask?.cancel()
        maskOptions = []
        maskSource = nil
        findingObjects = false
    }

    func isolate(afterReplacement: Bool = false) {
        guard let layer = draft.scene.selectedLayer, layer.id != draft.scene.place?.id else { return }
        cancelVision()
        maskSource = layer.picture.id
        findingObjects = true
        message = nil
        let generation = visionID
        let revision = draft.revision
        visionTask = Task {
            defer { if visionID == generation { findingObjects = false } }
            do {
                // Coalesce arrow-key repeats before starting a Vision request.
                if afterReplacement { try await Task.sleep(for: .milliseconds(120)) }
                guard !Task.isCancelled, generation == visionID, revision == draft.revision else { return }
                let task = Task.detached(priority: .userInitiated) { try MemoryVision.objects(in: layer.picture) }
                let choices = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
                guard !Task.isCancelled, generation == visionID, revision == draft.revision else { return }
                maskOptions = choices
                if choices.count == 1 { setMask(choices[0]) }
                if choices.count > 1 { message = "Choose an object under Edit Layers." }
                if choices.isEmpty { message = "No clear foreground object. Keep the original or choose another image." }
            } catch {
                if !Task.isCancelled { message = error.localizedDescription }
            }
        }
    }

    func setMask(_ image: MemoryPicture?) {
        if let image {
            guard masks.contains(where: { $0.id == image.id }) else { return }
        } else {
            cancelVision()
        }
        message = nil
        draft.update { $0.editSelected { $0.cutout = image } }
    }

    func save() async throws -> MemoryRecord {
        guard canConfirm else { throw CancellationError() }
        savingScene = true
        defer { savingScene = false }
        // Confirm the visible composition. Neither a late suggested photo
        // nor a Vision mask may change it while render and archive suspend.
        // Search results can still fill the shelves for subsequent editing.
        for row in [objects, places] {
            row.auto = false
            row.stopChoice()
        }
        if findingObjects { cancelVision() }
        let current = draft
        let generation = token
        let render = try await Task.detached(priority: .userInitiated) { try MemoryRenderer.render(current.scene) }.value
        guard generation == token, current.revision == draft.revision, !Task.isCancelled else { throw CancellationError() }
        // Practice compares the initial effort across scenes. Subsequent edits
        // and opening the Anki form must not restart that measurement.
        let record = MemoryRecord(encounter: encounter, scene: current.scene, render: render,
                                  creationSeconds: savedRecord?.creationSeconds ?? max(0, Date().timeIntervalSince(started)),
                                  revision: current.revision, saved: savedRecord?.saved ?? Date())
        try await library.archive.save(record, replacing: savedRecord?.revision)
        guard generation == token, current.revision == draft.revision, !Task.isCancelled else { throw CancellationError() }
        savedRecord = record
        onSave?(record)
        await library.reload()
        return record
    }
}
