import AppKit
import Observation
import TranslatorCore

@MainActor
@Observable
final class MemoryLibrary {
    let archive: MemoryArchive
    private(set) var catalog = MemoryArchive.Catalog()
    var problem: String?
    var location: MemoryLocationMode {
        didSet { AppDefaults.store.set(location.rawValue, forKey: MemoryLocationMode.key) }
    }
    private var reloadID = UUID()

    init() {
        let path: URL
        if AppDefaults.isIsolated {
            let parent = URL(fileURLWithPath: IPCClient.defaultSocketPath()).deletingLastPathComponent()
            path = parent.appendingPathComponent("Memory", isDirectory: true)
        } else {
            path = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Translator/Memory", isDirectory: true)
        }
        archive = MemoryArchive(directory: path)
        location = MemoryLocationMode(rawValue: AppDefaults.store.string(forKey: MemoryLocationMode.key) ?? "") ?? .manual
    }

    func reload() async {
        let id = UUID()
        reloadID = id
        do {
            let updated = try await archive.catalog()
            guard id == reloadID else { return }
            catalog = updated
            problem = nil
        } catch {
            if id == reloadID { problem = error.localizedDescription }
        }
    }

    func change(_ update: () async throws -> Void) async {
        do {
            try await update()
            await reload()
        } catch { problem = error.localizedDescription }
    }
}
