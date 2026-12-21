import XCTest
@testable import Sayzen

final class AgentKindTests: XCTestCase {
    func testInstallStepForEachAgent() {
        XCTAssertNil(AgentInstall.step(agent: "t3", hasNPM: true, hasBrew: true))
        XCTAssertEqual(AgentInstall.step(agent: "claude", hasNPM: false, hasBrew: false), .terminal("curl -fsSL https://claude.ai/install.sh | bash"))
        XCTAssertEqual(AgentInstall.step(agent: "codex", hasNPM: true, hasBrew: true), .terminal("npm install -g @openai/codex"))
        XCTAssertEqual(AgentInstall.step(agent: "codex", hasNPM: false, hasBrew: true), .terminal("brew install --cask codex"))
        XCTAssertEqual(AgentInstall.step(agent: "codex", hasNPM: false, hasBrew: false), .web(URL(string: "https://developers.openai.com/codex")!))
    }

    @MainActor func testOnlySupportedAgentsCanResumeWork() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("tasks.json")
        let old = ["id": "old", "agent": "t3", "status": "working", "threadId": "thread"]
        let recent = ["id": "new", "agent": "codex", "status": "working"]
        try JSONSerialization.data(withJSONObject: [old, recent]).write(to: file)
        try Data(#"{"t3":{"connected":true}}"#.utf8).write(to: folder.appendingPathComponent("config.json"))

        let runtime = AgentRuntime(directory: folder, executableOverrides: [:])
        let agents = try await runtime.invoke("get_agents") as? [[String: Any]]
        XCTAssertEqual(agents?.compactMap { $0["id"] as? String }, ["claude", "codex"])
        XCTAssertNil(runtime.defaultAgentID)
        let tasks = try await runtime.invoke("get_agent_tasks") as? [[String: Any]]
        XCTAssertEqual(tasks?.compactMap { $0["id"] as? String }, ["new"])
        XCTAssertEqual(tasks?.first?["status"] as? String, "interrupted")
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]]
        XCTAssertTrue(saved?.contains { ($0 as? [String: String]) == old } == true)
        do {
            _ = try await runtime.invoke("connect_agent", args: ["agent": "t3"])
            XCTFail("A removed agent cannot connect")
        } catch { XCTAssertEqual(error.localizedDescription, AgentKind.choiceMessage) }
    }
}
