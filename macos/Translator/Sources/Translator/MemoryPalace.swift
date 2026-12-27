import SwiftUI
import TranslatorCore

struct MemoryPlaces: View {
    @Bindable var library: MemoryLibrary
    var use: (MemoryPlace, MemoryPicture) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var active: MemoryPlace?
    @State private var selection: UUID?
    @State private var deleting = false

    var body: some View {
        VStack {
            HStack {
                Text("Places").font(.title2)
                Spacer()
                Button("Done") { dismiss() }
            }
            HStack {
                List(library.catalog.places, selection: $selection) { place in
                    Label(place.city.isEmpty ? place.name : "\(place.name) · \(place.city)",
                          systemImage: place.favorite ? "star.fill" : "mappin")
                        .tag(place.id)
                }.frame(width: 190)
                if let place = active {
                    VStack(alignment: .leading) {
                        TextField("Place", text: binding(\.name))
                        TextField("City", text: binding(\.city))
                        Toggle("Favorite", isOn: Binding(get: { active?.favorite == true },
                                                         set: { active?.favorite = $0 }))
                        ScrollView {
                            ForEach(place.perspectives) { image in
                                HStack {
                                    Button { use(place, image) } label: {
                                        MemoryThumbnail(data: image.data).frame(width: 84, height: 72)
                                    }.buttonStyle(.plain)
                                    TextField("View", text: Binding(get: {
                                        active?.perspectives.first { $0.id == image.id }?.viewLabel ?? ""
                                    }, set: { value in
                                        guard let index = active?.perspectives.firstIndex(where: { $0.id == image.id }) else { return }
                                        active?.perspectives[index].viewLabel = value
                                    }))
                                    Button("Use") { use(place, image) }
                                    Button { active?.perspectives.removeAll { $0.id == image.id } } label: {
                                        Image(systemName: "minus.circle")
                                    }.help("Remove view")
                                }
                            }
                        }
                        HStack {
                            Button("Delete…", role: .destructive) { deleting = true }
                            Spacer()
                            Button("Save Changes") {
                                Task { await library.change { try await library.archive.save(place) } }
                            }.disabled(place.name.isEmpty || place.perspectives.isEmpty)
                        }
                    }
                } else {
                    ContentUnavailableView("No Place Selected", systemImage: "mappin",
                                           description: Text("Save a view in the editor to reuse it here."))
                }
            }
            if let error = library.problem { Text(error).foregroundStyle(.secondary) }
        }
        .padding(18).frame(width: 570, height: 380)
        .task(id: selection) {
            active = nil
            guard let selection else { return }
            do {
                let place = try await library.archive.place(id: selection)
                if !Task.isCancelled { active = place }
            } catch { library.problem = error.localizedDescription }
        }
        .confirmationDialog("Delete this saved place and its views?", isPresented: $deleting) {
            Button("Delete", role: .destructive) {
                guard let id = active?.id else { return }
                selection = nil
                Task { await library.change { try await library.archive.remove(id) } }
            }
        }
    }

    private func binding(_ key: WritableKeyPath<MemoryPlace, String>) -> Binding<String> {
        Binding(get: { active?[keyPath: key] ?? "" }, set: { active?[keyPath: key] = $0 })
    }
}

struct MemoryPalace: View {
    @Bindable var library: MemoryLibrary
    let edit: (MemoryRecord) -> Void
    @State private var selection: UUID?
    @State private var record: MemoryRecord?
    @State private var deleting = false
    @State private var clearing = false
    @State private var practice: MemoryRecord?

    private var selectedContent: UUID? {
        library.catalog.scenes.first { $0.id == selection }?.contentID
    }

    var body: some View {
        HStack(spacing: 0) {
            List(library.catalog.scenes, selection: $selection) { item in
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.place.isEmpty ? item.encounter.word : item.place).font(.headline)
                    Text(item.action.isEmpty ? item.encounter.word : item.action)
                        .foregroundStyle(.secondary).lineLimit(1)
                    Text(item.saved, style: .date).font(.caption).foregroundStyle(.secondary)
                }.tag(item.id)
            }.frame(width: 220)
            VStack(alignment: .leading, spacing: 12) {
                if let record {
                    HStack {
                        Text(record.encounter.word).font(.title2)
                        Spacer()
                        Button("Edit…") { edit(record) }
                        Button("Practice") { practice = record }
                    }
                    if let image = record.render {
                        MemoryThumbnail(data: image).frame(maxWidth: .infinity, maxHeight: 230)
                    }
                    Text(record.scene.action)
                    Text(record.encounter.translation).foregroundStyle(.secondary)
                    let attempts = library.catalog.attempts.filter { $0.encounter == record.id }
                    let due = MemoryAttempt.due(since: record.saved, attempts: attempts, now: Date())
                    Text(due.map { "Day \($0) review due" } ?? "Reviews after 1, 7 and 30 days")
                        .font(.subheadline)
                    let attemptsLabel = attempts.count == 1 ? "1 attempt" : "\(attempts.count) attempts"
                    Text("Created in \(Int(record.creationSeconds)) s · \(attemptsLabel)")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(MemoryMode.allCases, id: \.self) { mode in
                        let results = attempts.filter { $0.mode == mode }
                        if !results.isEmpty {
                            let successes = results.filter(\.success).count
                            let seconds = results.reduce(0) { $0 + $1.elapsed } / Double(results.count)
                            let hints = results.reduce(0) { $0 + $1.hints }
                            let hintLabel = hints == 1 ? "1 hint" : "\(hints) hints"
                            Text("\(mode.title) · \(successes)/\(results.count) · \(seconds.formatted(.number.precision(.fractionLength(1)))) s · \(hintLabel)")
                                .font(.caption)
                        }
                    }
                    Button("Delete Scene…", role: .destructive) { deleting = true }
                } else {
                    ContentUnavailableView("Memory Palace", systemImage: "photo.on.rectangle",
                                           description: Text("Choose a saved scene to edit or practice."))
                }
                Spacer()
                if let error = library.problem { Text(error).foregroundStyle(.secondary) }
                Button("Clear Memory…", role: .destructive) { clearing = true }
                    .disabled(library.catalog.scenes.isEmpty && library.catalog.places.isEmpty)
            }
            .padding(20).frame(minWidth: 350, minHeight: 380)
        }
        // A macOS sheet leaves the word in the list and the detail heading
        // behind it. Hide both while testing recall, including for VoiceOver.
        .blur(radius: practice == nil ? 0 : 24)
        .accessibilityHidden(practice != nil)
        .task { await library.reload() }
        .task(id: selectedContent) {
            record = nil
            guard let selection, selectedContent != nil else { return }
            do {
                let entry = try await library.archive.scene(id: selection)
                if !Task.isCancelled { record = entry }
            } catch {
                if !Task.isCancelled { library.problem = error.localizedDescription }
            }
        }
        .sheet(item: $practice) { item in
            MemoryQuiz(record: item, library: library)
        }
        .confirmationDialog("Delete this scene and its practice results?", isPresented: $deleting) {
            Button("Delete", role: .destructive) {
                guard let id = selection else { return }
                selection = nil
                Task { await library.change { try await library.archive.remove(id) } }
            }
        }
        .confirmationDialog("Clear all saved scenes, places and practice results?", isPresented: $clearing) {
            Button("Clear Memory", role: .destructive) {
                selection = nil
                Task { await library.change { try await library.archive.clear() } }
            }
        }
    }
}

struct MemoryQuiz: View {
    let record: MemoryRecord
    let library: MemoryLibrary
    @Environment(\.dismiss) private var dismiss
    @State private var mode: MemoryMode = .together
    @State private var answer = ""
    @State private var hints = 0
    @State private var started = Date()
    @State private var result: Bool?
    @State private var picture: Data?
    @State private var readyMode: MemoryMode?
    @State private var saving = false
    @FocusState private var answering: Bool
    private var allowed: [MemoryMode] {
        MemoryMode.allCases.filter { mode in
            switch mode {
            case .text: return true
            case .place: return record.scene.place != nil
            case .object: return !record.scene.objects.isEmpty
            case .together: return record.scene.place != nil && !record.scene.objects.isEmpty
            }
        }
    }

    var body: some View {
        VStack(spacing: 14) {
            Picker("Cue", selection: $mode) {
                ForEach(allowed, id: \.self) { Text($0.title).tag($0) }
            }.pickerStyle(.segmented).disabled(saving)
            if readyMode != mode {
                ProgressView().frame(height: 205)
                Button("Cancel") { dismiss() }
            } else if mode != .text, picture == nil {
                Text("This image couldn’t be shown. Try another cue.")
                Button("Cancel") { dismiss() }
            } else if let result {
                Label(record.encounter.word, systemImage: result ? "checkmark.circle" : "arrow.uturn.backward")
                    .font(.title)
                if let render = record.render { MemoryThumbnail(data: render).frame(height: 205) }
                Text(record.encounter.translation)
                HStack {
                    Button("Done") { dismiss() }
                    Button("Try Again") { reset() }.keyboardShortcut(.defaultAction)
                }
            } else {
                if mode == .text { Text(record.scene.meaning).font(.title2) }
                else if let picture { MemoryThumbnail(data: picture).frame(height: 205) }
                if hints > 0 { Text(record.scene.hint.isEmpty ? record.scene.meaning : record.scene.hint) }
                TextField("Recall the word", text: $answer).focused($answering).onSubmit { check() }
                HStack {
                    Button("Cancel") { dismiss() }.disabled(saving)
                    Button("Hint") { hints += 1 }.disabled(saving || hints > 0)
                    Spacer()
                    Button("Check") { check() }.keyboardShortcut(.defaultAction).disabled(saving || trimmedAnswer.isEmpty)
                }
            }
            if let problem = library.problem { Text(problem) }
        }
        .padding(20).frame(width: 460)
        .onAppear { if !allowed.contains(mode) { mode = allowed.first ?? .text } }
        .task(id: mode) {
            readyMode = nil
            var scene = record.scene
            scene.mode = mode
            let image = await Task.detached { try? MemoryRenderer.render(scene) }.value
            guard !Task.isCancelled, scene.mode == mode else { return }
            picture = image
            readyMode = mode
            reset()
        }
    }

    private func reset() {
        answer = ""
        hints = 0
        result = nil
        started = Date()
        answering = true
    }

    private var trimmedAnswer: String { answer.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func check() {
        guard !trimmedAnswer.isEmpty, readyMode == mode, !saving, result == nil else { return }
        let attempts = library.catalog.attempts.filter { $0.encounter == record.id }
        let due = MemoryAttempt.due(since: record.saved, attempts: attempts, now: Date()) ?? 0
        let success = trimmedAnswer.caseInsensitiveCompare(record.encounter.word) == .orderedSame
        let attempt = MemoryAttempt(encounter: record.id, mode: mode, intervalDays: due,
                                    elapsed: Date().timeIntervalSince(started), hints: hints, success: success)
        saving = true
        Task {
            await library.change { try await library.archive.record(attempt) }
            result = success
            saving = false
        }
    }
}
