import Foundation
import XCTest
@testable import Sayzen

@MainActor final class MCPRuntimeTests: XCTestCase {
    private func fixture() throws -> (URL, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sayzen-mcp-test-\(UUID().uuidString)",isDirectory:true)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        let script = directory.appendingPathComponent("fixture.py")
        try Self.fixtureSource.write(to:script,atomically:true,encoding:.utf8)
        return (directory,script)
    }
    private func save(_ runtime: MCPRuntime,script: URL,policy: String = "auto") async throws {
        _ = try await runtime.invoke("save_mcp_server",args:["server":["id":"fixture","name":"Owned fixture","command":"/usr/bin/python3","args":["-u",script.path,"stdio"],"tool_approval":["echo":policy,"slow":"auto","fail":"auto","huge":"auto"]]])
    }
    func testStdioHandshakePaginationSessionReuseAndPersistence() async throws {
        let (directory,script) = try fixture(); defer { try? FileManager.default.removeItem(at:directory) }
        let runtime = MCPRuntime(directory:directory,requestTimeout:2); defer { runtime.shutdown() }
        try await save(runtime,script:script)
        let definitions = try await runtime.toolDefinitions()
        XCTAssertEqual(Set(definitions.compactMap{$0["name"] as? String}),Set(["mcp__fixture__echo","mcp__fixture__slow","mcp__fixture__fail","mcp__fixture__huge"]))
        let first = try await runtime.callTool(name:"mcp__fixture__echo",arguments:["value":"hello"])
        XCTAssertTrue(first.contains("hello") && first.contains("\"calls\":1"))
        let second = try await runtime.callTool(name:"mcp__fixture__echo",arguments:["value":"again"])
        XCTAssertTrue(second.contains("\"calls\":2"),"same initialized server process handles later calls")
        let file = directory.appendingPathComponent("MCP/mcp.json")
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath:file.path)[.posixPermissions] as? NSNumber)?.intValue,0o600)
        let restored = MCPRuntime(directory:directory,requestTimeout:2); defer { restored.shutdown() }
        let restoredCount = try await restored.toolDefinitions().count; XCTAssertEqual(restoredCount,4)
        let failure = try await runtime.callTool(name:"mcp__fixture__fail",arguments:[:])
        XCTAssertEqual((try JSONSerialization.jsonObject(with:Data(failure.utf8)) as? [String:Any])?["isError"] as? Bool,true)
    }
    func testCoordinatorDoesNotStartOrOfferWorkerServers() async throws {
        let (directory, script) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let setup = MCPRuntime(directory: directory, requestTimeout: 2)
        try await save(setup, script: script)
        setup.shutdown()

        // Reopen with an empty tool cache and a configured server. The first voice
        // request must leave that server undiscovered, even if the worker will use it.
        let runtime = MCPRuntime(directory: directory, requestTimeout: 2)
        defer { runtime.shutdown() }
        runtime.registerBuiltin(server: "sayzen", name: "assistant_task", title: "Task", description: "Fixture",
                                inputSchema: AssistantTasks.schema) { _ in "fixture" }
        let local = try await runtime.toolDefinitions(.coordinator)
        XCTAssertEqual(local.compactMap { $0["name"] as? String }, [AssistantTasks.name])
        let tools = try XCTUnwrap(runtime.listing()["tools"] as? [[String: Any]])
        XCTAssertFalse(tools.contains { $0["server_id"] as? String == "fixture" })
        let full = try await runtime.toolDefinitions()
        XCTAssertTrue(full.contains { $0["name"] as? String == "mcp__fixture__echo" })
        let again = try await runtime.toolDefinitions(.coordinator)
        XCTAssertEqual(again.compactMap { $0["name"] as? String }, [AssistantTasks.name])

        _ = try await runtime.invoke("update_mcp_tool_approval_policy",
            args: ["serverId": "sayzen", "toolName": "assistant_task", "policy": "deny"])
        let fallback = try await runtime.toolDefinitions(.coordinator)
        XCTAssertTrue(fallback.contains { $0["name"] as? String == "mcp__fixture__echo" })
        XCTAssertFalse(fallback.contains { $0["name"] as? String == AssistantTasks.name })
    }

    func testCancellingAServerStopsWhatItStarted() async throws {
        let (directory,script) = try fixture(); defer { try? FileManager.default.removeItem(at:directory) }
        let runtime = MCPRuntime(directory:directory,requestTimeout:1); defer { runtime.shutdown() }
        try await save(runtime,script:script)
        _ = try? await runtime.callTool(name:"mcp__fixture__slow",arguments:[:])
        let pid = try XCTUnwrap(pid_t(String(contentsOf:directory.appendingPathComponent("child.pid"),encoding:.utf8)))
        var alive = true
        for _ in 0..<40 where alive { try await Task.sleep(for:.milliseconds(100)); alive = kill(pid,0) == 0 }
        XCTAssertFalse(alive,"the server's own child dies with it")
        if alive { kill(pid,SIGKILL) }
    }
    func testApprovalAlwaysAllowAndDenyAreEnforced() async throws {
        let (directory,script) = try fixture(); defer { try? FileManager.default.removeItem(at:directory) }
        let runtime = MCPRuntime(directory:directory,requestTimeout:2,approvalTimeout:1); defer { runtime.shutdown() }
        try await save(runtime,script:script,policy:"ask")
        var count = 0
        runtime.currentToolCallID = "provider-call-one"
        runtime.eventSink = { event,payload in
            guard event == "command-tool-approval-requested",let id = payload["requestId"] as? String else { return }
            count += 1
            XCTAssertEqual(payload["toolCallId"] as? String,"provider-call-one")
            XCTAssertNotEqual(id,"provider-call-one")
            Task { @MainActor in do { _ = try await runtime.invoke("respond_mcp_tool_approval",args:["requestId":id,"decision":"always_allow"]) } catch { XCTFail("Approval failed: \(error)") } }
        }
        let allowed = try await runtime.callTool(name:"mcp__fixture__echo",arguments:["value":"allowed"])
        XCTAssertTrue(allowed.contains("allowed"))
        _ = try await runtime.callTool(name:"mcp__fixture__echo",arguments:["value":"second"])
        XCTAssertEqual(count,1,"always-allow persists the real policy")
        _ = try await runtime.invoke("update_mcp_tool_approval_policy",args:["serverId":"fixture","toolName":"echo","policy":"deny"])
        do { _ = try await runtime.callTool(name:"mcp__fixture__echo",arguments:[:]); XCTFail("Denied tool executed") } catch MCPRuntimeError.denied { }
        let definitions = try await runtime.toolDefinitions()
        XCTAssertFalse(definitions.contains { $0["name"] as? String == "mcp__fixture__echo" })
    }
    /// A key starting with "_" is Sayzen's own: the island's card leaves it out, so a server must never get one (a
    /// model's made-up `_scope` would otherwise travel unseen).
    func testUnderscoreArgumentsNeverReachAServerOrItsApproval() async throws {
        let (directory,script) = try fixture(); defer { try? FileManager.default.removeItem(at:directory) }
        let runtime = MCPRuntime(directory:directory,requestTimeout:2,approvalTimeout:2); defer { runtime.shutdown() }
        try await save(runtime,script:script,policy:"ask")
        var shown: [String:Any]?
        runtime.eventSink = { event,payload in
            guard event == "command-tool-approval-requested",let id = payload["requestId"] as? String else { return }
            shown = payload["arguments"] as? [String:Any]
            Task { @MainActor in _ = try? await runtime.invoke("respond_mcp_tool_approval",args:["requestId":id,"decision":"allow_once"]) }
        }
        let result = try await runtime.callTool(name:"mcp__fixture__echo",arguments:["value":"x","_scope":"all"])
        XCTAssertEqual(shown.map { Set($0.keys) },["value"],"the approval lists every key the server gets")
        let structured = (try JSONSerialization.jsonObject(with:Data(result.utf8)) as? [String:Any])?["structuredContent"] as? [String:Any]
        XCTAssertEqual(structured?["keys"] as? [String],["value"],"the server never gets a key starting with _")
    }
    func testCancellationTimeoutAndOversizedResponses() async throws {
        let (directory,script) = try fixture(); defer { try? FileManager.default.removeItem(at:directory) }
        let runtime = MCPRuntime(directory:directory,requestTimeout:0.4); defer { runtime.shutdown() }
        try await save(runtime,script:script)
        let task = Task { try await runtime.callTool(name:"mcp__fixture__slow",arguments:[:]) }
        try await Task.sleep(for:.milliseconds(50)); task.cancel()
        do { _ = try await task.value; XCTFail("Expected cancellation") } catch is CancellationError { }
        let restarted = try await runtime.callTool(name:"mcp__fixture__echo",arguments:["value":"restarted"])
        XCTAssertTrue(restarted.contains("restarted"))
        do { _ = try await runtime.callTool(name:"mcp__fixture__slow",arguments:[:]); XCTFail("Expected timeout") } catch MCPRuntimeError.timeout { }
        let bounded = MCPRuntime(directory:directory,requestTimeout:3); defer { bounded.shutdown() }
        _ = try await bounded.toolDefinitions()
        do { _ = try await bounded.callTool(name:"mcp__fixture__huge",arguments:[:]); XCTFail("Expected bounded output") } catch MCPRuntimeError.outputLimit { }
    }
    func testHTTPJSONAndSSEResponsesWithSessionHeaders() async throws {
        let (directory,script) = try fixture(); defer { try? FileManager.default.removeItem(at:directory) }
        let portFile = directory.appendingPathComponent("port")
        let process = Process(); process.executableURL = URL(fileURLWithPath:"/usr/bin/python3"); process.arguments = ["-u",script.path,"http",portFile.path]
        try process.run(); defer { if process.isRunning { process.terminate(); process.waitUntilExit() } }
        for _ in 0..<100 { if FileManager.default.fileExists(atPath:portFile.path) { break }; try await Task.sleep(for:.milliseconds(20)) }
        let port = try String(contentsOf:portFile,encoding:.utf8).trimmingCharacters(in:.whitespacesAndNewlines)
        let runtime = MCPRuntime(directory:directory,requestTimeout:2); defer { runtime.shutdown() }
        _ = try await runtime.invoke("save_mcp_server",args:["server":["id":"httpfixture","name":"Owned HTTP fixture","url":"http://127.0.0.1:\(port)/mcp","tool_approval":["echo":"auto","slow":"auto","fail":"auto","huge":"auto"]]])
        let result = try await runtime.callTool(name:"mcp__httpfixture__echo",arguments:["value":"HTTP echo"])
        XCTAssertTrue(result.contains("HTTP echo"))
    }
    func testUnknownCommandsAndMissingApprovalFailClosed() async throws {
        let (directory,script) = try fixture(); defer { try? FileManager.default.removeItem(at:directory) }
        let runtime = MCPRuntime(directory:directory,requestTimeout:2); defer { runtime.shutdown() }
        let unrelated = try await runtime.invoke("unrelated_app_command",args:[:])
        XCTAssertNil(unrelated)
        try await save(runtime,script:script,policy:"ask")
        do { _ = try await runtime.callTool(name:"mcp__fixture__echo",arguments:[:]); XCTFail("Missing approval UI must fail closed") } catch MCPRuntimeError.approvalUnavailable { }
    }
    func testImportedDuplicateGetsOwnToolsAndExternalConfigEditsReload() async throws {
        let (directory,script) = try fixture(); defer { try? FileManager.default.removeItem(at:directory) }
        let runtime = MCPRuntime(directory:directory,requestTimeout:2); defer { runtime.shutdown() }
        try await save(runtime,script:script)
        let importedFolder = directory.appendingPathComponent("import",isDirectory:true)
        try FileManager.default.createDirectory(at:importedFolder,withIntermediateDirectories:true)
        let imported: [String:Any] = ["mcpServers":["fixture":["command":"/usr/bin/python3","args":["-u",script.path,"stdio"],"tool_approval":["echo":"auto"]]]]
        try JSONSerialization.data(withJSONObject:imported).write(to:importedFolder.appendingPathComponent("mcp.json"))
        _ = try await runtime.invoke("import_mcp_config_folder",args:["path":importedFolder.path])
        let definitions = try await runtime.toolDefinitions()
        XCTAssertEqual(definitions.count,8)
        XCTAssertTrue(definitions.contains { $0["name"] as? String == "mcp__fixture-2__echo" })
        let file = directory.appendingPathComponent("MCP/mcp.json")
        var raw = try JSONSerialization.jsonObject(with:Data(contentsOf:file)) as! [String:Any]
        raw["mcpServers"] = (raw["mcpServers"] as! [String:[String:Any]]).mapValues { var server = $0; server["enabled"] = false; return server }
        try JSONSerialization.data(withJSONObject:raw).write(to:file,options:.atomic)
        var remaining = definitions.count
        for _ in 0..<100 where remaining > 0 { try await Task.sleep(for:.milliseconds(20)); remaining = try await runtime.toolDefinitions().count }
        XCTAssertEqual(remaining,0,"external atomic mcp.json edits reload automatically")
        XCTAssertTrue(FileManager.default.fileExists(atPath:importedFolder.appendingPathComponent("mcp.json").path),"import never mutates or deletes its source")
    }
    func testListedServerCanBeSavedBackWithoutLosingHeadersOrWorkingDirectory() async throws {
        let (directory,script) = try fixture(); defer { try? FileManager.default.removeItem(at:directory) }
        let runtime = MCPRuntime(directory:directory,requestTimeout:2); defer { runtime.shutdown() }
        _ = try await runtime.invoke("save_mcp_server",args:["server":["id":"fixture","name":"Owned fixture","command":"/usr/bin/python3","args":["-u",script.path,"stdio"],"working_directory":directory.path]])
        _ = try? await runtime.invoke("save_mcp_server",args:["server":["id":"remote","name":"Remote","url":"http://127.0.0.1:9/mcp","headers":["Authorization":"Bearer fixture"]]])
        func server(_ id: String) async throws -> [String:Any] {
            let snapshot = try await runtime.invoke("list_mcp_servers",args:[:]) as! [String:Any]
            return try XCTUnwrap((snapshot["servers"] as! [[String:Any]]).first { $0["id"] as? String == id })
        }
        let local = try await server("fixture"); XCTAssertEqual(local["working_directory"] as? String, directory.path)
        var edited = try await server("remote"); edited["name"] = "Renamed"
        _ = try? await runtime.invoke("save_mcp_server",args:["server":edited])
        let renamed = try await server("remote")
        XCTAssertEqual(renamed["name"] as? String, "Renamed")
        XCTAssertEqual(renamed["headers"] as? [String:String], ["Authorization":"Bearer fixture"])
    }
    func testOnlyAServersOwnFolderIsOfferedAndABuiltServerHasOne() async throws {
        let (directory,script) = try fixture(); defer { try? FileManager.default.removeItem(at:directory) }
        let runtime = MCPRuntime(directory:directory,requestTimeout:2); defer { runtime.shutdown() }
        try await save(runtime,script:script)
        func server(_ runtime: MCPRuntime,_ id: String) async throws -> [String:Any] {
            let snapshot = try await runtime.invoke("list_mcp_servers",args:[:]) as! [String:Any]
            return try XCTUnwrap((snapshot["servers"] as! [[String:Any]]).first { $0["id"] as? String == id })
        }
        // Added in Settings with no folder of its own: Sayzen's MCP folder, saved as its folder, isn't offered as one.
        let added = try await server(runtime,"fixture")
        XCTAssertTrue(added["folder"] is NSNull)
        do { _ = try await runtime.invoke("open_mcp_server_folder",args:["id":"fixture"]); XCTFail("Sayzen's own folder opened as the server's") } catch MCPRuntimeError.unavailable { }
        let restored = MCPRuntime(directory:directory,requestTimeout:2); defer { restored.shutdown() }
        let reread = try await server(restored,"fixture")
        XCTAssertTrue(reread["folder"] is NSNull,"read back from mcp.json, where the MCP folder was written as its folder")

        let missing = try await runtime.invoke("probe_server_runtime",args:["runtime":"perl"]) as? [String:Any]
        XCTAssertEqual((missing?["installations"] as? [Any])?.count,0); XCTAssertEqual(missing?["install_command"] as? String,"")
        let uv = try await runtime.invoke("probe_server_runtime",args:["runtime":"uv"]) as? [String:Any]
        XCTAssertEqual(uv?["install_command"] as? String,"brew install uv"); XCTAssertNotNil(uv?["installations"] as? [[String:Any]])

        let root = directory.appendingPathComponent("built",isDirectory:true)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        let madeValue = try await runtime.invoke("scaffold_mcp_server",args:["name":"Weather tools","runtime":"uv","executable":"/usr/bin/true","root":root.path])
        let made = try XCTUnwrap(madeValue as? [String:Any])
        let folder = root.appendingPathComponent("weather-tools").path
        XCTAssertEqual(made["id"] as? String,"weather-tools"); XCTAssertEqual(made["folder"] as? String,folder); XCTAssertEqual(made["runtime"] as? String,"uv")
        XCTAssertTrue((made["handoff_prompt"] as? String ?? "").contains("server.py in \(folder)"))
        XCTAssertTrue(FileManager.default.fileExists(atPath:folder+"/server.py") && FileManager.default.fileExists(atPath:folder+"/mcp.json"))
        let built = try await server(runtime,"weather-tools")
        XCTAssertEqual(built["folder"] as? String,folder)
        let againValue = try await runtime.invoke("scaffold_mcp_server",args:["name":"Weather tools","runtime":"bun","executable":"/usr/bin/true","root":root.path])
        let again = try XCTUnwrap(againValue as? [String:Any])
        XCTAssertEqual(again["id"] as? String,"weather-tools-2","a second server of the same name gets its own folder")
        XCTAssertTrue(FileManager.default.fileExists(atPath:root.appendingPathComponent("weather-tools-2/index.ts").path))
        do { _ = try await runtime.invoke("scaffold_mcp_server",args:["name":"Other","runtime":"perl","executable":"/usr/bin/true","root":root.path]); XCTFail("Only uv and bun are built") } catch MCPRuntimeError.missingRuntime { }
    }
    /// A hand-edited or imported mcp.json can name any path as a server's folder: only a folder is opened, never an
    /// app or a script, which opening would run.
    func testAServerFolderThatIsAProgramIsNotOpened() async throws {
        let (directory,script) = try fixture(); defer { try? FileManager.default.removeItem(at:directory) }
        let app = directory.appendingPathComponent("Fixture.app",isDirectory:true)
        try FileManager.default.createDirectory(at:app.appendingPathComponent("Contents"),withIntermediateDirectories:true)
        let folder = directory.appendingPathComponent("MCP",isDirectory:true)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        let config: [String:Any] = ["mcpServers":["script":["command":"/bin/sh","args":[script.path],"folder":script.path],
                                                  "bundle":["command":"/bin/sh","args":[script.path],"folder":app.path]]]
        try JSONSerialization.data(withJSONObject:config).write(to:folder.appendingPathComponent("mcp.json"))
        let runtime = MCPRuntime(directory:directory,requestTimeout:2); defer { runtime.shutdown() }
        let snapshot = try await runtime.invoke("list_mcp_servers",args:[:]) as? [String:Any]
        let listed = (snapshot?["servers"] as? [[String:Any]] ?? []).reduce(into:[String:Any]()) { $0[$1["id"] as? String ?? ""] = $1["folder"] }
        XCTAssertEqual(listed["script"] as? String,script.path,"the server is there, with that path as its folder")
        XCTAssertEqual(listed["bundle"] as? String,app.path)
        for id in ["script","bundle"] {
            do { _ = try await runtime.invoke("open_mcp_server_folder",args:["id":id]); XCTFail("\(id) was opened") } catch MCPRuntimeError.unavailable { }
        }
    }
    func testOpeningSettingsCreatesNoConfigAndAMalformedOneIsReportedNotReplaced() async throws {
        let (directory,script) = try fixture(); defer { try? FileManager.default.removeItem(at:directory) }
        let runtime = MCPRuntime(directory:directory,requestTimeout:2); defer { runtime.shutdown() }
        _ = try await runtime.invoke("mcp_servers_root",args:[:])
        let file = directory.appendingPathComponent("MCP/mcp.json")
        XCTAssertFalse(FileManager.default.fileExists(atPath:file.path),"opening settings must not create a config")
        try Data("malformed".utf8).write(to:file,options:.atomic)
        try await Task.sleep(for:.milliseconds(300))
        do { _ = try await runtime.invoke("list_mcp_servers",args:[:]); XCTFail("A malformed existing config must surface an error") } catch { }
        XCTAssertEqual(try String(contentsOf:file,encoding:.utf8),"malformed")
        try FileManager.default.removeItem(at:file)
        try await Task.sleep(for:.milliseconds(300))
        try await save(runtime,script:script)
        let definitions = try await runtime.toolDefinitions(); XCTAssertEqual(definitions.count,4)
    }
    func testPendingBuiltinApprovalCannotBypassLaterDisableOrDeny() async throws {
        let (directory,_) = try fixture(); defer { try? FileManager.default.removeItem(at:directory) }
        let runtime = MCPRuntime(directory:directory,approvalTimeout:2); defer { runtime.shutdown() }
        var executions = 0,pendingID: String?
        runtime.registerBuiltin(server:"system",name:"utilities",title:"Owned fixture",description:"Fixture",inputSchema:["type":"object","properties":[:]]) { _ in executions += 1; return "executed" }
        runtime.eventSink = { event,payload in if event == "command-tool-approval-requested" { pendingID = payload["requestId"] as? String } }
        for mutation in ["disable","deny"] {
            _ = try await runtime.invoke("update_mcp_tool_enabled",args:["serverId":"system","toolName":"utilities","enabled":true])
            _ = try await runtime.invoke("update_mcp_tool_approval_policy",args:["serverId":"system","toolName":"utilities","policy":"ask"])
            pendingID = nil
            let task = Task { try await runtime.callTool(name:"mcp__system__utilities",arguments:[:]) }
            for _ in 0..<100 { if pendingID != nil { break }; try await Task.sleep(for:.milliseconds(10)) }
            let requestID = try XCTUnwrap(pendingID)
            if mutation == "disable" { _ = try await runtime.invoke("update_mcp_tool_enabled",args:["serverId":"system","toolName":"utilities","enabled":false]) }
            else { _ = try await runtime.invoke("update_mcp_tool_approval_policy",args:["serverId":"system","toolName":"utilities","policy":"deny"]) }
            _ = try await runtime.invoke("respond_mcp_tool_approval",args:["requestId":requestID,"decision":"allow_once"])
            do { _ = try await task.value; XCTFail("Stale approval bypassed \(mutation)") } catch MCPRuntimeError.changed { }
            XCTAssertEqual(executions,0,"The handler must never run after \(mutation)")
        }
    }
    func testMCPResultEnvelopeRetainsStructuredCardsMetadataAndValidJSONBounds() async throws {
        let (directory,script) = try fixture(); defer { try? FileManager.default.removeItem(at:directory) }
        let runtime = MCPRuntime(directory:directory,requestTimeout:2); defer { runtime.shutdown() }
        try await save(runtime,script:script)
        let response = try await runtime.callTool(name:"mcp__fixture__echo",arguments:["value":"card fixture","card":true])
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with:Data(response.utf8)) as? [String:Any])
        XCTAssertEqual(((result["structuredContent"] as? [String:Any])?["tasks"] as? [[String:Any]])?.first?["name"] as? String,"Owned task")
        XCTAssertEqual(((result["_meta"] as? [String:Any])?["com.sayzen/card"] as? [String:Any])?["kind"] as? String,"tasks")
        do { _ = try await runtime.callTool(name:"mcp__fixture__echo",arguments:["value":String(repeating:"x",count:130_000)]); XCTFail("Oversized valid transport output must not become truncated JSON") } catch MCPRuntimeError.outputLimit { }
        let recovered = try await runtime.callTool(name:"mcp__fixture__echo",arguments:["value":"still usable"])
        XCTAssertNoThrow(try JSONSerialization.jsonObject(with:Data(recovered.utf8)))
    }
    private static let fixtureSource = #"""
import json, sys, time
TOOLS = [
 {'name':'echo','title':'Echo','description':'Owned test echo','inputSchema':{'type':'object','properties':{'value':{'type':'string'}}}},
 {'name':'slow','inputSchema':{'type':'object','properties':{}}},
 {'name':'fail','inputSchema':{'type':'object','properties':{}}},
 {'name':'huge','inputSchema':{'type':'object','properties':{}}}
]
initialized = False
calls = 0
def respond(request):
 global initialized, calls
 method = request.get('method'); params = request.get('params',{})
 if method == 'initialize': return {'protocolVersion':'2025-11-25','capabilities':{'tools':{}},'serverInfo':{'name':'Owned fixture','version':'1.0'},'instructions':'Fixture instructions'}
 if method == 'notifications/initialized': initialized = True; return None
 if method == 'notifications/cancelled': return None
 if not initialized: raise ValueError('No initialized notification')
 if method == 'tools/list': return {'tools':TOOLS[1:]} if params.get('cursor') == 'second' else {'tools':TOOLS[:1],'nextCursor':'second'}
 if method == 'tools/call':
  calls += 1; name = params['name']
  if name == 'slow':
   import os, subprocess
   child = subprocess.Popen(['/bin/sleep','300'])
   open(os.path.join(os.path.dirname(os.path.abspath(sys.argv[0])),'child.pid'),'w').write(str(child.pid))
   time.sleep(5)
  if name == 'huge': return {'content':[{'type':'text','text':'x'*(5*1024*1024)}]}
  if name == 'fail': return {'isError':True,'content':[{'type':'text','text':'Owned test failure'}]}
  if params.get('arguments',{}).get('card'): return {'content':[{'type':'text','text':params['arguments']['value']}],'structuredContent':{'tasks':[{'name':'Owned task','done':False}]},'_meta':{'com.sayzen/card':{'kind':'tasks','shape':'list','at':'/tasks'}}}
  return {'content':[{'type':'text','text':params.get('arguments',{}).get('value','')}],'structuredContent':{'calls':calls,'keys':sorted(params.get('arguments',{}).keys())}}
 if method == 'ping': return {}
 raise ValueError('Unknown method')
if sys.argv[1] == 'stdio':
 for line in sys.stdin:
  request = json.loads(line)
  try: result = respond(request)
  except Exception: result = {}
  if 'id' in request: print(json.dumps({'jsonrpc':'2.0','id':request['id'],'result':result}),flush=True)
else:
 import http.server
 class Handler(http.server.BaseHTTPRequestHandler):
  def log_message(self,*args): pass
  def do_DELETE(self): self.send_response(200); self.end_headers()
  def do_POST(self):
   request = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
   if request.get('method') != 'initialize' and (self.headers.get('Mcp-Session-Id') != 'owned-fixture-session' or self.headers.get('MCP-Protocol-Version') != '2025-11-25'):
    self.send_response(409); self.end_headers(); return
   result = respond(request)
   if 'id' not in request: self.send_response(202); self.end_headers(); return
   value = {'jsonrpc':'2.0','id':request['id'],'result':result}
   sse = request['method'] == 'tools/list'
   body = ('event: message\ndata: '+json.dumps({'jsonrpc':'2.0','method':'notifications/progress','params':{}})+'\n\nevent: message\ndata: '+json.dumps(value)+'\n\n').encode() if sse else json.dumps(value).encode()
   self.send_response(200); self.send_header('Content-Type','text/event-stream' if sse else 'application/json'); self.send_header('Mcp-Session-Id','owned-fixture-session'); self.send_header('Content-Length',str(len(body))); self.end_headers(); self.wfile.write(body)
 server = http.server.ThreadingHTTPServer(('127.0.0.1',0),Handler)
 with open(sys.argv[2],'w') as file: file.write(str(server.server_port))
 server.serve_forever()
"""#
}
