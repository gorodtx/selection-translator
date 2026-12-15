import AppKit
import SwiftUI
import TranslatorCore

/// Add to Anki: pick the values to send, then create a new note or update the notes that
/// already have this word. Mirrors the GTK dialog's decision model exactly.
///
/// Laid out like a settings pane (a right-aligned label column, controls stacked to its
/// right), with Cancel and the default button at the bottom right, outside any scrolling.
struct AnkiUpsertSheet: View {
    @Bindable var model: TranslationModel
    var openSettings: () -> Void
    var onFinished: (Bool) -> Void

    /// The window's size before the content has measured itself.
    static let initialSize = CGSize(width: Self.width, height: 300)
    private static let width: CGFloat = 510
    private static let placeholderHeight: CGFloat = 230
    /// `SettingsPane`'s horizontal padding, which the form sits in.
    private static let sideMargin: CGFloat = 30

    private enum Phase: Equatable {
        case preparing
        case ready
        /// AnkiConnect did not answer. Said before anything about settings: with Anki
        /// closed, the decks and note types Settings would offer cannot be listed either.
        case notRunning
        /// Anki answers, but settings lack what the backend needs; the sentence says what.
        case notSetUp(String)
        case failed(String)
    }

    @State private var phase: Phase = .preparing
    @State private var translations = AnkiDraftValues()
    @State private var definitions = AnkiDraftValues()
    @State private var examples = AnkiDraftValues()
    @State private var synonymInput = ""
    @State private var definitionInput = ""
    @State private var exampleInput = ""
    @State private var descriptionInput = ""
    @FocusState private var focusedInput: ManualInput?
    @State private var draftSource: AnkiNoteSource?
    @State private var translationAction: FieldAction = .mergeUniqueSelected
    @State private var definitionsAction: FieldAction = .mergeUniqueSelected
    @State private var examplesAction: FieldAction = .mergeUniqueSelected
    @State private var imageAction: ImageAction = .keepExisting
    @State private var attachment: AnkiStagedImage?
    @State private var previewImagePath: String?
    @State private var imageNotice: ImageNotice?
    @State private var imageTask: Task<Void, Never>?
    @State private var createNew = true
    @State private var targetNoteIds: Set<Int> = []
    @State private var isApplying = false
    @State private var applyFailure: String?
    @State private var formHeight: CGFloat = 0
    /// The newest preparation this window started; an older one finishing late is ignored.
    @State private var preparation = UUID()
    @State private var draftDeck: String?
    @State private var draftNoteType: String?

    private enum ManualInput: Hashable { case synonym, definition, example, description }
    private enum ImageNotice {
        case waiting, checking, error(String)
    }

    var body: some View {
        VStack(spacing: 0) {
            switch phase {
            case .preparing:
                ProgressView {
                    Text(model.state.loading ? "Translating “\(currentSource.text)”…" : "Reading your Anki collection…")
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, Self.sideMargin)
                .frame(height: Self.placeholderHeight)
            case .notRunning:
                // Try Again, the default button below, is the way forward once Anki is
                // open; the window also carries on by itself when Anki reports back.
                ContentUnavailableView(
                    "Anki Isn’t Running",
                    systemImage: "rectangle.stack.slash",
                    description: Text("Open Anki with the AnkiConnect add-on.")
                )
                .frame(height: Self.placeholderHeight)
            case let .notSetUp(instruction):
                // Its one way forward is the default button below, as in an alert.
                ContentUnavailableView(
                    "Anki Isn’t Set Up",
                    systemImage: "rectangle.stack",
                    description: Text(instruction)
                )
                .frame(height: Self.placeholderHeight)
            case let .failed(message):
                ContentUnavailableView(
                    "Can’t Read Anki",
                    systemImage: "exclamationmark.triangle",
                    description: Text(message)
                )
                .frame(height: Self.placeholderHeight)
            case .ready:
                if let preview = model.upsertPreview {
                    form(preview)
                }
            }
            footer
        }
        .frame(width: Self.width)
        .background {
            AnkiImagePaste(isEnabled: phase == .ready && !isApplying, receive: pasteImage)
                .frame(width: 0, height: 0)
        }
        .onAppear { prepare() }
        .onDisappear {
            preparation = UUID()
            resetDraft()
        }
        // Fixed in Settings while this window waited: carry on without being asked.
        .onChange(of: model.app.settings.anki) {
            if case .notSetUp = phase, AnkiSetupGap.gaps(in: model.app.settings.anki).isEmpty {
                prepare()
            }
        }
        // Anki opened while this window said it was not running.
        .onChange(of: model.app.ankiStatus.available) { _, available in
            if available, phase == .notRunning { prepare() }
        }
        // The field names fixed (in Settings, or by choosing another note type): prepare
        // again, since the notes that match this word are found through the word field.
        .onChange(of: model.app.ankiFieldIssues.isEmpty) { hadNone, hasNone in
            if !hadNone, hasNone, phase == .ready,
               draftNoteType == model.app.settings.anki.model, fieldWarning != nil {
                prepare()
            }
        }
        // A lookup can finish while its own Add to Anki window is open.
        .onChange(of: lookup) { followLookup() }
    }

    // MARK: - The lookup underneath

    /// The lookup the app holds now, in the terms the note was prepared from.
    private var currentSource: AnkiNoteSource {
        AnkiNoteSource(
            text: model.state.originalText.trimmingCharacters(in: .whitespacesAndNewlines),
            requestId: model.activeRequestId,
            closedSessions: model.isClosed ? 1 : 0,
            finished: !model.state.loading
        )
    }

    private struct Lookup: Equatable {
        var source: AnkiNoteSource
        var loading: Bool
        var canAdd: Bool
    }

    private var lookup: Lookup {
        Lookup(source: currentSource, loading: model.state.loading, canAdd: model.state.canAddAnki)
    }

    /// Follows a new lookup: prepares the note again from it once it has finished, and
    /// closes when there is nothing left to add from.
    private func followLookup() {
        let now = lookup
        switch AnkiSheetFollowUp.after(
            preparedFrom: model.ankiNoteSource, now: now.source, loading: now.loading, canAdd: now.canAdd
        ) {
        case .keep:
            break
        case .wait:
            preparation = UUID()
            model.abandonUpsertPreparation()
            applyFailure = nil
            phase = .preparing
        case .prepare:
            prepare()
        case .close:
            onFinished(false)
        }
    }

    // MARK: - Form

    /// The tallest the form may be before it scrolls: what the screen has left once the
    /// title bar and the button row are placed.
    private var formCap: CGFloat {
        let screen = NSScreen.main?.visibleFrame.height ?? 800
        return max(240, screen - 28 - 72 - 80)
    }

    private var formScrolls: Bool { formHeight > formCap }

    private func form(_ preview: UpsertPreview) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                SettingsPane {
                    sections(preview)
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { formHeight = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: formHeight > 0 ? min(formHeight, formCap) : nil)
            if formScrolls { Divider() }
        }
    }

    @ViewBuilder
    private func sections(_ preview: UpsertPreview) -> some View {
        SettingsSection(title: "Word") {
            // The word the values below were prepared from, not whatever the popup shows.
            Text(model.ankiNoteSource?.text ?? "")
                .lineLimit(2)
                .textSelection(.enabled)
        }
        SettingsSection(title: "Deck") { deckPicker }
        SettingsSection(title: "Note Type") {
            // The same pop-up as in Settings; a new note type has other fields, so the
            // preview is made again for it.
            if model.app.ankiNoteTypesSupported {
                AnkiNoteTypePicker(model: model.app, draftSelection: $draftNoteType) { prepare() }
            } else {
                Text(draftNoteType ?? model.app.settings.anki.model)
            }
        }

        SettingsDivider()

        SettingsSection(title: "Translations") {
            checkboxes($translations)
            manualField("Add synonym", text: $synonymInput, focus: .synonym) {
                if translations.add(synonymInput) { synonymInput = "" }
            }
        }
        SettingsSection(title: "Definitions") {
            checkboxes($definitions)
            manualField("Add definition", text: $definitionInput, focus: .definition) {
                if definitions.add(definitionInput) { definitionInput = "" }
            }
        }
        SettingsSection(title: "Examples") {
            checkboxes($examples)
            manualField("Add example", text: $exampleInput, focus: .example, submit: addExample)
            manualField("Description (optional)", text: $descriptionInput, focus: .description, submit: addExample)
        }
        SettingsSection(title: "Image") { imageControls(hasMatches: !preview.matches.isEmpty) }

        if !preview.matches.isEmpty {
            SettingsDivider()
            SettingsSection(title: "Note") { target(preview.matches) }
            SettingsSection(title: "Merge") { mergeGrid }
                .disabled(createNew)
        }
    }

    private func manualField(_ title: String, text: Binding<String>, focus: ManualInput,
                             submit: @escaping () -> Void) -> some View {
        TextField(title, text: text)
            .textFieldStyle(.roundedBorder)
            .controlSize(.small)
            .focused($focusedInput, equals: focus)
            .onSubmit(submit)
    }

    private func addExample() {
        guard examples.add(exampleInput, description: descriptionInput) else {
            focusedInput = .example
            return
        }
        exampleInput = ""
        descriptionInput = ""
        focusedInput = .example
    }

    private func checkboxes(_ values: Binding<AnkiDraftValues>) -> some View {
        ForEach(values.wrappedValue.items, id: \.self) { value in
            selectableCheckbox(value, isOn: Binding(
                get: { values.wrappedValue.includes(value) },
                set: { values.wrappedValue.setIncluded(value, $0) }
            ))
        }
    }

    private func selectableCheckbox(_ title: String, description: String? = nil, isOn: Binding<Bool>) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Toggle(title, isOn: isOn)
                .toggleStyle(SettingsToggleStyle.current)
                .labelsHidden()
            VStack(alignment: .leading, spacing: 2) {
                Text(title).fixedSize(horizontal: false, vertical: true)
                if let description { SettingsNote(description) }
            }
            .textSelection(.enabled)
        }
    }

    /// The deck is a pop-up of the collection's decks once Anki has listed them. Changing
    /// it changes the default deck (as Anki's own Add window does) and looks for matches
    /// in the new deck, since the matches found so far belong to the old one.
    private var deckPicker: some View {
        let current = draftDeck ?? model.app.settings.anki.deck
        // The configured deck leads the list when Anki does not have it, so the pop-up says
        // what is set; a blank one is no deck at all, not an empty item.
        let decks = model.app.ankiDecks.contains(current) || current.isEmpty
            ? model.app.ankiDecks
            : [current] + model.app.ankiDecks
        return Picker("Deck", selection: Binding(
            get: { current },
            set: { deck in
                guard deck != current, !isApplying else { return }
                draftDeck = deck
                model.app.settings.anki.deck = deck
                // Invalidate the old preview before an Add or Update can use it.
                // Preparation saves the deck along with the existing note type and fields.
                prepare()
            }
        )) {
            if current.isEmpty { Text("None").tag("") }
            ForEach(decks, id: \.self) { Text($0).tag($0) }
        }
        .labelsHidden()
        .fixedSize()
        .disabled(model.app.ankiDecks.isEmpty || isApplying)
        .help(model.app.ankiDecks.isEmpty ? "Anki hasn’t listed its decks. Is Anki running?" : "The deck the note goes to.")
    }

    @ViewBuilder
    private func imageControls(hasMatches: Bool) -> some View {
        HStack(spacing: 8) {
            Button("Search", action: searchForImage)
            Button("Choose…", action: chooseImage)
            if attachment != nil || previewImagePath != nil {
                Button("Remove", action: removeImage)
            }
        }
        .disabled(isApplying)
        if let name = attachment?.name ?? previewImagePath.map({ URL(fileURLWithPath: $0).lastPathComponent }) {
            SettingsNote(name)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(name)
            if hasMatches {
                SettingsToggle(
                    title: "Replace the image on existing notes",
                    isOn: Binding(
                        get: { imageAction == .replaceWithSelected },
                        set: { imageAction = $0 ? .replaceWithSelected : .keepExisting }
                    )
                )
                .disabled(createNew || isApplying)
            }
        }
        switch imageNotice {
        case .waiting:
            SettingsNote("Waiting for an image in Downloads…")
        case .checking:
            SettingsNote("Checking the image…")
        case let .error(message):
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(.secondary)
        case nil:
            SettingsNote("Paste a copied image with ⌘V.")
        }
    }

    @ViewBuilder
    private func target(_ matches: [UpsertMatch]) -> some View {
        Picker("Note", selection: $createNew) {
            Text("Create a new note").tag(true)
            Text(matches.count == 1 ? "Update the existing note" : "Update existing notes").tag(false)
        }
        .pickerStyle(.radioGroup)
        .labelsHidden()

        VStack(alignment: .leading, spacing: 6) {
            ForEach(matches) { match in
                selectableCheckbox(
                    match.word,
                    description: match.translation.isEmpty ? nil : match.translation,
                    isOn: Binding(
                        get: { targetNoteIds.contains(match.noteId) },
                        set: { on in
                            if on { targetNoteIds.insert(match.noteId) } else { targetNoteIds.remove(match.noteId) }
                        }
                    )
                )
            }
        }
        // Under the radio button's title, since these belong to the second choice.
        .padding(.leading, 20)
        .disabled(createNew)
    }

    /// How each field of an existing note takes the selected values.
    private var mergeGrid: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 8) {
            mergeRow("Translations", selection: $translationAction)
            mergeRow("Definitions", selection: $definitionsAction)
            mergeRow("Examples", selection: $examplesAction)
        }
    }

    private static let mergeOrder: [FieldAction] = [.mergeUniqueSelected, .replaceWithSelected, .keepExisting]

    private func mergeRow(_ title: String, selection: Binding<FieldAction>) -> some View {
        GridRow {
            Text(title)
            Picker(title, selection: selection) {
                ForEach(Self.mergeOrder, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.radioGroup)
            .horizontalRadioGroupLayout()
            .labelsHidden()
        }
    }

    // MARK: - Footer

    private var footer: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let status {
                Label {
                    Text(status.text)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: status.symbol)
                        .foregroundStyle(status.tint)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 12) {
                if isApplying {
                    ProgressView().controlSize(.small)
                }
                Spacer()
                Button {
                    onFinished(false)
                } label: {
                    Text("Cancel").frame(minWidth: 58)
                }
                .keyboardShortcut(.cancelAction)
                Button(action: primary.action) {
                    Text(primary.title).frame(minWidth: 58)
                }
                .keyboardShortcut(focusedInput == nil ? .defaultAction : nil)
                .disabled(!primary.enabled)
            }
        }
        // The pane's own side margin, so the buttons end where the divider and the text
        // above them end: one margin for the whole window.
        .padding(.horizontal, Self.sideMargin)
        .padding(.bottom, 20)
        // The pane already ends in its own 20 pt margin; a scrolled form or a placeholder
        // does not.
        .padding(.top, phase == .ready && !formScrolls ? 0 : 20)
    }

    private struct Status {
        let text: String
        let symbol: String
        let tint: Color
    }

    private var status: Status? {
        if let applyFailure {
            return Status(text: applyFailure, symbol: "xmark.circle.fill", tint: .red)
        }
        if phase == .ready, !model.app.ankiStatus.available {
            return Status(
                text: "Anki isn’t running. Open Anki with AnkiConnect to add the note.",
                symbol: "exclamationmark.triangle.fill",
                tint: .yellow
            )
        }
        if let fieldWarning {
            return Status(
                text: fieldWarning + " Fix the field names in Settings to add the note.",
                symbol: "exclamationmark.triangle.fill",
                tint: .yellow
            )
        }
        return nil
    }

    /// Mapped names the note type does not have. Anki drops a field it does not know and
    /// then refuses the note as empty, so Add is not offered until they are fixed.
    private var fieldWarning: String? {
        guard phase == .ready else { return nil }
        return AnkiFieldCheck.warning(issues: model.draftFieldIssues, noteType: draftNoteType ?? "")
    }

    /// The default button: what moves this window forward in its current state.
    private var primary: (title: String, enabled: Bool, action: () -> Void) {
        switch phase {
        case .notSetUp:
            return ("Open Settings…", true, openSettings)
        case .failed, .notRunning:
            return ("Try Again", true, { prepare() })
        case .preparing:
            return ("Add", false, {})
        case .ready:
            if fieldWarning != nil { return ("Open Settings…", true, openSettings) }
            return (createNew ? "Add" : "Update", canApply, { Task { await apply() } })
        }
    }

    private var canApply: Bool {
        guard phase == .ready, !isApplying, model.upsertPreview != nil else { return false }
        if case .checking = imageNotice { return false }
        if createNew {
            return !translations.selection.isEmpty || !definitions.selection.isEmpty || !examples.selection.isEmpty
        }
        return !targetNoteIds.isEmpty
    }

    // MARK: - Actions

    /// Prepares the note from the lookup the app holds now, and remembers which one that
    /// was: the Word row shows it, and a later lookup is measured against it.
    private func prepare() {
        let token = UUID()
        preparation = token
        let source = currentSource
        if draftSource?.isSameLookup(as: source) != true { resetDraft() }
        draftSource = source
        model.ankiNoteSource = source
        phase = .preparing
        applyFailure = nil
        formHeight = 0
        // Still translating: the backend has no result to prepare from yet, or only a
        // partial one. `followLookup` prepares once the lookup has finished.
        guard !model.state.loading else {
            model.abandonUpsertPreparation()
            return
        }
        Task { await finishPreparing(token) }
    }

    private func finishPreparing(_ token: UUID) async {
        guard token == preparation else { return }
        async let status: Void = model.app.refreshAnkiStatus()
        if draftDeck?.isEmpty != false { draftDeck = model.app.settings.anki.deck }
        if draftNoteType?.isEmpty != false { draftNoteType = model.app.settings.anki.model }
        await model.prepareUpsert(deck: draftDeck, noteType: draftNoteType)
        await status
        // A newer lookup or a closed window took over while this one was out.
        guard token == preparation else { return }
        guard let preview = model.upsertPreview else {
            // The status was asked alongside: an Anki that does not answer is the reason,
            // whatever else is missing.
            guard model.app.ankiStatus.available else {
                phase = .notRunning
                return
            }
            let gaps = AnkiSetupGap.gaps(in: model.app.settings.anki)
            if let instruction = AnkiSetupGap.instruction(for: gaps) {
                phase = .notSetUp(instruction)
            } else {
                phase = .failed(model.banner?.text ?? "Anki didn’t answer.")
            }
            return
        }
        translations.load(preview.values.translations)
        definitions.load(preview.values.definitionsEn)
        examples.load(preview.values.examplesEn)
        if attachment == nil { previewImagePath = preview.values.imagePath }
        createNew = preview.matches.isEmpty
        targetNoteIds = preview.matches.first.map { [$0.noteId] } ?? []
        phase = .ready
        #if ANKI_DELAYED_RESPONSE_PROBE
        AnkiDelayedResponseProbe.register(
            word: draftSource?.text ?? "",
            setDraft: { value, image in
                translations.add(value)
                pasteImage(image)
            },
            selection: { translations.selection },
            image: { attachment?.file },
            apply: { await apply() }
        )
        #endif
        if model.app.ankiStatus.available, model.app.ankiDecks.isEmpty {
            await model.app.loadDecks()
        }
    }

    private func resetDraft() {
        removeImage()
        draftSource = nil
        translations = AnkiDraftValues()
        definitions = AnkiDraftValues()
        examples = AnkiDraftValues()
        synonymInput = ""
        definitionInput = ""
        exampleInput = ""
        descriptionInput = ""
        focusedInput = nil
    }

    private func searchForImage() {
        let word = draftSource?.text ?? ""
        startImageTask(checking: false) {
            try await AnkiImageSearch.start(word: word, waiting: {
                imageNotice = .waiting
            }, rejected: { failure in
                imageNotice = .error(failure.localizedDescription)
            })
        }
    }

    private func pasteImage(_ data: Data?) {
        guard let data else {
            stopImageTask()
            imageNotice = .error("The clipboard doesn’t contain a supported image. Copy the image itself or choose a file.")
            return
        }
        startImageTask {
            try await Task.detached(priority: .utility) { try AnkiImageAttachment(data: data) }.value
        }
    }

    private func startImageTask(checking: Bool = true,
                                _ work: @escaping @MainActor () async throws -> AnkiImageAttachment) {
        stopImageTask()
        imageNotice = checking ? .checking : nil
        imageTask = Task {
            do {
                let image = try await work()
                try Task.checkCancellation()
                let staged = try await Task.detached(priority: .utility) { try image.stageForUpload() }.value
                try Task.checkCancellation()
                attachment = staged
                previewImagePath = nil
                imageAction = .replaceWithSelected
                imageNotice = nil
            } catch {
                guard !Task.isCancelled else { return }
                imageNotice = .error(error.localizedDescription)
            }
            imageTask = nil
        }
    }

    private func stopImageTask() {
        imageTask?.cancel()
        imageTask = nil
        switch imageNotice {
        case .waiting, .checking: imageNotice = nil
        case .error, nil: break
        }
    }

    private func removeImage() {
        stopImageTask()
        attachment = nil
        previewImagePath = nil
        imageAction = .keepExisting
        imageNotice = nil
    }

    private func chooseImage() {
        stopImageTask()
        let token = preparation
        let dialog = NSOpenPanel()
        dialog.allowsMultipleSelection = false
        dialog.canChooseDirectories = false
        dialog.allowedContentTypes = AnkiImageAttachment.formats
        dialog.prompt = "Choose"
        let pick = { (response: NSApplication.ModalResponse) in
            guard token == preparation, response == .OK, let url = dialog.url else { return }
            startImageTask {
                try await Task.detached(priority: .utility) { try AnkiImageAttachment(file: url) }.value
            }
        }
        // A sheet on this window, as file dialogs are when a window asks for them.
        if let window = NSApp.keyWindow {
            dialog.beginSheetModal(for: window, completionHandler: pick)
        } else {
            pick(dialog.runModal())
        }
    }

    private func apply() async {
        guard canApply else { return }
        isApplying = true
        applyFailure = nil
        defer { isApplying = false }
        stopImageTask()
        let token = preparation
        var decision = UpsertDecision(
            createNew: createNew,
            targetNoteIds: createNew ? [] : Array(targetNoteIds).sorted(),
            translationAction: translationAction,
            definitionsAction: definitionsAction,
            examplesAction: examplesAction,
            imageAction: imageAction,
            selectedTranslations: translations.selection,
            selectedDefinitionsEn: definitions.selection,
            selectedExamplesEn: examples.selection,
            imagePath: nil
        )

        var staged: AnkiStagedImage?
        defer { withExtendedLifetime(staged) {} }
        if decision.createNew || decision.imageAction == .replaceWithSelected {
            do {
                if let attachment {
                    staged = attachment
                } else if let previewImagePath {
                    staged = try await Task.detached(priority: .utility) {
                        try AnkiImageAttachment(file: URL(fileURLWithPath: previewImagePath)).stageForUpload()
                    }.value
                }
                decision.imagePath = staged?.file.path
            } catch {
                if token == preparation { imageNotice = .error(error.localizedDescription) }
                return
            }
        }
        guard token == preparation else { return }
        let success = await model.applyUpsert(decision)
        guard token == preparation else { return }
        if success {
            onFinished(true)
        } else {
            // Stay open with the choices intact, and say why here: the popup that would
            // show the banner is not on screen.
            applyFailure = model.banner?.text ?? "Anki didn’t add the note."
        }
    }
}
