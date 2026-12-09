import AppKit
import SwiftUI
import Darwin

/// The only caller is the native Web Agent settings panel, never a WebView
/// message handler. The Chrome Apple Event alphabet is create a normal
/// diagnostics window, get its own tab ID, and read that tab's URL. No JS,
/// arbitrary command, browser history, or caller-provided path.
enum WebAgentDiagnostics {
    static let page = "chrome-extension://kfncngcfohmfhebnnpfickijiefheieb/diagnostic.html"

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
            let components = version.split(separator: ".", omittingEmptySubsequences: false)
            guard (1...4).contains(components.count),
                  components.allSatisfy({ part in
                      (1...5).contains(part.count)
                      && part.utf8.allSatisfy { (48...57).contains($0) }
                      && (part.count == 1 || part.first != "0")
                      && (UInt16(part) != nil)
                  })
            else { return .init(.failed) }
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
    let directory: URL
    let bundledDirectory: URL?
    @ObservedObject private var model = WebAgentDiagnosticsModel.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox("Connection diagnostics") {
                VStack(alignment: .leading, spacing: 8) {
                    if !enabled {
                        Text("Plugin is disabled").foregroundStyle(.secondary)
                        Text("Enable and save the plugin before running diagnostics.")
                            .font(SettingsFont.minimum).foregroundStyle(.secondary)
                    } else {
                        Text(String(format: String(localized: "Chrome extension: %@"), model.result?.outcome.extensionStatus ?? String(localized: "Unconfirmed")))
                        Text(String(format: String(localized: "Extension version: %@"), model.result?.version ?? String(localized: "Unconfirmed")))
                        Text(String(format: String(localized: "Native Host: %@"), model.result?.outcome.hostStatus ?? String(localized: "Unconfirmed")))
                        if let checkedAt = model.checkedAt {
                            Text(String(format: String(localized: "Last checked: %@"), checkedAt.formatted(date: .abbreviated, time: .standard)))
                                .foregroundStyle(.secondary)
                        } else {
                            Text("Last checked: not yet checked").foregroundStyle(.secondary)
                        }
                    }
                    Button(model.detecting ? String(localized: "Checking connection…") : String(localized: "Check connection")) {
                        model.detect(enabled: enabled)
                    }
                    .disabled(!enabled || model.detecting)
                    Text("Opens a one-time diagnostic page in regular Chrome and reads only that tab’s fixed response. Results apply to the profile used for that window; a probe response does not establish a Gemini or CLI connection.")
                        .font(SettingsFont.minimum).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            GroupBox("Service support") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label("Gemini Web · Supported", systemImage: "checkmark.circle")
                        Spacer()
                        Text(verbatim: "gemini.google.com").foregroundStyle(.secondary)
                    }
                    Text("Request page actions from the extension on the official Gemini site. Support is not a connection result.")
                        .font(SettingsFont.minimum).foregroundStyle(.secondary)
                    HStack {
                        Label("ChatGPT Web · Planned", systemImage: "clock")
                        Spacer()
                        Text(verbatim: "chatgpt.com").foregroundStyle(.secondary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            DisclosureGroup("Installation and troubleshooting") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("1. In regular Chrome, open chrome://extensions, enable Developer mode, and choose Load unpacked. Select the chrome-extension directory in the Web Agent resources.")
                    if let bundledDirectory {
                        Button("Show new bundled extension in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([bundledDirectory.appendingPathComponent("chrome-extension", isDirectory: true)])
                        }
                        .disabled(!FileManager.default.fileExists(atPath: bundledDirectory.appendingPathComponent("chrome-extension/manifest.json").path))
                    } else {
                        Text("Bundled extension resources not found.").foregroundStyle(.secondary)
                    }
                    Button("Show current plugin directory in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([directory])
                    }
                    Text("2. Extension ID: kfncngcfohmfhebnnpfickijiefheieb. If an older extension was loaded from a user plugin copy, replace only its chrome-extension directory with the trusted new bundled resources, then reload in Chrome. Do not overwrite settings.json or change the enable switch.")
                    Text("3. Open regular Chrome first. If prompted, allow Polter to access Google Chrome in System Settings → Privacy & Security → Automation. Missing permission, an unloaded extension, or an older extension leaves the extension unconfirmed.")
                    Text("4. If the Native Host does not connect: the app currently ships source only. Developers with Python 3 and the matching Zig toolchain can review python3 -B tools/web-agent/probe_install.py install in a trusted source checkout, then explicitly append --confirm. Disabling the plugin does not uninstall the probe or extension.")
                }
                .font(SettingsFont.minimum)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .onDisappear { if model.detecting { model.invalidate() } }
    }
}
