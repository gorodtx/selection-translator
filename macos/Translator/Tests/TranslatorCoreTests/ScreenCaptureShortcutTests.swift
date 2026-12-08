import Testing
@testable import TranslatorCore

@Suite struct ScreenCaptureShortcutTests {
    private let controlE = KeyCombo(keyCode: 14, modifiers: KeyCombo.controlMask)
    private let controlShiftE = KeyCombo(keyCode: 14, modifiers: KeyCombo.controlMask | KeyCombo.shiftMask)

    @Test func automaticAddsShiftAndFollowsTranslationChanges() {
        let shortcut = ScreenCaptureShortcut(storageString: nil)
        #expect(shortcut.resolve(translationShortcut: controlE).combo == controlShiftE)

        let defaultCombo = KeyCombo.defaultCombo
        let expected = KeyCombo(keyCode: defaultCombo.keyCode, modifiers: defaultCombo.modifiers | KeyCombo.shiftMask)
        #expect(shortcut.resolve(translationShortcut: defaultCombo).combo == expected)
    }

    @Test func automaticNeedsAnUnshiftedTranslationShortcut() {
        let shortcut = ScreenCaptureShortcut.automatic
        #expect(shortcut.resolve(translationShortcut: nil) == .translationShortcutMissing)
        #expect(shortcut.resolve(translationShortcut: controlShiftE) == .translationShortcutUsesShift)
        #expect(shortcut.resolve(translationShortcut: controlShiftE).combo == nil)
    }

    @Test func customSurvivesPersistenceAndTranslationChanges() {
        let choice = ScreenCaptureShortcut.custom(controlShiftE)
        let restored = ScreenCaptureShortcut(storageString: choice.storageString)
        #expect(restored == choice)
        #expect(restored.resolve(translationShortcut: controlE).combo == controlShiftE)
        #expect(restored.resolve(translationShortcut: .defaultCombo).combo == controlShiftE)
        #expect(restored.resolve(translationShortcut: nil).combo == controlShiftE)
    }

    @Test func translationWinsADuplicateWithoutLosingTheSavedChoice() {
        let choice = ScreenCaptureShortcut.custom(controlShiftE)
        let conflict = choice.resolve(translationShortcut: controlShiftE)
        #expect(conflict == .sameAsTranslation(controlShiftE))
        #expect(conflict.combo == nil)
        #expect(choice.resolve(translationShortcut: controlE).combo == controlShiftE)
    }

    @Test func clearingAndResettingHaveDistinctStoredChoices() {
        let disabled = ScreenCaptureShortcut(storageString: ScreenCaptureShortcut.disabled.storageString)
        #expect(disabled.resolve(translationShortcut: controlE) == .disabled)

        let automatic = ScreenCaptureShortcut(storageString: ScreenCaptureShortcut.automatic.storageString)
        #expect(ScreenCaptureShortcut.automatic.storageString == nil)
        #expect(automatic.resolve(translationShortcut: controlE).combo == controlShiftE)
    }

    @Test(arguments: ["invalid", "14:0", "14:512"])
    func invalidStoredChoicesFallBackToAutomatic(_ stored: String) {
        #expect(ScreenCaptureShortcut(storageString: stored) == .automatic)
    }
}
