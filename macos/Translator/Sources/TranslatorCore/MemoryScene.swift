import Foundation

public struct MemorySuggestions: Codable, Equatable, Sendable {
    public let synonyms: [String]
    public let related: [String]
    public let sounds: [String]
    public let actions: [String]
}

public struct MemorySource: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let title: String
    public let source: String
    public let license: String
    public let author: String

    public var credit: String {
        [title, author, license, source, "Adapted in Translator"].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

public struct MemoryPage: Codable, Sendable {
    public let items: [MemorySource]
    public let more: Bool
}

public enum MemoryMode: String, Codable, CaseIterable, Sendable {
    case object, place, together, text

    public var title: String {
        switch self {
        case .object: return "Object only"
        case .place: return "Place only"
        case .together: return "Together"
        case .text: return "No image"
        }
    }
}

public struct MemoryPicture: Codable, Equatable, Identifiable, Sendable {
    public var id = UUID()
    public var title: String
    public var data: Data
    public var source: MemorySource?
    // Only a label the user entered may be used in a place search. The title
    // can contain a private filename or the original photographer's title.
    public var viewLabel: String?

    public init(title: String, data: Data, source: MemorySource? = nil) {
        self.title = title
        self.data = data
        self.source = source
    }
}

public struct MemoryPose: Codable, Equatable, Sendable {
    public var x = 0.5
    public var y = 0.5
    public var scale = 1.0
    public var angle = 0.0
    public var mirrored = false
    public var crop = 0.0
    public var shadow = false
    public init() {}

    public mutating func move(x: Double, y: Double, snap: Bool) {
        func position(_ value: Double) -> Double {
            let clamped = min(1, max(0, value))
            if snap, abs(clamped - 0.5) < 0.025 { return 0.5 }
            return clamped
        }
        self.x = position(x)
        self.y = position(y)
    }
}

public struct MemoryLayer: Codable, Equatable, Identifiable, Sendable {
    public var id = UUID()
    public var picture: MemoryPicture
    public var pose = MemoryPose()
    public var cutout: MemoryPicture?
    public var appearance: MemoryPicture { cutout ?? picture }

    public init(picture: MemoryPicture) { self.picture = picture }

    public mutating func replace(with picture: MemoryPicture) {
        self.picture = picture
        cutout = nil
    }
}

public struct MemoryScene: Codable, Equatable, Sendable {
    public var mode: MemoryMode = .together
    public var place: MemoryLayer?
    public var objects: [MemoryLayer] = []
    public var selected: UUID?
    public var placeName = ""
    public var city = ""
    public var perspective = ""
    public var meaning = ""
    public var partOfSpeech = ""
    public var hint = ""
    public var action = ""
    public init() {}

    public var visible: [MemoryLayer] {
        let background = place.map { [$0] } ?? []
        switch mode {
        case .object: return objects
        case .place: return background
        case .together: return background + objects
        case .text: return []
        }
    }

    public var credits: String {
        var seen = Set<String>()
        return visible.compactMap { $0.picture.source?.credit }
            .filter { seen.insert($0).inserted }.joined(separator: "\n")
    }

    public var selectedLayer: MemoryLayer? {
        (objects + (place.map { [$0] } ?? [])).first { $0.id == selected }
    }

    public mutating func choose(_ picture: MemoryPicture, place isPlace: Bool, adding: Bool = false) {
        if isPlace {
            if place == nil { place = MemoryLayer(picture: picture) }
            else { place?.replace(with: picture) }
            selected = place?.id
        } else if !adding, let index = objects.firstIndex(where: { $0.id == selected }) ?? objects.indices.last {
            objects[index].replace(with: picture)
            selected = objects[index].id
        } else if objects.count < 6 {
            var layer = MemoryLayer(picture: picture)
            layer.pose.scale = 0.55
            layer.pose.shadow = true
            objects.append(layer)
            selected = layer.id
        }
    }

    public mutating func editSelected(_ change: (inout MemoryLayer) -> Void) {
        if let index = objects.firstIndex(where: { $0.id == selected }) {
            change(&objects[index])
        } else if place?.id == selected, place != nil {
            change(&place!)
        }
    }

    public mutating func reorder(by offset: Int) {
        guard let index = objects.firstIndex(where: { $0.id == selected }) else { return }
        let destination = min(objects.count - 1, max(0, index + offset))
        objects.insert(objects.remove(at: index), at: destination)
    }

    public mutating func removeSelected() {
        if selected == place?.id { place = nil }
        objects.removeAll { $0.id == selected }
        selected = objects.last?.id ?? place?.id
    }
}

public struct MemoryDraft: Sendable {
    public let encounter: UUID
    public private(set) var revision: UInt64 = 0
    public private(set) var scene: MemoryScene
    public private(set) var undo: [MemoryScene] = []
    public private(set) var redo: [MemoryScene] = []

    public init(encounter: UUID, scene: MemoryScene = MemoryScene(), revision: UInt64 = 0) {
        self.encounter = encounter
        self.scene = scene
        self.revision = revision
    }

    public mutating func update(_ change: (inout MemoryScene) -> Void, recording: Bool = true) {
        let before = scene
        change(&scene)
        guard before != scene else { return }
        if recording {
            undo.append(before)
            if undo.count > 16 { undo.removeFirst() }
            redo.removeAll()
        }
        revision &+= 1
    }

    public mutating func step(back: Bool) {
        guard let previous = back ? undo.popLast() : redo.popLast() else { return }
        if back { redo.append(scene) } else { undo.append(scene) }
        scene = previous
        revision &+= 1
    }
}

public struct MemoryEncounter: Codable, Identifiable, Sendable {
    public let id: UUID
    public let entryId: Int?
    public let word: String
    public let translation: String
    public let started: Date

    public init(id: UUID, entryId: Int?, word: String, translation: String, started: Date = Date()) {
        self.id = id
        self.entryId = entryId
        self.word = word
        self.translation = translation
        self.started = started
    }
}

public struct MemoryRecord: Codable, Identifiable, Sendable {
    public var id: UUID { encounter.id }
    public let encounter: MemoryEncounter
    public let scene: MemoryScene
    public let render: Data?
    public let saved: Date
    public let creationSeconds: Double
    public let revision: UInt64

    public init(encounter: MemoryEncounter, scene: MemoryScene, render: Data?, creationSeconds: Double,
                revision: UInt64, saved: Date = Date()) {
        self.encounter = encounter
        self.scene = scene
        self.render = render
        self.creationSeconds = creationSeconds
        self.revision = revision
        self.saved = saved
    }
}

public struct MemoryPlace: Codable, Identifiable, Sendable {
    public var id = UUID()
    public var name: String
    public var city: String
    public var favorite = false
    public var used = Date()
    public var perspectives: [MemoryPicture]
    public init(name: String, city: String, perspectives: [MemoryPicture]) {
        self.name = name
        self.city = city
        self.perspectives = perspectives
    }
}

public struct MemoryAttempt: Codable, Identifiable, Sendable {
    public var id = UUID()
    public let encounter: UUID
    public let mode: MemoryMode
    public let intervalDays: Int
    public let elapsed: Double
    public let hints: Int
    public let success: Bool
    public let date: Date

    public init(encounter: UUID, mode: MemoryMode, intervalDays: Int, elapsed: Double, hints: Int,
                success: Bool, date: Date = Date()) {
        self.encounter = encounter
        self.mode = mode
        self.intervalDays = intervalDays
        self.elapsed = elapsed
        self.hints = hints
        self.success = success
        self.date = date
    }

    public static func due(since saved: Date, attempts: [MemoryAttempt], now: Date) -> Int? {
        let elapsed = now.timeIntervalSince(saved)
        return [1, 7, 30].first { day in
            elapsed >= Double(day) * 86400 && !attempts.contains { $0.intervalDays == day }
        }
    }
}
