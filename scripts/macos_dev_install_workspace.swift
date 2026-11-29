import AppKit

enum WorkspaceError: Error {
    case invalidArguments, unexpectedApplication, quitRefused, quitTimedOut
}

@MainActor
func run() async throws {
    let arguments = CommandLine.arguments
    guard arguments.count == 3 else { throw WorkspaceError.invalidArguments }
    let url = URL(fileURLWithPath: arguments[2]).resolvingSymlinksInPath()
    let executable = url.appendingPathComponent("Contents/MacOS/Translator")
    let identifier = "com.translator.desktop"

    func matches(_ app: NSRunningApplication) -> Bool {
        app.bundleIdentifier == identifier
            && app.bundleURL?.resolvingSymlinksInPath().path == url.path
            && app.executableURL?.resolvingSymlinksInPath().path == executable.path
    }

    switch arguments[1] {
    case "stop":
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
            .filter { $0.bundleURL?.resolvingSymlinksInPath().path == url.path && !$0.isTerminated }
        guard apps.count <= 1 else { throw WorkspaceError.unexpectedApplication }
        guard let app = apps.first else { print("stopped"); return }
        guard matches(app) else { throw WorkspaceError.unexpectedApplication }
        guard app.terminate() || app.isTerminated else { throw WorkspaceError.quitRefused }
        let deadline = ContinuousClock.now.advanced(by: .seconds(12))
        while !app.isTerminated {
            guard ContinuousClock.now < deadline else { throw WorkspaceError.quitTimedOut }
            try await Task.sleep(for: .milliseconds(100))
        }
        print("quit")
    case "start":
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        let app = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        guard matches(app), !app.isTerminated else { throw WorkspaceError.unexpectedApplication }
        print(app.processIdentifier)
    default:
        throw WorkspaceError.invalidArguments
    }
}

do {
    try await run()
} catch {
    FileHandle.standardError.write(Data("Translator workspace: \(error)\n".utf8))
    exit(1)
}
