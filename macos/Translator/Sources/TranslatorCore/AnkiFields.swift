import Foundation

/// Whether the configured field names match the note type Anki actually has.
///
/// Getting one wrong is invisible in Settings and fails much later, when a card is added,
/// far from the setting that caused it. The rule that matters here is a negative one: an
/// empty field list means there is nothing to compare against — the note type does not
/// exist, or Anki is closed, and both answer alike — so flagging every name at that point
/// would paint a correct configuration red. That is why the decision lives in a pure
/// function instead of in the view.
public struct AnkiFieldIssue: Equatable, Sendable, Identifiable {
    public let configured: String
    /// A field the note type does have that differs only in case or surrounding space,
    /// when there is one. Then the fix is obvious rather than a hunt.
    public let suggestion: String?

    public var id: String { configured }

    public init(configured: String, suggestion: String? = nil) {
        self.configured = configured
        self.suggestion = suggestion
    }
}

public enum AnkiFieldCheck {
    /// Anki's own refusal, plus what it means here.
    ///
    /// A mistyped field name makes Anki answer "cannot create note because it is empty",
    /// which sends the user to look at the card — the note is not empty, the name is
    /// wrong. Both halves are known on this side, so the message says both. With nothing
    /// known, Anki's words stand alone rather than being decorated with a guess.
    public static func explain(failure: String, issues: [AnkiFieldIssue]) -> String {
        guard !issues.isEmpty else { return failure }
        let names = issues.map { "“\($0.configured)”" }.joined(separator: ", ")
        let plural = issues.count == 1 ? "no" : "none of"
        let suggestion = issues.compactMap(\.suggestion).first
        let fix = suggestion.map { " Anki has “\($0)”." } ?? ""
        return "\(failure) The note type has \(plural) \(names).\(fix) Fix the field mapping in Settings."
    }

    /// What Add to Anki says before a card is added with names the note type lacks, so
    /// the user fixes the mapping instead of meeting Anki's "cannot create note because it
    /// is empty" afterwards. Nil when nothing is wrong, or nothing is known.
    ///
    /// The suggestions are named only when every name has one: then the whole fix is a
    /// matter of capitals, and saying so is quicker than a list of what is missing.
    public static func warning(issues: [AnkiFieldIssue], noteType: String) -> String? {
        guard !issues.isEmpty else { return nil }
        let quoted = { (names: [String]) in listed(names.map { "“\($0)”" }) }
        let target = noteType.trimmingCharacters(in: .whitespaces)
        let of = target.isEmpty ? "the note type" : target
        let verb = issues.count == 1 ? "isn’t a field" : "aren’t fields"
        var text = "\(quoted(issues.map(\.configured))) \(verb) of \(of)."
        let suggestions = issues.compactMap(\.suggestion)
        if suggestions.count == issues.count {
            text += " Anki has \(quoted(suggestions))."
        }
        return text
    }

    /// "a", "a and b", "a, b and c".
    private static func listed(_ items: [String]) -> String {
        guard let last = items.last else { return "" }
        return items.count == 1 ? last : items.dropLast().joined(separator: ", ") + " and " + last
    }

    /// Configured names the note type does not have. Empty when nothing can be concluded.
    public static func issues(configured: [String], modelFields: [String]) -> [AnkiFieldIssue] {
        // Nothing to compare against is not the same as everything being wrong.
        guard !modelFields.isEmpty else { return [] }

        let known = Set(modelFields.map { $0.trimmingCharacters(in: .whitespaces) })
        // A name differing only in case is the common mistake, and worth naming outright.
        var nearby: [String: String] = [:]
        for field in modelFields {
            let key = field.trimmingCharacters(in: .whitespaces).lowercased()
            if nearby[key] == nil { nearby[key] = field }
        }

        var reported = Set<String>()
        return configured.compactMap { name in
            let trimmed = name.trimmingCharacters(in: .whitespaces)
            // An empty mapping means "leave this field alone", which the backend honours
            // by dropping it. Not a mistake, so not a warning.
            guard !trimmed.isEmpty, !known.contains(trimmed) else { return nil }
            guard reported.insert(trimmed).inserted else { return nil }
            return AnkiFieldIssue(configured: name, suggestion: nearby[trimmed.lowercased()])
        }
    }
}

/// What is still missing before a note can be added at all.
///
/// The backend refuses `anki.prepare_upsert` with one generic "not configured" error
/// unless the deck, the note type and all five field names are set (`is_config_ready` in
/// `anki_flow.py`). The Add to Anki window has to say which of those is missing and where
/// to fix it, so the same rule is stated here, where it is tested.
public enum AnkiSetupGap: Equatable, Sendable {
    case deck
    case noteType
    case fieldNames

    public static func gaps(in settings: AnkiSettings) -> [AnkiSetupGap] {
        let blank = { (value: String) in value.trimmingCharacters(in: .whitespaces).isEmpty }
        var gaps: [AnkiSetupGap] = []
        if blank(settings.deck) { gaps.append(.deck) }
        if blank(settings.model) { gaps.append(.noteType) }
        let fields = settings.fields
        if [fields.word, fields.translation, fields.exampleEn, fields.definitionsEn, fields.image].contains(where: blank) {
            gaps.append(.fieldNames)
        }
        return gaps
    }

    /// One sentence saying what to do in Settings, or nil when nothing is missing.
    public static func instruction(for gaps: [AnkiSetupGap]) -> String? {
        if gaps == [.fieldNames] { return "Fill in the field names in Settings." }
        let items = gaps.map { gap in
            switch gap {
            case .deck: return "a deck"
            case .noteType: return "a note type"
            case .fieldNames: return "field names"
            }
        }
        guard let last = items.last else { return nil }
        let list = items.count == 1 ? last : items.dropLast().joined(separator: ", ") + " and " + last
        return "Choose \(list) in Settings."
    }
}

/// The lookup an Add to Anki note is prepared from.
///
/// The backend keeps one prepared note, and it belongs to the current lookup: a lookup of
/// another word, opening a history entry, or closing the session (Esc or a click outside
/// the popup) drops it, and adding then fails with "Prepare an upsert first.". The window
/// compares what it prepared from with what the app holds now.
public struct AnkiNoteSource: Equatable, Sendable {
    /// The looked-up text, as the Word row shows it.
    public var text: String
    public var requestId: Int
    public var encounter: UUID?
    /// How many times the backend session has been closed so far.
    public var closedSessions: Int
    /// The lookup had its final result. A note prepared from a partial one is prepared
    /// again when the final one arrives.
    public var finished: Bool

    public init(text: String, requestId: Int, closedSessions: Int, finished: Bool = true, encounter: UUID? = nil) {
        self.text = text
        self.requestId = requestId
        self.closedSessions = closedSessions
        self.finished = finished
        self.encounter = encounter
    }

    /// The same lookup, whether or not it has finished since.
    public func isSameLookup(as other: AnkiNoteSource) -> Bool {
        text == other.text && requestId == other.requestId && encounter == other.encounter
    }
}

/// What Add to Anki does when the lookup under it changes while it is open.
public enum AnkiSheetFollowUp: Equatable, Sendable {
    /// Still the lookup it was prepared from.
    case keep
    /// The lookup is still translating; prepare once it has finished.
    case wait
    /// A lookup finished with something to add: prepare the note from it.
    case prepare
    /// Nothing is left to add from: the session was closed, or the new lookup has no
    /// result. The window closes rather than offer an Add that must fail.
    case close

    public static func after(
        preparedFrom prepared: AnkiNoteSource?,
        now: AnkiNoteSource,
        loading: Bool,
        canAdd: Bool
    ) -> AnkiSheetFollowUp {
        // Not prepared yet: the first preparation reads the lookup as it is then.
        guard let prepared else { return .keep }
        // A closed session has no active request, and the backend drops a preparation
        // made for none without answering.
        if now.closedSessions != prepared.closedSessions { return .close }
        if now.isSameLookup(as: prepared) {
            // The same word looked up again reuses the entry and keeps the prepared note;
            // one prepared before the lookup finished is prepared again from the result.
            guard !prepared.finished, !loading else { return .keep }
            return canAdd ? .prepare : .close
        }
        if loading { return .wait }
        return canAdd ? .prepare : .close
    }
}
