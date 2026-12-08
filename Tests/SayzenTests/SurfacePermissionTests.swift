import XCTest
@testable import Sayzen

/// Approvals are answered only from the island; tool and MCP configuration, which can start programs, only from main.
final class SurfacePermissionTests: XCTestCase {
    @MainActor func testApprovalAndConfigurationCommandsAreSeparate() {
        XCTAssertTrue(WebCoordinator.approvalCommands.isDisjoint(with: WebCoordinator.mcpConfigurationCommands))
        XCTAssertTrue(WebCoordinator.mcpConfigurationCommands.contains("save_mcp_server"))
        XCTAssertTrue(WebCoordinator.mcpConfigurationCommands.contains("update_mcp_tool_settings"))
        XCTAssertTrue(WebCoordinator.approvalCommands.contains("remove_agent_task_context"))
    }
}
