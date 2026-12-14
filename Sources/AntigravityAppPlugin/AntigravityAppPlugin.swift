import AppKit
import ClaudeStatisticsKit
import Foundation

/// Terminal / GUI host plugin for Google's Antigravity desktop application
/// (`com.google.antigravity`).
///
/// Teaches Claude Statistics that `com.google.antigravity` is a valid focus
/// target (so Notch hooks fired from inside Antigravity.app aren't dropped as
/// an unclaimed host and clicking a Notch card focuses Antigravity.app), and
/// provides launcher actions for opening workspaces or resuming conversations.
@objc(AntigravityAppPlugin)
public final class AntigravityAppPlugin: NSObject, TerminalPlugin {
    public static let manifest = PluginManifest(bundle: Bundle(for: AntigravityAppPlugin.self))!

    public let descriptor = TerminalDescriptor(
        id: "com.google.antigravity",
        displayName: "Antigravity",
        category: .terminal,
        bundleIdentifiers: ["com.google.antigravity"],
        terminalNameAliases: ["antigravity", "antigravity.app", "agy"],
        processNameHints: ["antigravity", "agy"],
        focusPrecision: .appOnly,
        autoLaunchPriority: nil,
        boundProviderID: "antigravity"
    )

    public override init() { super.init() }

    public func detectInstalled() -> Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: descriptor.bundleIdentifiers.first ?? "") != nil
    }

    public func makeFocusStrategy() -> (any TerminalFocusStrategy)? {
        AntigravityAppFocusStrategy()
    }

    public func makeLauncher() -> (any TerminalLauncher)? {
        AntigravityAppLauncher(bundleIdentifiers: Array(descriptor.bundleIdentifiers))
    }
}

struct AntigravityAppLauncher: TerminalLauncher {
    let bundleIdentifiers: [String]

    func launch(_ request: TerminalLaunchRequest) {
        DiagnosticLogger.shared.info(
            "Antigravity app launch executable=\(request.executable) arguments=\(request.arguments.joined(separator: " ")) cwd=\(request.cwd)"
        )

        if request.executable == "agy",
           let sessionID = resumeSessionID(from: request.arguments) {
            copyCommandAndNotify(request, messageKey: "detail.resumeCopiedManual")
            let activated = activateAntigravityApp()
            DiagnosticLogger.shared.info("Antigravity app launch resume fallback session=\(sessionID) activate=\(activated)")
            return
        }

        if request.executable == "agy",
           request.arguments.isEmpty,
           openWorkspace(request.cwd) {
            return
        }

        if request.executable == "agy",
           request.arguments.isEmpty,
           case .newSession = request.intent {
            _ = activateAntigravityApp()
            return
        }

        if let url = URL(string: "antigravity://"), NSWorkspace.shared.open(url) {
            return
        }

        _ = activateAntigravityApp()
    }

    private func openWorkspace(_ path: String) -> Bool {
        guard let appURL = appURL() else { return false }

        let expanded = (path as NSString).expandingTildeInPath
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return false
        }

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open(
            [URL(fileURLWithPath: expanded, isDirectory: true)],
            withApplicationAt: appURL,
            configuration: configuration
        )
        _ = activateAntigravityApp()
        return true
    }

    private func resumeSessionID(from arguments: [String]) -> String? {
        guard arguments.count == 2,
              ["--conversation", "--resume", "-r", "resume"].contains(arguments[0]),
              !arguments[1].isEmpty else {
            return nil
        }
        return arguments[1]
    }

    private func copyCommandAndNotify(_ request: TerminalLaunchRequest, messageKey: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(request.commandInWorkingDirectory, forType: .string)
        TerminalDispatch.notify(NSLocalizedString(messageKey, comment: ""))
    }

    private func activateAntigravityApp() -> Bool {
        if let running = bundleIdentifiers
            .lazy
            .flatMap({ NSRunningApplication.runningApplications(withBundleIdentifier: $0) })
            .first {
            running.unhide()
            let activated = running.activate(options: [.activateAllWindows])
            let reopened = running.bundleIdentifier.map { runAppleScript(command: "reopen", bundleIdentifier: $0) } ?? false
            let appleActivated = running.bundleIdentifier.map { runAppleScript(command: "activate", bundleIdentifier: $0) } ?? false
            return activated || reopened || appleActivated
        }

        guard let appURL = appURL() else { return false }

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: appURL, configuration: configuration)
        return true
    }

    private func appURL() -> URL? {
        bundleIdentifiers
            .lazy
            .compactMap({ NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) })
            .first
    }

    private func runAppleScript(command: String, bundleIdentifier: String) -> Bool {
        let escaped = bundleIdentifier
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let source = "tell application id \"\(escaped)\" to \(command)"
        var error: NSDictionary?
        guard let script = NSAppleScript(source: source) else { return false }
        script.executeAndReturnError(&error)
        if let error {
            DiagnosticLogger.shared.warning("Antigravity app launch AppleScript \(command) failed error=\(error)")
            return false
        }
        return true
    }
}

struct AntigravityAppFocusStrategy: TerminalFocusStrategy {
    private let bundleIdentifier = "com.google.antigravity"

    func capability(for target: TerminalFocusTarget) -> TerminalFocusCapability {
        .appOnly
    }

    func directFocus(target: TerminalFocusTarget) async -> TerminalFocusExecutionResult? {
        await activate(sessionId: target.sessionId)
    }

    func resolvedFocus(target: TerminalFocusTarget) async -> TerminalFocusExecutionResult? {
        await activate(sessionId: target.sessionId)
    }

    @MainActor
    private func activate(sessionId: String?) -> TerminalFocusExecutionResult {
        let activated = activateAntigravityApp()
        DiagnosticLogger.shared.info(
            "Antigravity app focus result session=\(sessionId ?? "-") mode=activateOnly activate=\(activated)"
        )

        return activated
            ? TerminalFocusExecutionResult(capability: .appOnly, resolvedStableID: nil)
            : TerminalFocusExecutionResult(capability: .unresolved, resolvedStableID: nil)
    }

    @MainActor
    private func activateAntigravityApp() -> Bool {
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).first {
            app.unhide()
            let activated = app.activate(options: [.activateAllWindows])
            let reopened = runAppleScript(command: "reopen")
            let appleActivated = runAppleScript(command: "activate")
            return activated || reopened || appleActivated
        }

        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) else {
            return false
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: appURL, configuration: configuration)
        return true
    }

    @MainActor
    private func runAppleScript(command: String) -> Bool {
        let source = "tell application id \"\(bundleIdentifier)\" to \(command)"
        var error: NSDictionary?
        guard let script = NSAppleScript(source: source) else { return false }
        script.executeAndReturnError(&error)
        if let error {
            DiagnosticLogger.shared.warning("Antigravity app focus AppleScript \(command) failed error=\(error)")
            return false
        }
        return true
    }
}
