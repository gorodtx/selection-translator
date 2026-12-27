import Foundation

/// A manifest contains only searchable metadata. Images are read on demand.
/// Write the new body first, then replace the manifest atomically.
public actor MemoryArchive {
    public enum Conflict: LocalizedError, Equatable {
        case changed
        public var errorDescription: String? {
            "This scene was changed or removed in another window. Reopen it before saving."
        }
    }

    public struct Saved: Codable, Identifiable, Sendable {
        public var id: UUID { encounter.id }
        /// Changes on every successful scene write, independent of the selected
        /// encounter, and remains stable when only practice results change.
        public var contentID: UUID { file }
        public let encounter: MemoryEncounter
        public let saved: Date
        public let place: String
        public let action: String
        public let mode: MemoryMode
        public let creationSeconds: Double
        // Optional for archives written before revision checks were introduced.
        public let revision: UInt64?
        fileprivate let file: UUID
    }

    public struct Place: Codable, Identifiable, Sendable {
        public let id: UUID
        public let name: String
        public let city: String
        public let favorite: Bool
        public let used: Date
        fileprivate let file: UUID
    }

    public struct Catalog: Codable, Sendable {
        public fileprivate(set) var scenes: [Saved] = []
        public fileprivate(set) var places: [Place] = []
        public fileprivate(set) var attempts: [MemoryAttempt] = []
        public init() {}

        public func scenes(for entry: Int, word: String) -> [Saved] {
            let key = word.trimmingCharacters(in: .whitespacesAndNewlines)
            return scenes.filter {
                $0.encounter.entryId == entry &&
                $0.encounter.word.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(key) == .orderedSame
            }
        }
    }

    private let directory: URL
    private let manager = FileManager.default
    private var manifest: URL { directory.appendingPathComponent("catalog.json") }

    public init(directory: URL) { self.directory = directory }

    public func catalog() throws -> Catalog {
        guard manager.fileExists(atPath: manifest.path) else { return Catalog() }
        return try read(Catalog.self, from: manifest)
    }

    private func body(_ id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString).appendingPathExtension("json")
    }

    private func read<T: Decodable>(_ type: T.Type, from url: URL) throws -> T {
        try JSONDecoder().decode(type, from: Data(contentsOf: url))
    }

    private func write<T: Encodable>(_ value: T, to url: URL) throws {
        try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(value).write(to: url, options: .atomic)
    }

    private func commit<T: Encodable>(_ value: T, file: UUID, index: Catalog, obsolete: UUID?) throws {
        try write(value, to: body(file))
        do { try write(index, to: manifest) }
        catch {
            try? manager.removeItem(at: body(file))
            throw error
        }
        if let obsolete { try? manager.removeItem(at: body(obsolete)) }
    }

    public func save(_ record: MemoryRecord, replacing expected: UInt64? = nil) throws {
        var index = try catalog()
        let previous = index.scenes.first { $0.id == record.id }
        if let previous {
            let actual = try previous.revision ?? read(MemoryRecord.self, from: body(previous.file)).revision
            guard actual == expected, record.revision >= actual else { throw Conflict.changed }
        } else if expected != nil {
            // A deleted scene must not be resurrected by an older editor.
            throw Conflict.changed
        }
        try Task.checkCancellation()
        let file = UUID()
        let summary = Saved(encounter: record.encounter, saved: record.saved, place: record.scene.placeName,
                            action: record.scene.action, mode: record.scene.mode, creationSeconds: record.creationSeconds,
                            revision: record.revision, file: file)
        index.scenes.removeAll { $0.id == record.id }
        index.scenes.insert(summary, at: 0)
        try commit(record, file: file, index: index, obsolete: previous?.file)
    }

    public func save(_ place: MemoryPlace) throws {
        var index = try catalog()
        let previous = index.places.first { $0.id == place.id }
        let file = UUID()
        index.places.removeAll { $0.id == place.id }
        index.places.insert(Place(id: place.id, name: place.name, city: place.city, favorite: place.favorite,
                                  used: place.used, file: file), at: 0)
        index.places.sort { a, b in a.favorite == b.favorite ? a.used > b.used : a.favorite }
        try commit(place, file: file, index: index, obsolete: previous?.file)
    }

    public func scene(id: UUID) throws -> MemoryRecord {
        guard let item = try catalog().scenes.first(where: { $0.id == id }) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        return try read(MemoryRecord.self, from: body(item.file))
    }

    public func place(id: UUID) throws -> MemoryPlace {
        guard let item = try catalog().places.first(where: { $0.id == id }) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        return try read(MemoryPlace.self, from: body(item.file))
    }

    public func place(named name: String, city: String) throws -> MemoryPlace? {
        func key(_ value: String) -> String {
            value.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
        }
        let label = key(name), town = key(city)
        guard !label.isEmpty else { return nil }
        let matches = try catalog().places.filter {
            key($0.name) == label && (town.isEmpty || key($0.city) == town)
        }
        // A chain with a branch in another city is not a reliable match.
        guard matches.count == 1, let match = matches.first else { return nil }
        return try read(MemoryPlace.self, from: body(match.file))
    }

    public func record(_ attempt: MemoryAttempt) throws {
        var index = try catalog()
        guard index.scenes.contains(where: { $0.id == attempt.encounter }) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        index.attempts.append(attempt)
        try write(index, to: manifest)
    }

    public func remove(_ id: UUID) throws {
        var index = try catalog()
        let files = index.scenes.filter { $0.id == id }.map(\.file) + index.places.filter { $0.id == id }.map(\.file)
        index.places.removeAll { $0.id == id }
        index.scenes.removeAll { $0.id == id }
        index.attempts.removeAll { $0.encounter == id }
        try write(index, to: manifest)
        for file in files { try manager.removeItem(at: body(file)) }
    }

    public func clear() throws {
        if manager.fileExists(atPath: directory.path) { try manager.removeItem(at: directory) }
    }
}
