import AppKit
import SwiftUI
import TranslatorCore

struct MemoryEditor: View {
    @Bindable var editor: MemoryEditorModel
    let lexical: AppleLexical?
    let definitions: [String]
    var compact = false
    @State private var advanced = false
    @State private var enlarged = false
    @State private var saving = false
    @State private var showPlaces = false
    @State private var placeName = ""
    @State private var city = ""
    @State private var perspective = ""
    @State private var hint = ""
    @State private var action = ""
    @State private var customMeaning = ""
    @State private var pos = ""
    @State private var savingPlace = false

    private var scene: MemoryScene { editor.draft.scene }
    private var library: MemoryLibrary { editor.library }
    private var disabled: Bool { saving || editor.applying || editor.savingScene }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(editor.encounter.word).font(.headline).lineLimit(1)
                Spacer()
                Button { editor.draft.step(back: true) } label: { Image(systemName: "arrow.uturn.backward") }
                    .keyboardShortcut("z").help("Undo").disabled(editor.draft.undo.isEmpty)
                Button { editor.draft.step(back: false) } label: { Image(systemName: "arrow.uturn.forward") }
                    .keyboardShortcut("z", modifiers: [.command, .shift]).help("Redo").disabled(editor.draft.redo.isEmpty)
                Button { enlarged = true } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                    .help("Enlarge")
            }
            MemoryCanvas(editor: editor).frame(maxHeight: compact ? 112 : 205).frame(maxWidth: .infinity)
            MemoryShelfView(editor: editor, row: editor.objects, compact: compact)
            MemoryShelfView(editor: editor, row: editor.places, compact: compact)

            Picker("Scene", selection: Binding(get: { scene.mode }, set: { mode in
                editor.draft.update {
                    $0.mode = mode
                    if !$0.visible.contains(where: { $0.id == scene.selected }) { $0.selected = $0.visible.last?.id }
                }
            })) {
                ForEach(MemoryMode.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .labelsHidden().pickerStyle(.segmented)
            HStack {
                Button("Places…") { showPlaces = true }
                Button("Save Scene") { save() }.disabled(!editor.canConfirm)
                Spacer()
                Button(advanced ? "Compact" : "Edit Layers") { advanced.toggle() }
            }
            if advanced {
                Toggle("Add the next object as a new layer", isOn: $editor.addLayer)
                    .disabled(scene.objects.count >= 6)
                if !scene.visible.isEmpty { MemoryLayerControls(editor: editor) }
            }

            DisclosureGroup("Meaning and associations") {
                meaningControls
            }
            DisclosureGroup("Place and perspective") {
                placeControls
            }
            if let message = editor.message ?? library.problem {
                Text(message).font(.subheadline).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .disabled(disabled)
        .onAppear {
            placeName = scene.placeName
            city = scene.city
            perspective = scene.perspective
            hint = scene.hint
            action = scene.action
            customMeaning = scene.meaning
            pos = scene.partOfSpeech
            editor.open()
        }
        .onChange(of: editor.location.current) { _, value in
            if let value, library.location != .manual, placeName.isEmpty, city.isEmpty, perspective.isEmpty {
                editor.suggestPlace(value)
            }
        }
        .onChange(of: library.location) { _, mode in
            if mode == .manual { editor.location.cancel() }
        }
        .onChange(of: scene.placeName) { _, value in placeName = value }
        .onChange(of: scene.city) { _, value in city = value }
        .onChange(of: scene.perspective) { _, value in perspective = value }
        .onChange(of: scene.hint) { _, value in hint = value }
        .onChange(of: scene.action) { _, value in action = value }
        .onChange(of: scene.meaning) { _, value in customMeaning = value }
        .onChange(of: scene.partOfSpeech) { _, value in pos = value }
        .sheet(isPresented: $enlarged) {
            VStack {
                MemoryCanvas(editor: editor)
                MemoryLayerControls(editor: editor)
                Button("Done") { enlarged = false }.keyboardShortcut(.defaultAction)
            }.padding(20).frame(width: 720, height: 760)
        }
        .sheet(isPresented: $showPlaces) {
            MemoryPlaces(library: library) { place, picture in
                editor.use(place, picture: picture)
                showPlaces = false
            }
        }
        .background {
            AnkiImagePaste(isEnabled: !disabled, receive: { data in
                editor.paste(data, row: scene.selected == scene.place?.id && scene.place != nil ? editor.places : editor.objects)
            }).frame(width: 0, height: 0)
        }
    }

    private var meaningControls: some View {
        VStack(alignment: .leading, spacing: 7) {
            Menu("Choose a sense") {
                ForEach(lexical?.groupedEntries ?? [], id: \.pos) { entry in
                    ForEach(entry.senses, id: \.index) { sense in
                        Button("\(entry.pos) · \(sense.translation)") { editor.changeMeaning(sense.translation, pos: entry.pos) }
                    }
                }
                ForEach(definitions, id: \.self) { definition in
                    Button(definition) { editor.changeMeaning(definition, pos: "") }
                }
            }
            HStack {
                TextField("Meaning", text: $customMeaning).onSubmit { editor.changeMeaning(customMeaning, pos: pos) }
                TextField("Part of speech", text: $pos).frame(width: 108)
                Button("Use") { editor.changeMeaning(customMeaning, pos: pos) }
            }
            if let suggestions = editor.suggestions {
                terms("Synonyms", suggestions.synonyms)
                terms("Related", suggestions.related)
                terms("Sounds", suggestions.sounds)
                terms("Actions", suggestions.actions)
            }
            TextField("What happens here?", text: $action)
                .onChange(of: action) { _, value in editor.draft.update { $0.action = value } }
            TextField("Optional hint", text: $hint)
                .onChange(of: hint) { _, value in editor.draft.update { $0.hint = String(value.prefix(500)) } }
        }.padding(.top, 6)
    }

    @ViewBuilder
    private func terms(_ title: String, _ words: [String]) -> some View {
        if !words.isEmpty {
            HStack {
                Text(title).foregroundStyle(.secondary).frame(width: 78, alignment: .leading)
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(words, id: \.self) { word in
                            Button(word) {
                                if title == "Actions" { action = word }
                                else { editor.objects.query = word; editor.search(editor.objects) }
                            }.controlSize(.small)
                        }
                    }
                }
            }
        }
    }

    private var placeControls: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                TextField("Place", text: $placeName)
                TextField("City", text: $city)
                TextField("View", text: $perspective)
            }
            HStack {
                Button("Search Place") {
                    editor.draft.update { $0.placeName = placeName; $0.city = city; $0.perspective = perspective }
                    editor.places.query = editor.placeQuery
                    editor.search(editor.places)
                }.disabled(placeName.isEmpty)
                Button("Save View") { savePlace() }.disabled(scene.place == nil || placeName.isEmpty || savingPlace)
                if library.location != .manual { Button("Find Nearby") { editor.location.request() } }
            }
            if let message = editor.location.message { SettingsNote(message) }
            if !editor.location.nearby.isEmpty {
                Menu("Nearby places") {
                    ForEach(editor.location.nearby) { choice in
                        Button(choice.name) { editor.setPlace(choice) }
                    }
                }
            }
        }.padding(.top, 6)
    }

    private func savePlace() {
        guard var image = scene.place?.picture else { return }
        image.viewLabel = perspective.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = placeName, town = city
        editor.draft.update { $0.placeName = name; $0.city = town; $0.perspective = image.viewLabel ?? "" }
        editor.places.query = editor.placeQuery
        savingPlace = true
        Task {
            defer { savingPlace = false }
            await library.change {
                var place = MemoryPlace(name: name, city: town, perspectives: [])
                if let previous = try await library.archive.place(named: name, city: town),
                   previous.city.caseInsensitiveCompare(town) == .orderedSame { place = previous }
                place.perspectives.removeAll { $0.id == image.id }
                place.perspectives.insert(image, at: 0)
                place.used = Date()
                try await library.archive.save(place)
                editor.places.savedPlace = place
            }
        }
    }

    private func save() {
        saving = true
        Task {
            defer { saving = false }
            do {
                _ = try await editor.save()
                editor.message = "Scene saved in Memory."
            } catch is CancellationError {
                return
            } catch { editor.message = error.localizedDescription }
        }
    }
}

struct MemoryWindow: View {
    let editor: MemoryEditorModel
    let lexical: AppleLexical?
    let definitions: [String]

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                MemoryEditor(editor: editor, lexical: lexical, definitions: definitions, compact: geometry.size.height < 630)
                    .padding(geometry.size.height < 630 ? 12 : 20)
            }
        }
        .frame(minWidth: 450, minHeight: 420)
        .onDisappear { editor.close() }
    }
}
