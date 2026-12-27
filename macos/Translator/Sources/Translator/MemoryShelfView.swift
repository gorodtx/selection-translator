import AppKit
import SwiftUI
import TranslatorCore
import UniformTypeIdentifiers

struct MemoryShelfView: View {
    @Bindable var editor: MemoryEditorModel
    @Bindable var row: MemoryShelf
    var compact = false
    @State private var scrollTarget: String?
    @Environment(\.accessibilityReduceMotion) private var reducedMotion
    @Environment(\.colorSchemeContrast) private var contrast

    private var name: String { row.place ? "Place" : "Object" }
    private var active: MemoryPicture? {
        let scene = editor.draft.scene
        if row.place { return scene.place?.picture }
        return scene.objects.first { $0.id == scene.selected }?.picture ?? scene.objects.last?.picture
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                Text(name).font(.headline).frame(width: 58, alignment: .leading)
                TextField(row.place ? "Place, city, view" : "Search images", text: Binding(
                    get: { row.query },
                    set: { value in
                        row.cancel()
                        row.query = value
                        row.auto = false
                    }
                ))
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { editor.search(row) }
                Button { editor.search(row) } label: { Image(systemName: "magnifyingglass") }
                    .help("Search \(name.lowercased())")
                Menu {
                    Button("Choose File…") { chooseFile() }
                    Button("Paste Image") { paste() }
                    Divider()
                    ForEach(ImageSearchProvider.allCases, id: \.self) { provider in
                        Button(provider.rawValue) { browser(provider) }
                    }
                } label: { Image(systemName: "photo.badge.plus") }
                .fixedSize()
                .help("Image from a file, clipboard or browser")
            }
            ScrollViewReader { reader in
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 7) {
                        if let active, !row.sources.contains(where: { $0.id == active.source?.id }),
                           row.savedPlace?.perspectives.contains(where: { $0.id == active.id }) != true {
                            tile(active.title, selected: true) { MemoryThumbnail(data: active.data) } action: {}
                        }
                        if let saved = row.savedPlace {
                            ForEach(saved.perspectives) { view in
                                let title = view.viewLabel?.isEmpty == false ? view.viewLabel ?? "" : saved.name
                                tile("Saved · \(title)", selected: active?.id == view.id) {
                                    MemoryThumbnail(data: view.data)
                                } action: { editor.use(saved, picture: view) }
                                .help("Saved · \(title)")
                            }
                        }
                        ForEach(row.candidates, id: \.name) { attachment in
                            tile("Use \(attachment.name)", selected: false) {
                                MemoryThumbnail(data: attachment.imageData)
                            } action: {
                                editor.choose(row, adding: editor.addLayer && !row.place) {
                                    MemoryPicture(title: attachment.name, data: attachment.imageData)
                                }
                                row.candidates.removeAll { $0.name == attachment.name }
                            }
                        }
                        ForEach(row.sources) { item in
                            tile(item.title, selected: active?.source?.id == item.id) {
                                if let image = row.previews[item.id] {
                                    Image(decorative: image, scale: 1).resizable().scaledToFill()
                                } else {
                                    ProgressView().controlSize(.small)
                                }
                            } action: { editor.select(item, row: row) }
                            .id(item.id)
                            .help(item.credit)
                        }
                        if row.more {
                            Button("More") { editor.search(row, next: true) }
                                .disabled(row.searching)
                        }
                        if row.searching && row.sources.isEmpty { ProgressView().controlSize(.small) }
                        if row.sources.isEmpty && row.candidates.isEmpty && !row.searching && active == nil {
                            Text(row.place ? "Choose a place or drop a photo" : "Drop a photo or paste with ⌘V")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .padding(3)
                    .scrollTargetLayout()
                }
                .scrollIndicators(.automatic)
                .frame(height: compact ? 51 : 76)
                .focusable()
                .accessibilityLabel("\(name) images")
                .onMoveCommand { direction in
                    guard direction == .left || direction == .right, !row.sources.isEmpty else { return }
                    let current = row.sources.firstIndex { $0.id == scrollTarget ?? active?.source?.id } ?? -1
                    let next = min(row.sources.count - 1, max(0, current + (direction == .right ? 1 : -1)))
                    let item = row.sources[next]
                    scrollTarget = item.id
                    withAnimation(reducedMotion ? nil : Motion.stateChange) { reader.scrollTo(item.id, anchor: .center) }
                    editor.select(item, row: row)
                }
            }
            if let message = row.message {
                Text(message).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if !compact, let source = active?.source {
                HStack {
                    Text([source.author, source.license].joined(separator: " · ")).lineLimit(1)
                    if let url = URL(string: source.source) { Link("Source", destination: url) }
                }.font(.caption).foregroundStyle(.secondary)
            }
        }
        .onDrop(of: [.fileURL, .image], isTargeted: nil, perform: drop)
        .onChange(of: row.query) { _, _ in row.browserTask?.cancel() }
    }

    private func tile<Content: View>(_ title: String, selected: Bool, @ViewBuilder content: () -> Content,
                                    action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ZStack(alignment: .bottomTrailing) {
                content().frame(width: compact ? 58 : 81, height: compact ? 41 : 65).clipped()
                if selected && !row.place && editor.findingObjects {
                    ProgressView().controlSize(.mini).padding(4).background(.regularMaterial, in: Circle()).padding(3)
                } else if selected {
                    Image(systemName: "checkmark.circle.fill").symbolRenderingMode(.palette)
                        .foregroundStyle(.white, Color.accentColor).padding(4)
                }
            }
            .background(.quaternary)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .stroke(selected ? Color.accentColor : Color.secondary.opacity(0.5),
                            lineWidth: selected || contrast == .increased ? 2 : 1)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(selected && !row.place && editor.findingObjects ? "Isolating object" : "")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func chooseFile() {
        let picker = NSOpenPanel()
        picker.allowedContentTypes = AnkiImageAttachment.formats
        picker.allowsMultipleSelection = false
        let generation = row.generation
        picker.begin { response in
            guard response == .OK, let url = picker.url, generation == row.generation else { return }
            editor.useFile(url, row: row)
        }
    }

    private func paste() {
        let clipboard = NSPasteboard.general
        let types = AnkiImageAttachment.formats.map { NSPasteboard.PasteboardType($0.identifier) }
        let data = clipboard.availableType(from: types).flatMap { clipboard.data(forType: $0) }
        editor.paste(data, row: row)
    }

    private func browser(_ provider: ImageSearchProvider) {
        row.browserTask?.cancel()
        row.candidates = []
        let query = row.query
        row.browserTask = Task {
            do {
                try await AnkiImageSearch.start(provider: provider, query: query, waiting: {
                    row.message = "Download an image, then choose its preview here."
                }, offer: { candidate in
                    row.candidates.removeAll { $0.name == candidate.name }
                    row.candidates.insert(candidate, at: 0)
                    if row.candidates.count > 6 { row.candidates.removeLast() }
                    row.message = "Choose a downloaded image to use it."
                })
            } catch {
                if !Task.isCancelled { row.message = error.localizedDescription }
            }
        }
    }

    func drop(_ providers: [NSItemProvider]) -> Bool {
        guard let item = providers.first else { return false }
        let generation = row.generation
        if item.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            item.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
                guard let data, let url = URL(dataRepresentation: data, relativeTo: nil), url.isFileURL else { return }
                Task { @MainActor in
                    if row.generation == generation { editor.useFile(url, row: row) }
                }
            }
        } else if let type = AnkiImageAttachment.formats.first(where: { item.hasItemConformingToTypeIdentifier($0.identifier) }) {
            item.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, _ in
                Task { @MainActor in
                    if row.generation == generation { editor.paste(data, row: row) }
                }
            }
        } else { return false }
        return true
    }
}
