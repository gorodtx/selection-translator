import Foundation
import Security

/// An opt-in test domain keeps first-run and hot-key probes out of the user's defaults.
enum AppDefaults {
    private static let isolatedStore: UserDefaults? = {
        if let suite = ProcessInfo.processInfo.environment["TRANSLATOR_DEFAULTS_SUITE"],
           !suite.isEmpty, let isolated = UserDefaults(suiteName: suite) {
            return isolated
        }
        return nil
    }()
    static let store: UserDefaults = isolatedStore ?? .standard
    static var isIsolated: Bool { isolatedStore != nil }
}

/// A request is only a record of asking. macOS still decides whether this process has access.
enum PermissionPrompt: String {
    case accessibility = "accessibilityPermissionRequested"
    case screenCapture = "screenCapturePermissionRequested"

    static let currentBuild: String = {
        var running: SecCode?
        var executable: SecStaticCode?
        var information: CFDictionary?
        let flags = SecCSFlags(rawValue: 0)
        if SecCodeCopySelf(flags, &running) == errSecSuccess, let running,
           SecCodeCopyStaticCode(running, flags, &executable) == errSecSuccess, let executable,
           SecCodeCopySigningInformation(executable, flags, &information) == errSecSuccess,
           let hash = (information as? [String: Any])?[kSecCodeInfoUnique as String] as? Data {
            return "cdhash:" + hash.base64EncodedString()
        }
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        return "build:" + (build ?? "development")
    }()

    func wasRequested(in defaults: UserDefaults, build: String = currentBuild) -> Bool {
        defaults.string(forKey: rawValue) == build
    }

    func record(in defaults: UserDefaults, build: String = currentBuild) {
        defaults.set(build, forKey: rawValue)
    }
}
