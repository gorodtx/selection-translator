import AppKit
import SwiftUI
import TranslatorCore

/// General: what setup still needs (only while it needs something), the shortcuts, and
/// opening at login.
struct GeneralSettingsPane: View {
    @Bindable var model: AppModel
    var applyHotKey: (KeyCombo?) -> Void
    var suspendHotKey: (Bool) -> Void
    var applyCaptureHotKey: () -> Void
    @State private var recordingCaptureShortcut = false
    @State private var rejectedCaptureCombo: KeyCombo?

    var body: some View {
        SettingsPane {
            if !model.setupPlan.checklist.isEmpty {
                SettingsSection(title: "Setup") {
                    SetupChecklist(model: model) {
                        ShortcutRecorderField.current?.beginRecording()
                    }
                }
                SettingsDivider()
            }

            SettingsSection(title: "Shortcut") {
                ShortcutRecorder(
                    combo: model.hotKey,
                    onChange: { combo in
                        model.updateHotKey(combo)
                        applyHotKey(combo)
                    },
                    onRecordingChange: suspendHotKey
                )
                SettingsNote(
                    model.hotKey == nil
                        ? "No shortcut. Translate is still in the Services menu."
                        : "Also available in the Services menu."
                )
            }

            SettingsSection(title: "Screen Capture") {
                HStack(spacing: 8) {
                    CaptureShortcutRecorder(
                        combo: model.captureHotKey,
                        onChange: updateCaptureShortcut,
                        onRecordingChange: { recording in
                            recordingCaptureShortcut = recording
                            if recording { rejectedCaptureCombo = nil }
                            suspendHotKey(recording)
                        }
                    )
                    if model.captureShortcut != .automatic {
                        Button("Use Automatic") {
                            rejectedCaptureCombo = nil
                            _ = model.updateCaptureShortcut(.automatic)
                            applyCaptureHotKey()
                        }
                    }
                }
                captureShortcutStatus
            }

            SettingsSection(title: "Memory") {
                Picker("Location", selection: Binding(
                    get: { model.memory.location }, set: { model.memory.location = $0 }
                )) {
                    ForEach(MemoryLocationMode.allCases, id: \.self) { mode in Text(mode.title).tag(mode) }
                }
                .labelsHidden()
                SettingsNote("Optional one-time location for nearby places. Image searches use place names only.")
            }

            SettingsSection(title: "Startup") {
                // Read from the system every time the window becomes key: the user can
                // change it in System Settings and the app is never told.
                SettingsToggle(
                    title: "Open at login",
                    description: "The shortcut works only while the app is open.",
                    isOn: Binding(
                        get: { model.loginItem.isOn },
                        set: { model.setLoginItem($0) }
                    )
                ) {
                    loginItemState
                }
            }
        }
    }

    private func updateCaptureShortcut(_ combo: KeyCombo?) -> KeyCombo? {
        let accepted = model.updateCaptureShortcut(combo.map(ScreenCaptureShortcut.custom) ?? .disabled)
        rejectedCaptureCombo = accepted ? nil : combo
        if recordingCaptureShortcut {
            // The recorder commits through onChange without sending a separate stop event.
            // Resume both registrations once, using the newly saved choice.
            recordingCaptureShortcut = false
            suspendHotKey(false)
        } else if accepted {
            applyCaptureHotKey()
        }
        return model.captureHotKey
    }

    @ViewBuilder
    private var captureShortcutStatus: some View {
        if let rejectedCaptureCombo, rejectedCaptureCombo == model.hotKey {
            duplicateCaptureStatus(rejectedCaptureCombo)
        } else {
            switch model.captureShortcutResolution {
            case let .available(combo):
                if model.captureShortcutRegistration == false && !recordingCaptureShortcut {
                    SettingsStatus(
                        level: .warning,
                        title: ShortcutAvailability.conflict(for: combo)?.message(for: combo)
                            ?? "\(combo.displayString) is unavailable.",
                        note: "Record a different shortcut."
                    )
                } else if model.captureShortcut == .automatic {
                    SettingsNote("Automatic. Adds Shift to the translation shortcut.")
                }
            case .translationShortcutMissing:
                SettingsNote("No translation shortcut to use automatically. Record a shortcut for screen capture.")
            case .translationShortcutUsesShift:
                SettingsNote("The translation shortcut already uses Shift. Record a different shortcut.")
            case let .sameAsTranslation(combo):
                duplicateCaptureStatus(combo)
            case .disabled:
                SettingsNote("No screen capture shortcut.")
            }
        }
    }

    private func duplicateCaptureStatus(_ combo: KeyCombo) -> some View {
        SettingsStatus(
            level: .warning,
            title: "\(combo.displayString) is already used for translation.",
            note: "Record a different shortcut."
        )
    }

    /// Registered already but not approved, or a state this build does not know: said
    /// under the checkbox's text, with the one button that helps.
    @ViewBuilder
    private var loginItemState: some View {
        if let problem = model.settingsProblems[.loginItem] {
            SettingsStatus(level: .error, title: problem)
        }
        switch model.loginItem {
        case .requiresApproval:
            SettingsStatus(level: .warning, title: "Waiting for your approval in System Settings.")
            Button("Open Login Items…") { LoginItem.openSettings() }
        case .unavailable:
            SettingsStatus(level: .unknown, title: "The system reported a state this version does not understand.")
        case .enabled, .notRegistered:
            EmptyView()
        }
    }
}

/// Reuses the native recorder while keeping the setup checklist pointed at the ordinary field.
private struct CaptureShortcutRecorder: NSViewRepresentable {
    var combo: KeyCombo?
    var onChange: (KeyCombo?) -> KeyCombo?
    var onRecordingChange: (Bool) -> Void

    func makeNSView(context: Context) -> ShortcutRecorderField {
        let translationField = ShortcutRecorderField.current
        let field = ShortcutRecorderField()
        ShortcutRecorderField.current = translationField
        field.setAccessibilityLabel("Screen Capture Shortcut")
        configure(field)
        return field
    }

    func updateNSView(_ field: ShortcutRecorderField, context: Context) {
        configure(field)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ShortcutRecorderField, context: Context) -> CGSize? {
        CGSize(width: ShortcutRecorderField.width, height: nsView.intrinsicContentSize.height)
    }

    private func configure(_ field: ShortcutRecorderField) {
        field.onRecordingChange = onRecordingChange
        field.onChange = { [weak field] combo in
            let resolved = onChange(combo)
            // Restore the displayed value after a rejected chord, even if the model stayed the same.
            if field?.combo != resolved { field?.combo = resolved }
        }
        if field.combo != combo { field.combo = combo }
    }
}
