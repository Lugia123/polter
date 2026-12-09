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
