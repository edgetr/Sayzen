//! The tool runtime against a fake MCP server: a short Python program speaking line-delimited JSON-RPC, started the
//! way the Windows engine starts servers (here without a job object, which only Windows has).

use super::*;
use crate::engine::tests::{engine, FakePlatform};
use crate::engine::Surface;
use serde_json::json;
use std::time::Duration;

const FAKE_SERVER: &str = r#"
import json, sys, time
mode = sys.argv[1]
pongs = sys.argv[2]
def send(message):
    sys.stdout.write(json.dumps(message) + "\n"); sys.stdout.flush()
sys.stderr.write("token=do-not-log\n"); sys.stderr.flush()
for line in sys.stdin:
    message = json.loads(line)
    if "method" not in message:
        if message.get("id") == "s1" and "result" in message:
            open(pongs, "a").write("pong\n")
        continue
    method, id = message["method"], message.get("id")
    if id is None:
        continue
    if mode == "garbage":
        sys.stdout.write("this is not json\n"); sys.stdout.flush(); continue
    if method == "initialize":
        send({"jsonrpc": "2.0", "id": id, "result": {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "fake", "version": "1"}, "instructions": "Be kind."}})
    elif method == "tools/list":
        if message["params"].get("cursor") is None:
            send({"jsonrpc": "2.0", "id": id, "result": {"tools": [{"name": "echo", "title": "Echo", "description": "Echo back.", "inputSchema": {"type": "object"}}], "nextCursor": "page2"}})
        else:
            send({"jsonrpc": "2.0", "id": id, "result": {"tools": [{"name": "slow", "inputSchema": {"type": "object"}, "annotations": {"readOnlyHint": True}}]}})
    elif method == "tools/call":
        if message["params"]["name"] == "slow":
            time.sleep(30); continue
        send({"jsonrpc": "2.0", "id": "s1", "method": "ping"})
        send({"jsonrpc": "2.0", "method": "notifications/message", "params": {"level": "info"}})
        text = json.dumps({"jsonrpc": "2.0", "id": id, "result": {"content": [{"type": "text", "text": json.dumps(message["params"]["arguments"], sort_keys=True)}]}})
        sys.stdout.write(text[:10]); sys.stdout.flush(); time.sleep(0.05)
        sys.stdout.write(text[10:] + "\n"); sys.stdout.flush()
    else:
        send({"jsonrpc": "2.0", "id": id, "error": {"code": -32601, "message": "no"}})
"#;

fn python() -> Option<PathBuf> {
    std::env::var_os("PATH").and_then(|path| std::env::split_paths(&path).map(|dir| dir.join("python3")).find(|p| p.is_file()))
}

/// The fake server's script and where it notes the pings Sayzen answered; `None` without Python on this machine.
fn script(dir: &Path) -> Option<(PathBuf, PathBuf, PathBuf)> {
    let Some(python) = python() else { eprintln!("python3 is not installed: skipping the fake MCP server"); return None };
    let file = dir.join("fake_mcp.py");
    std::fs::write(&file, FAKE_SERVER).unwrap();
    Some((python, file, dir.join("pongs.txt")))
}

fn server_config(python: &Path, file: &Path, pongs: &Path, mode: &str) -> Value {
    json!({"id": "fake", "name": "Fake", "command": python.to_string_lossy(), "args": [file.to_string_lossy(), mode, pongs.to_string_lossy()]})
}

async fn wait_for_event(platform: &FakePlatform, name: &str, after: usize) -> Value {
    for _ in 0..300 {
        if let Some((_, _, payload)) = platform.events.lock().unwrap().iter().skip(after).find(|(_, event, _)| event == name) { return payload.clone(); }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    panic!("{name} never arrived");
}

fn count(platform: &FakePlatform, name: &str) -> usize { platform.events.lock().unwrap().iter().filter(|(_, event, _)| event == name).count() }

#[test]
fn policies_decide_before_anything_runs() {
    assert_eq!(decide("auto", false, false, false), Ok(Decision::Run));
    assert_eq!(decide("ask", false, false, false), Ok(Decision::Ask));
    assert_eq!(decide("ask", true, false, false), Ok(Decision::Run), "Run tools without asking");
    assert_eq!(decide("deny", true, false, false), Err(McpError::Denied), "Never stays Never");
    assert_eq!(decide("auto", true, true, false), Ok(Decision::Ask), "a command always asks");
    assert_eq!(decide("deny", false, true, false), Err(McpError::Denied));
    assert_eq!(decide("ask", false, false, true), Err(McpError::Unattended), "nobody is there to answer");
    assert_eq!(decide("auto", false, true, true), Err(McpError::Unattended), "a command is never run unattended");
    assert_eq!(decide("auto", false, false, true), Ok(Decision::Run), "tools that run without asking still run");
}

#[tokio::test]
async fn servers_are_configured_from_the_main_window_and_saved_like_the_mac() {
    let (platform, engine, dir) = engine();
    let Some((python, file, pongs)) = script(&dir) else { return };
    let server = json!({"server": server_config(&python, &file, &pongs, "ok")});
    let refused = engine.invoke("save_mcp_server", server.clone(), Surface::Command).await.unwrap_err();
    assert_eq!((refused.code, refused.message.as_str()), ("forbidden", "Tools are configured in the main window."));
    let snapshot = engine.invoke("save_mcp_server", server, Surface::Main).await.unwrap();
    let listed = &snapshot["servers"][0];
    assert_eq!((listed["id"].as_str(), listed["status"].as_str(), listed["server_type"].as_str()), (Some("fake"), Some("enabled"), Some("stdio")));
    assert_eq!(listed["instructions"], "Be kind.");
    let tools: Vec<&Value> = snapshot["tools"].as_array().unwrap().iter().filter(|t| t["server_id"] == "fake").collect();
    assert_eq!(tools.iter().map(|t| t["name"].as_str().unwrap()).collect::<Vec<_>>(), ["echo", "slow"], "both pages of tools/list");
    assert_eq!((tools[1]["read_only"].as_bool(), tools[0]["available"].as_bool()), (Some(true), Some(true)));
    let builtin_servers: Vec<&str> = snapshot["servers"].as_array().unwrap().iter().filter(|s| s["server_type"] == "builtin").map(|s| s["id"].as_str().unwrap()).collect();
    assert_eq!(builtin_servers, ["sayzen", "system", "web"]);
    assert_eq!(snapshot["servers"][2]["tool_approval"]["run_command"], "ask");
    assert!(count(&platform, "mcp-servers-changed") >= 1);

    let saved: Value = serde_json::from_slice(&std::fs::read(dir.join("MCP").join("mcp.json")).unwrap()).unwrap();
    assert_eq!(saved["mcpServers"]["fake"]["args"][1], "ok");
    assert_eq!(saved["sayzenToolOptions"], json!({"page_characters": 10000, "search_pages": 3, "searches_per_answer": 0}));
    // Another launch reads it back.
    let again = Engine::new(platform.clone(), dir.clone());
    assert_eq!(again.invoke("list_mcp_servers", json!({}), Surface::Main).await.unwrap()["servers"][0]["id"], "fake");

    let settings = engine.invoke("update_mcp_tool_settings", json!({"allowAllTools": true, "options": {"search_pages": 5}}), Surface::Main).await.unwrap();
    assert_eq!((settings["allow_all_tools"].as_bool(), settings["tool_options"]["search_pages"].as_i64()), (Some(true), Some(5)));
    assert!(engine.invoke("update_mcp_tool_settings", json!({"options": {"search_pages": 9}}), Surface::Main).await.is_err());
    let deleted = engine.invoke("delete_mcp_server", json!({"id": "fake"}), Surface::Main).await.unwrap();
    assert!(deleted["servers"].as_array().unwrap().iter().all(|s| s["id"] != "fake"));
    engine.tools.shutdown();
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn tool_calls_wait_for_the_islands_answer() {
    let (platform, engine, dir) = engine();
    let Some((python, file, pongs)) = script(&dir) else { return };
    engine.invoke("save_mcp_server", json!({"server": server_config(&python, &file, &pongs, "ok")}), Surface::Main).await.unwrap();
    let names: Vec<String> = engine.tool_definitions().await.unwrap().iter().map(|t| t["name"].as_str().unwrap().to_owned()).collect();
    assert!(names.contains(&"mcp__fake__echo".to_owned()) && names.contains(&"mcp__web__fetch_url".to_owned()));
    assert!(names.windows(2).all(|w| w[0] <= w[1]), "sorted by name");

    let operation = Uuid::new_v4();
    let executor = engine.tool_executor(operation);
    let before = platform.events.lock().unwrap().len();
    let call = tokio::spawn(executor("toolu_1".into(), "mcp__fake__echo".into(), json!({"word": "merhaba"})));
    let request = wait_for_event(&platform, "command-tool-approval-requested", before).await;
    assert_eq!((request["toolCallId"].as_str(), request["serverId"].as_str(), request["serverName"].as_str(), request["toolName"].as_str()),
               (Some("toolu_1"), Some("fake"), Some("Fake"), Some("echo")));
    assert_eq!((request["arguments"]["word"].as_str(), request["allowsAlwaysAllow"].as_bool(), request["timeoutMs"].as_u64()), (Some("merhaba"), Some(true), Some(60_000)));
    let answer = json!({"requestId": request["requestId"], "decision": "allow_once"});
    let refused = engine.invoke("respond_mcp_tool_approval", answer.clone(), Surface::Main).await.unwrap_err();
    assert_eq!((refused.code, refused.message.as_str()), ("forbidden", "Approvals are answered in the island."));
    engine.invoke("respond_mcp_tool_approval", answer, Surface::Command).await.unwrap();
    let result: Value = serde_json::from_str(&call.await.unwrap()).unwrap();
    assert_eq!(result["content"][0]["text"], r#"{"word": "merhaba"}"#, "a response split across writes and after a ping and a notification");
    for _ in 0..200 { if std::fs::read_to_string(&pongs).is_ok_and(|p| !p.is_empty()) { break; } tokio::time::sleep(Duration::from_millis(10)).await; }
    assert_eq!(std::fs::read_to_string(&pongs).unwrap(), "pong\n", "the server's ping was answered");

    // Declined.
    let before = platform.events.lock().unwrap().len();
    let call = tokio::spawn(executor("toolu_2".into(), "mcp__fake__echo".into(), json!({})));
    let request = wait_for_event(&platform, "command-tool-approval-requested", before).await;
    engine.invoke("respond_mcp_tool_approval", json!({"requestId": request["requestId"], "decision": "deny"}), Surface::Command).await.unwrap();
    assert_eq!(call.await.unwrap(), "Error: Tool execution was declined.");
    assert!(engine.invoke("respond_mcp_tool_approval", json!({"requestId": request["requestId"], "decision": "deny"}), Surface::Command).await.is_err(), "answered once");

    // Always allowed: saved, and the next call runs at once.
    let before = platform.events.lock().unwrap().len();
    let call = tokio::spawn(executor("toolu_3".into(), "mcp__fake__echo".into(), json!({"n": 1})));
    let request = wait_for_event(&platform, "command-tool-approval-requested", before).await;
    engine.invoke("respond_mcp_tool_approval", json!({"requestId": request["requestId"], "decision": "always_allow"}), Surface::Command).await.unwrap();
    assert!(!call.await.unwrap().starts_with("Error"));
    let listed = engine.invoke("list_mcp_servers", json!({}), Surface::Main).await.unwrap();
    assert_eq!(listed["servers"][0]["tool_approval"]["echo"], "auto");
    let asked = count(&platform, "command-tool-approval-requested");
    assert!(!executor("toolu_4".into(), "mcp__fake__echo".into(), json!({})).await.starts_with("Error"));
    assert_eq!(count(&platform, "command-tool-approval-requested"), asked);
    engine.tools.shutdown();
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn work_nobody_watches_is_refused_instead_of_asking() {
    let (platform, engine, dir) = engine();
    let operation = Uuid::new_v4();
    engine.tools.unattended.lock().unwrap().insert(operation);
    let result = engine.tool_executor(operation)("t".into(), "mcp__system__utilities".into(), json!({"action": "calculate", "expression": "1+1"})).await;
    assert!(result.starts_with("Error: This tool asks before it runs, and nobody is there to approve it"), "{result}");
    assert_eq!(count(&platform, "command-tool-approval-requested"), 0);
    // Set to run without asking, it runs.
    engine.invoke("update_mcp_tool_approval_policy", json!({"serverId": "system", "toolName": "utilities", "policy": "auto"}), Surface::Main).await.unwrap();
    let result: Value = serde_json::from_str(&engine.tool_executor(operation)("t".into(), "mcp__system__utilities".into(), json!({"action": "calculate", "expression": "6*7"})).await).unwrap();
    assert_eq!(result["result"], 42.0);
    std::fs::remove_dir_all(dir).unwrap();
}

// The fake platform's shell is /bin/sh; Windows runs PowerShell, which a real Windows run checks.
#[cfg(unix)]
#[tokio::test]
async fn a_command_always_asks_and_runs_bounded() {
    let (platform, engine, dir) = engine();
    // Even with "Run tools without asking" on.
    engine.invoke("update_mcp_tool_settings", json!({"allowAllTools": true}), Surface::Main).await.unwrap();
    let executor = engine.tool_executor(Uuid::new_v4());
    let call = tokio::spawn(executor("c1".into(), "mcp__system__run_command".into(), json!({"command": "echo hello; echo oops >&2; exit 3", "folder": dir.to_string_lossy()})));
    let request = wait_for_event(&platform, "command-tool-approval-requested", 0).await;
    assert_eq!((request["allowsAlwaysAllow"].as_bool(), request["arguments"]["command"].as_str()), (Some(false), Some("echo hello; echo oops >&2; exit 3")));
    assert!(engine.invoke("respond_mcp_tool_approval", json!({"requestId": request["requestId"], "decision": "always_allow"}), Surface::Command).await.is_err());
    engine.invoke("respond_mcp_tool_approval", json!({"requestId": request["requestId"], "decision": "allow_once"}), Surface::Command).await.unwrap();
    let report: Value = serde_json::from_str(&call.await.unwrap()).unwrap();
    assert_eq!(report, json!({"exit_code": 3, "output": "hello\n", "errors": "oops\n"}));

    let before = platform.events.lock().unwrap().len();
    let call = tokio::spawn(executor("c2".into(), "mcp__system__run_command".into(), json!({"command": "sleep 20", "timeout_seconds": 1})));
    let request = wait_for_event(&platform, "command-tool-approval-requested", before).await;
    engine.invoke("respond_mcp_tool_approval", json!({"requestId": request["requestId"], "decision": "allow_once"}), Surface::Command).await.unwrap();
    let started = std::time::Instant::now();
    let report: Value = serde_json::from_str(&call.await.unwrap()).unwrap();
    assert_eq!(report["timed_out"], true);
    assert!(started.elapsed() < Duration::from_secs(10));
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn an_unanswered_approval_expires_and_is_forgotten() {
    let (_platform, engine, dir) = engine();
    engine.tools.set_timeouts(Duration::from_secs(30), Duration::from_millis(100));
    let result = engine.tool_executor(Uuid::new_v4())("t".into(), "mcp__system__utilities".into(), json!({"action": "calculate", "expression": "1"})).await;
    assert_eq!(result, "Error: The MCP request timed out.");
    assert!(engine.tools.approvals.lock().unwrap().is_empty());
    // A call given up while it waits takes its approval with it.
    engine.tools.set_timeouts(Duration::from_secs(30), Duration::from_secs(60));
    let waiting = tokio::spawn(engine.tool_executor(Uuid::new_v4())("t".into(), "mcp__system__utilities".into(), json!({"action": "calculate", "expression": "1"})));
    for _ in 0..100 { if !engine.tools.approvals.lock().unwrap().is_empty() { break; } tokio::time::sleep(Duration::from_millis(5)).await; }
    waiting.abort();
    let _ = waiting.await;
    assert!(engine.tools.approvals.lock().unwrap().is_empty());
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn web_searches_stop_at_the_answers_limit() {
    let (_platform, engine, dir) = engine();
    let results = r#"<a class="result__a" href="https://example.com/a">Example</a><a class="result__snippet">About it</a>"#;
    engine.tools.use_reader(Arc::new(move |url: String| {
        let page = if url.contains("duckduckgo") { results.to_owned() } else { "<main>Read me</main>".to_owned() };
        Box::pin(async move { Ok(page) })
    }));
    engine.invoke("update_mcp_tool_settings", json!({"options": {"searches_per_answer": 1}}), Surface::Main).await.unwrap();
    engine.invoke("update_mcp_tool_approval_policy", json!({"serverId": "web", "toolName": "web_search", "policy": "auto"}), Surface::Main).await.unwrap();
    let executor = engine.tool_executor(Uuid::new_v4());
    let first: Value = serde_json::from_str(&executor("s".into(), "mcp__web__web_search".into(), json!({"query": "sayzen"})).await).unwrap();
    assert_eq!((first["results"][0]["snippet"].as_str(), first["results"][0]["text"].as_str()), (Some("About it"), Some("Read me")));
    let second = executor("s2".into(), "mcp__web__web_search".into(), json!({"query": "again"})).await;
    assert_eq!(second, "Error: This answer has used its one web search. Answer from the results so far; the limit is in Settings › AI.");
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn edits_made_outside_sayzen_are_applied_and_a_broken_file_is_kept() {
    let (platform, engine, dir) = engine();
    let path = dir.join("MCP").join("mcp.json");
    std::fs::write(&path, r#"{"mcpServers": {"notes": {"url": "https://notes.example.com/mcp", "enabled": false}}}"#).unwrap();
    engine.tools.reload_external(&engine);
    let listed = engine.invoke("list_mcp_servers", json!({}), Surface::Main).await.unwrap();
    assert_eq!((listed["servers"][0]["id"].as_str(), listed["servers"][0]["status"].as_str()), (Some("notes"), Some("disabled")));
    std::fs::write(&path, r#"{"servers": []}"#).unwrap();
    engine.tools.reload_external(&engine);
    let error = engine.invoke("list_mcp_servers", json!({}), Surface::Main).await.unwrap_err();
    assert_eq!(error.message, "MCP configuration: Expected an mcpServers object.");
    assert!(engine.invoke("update_mcp_tool_settings", json!({"allowAllTools": true}), Surface::Main).await.is_err(), "nothing is saved over it");
    assert_eq!(std::fs::read_to_string(&path).unwrap(), r#"{"servers": []}"#);
    assert!(count(&platform, "mcp-servers-changed") >= 2);
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn the_inventory_lists_what_windows_has() {
    let (_platform, engine, dir) = engine();
    let inventory = engine.invoke("get_api_builtin_inventory", json!({}), Surface::Main).await.unwrap();
    let rows = inventory["builtins"].as_array().unwrap();
    assert_eq!(rows.len(), 21);
    let available = |name: &str| rows.iter().find(|r| r["name"] == name).unwrap()["available"].as_bool().unwrap();
    assert!(available("run_command") && available("web_search") && available("search_docs"));
    assert!(!available("run_script") && !available("shortcuts") && !available("mail") && !available("calendar"));
    let probe = engine.invoke("probe_server_runtime", json!({"runtime": "uv"}), Surface::Main).await.unwrap();
    assert!(probe["install_command"].as_str().unwrap().starts_with("winget"));
    assert_eq!(engine.invoke("probe_server_runtime", json!({"runtime": "perl"}), Surface::Main).await.unwrap(), json!({"installations": [], "install_command": ""}));
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn the_stdio_framing_survives_limits_garbage_and_hangs() {
    let dir = std::env::temp_dir().join(format!("sayzen-rpc-{}", Uuid::new_v4()));
    std::fs::create_dir_all(&dir).unwrap();
    let Some((python, file, pongs)) = script(&dir) else { return };
    let platform = FakePlatform::default();
    let start = |mode: &str| {
        let launch = process::Launch { program: python.clone(), arguments: vec![file.to_string_lossy().into(), mode.into(), pongs.to_string_lossy().into()],
                                       directory: None, environment: process::environment(process::inherited(), &[], &[], &std::env::var("PATH").unwrap_or_default()) };
        crate::engine::Platform::spawn(&platform, &launch).unwrap()
    };
    // A hung call times out, tells the server, and the transport closes.
    let stdio = rpc::Stdio::start(start("ok"), Duration::from_millis(500));
    let connection = Connection::new(Transport::Stdio(stdio.clone()));
    assert_eq!(connection.list_tools().await.unwrap().len(), 2);
    assert_eq!(connection.call("slow", json!({})).await.unwrap_err(), McpError::Timeout);
    assert_eq!(stdio.request("ping", json!({})).await.unwrap_err(), McpError::Unavailable);
    // Anything that isn't JSON-RPC ends the session.
    let garbage = Connection::new(Transport::Stdio(rpc::Stdio::start(start("garbage"), Duration::from_secs(5))));
    assert_eq!(garbage.list_tools().await.unwrap_err(), McpError::ProtocolFailure);
    // A program that isn't there is reported as such.
    let missing = process::SearchPath { folders: vec![dir.clone()], extensions: vec![] };
    assert_eq!(missing.resolve("no-such-server"), None);
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn remote_servers_get_a_token_only_over_a_secure_address_and_refresh_once() {
    use crate::engine::providers::client::tests::serve;
    let initialize = json!({"jsonrpc": "2.0", "id": "1", "result": {"protocolVersion": "2025-11-25", "capabilities": {}}}).to_string();
    let listed = format!("event: message\ndata: {}\n\n", json!({"jsonrpc": "2.0", "id": "2", "result": {"tools": [{"name": "find", "inputSchema": {"type": "object"}}]}}));
    let server = serve(vec![(200, "application/json", initialize), (202, "text/plain", String::new()), (401, "application/json", "{}".into()),
                            (200, "text/event-stream", listed)]).await;
    let asked = Arc::new(Mutex::new(Vec::new()));
    let seen = asked.clone();
    let token: rpc::TokenSource = Arc::new(move |refresh| { seen.lock().unwrap().push(refresh); Box::pin(async move { Ok(if refresh { "fresh".into() } else { "stale".into() }) }) });
    let config = ServerConfig { id: "r".into(), url: Some(format!("{}mcp", server.base)), headers: [("X-Team".into(), "a".into())].into(), ..Default::default() };
    let http = rpc::Http::new(&config, Duration::from_secs(5), Some(token.clone())).unwrap();
    let tools = Connection::new(Transport::Http(http)).list_tools().await.unwrap();
    assert_eq!(tools[0]["name"], "find");
    assert_eq!(*asked.lock().unwrap(), [false, false, false, true], "one refresh after the 401");
    let requests = server.requests.lock().unwrap();
    let header = |index: usize, name: &str| requests[index].1.iter().find(|(k, _)| k == name).map(|(_, v)| v.clone());
    assert_eq!(header(3, "authorization").as_deref(), Some("Bearer fresh"));
    assert_eq!(header(3, "mcp-protocol-version").as_deref(), Some("2025-11-25"));
    assert_eq!(header(0, "x-team").as_deref(), Some("a"));
    drop(requests);
    // A token never travels in the clear to another machine.
    for insecure in ["http://example.com/mcp", "ftp://example.com/mcp"] {
        let config = ServerConfig { url: Some(insecure.into()), ..config.clone() };
        assert!(rpc::Http::new(&config, Duration::from_secs(5), Some(token.clone())).is_err(), "{insecure}");
    }
    let with_credentials = ServerConfig { url: Some("https://user:pw@example.com/mcp".into()), ..config };
    assert!(rpc::Http::new(&with_credentials, Duration::from_secs(5), None).is_err());
}
