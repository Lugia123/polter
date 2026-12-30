import AppKit
import SwiftUI
import Darwin

/// The only caller is the native Web Agent settings panel, never a WebView
/// message handler. The Chrome Apple Event alphabet is create a normal
/// diagnostics window, get its own tab ID, and read that tab's URL. No JS,
/// arbitrary command, browser history, or caller-provided path.
enum WebAgentDiagnostics {
    static let page = "chrome-extension://\(WebAgentExtensionFiles.extensionID)/diagnostic.html"

    static let managementAddress = "chrome://extensions/"
    static let managementScript = """
        tell application "Google Chrome"
            with timeout of 5 seconds
                if (count of windows) is 0 then make new window with properties {mode:"normal"}
                make new tab at end of tabs of front window with properties {URL:"\(managementAddress)"}
                activate
            end timeout
        end tell
        """

    enum Outcome: String, Sendable {
        case ready, not_connected, incompatible, unavailable, probing
        case timeout, chromeNotRunning, automationDenied, cancelled, readFailed, failed

        var extensionStatus: String {
            switch self {
            case .ready, .not_connected, .incompatible, .unavailable, .probing:
                return String(localized: "Responded (this diagnostic extension page)")
            default:
                return String(localized: "Unconfirmed")
            }
        }

        var hostStatus: String {
            switch self {
            case .ready: return String(localized: "Fixed version/status probe responded")
            case .not_connected: return String(localized: "Not connected")
            case .incompatible: return String(localized: "Incompatible version")
            case .unavailable: return String(localized: "Unavailable (interface missing, timeout, or invalid response)")
            case .probing: return String(localized: "Unconfirmed (extension responded, local probe incomplete)")
            case .timeout: return String(localized: "Unconfirmed (extension did not respond in time)")
            case .chromeNotRunning: return String(localized: "Unconfirmed (open regular Google Chrome first)")
            case .automationDenied: return String(localized: "Unconfirmed (Chrome automation permission denied)")
            case .cancelled: return String(localized: "Unconfirmed (diagnostic tab closed or left)")
            case .readFailed: return String(localized: "Unconfirmed (could not read diagnostic tab)")
            case .failed: return String(localized: "Unconfirmed (could not complete Chrome diagnostics)")
            }
        }
    }

    struct Result: Equatable, Sendable {
        let outcome: Outcome
        let version: String?

        init(_ outcome: Outcome, version: String? = nil) {
            self.outcome = outcome
            self.version = version
        }

        static func parse(_ answer: String) -> Self {
            let fields = answer.split(separator: ":", omittingEmptySubsequences: false)
            if fields.count == 1,
               let outcome = Outcome(rawValue: String(fields[0])),
               [.timeout, .automationDenied, .cancelled, .readFailed, .failed].contains(outcome) {
                return .init(outcome)
            }
            guard fields.count == 2,
                  let outcome = Outcome(rawValue: String(fields[0])),
                  [.ready, .not_connected, .incompatible, .unavailable, .probing].contains(outcome)
            else { return .init(.failed) }
            let version = String(fields[1])
            guard WebAgentExtensionFiles.validVersion(version) else { return .init(.failed) }
            return .init(outcome, version: version)
        }
    }

    /// The identifier is generated here, never read from the page. The script
    /// returns only one of our closed status values, and never passes browser
    /// URLs into application state or logs. The diagnostic tab is left visible
    /// so the person can close it themselves; no other tab is closed or read.
    static func script(for id: UUID) -> String {
        let token = id.uuidString.lowercased()
        return """
        try
          tell application id "com.google.Chrome"
            with timeout of 5 seconds
                set ownWindow to make new window with properties {mode:"normal"}
                set ownWindowID to id of ownWindow
                set ownTabID to id of active tab of ownWindow
                set URL of tab id ownTabID of window id ownWindowID to "\(page)#request=\(token)"
            end timeout
            set extensionAnswer to "timeout"
            set sawPage to false
            set replyPrefix to "\(page)#result=\(token):"
            repeat 16 times
                delay 0.5
                try
                    with timeout of 2 seconds
                        set ownURL to URL of tab id ownTabID of window id ownWindowID
                    end timeout
                    considering case
                        if ownURL starts with replyPrefix then
                            set sawPage to true
                            if (length of ownURL) > (length of replyPrefix) + 48 then return "readFailed"
                            set replyBody to text ((length of replyPrefix) + 1) thru -1 of ownURL
                            if replyBody starts with "probing:" then
                                set extensionAnswer to replyBody
                            else if replyBody starts with "ready:" or replyBody starts with "not_connected:" or replyBody starts with "incompatible:" or replyBody starts with "unavailable:" then
                                return replyBody
                            else
                                return "readFailed"
                            end if
                        else if ownURL is "\(page)#request=\(token)" then
                            set sawPage to true
                        else if not sawPage and (ownURL is "about:blank" or ownURL is "" or ownURL is "chrome://newtab/" or ownURL is "chrome://new-tab-page/") then
                            -- Chrome's new window may be between navigation and load.
                            set sawPage to false
                        else if ownURL starts with "chrome-error:" then
                            return "timeout"
                        else
                            return "cancelled"
                        end if
                    end considering
                on error number errNum
                    if errNum is -1728 then return "cancelled"
                    if errNum is -1743 then return "automationDenied"
                    return "readFailed"
                end try
            end repeat
            return extensionAnswer
          end tell
        on error number errNum
            if errNum is -1743 then return "automationDenied"
            return "failed"
        end try
        """
    }
}

/// Only one fixed child process at a time. Process termination is asynchronous;
/// neither Apple Events nor their permission prompt block the settings UI.
@MainActor
final class WebAgentDiagnosticsModel: ObservableObject {
    static let shared = WebAgentDiagnosticsModel()
    @Published private(set) var detecting = false
    @Published private(set) var result: WebAgentDiagnostics.Result?
    @Published private(set) var checkedAt: Date?
    private var generation = UUID()
    private var active: UUID?
    private var process: Process?
    private var deadline: Task<Void, Never>?
    private var timedOut = false

    func invalidate() {
        generation = UUID()
        result = nil
        checkedAt = nil
        stopProcess()
    }

    private func stopProcess() {
        guard let process, process.isRunning else { return }
        process.terminate()
        // A blocked Apple Event must not retain a worker forever. Kill only
        // our still-running child, not Chrome or a browser tab.
        Task {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard self.process === process, process.isRunning else { return }
            kill(process.processIdentifier, SIGKILL)
        }
    }

    // Separate the lifecycle from process IO for deterministic unit tests.
    func begin(enabled: Bool) -> UUID? {
        guard enabled, !detecting else { return nil }
        generation = UUID()
        result = nil
        checkedAt = nil
        detecting = true
        active = generation
        timedOut = false
        return generation
    }

    func finish(_ ticket: UUID, result: WebAgentDiagnostics.Result) {
        guard active == ticket else { return }
        deadline?.cancel()
        deadline = nil
        process = nil
        active = nil
        detecting = false
        guard generation == ticket else { return }
        self.result = timedOut ? .init(.timeout) : result
        checkedAt = Date()
    }

    func detect(enabled: Bool) {
        guard let ticket = begin(enabled: enabled) else { return }
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.Chrome").isEmpty else {
            finish(ticket, result: .init(.chromeNotRunning))
            return
        }
        let child = Process()
        let output = Pipe()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        child.arguments = ["-e", WebAgentDiagnostics.script(for: ticket)]
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        child.standardInput = FileHandle.nullDevice
        child.terminationHandler = { ended in
            // The fixed script returns up to 48 ASCII bytes. Do not log its
            // output or any Apple Event error text.
            let bytes = (try? output.fileHandleForReading.read(upToCount: 128)) ?? Data()
            let raw = String(data: bytes, encoding: .utf8) ?? ""
            let answer = raw.hasSuffix("\n") ? String(raw.dropLast()) : raw
            let result: WebAgentDiagnostics.Result = ended.terminationStatus == 0
                ? .parse(answer) : .init(.failed)
            Task { @MainActor in self.finish(ticket, result: result) }
        }
        process = child
        do {
            try child.run()
        } catch {
            finish(ticket, result: .init(.failed))
            return
        }
        deadline = Task {
            do { try await Task.sleep(nanoseconds: 15_000_000_000) } catch { return }
            guard active == ticket else { return }
            timedOut = true
            stopProcess()
        }
    }
}

/// Native status UI, intentionally not a capability of PluginPageBridge.
struct WebAgentDiagnosticsView: View {
    let enabled: Bool
    let bundledExtension: URL?
    @State private var evidence = WebAgentExtensionFiles.Evidence()
    @State private var refreshing = true
    @State private var refreshID = UUID()
    @State private var chromeOpenFailed = false
    @State private var openingChrome = false
    @ObservedObject private var model = WebAgentDiagnosticsModel.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            installation
            diskComparison
            GroupBox(String(localized: "Connection diagnostics")) {
                VStack(alignment: .leading, spacing: 8) {
                    if !enabled {
                        Text(String(localized: "Plugin is disabled")).foregroundStyle(.secondary)
                        Text(String(localized: "Enable and save the plugin before running diagnostics."))
                            .font(SettingsFont.minimum).foregroundStyle(.secondary)
                    } else {
                        Text(String(format: String(localized: "Chrome load check: %@"), model.result?.outcome.extensionStatus ?? String(localized: "Unconfirmed")))
                        Text(String(format: String(localized: "Loaded extension version: %@"), model.result?.version ?? String(localized: "Unconfirmed")))
                        if let loaded = model.result?.version, let bundled = evidence.bundledVersion, loaded != bundled {
                            Label(String(localized: "Chrome responded with a different version. Reload the bundled extension in Chrome."),
                                  systemImage: "exclamationmark.triangle")
                        }
                        Text(String(format: String(localized: "Native Host: %@"), model.result?.outcome.hostStatus ?? String(localized: "Unconfirmed")))
                        if let checkedAt = model.checkedAt {
                            Text(String(format: String(localized: "Last checked: %@"), checkedAt.formatted(date: .abbreviated, time: .standard)))
                                .foregroundStyle(.secondary)
                        } else {
                            Text(String(localized: "Last checked: not yet checked")).foregroundStyle(.secondary)
                        }
                    }
                    Button(model.detecting ? String(localized: "Checking connection…") : String(localized: "Check connection")) {
                        model.detect(enabled: enabled)
                    }
                    .disabled(!enabled || model.detecting)
                    Text(String(localized: "Opens a one-time diagnostic page in regular Chrome and reads only that tab’s fixed response. Results apply to the profile used for that window; a probe response does not establish a Gemini or CLI connection."))
                        .font(SettingsFont.minimum).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            GroupBox(String(localized: "Service support")) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label(String(localized: "Gemini Web · Supported"), systemImage: "checkmark.circle")
                        Spacer()
                        Text(verbatim: "gemini.google.com").foregroundStyle(.secondary)
                    }
                    Text(String(localized: "Request page actions from the extension on the official Gemini site. Support is not a connection result."))
                        .font(SettingsFont.minimum).foregroundStyle(.secondary)
                    HStack {
                        Label(String(localized: "ChatGPT Web · Planned"), systemImage: "clock")
                        Spacer()
                        Text(verbatim: "chatgpt.com").foregroundStyle(.secondary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .task(id: refreshID) {
            refreshing = true
            let bundled = bundledExtension
            let checked = await Task.detached(priority: .utility) {
                let chrome = FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent("Library/Application Support/Google/Chrome", isDirectory: true)
                return WebAgentExtensionFiles.inspect(bundled: bundled, chrome: chrome)
            }.value
            guard !Task.isCancelled else { return }
            evidence = checked
            refreshing = false
        }
        .onDisappear { model.invalidate() }
    }

    private var installation: some View {
        GroupBox(String(localized: "Install the Chrome extension")) {
            VStack(alignment: .leading, spacing: 8) {
                Text(String(localized: "1. In Google Chrome, open the extensions page and turn on Developer mode."))
                Button(String(localized: "Open Chrome extensions")) { openChromeExtensions() }
                    .disabled(openingChrome)
                Text(verbatim: WebAgentDiagnostics.managementAddress)
                    .font(SettingsFont.minimumMonospaced).textSelection(.enabled)
                if chromeOpenFailed {
                    Text(String(localized: "Could not open the extensions page. Paste the address above into Google Chrome."))
                        .foregroundStyle(.secondary)
                }
                Text(String(localized: "2. Choose Load unpacked and select this folder bundled with Polter."))
                if let bundledExtension {
                    Text(verbatim: bundledExtension.path)
                        .font(SettingsFont.minimumMonospaced)
                        .textSelection(.enabled)
                    HStack {
                        Button(String(localized: "Copy path")) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(bundledExtension.path, forType: .string)
                        }
                        Button(String(localized: "Show in Finder")) {
                            NSWorkspace.shared.activateFileViewerSelecting([bundledExtension])
                        }
                        .disabled(refreshing || evidence.bundledVersion == nil)
                    }
                }
                if !refreshing && evidence.bundledVersion == nil {
                    Text(String(localized: "Bundled extension resources could not be verified.")).foregroundStyle(.secondary)
                }
                Text(String(localized: "3. After loading or reloading the extension, refresh the disk comparison and check the connection."))
                Text(String(localized: "If Chrome asks for permission, allow Polter to control Google Chrome in System Settings → Privacy & Security → Automation."))
                    .font(SettingsFont.minimum).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var diskComparison: some View {
        GroupBox(String(localized: "Extension files on disk")) {
            VStack(alignment: .leading, spacing: 8) {
                if refreshing {
                    Text(String(localized: "Checking extension files…"))
                } else {
                    Text(comparisonText)
                    if let version = evidence.bundledVersion {
                        Text(String(format: String(localized: "Bundled version: %@"), version))
                    }
                    if let version = evidence.installedVersion {
                        Text(String(format: String(localized: "Version on disk in Chrome’s registered folder: %@"), version))
                    }
                    if let digest = evidence.bundledSHA256 {
                        digestText(String(localized: "Bundled SHA-256"), digest: digest)
                    }
                    if let digest = evidence.installedSHA256 {
                        digestText(String(localized: "Chrome folder SHA-256"), digest: digest)
                    }
                    if let profile = evidence.profile {
                        Text(String(format: String(localized: "Google Chrome registration profile folder: %@"), profile))
                    }
                    if let path = evidence.installedPath {
                        Text(verbatim: path).font(SettingsFont.minimumMonospaced).textSelection(.enabled)
                    }
                }
                Button(String(localized: "Refresh disk comparison")) {
                    refreshing = true
                    refreshID = UUID()
                }.disabled(refreshing)
                Text(String(localized: "The disk comparison uses standard Google Chrome profile records. The connection check applies to the profile Chrome chooses for its diagnostic window."))
                    .font(SettingsFont.minimum).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func digestText(_ label: String, digest: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
            Text(verbatim: digest)
                .font(SettingsFont.minimumMonospaced)
                .textSelection(.enabled)
        }
    }

    private var comparisonText: String {
        switch evidence.comparison {
        case .insufficient:
            return String(localized: "Insufficient disk evidence. Chrome may have multiple profiles with this extension.")
        case .unregistered:
            return String(localized: "No Web Agent extension registration found in Chrome’s profiles")
        case .differentVersion:
            return String(localized: "Different version on disk")
        case .differentContents:
            return String(localized: "Same version, different files on disk")
        case .identical:
            return String(localized: "All extension files on disk match the bundled copy")
        }
    }

    private func openChromeExtensions() {
        guard !openingChrome else { return }
        chromeOpenFailed = false
        openingChrome = true
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        child.arguments = ["-e", WebAgentDiagnostics.managementScript]
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        child.terminationHandler = { ended in
            let failed = ended.terminationStatus != 0
            Task { @MainActor in
                chromeOpenFailed = failed
                openingChrome = false
            }
        }
        do {
            try child.run()
        } catch {
            chromeOpenFailed = true
            openingChrome = false
        }
    }
}
