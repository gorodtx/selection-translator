/// The saved choice for the screen capture shortcut, independent of the translation shortcut.
public enum ScreenCaptureShortcut: Equatable, Sendable {
    case automatic
    case custom(KeyCombo)
    case disabled

    public init(storageString: String?) {
        if storageString == "none" {
            self = .disabled
        } else if let storageString, let combo = KeyCombo(storageString: storageString), combo.isUsable {
            self = .custom(combo)
        } else {
            self = .automatic
        }
    }

    public var storageString: String? {
        switch self {
        case .automatic: return nil
        case let .custom(combo): return combo.storageString
        case .disabled: return "none"
        }
    }

    public enum Resolution: Equatable, Sendable {
        case available(KeyCombo)
        case translationShortcutMissing
        case translationShortcutUsesShift
        case sameAsTranslation(KeyCombo)
        case disabled

        public var combo: KeyCombo? {
            guard case let .available(combo) = self else { return nil }
            return combo
        }
    }

    public func resolve(translationShortcut: KeyCombo?) -> Resolution {
        switch self {
        case .automatic:
            guard let translationShortcut, translationShortcut.isUsable else {
                return .translationShortcutMissing
            }
            guard translationShortcut.modifiers & KeyCombo.shiftMask == 0 else {
                return .translationShortcutUsesShift
            }
            return .available(KeyCombo(
                keyCode: translationShortcut.keyCode,
                modifiers: translationShortcut.modifiers | KeyCombo.shiftMask
            ))
        case let .custom(combo):
            return combo == translationShortcut ? .sameAsTranslation(combo) : .available(combo)
        case .disabled:
            return .disabled
        }
    }
}
