import Darwin
import Foundation
import Testing
@testable import Ghostty

@Suite
struct WebAgentDiagnosticsTests {
    @Test
    func protocolOnlyAcceptsClosedStatusesAndVersions() {
        typealias Result = WebAgentDiagnostics.Result
        #expect(Result.parse("ready:0.4.2") == Result(.ready, version: "0.4.2"))
        #expect(Result.parse("probing:0.4.2") == Result(.probing, version: "0.4.2"))
        #expect(Result.parse("not_connected:0.4.2") == Result(.not_connected, version: "0.4.2"))
        #expect(Result.parse("unavailable:0.4.2") == Result(.unavailable, version: "0.4.2"))
        #expect(Result.parse("timeout") == Result(.timeout))
        #expect(Result.parse("cancelled") == Result(.cancelled))
        #expect(Result.parse("readFailed") == Result(.readFailed))
        #expect(Result.parse("automationDenied") == Result(.automationDenied))
        for invalid in ["ready", "ready:1.65536", "ready:01.2", "ready:1:2", "ready:1.2\n",
                        "ready:1.2.3.4.5", "failed:0.4.2", "something:1", "ready:"] {
            #expect(Result.parse(invalid) == Result(.failed))
        }
    }

    @MainActor
    @Test
    func disabledAndStaleResultsCannotBecomeCurrent() throws {
        let model = WebAgentDiagnosticsModel()
        #expect(model.begin(enabled: false) == nil)
        let first = try #require(model.begin(enabled: true))
        #expect(model.begin(enabled: true) == nil)
        model.invalidate() // switched off while the first check is in progress
        #expect(model.begin(enabled: true) == nil) // still one physical request
        model.finish(first, result: .init(.ready, version: "0.4.2"))
        #expect(model.result == nil)
        #expect(model.checkedAt == nil)
        let second = try #require(model.begin(enabled: true))
        #expect(first != second)
        model.finish(first, result: .init(.ready, version: "0.4.2"))
        #expect(model.detecting)
        model.finish(second, result: .init(.not_connected, version: "0.4.2"))
        #expect(model.result?.outcome == .not_connected)
        #expect(model.checkedAt != nil)
    }

    @Test
    func managementScriptOpensOnlyTheFixedPage() {
        let script = WebAgentDiagnostics.managementScript
        #expect(script.contains(#"tell application "Google Chrome""#))
        #expect(script.contains("if (count of windows) is 0 then make new window"))
        #expect(script.contains(#"make new tab at end of tabs of front window with properties {URL:"chrome://extensions/"}"#))
        #expect(!script.contains("URL of"))
        #expect(!script.contains("execute javascript"))
    }

    @Test
    func scriptIsBoundToOneNewNormalWindowAndRequest() {
        let id = UUID(uuidString: "D3024D08-C3AA-44F3-9EF3-716D14DA4645")!
        let script = WebAgentDiagnostics.script(for: id)
        #expect(script.contains("make new window with properties {mode:\"normal\"}"))
        #expect(script.contains("URL of tab id ownTabID of window id ownWindowID"))
        #expect(script.contains(WebAgentDiagnostics.page + "#request=" + id.uuidString.lowercased()))
        #expect(script.contains(WebAgentDiagnostics.page + "#result=" + id.uuidString.lowercased() + ":"))
        #expect(script.contains("return \"cancelled\""))
        #expect(script.contains("return \"readFailed\""))
        #expect(!script.contains("execute javascript"))
        #expect(!script.contains("every tab"))
    }
}

@Suite
struct WebAgentExtensionFilesTests {
    private struct Fixture {
        let root: URL
        var chrome: URL { root.appendingPathComponent("Chrome") }
        var bundled: URL { root.appendingPathComponent("Bundled") }
        var installed: URL { root.appendingPathComponent("Installed") }

        func writeJSON(_ object: [String: Any], at url: URL) throws {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
                .write(to: url)
        }

        func prepare(_ folder: URL, version: String = "0.4.2") throws {
            let key = """
            MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAtrpJCpMg3lYTD4IoN4UdMU+SzQvh9EBvrWqySk/w1y54lu
            Z1YHWlPSQCG4U6zvjJKWkAPzuo5g0SmC1S0Hc6j0SC+SYHpdtzhwcciNz8rJPQsfiGHU9tl73yncqLAdvR4uZAfxal
            buq2j3GYTJSJDZo0n2vrvl7R2FbAmRzrSsm4Se9MoKnLx8IyRZyCwWN30cceMa4XjaqYHiVfXcwnhOyPV/K9Io8H1G
            zF8sJJ1GGZ1vEEVLmkMGIU+xJ/7SOYaU77QbhQhmgaN01pSOSw+PN+k4pLrs3pm8b1/M++GdbCnboGSteDXgdPvdcR
            tmmTBFZcACXX/ISubeASBySNKwIDAQAB
            """.replacingOccurrences(of: "\n", with: "")
            try writeJSON(["key": key, "version": version], at: folder.appendingPathComponent("manifest.json"))
            try FileManager.default.createDirectory(at: folder.appendingPathComponent("src"), withIntermediateDirectories: true)
            try Data("original".utf8).write(to: folder.appendingPathComponent("src/page.js"))
        }

        func register(_ path: String?, in profile: String = "Default", file: String = "Preferences") throws {
            let settings = path.map { [WebAgentExtensionFiles.extensionID: ["path": $0]] } ?? [:]
            try writeJSON(["extensions": ["settings": settings]], at: chrome.appendingPathComponent("\(profile)/\(file)"))
        }

        func inspect() -> WebAgentExtensionFiles.Evidence {
            WebAgentExtensionFiles.inspect(bundled: bundled, chrome: chrome)
        }
    }

    private func withFixture(_ body: (Fixture) throws -> Void) throws {
        // Foundation may rewrite /private/var to the /var symlink. Resolve
        // only the system temporary parent before creating the test tree.
        let temporary = FileManager.default.temporaryDirectory.path
        let canonical = try #require(realpath(temporary, nil))
        defer { free(canonical) }
        let root = URL(fileURLWithPath: String(cString: canonical), isDirectory: true)
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = Fixture(root: root)
        try fixture.prepare(fixture.bundled)
        try fixture.prepare(fixture.installed)
        try fixture.register(fixture.installed.path)
        try body(fixture)
    }

    @Test
    func registeredPathAndDeterministicWholeTreeSHA256() throws {
        try withFixture { fixture in
            let evidence = fixture.inspect()
            let expected = "05cf04a9f60f8324b2dcc4f0c0e7b0f61fb9ed0104b70f6d7e554566dcebb944"
            #expect(evidence.comparison == .identical)
            #expect(evidence.installedPath == fixture.installed.path)
            #expect(evidence.profile == "Default")
            #expect(evidence.bundledVersion == "0.4.2")
            #expect(evidence.installedVersion == "0.4.2")
            #expect(evidence.bundledSHA256 == expected)
            #expect(evidence.installedSHA256 == expected)
        }
    }

    @Test(arguments: ["bytes", "rename", "missing", "extra"])
    func sameVersionFileDifferences(kind: String) throws {
        try withFixture { fixture in
            let file = fixture.installed.appendingPathComponent("src/page.js")
            switch kind {
            case "bytes": try Data("modified".utf8).write(to: file)
            case "rename": try FileManager.default.moveItem(at: file, to: file.deletingLastPathComponent().appendingPathComponent("other.js"))
            case "missing": try FileManager.default.removeItem(at: file)
            default: try Data().write(to: fixture.installed.appendingPathComponent(".hidden"))
            }
            let evidence = fixture.inspect()
            #expect(evidence.comparison == .differentContents)
            #expect(evidence.installedSHA256 != evidence.bundledSHA256)
        }
    }

    @Test
    func differentVersionAndMissingManifest() throws {
        try withFixture { fixture in
            try fixture.prepare(fixture.installed, version: "0.4.1")
            #expect(fixture.inspect().comparison == .differentVersion)
            #expect(fixture.inspect().installedVersion == "0.4.1")
            try FileManager.default.removeItem(at: fixture.installed.appendingPathComponent("manifest.json"))
            #expect(fixture.inspect().comparison == .insufficient)
            #expect(fixture.inspect().installedSHA256 == nil)
        }
    }

    @Test
    func absentRegistrationAndAmbiguousOrUnreadableProfiles() throws {
        try withFixture { fixture in
            try fixture.register(nil)
            #expect(fixture.inspect().comparison == .unregistered)
            try fixture.register(fixture.installed.path, file: "Secure Preferences")
            #expect(fixture.inspect().comparison == .identical)
            try fixture.register(fixture.bundled.path)
            #expect(fixture.inspect().comparison == .insufficient)
            try fixture.register(nil)
            try fixture.register(fixture.installed.path, in: "Profile 2")
            #expect(fixture.inspect().comparison == .insufficient)
            try Data("corrupt".utf8).write(to: fixture.chrome.appendingPathComponent("Profile 2/Preferences"))
            #expect(fixture.inspect().comparison == .insufficient)
        }
    }

    @Test
    func resolvesChromeManagedPathAndRejectsTraversal() throws {
        try withFixture { fixture in
            let relative = WebAgentExtensionFiles.extensionID + "/0.4.2_0"
            let managed = fixture.chrome.appendingPathComponent("Default/Extensions/" + relative)
            try fixture.prepare(managed)
            try fixture.register(relative)
            #expect(fixture.inspect().comparison == .identical)
            #expect(fixture.inspect().installedPath == managed.path)
            try fixture.register("../" + relative)
            #expect(fixture.inspect().comparison == .insufficient)
        }
    }

    @Test
    func rejectsLinkedPathsAndOversizedFiles() throws {
        try withFixture { fixture in
            let fm = FileManager.default
            let alias = fixture.root.appendingPathComponent("Alias")
            try fm.createSymbolicLink(at: alias, withDestinationURL: fixture.installed)
            try fixture.register(alias.path)
            #expect(fixture.inspect().comparison == .insufficient)
            try fixture.register(fixture.installed.path)
            let file = fixture.installed.appendingPathComponent("src/page.js")
            try fm.removeItem(at: file)
            try fm.createSymbolicLink(at: file, withDestinationURL: fixture.bundled.appendingPathComponent("src/page.js"))
            #expect(fixture.inspect().comparison == .insufficient)
            try fm.removeItem(at: file)
            try Data().write(to: file)
            let handle = try FileHandle(forWritingTo: file)
            try handle.truncate(atOffset: 33 * 1024 * 1024)
            try handle.close()
            #expect(fixture.inspect().comparison == .insufficient)
        }
    }
}
