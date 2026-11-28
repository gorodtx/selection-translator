import Foundation

/// The checked suggestions and manual values belonging to one Add to Anki draft.
public struct AnkiDraftValues {
    public private(set) var items: [String] = []
    private var custom: [String] = []
    private var checked: Set<String> = []

    public init() {}

    public var selection: [String] { items.filter(checked.contains) }

    public func includes(_ value: String) -> Bool { checked.contains(value) }

    public mutating func setIncluded(_ value: String, _ included: Bool) {
        if included { checked.insert(value) } else { checked.remove(value) }
    }

    public mutating func load(_ suggestions: [String]) {
        let previous = Set(items)
        var seen: Set<String> = []
        items = (suggestions + custom).filter { seen.insert($0).inserted }
        checked.formIntersection(seen)
        checked.formUnion(seen.subtracting(previous))
    }

    /// The description, when provided, travels in the same Examples value as its sentence.
    @discardableResult
    public mutating func add(_ input: String, description: String = "") -> Bool {
        let value = Self.singleLine(input)
        guard !value.isEmpty else { return false }
        let detail = Self.singleLine(description)
        let entry = detail.isEmpty ? value : "\(value) — \(detail)"
        if !items.contains(entry) {
            items.append(entry)
            custom.append(entry)
        }
        checked.insert(entry)
        return true
    }

    private static func singleLine(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
