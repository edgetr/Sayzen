"""Silent executable acceptance: python windows/tests/notes_mcp_acceptance.py <test-hooks Sayzen.exe>.
Uses only temporary app/agent data. Requires no model or API calls.
"""
import json, os, pathlib, queue, shutil, subprocess, sys, tempfile, threading

def read(process):
    result = queue.Queue()
    threading.Thread(target=lambda: result.put(process.stdout.readline()), daemon=True).start()
    line = result.get(timeout=45)
    assert line, "Sayzen exited before answering"
    return json.loads(line)

def send(process, value):
    process.stdin.write(value + "\n")
    process.stdin.flush()

exe = str(pathlib.Path(sys.argv[1]).resolve())
shim_exe = exe  # Server authentication requires the very same installed executable path.
with tempfile.TemporaryDirectory(prefix="sayzen-notes-acceptance-") as folder:
    env = dict(os.environ, SAYZEN_SILENT="1", SAYZEN_DATA_DIR=folder,
               CLAUDE_CONFIG_DIR=folder + "/claude", CODEX_HOME=folder + "/codex")
    def start(*args):
        program = shim_exe if args == ("mcp",) else exe
        return subprocess.Popen([program, *args], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, text=True, encoding="utf-8", env=env,
                                creationflags=subprocess.CREATE_NO_WINDOW)
    shim = start("mcp")
    app = None
    def request(method, params=None):
        send(shim, json.dumps(dict(jsonrpc="2.0", id=1, method=method, params=params or {})))
        return read(shim)["result"]
    def call(name, args=None):
        return request("tools/call", dict(name=name, arguments=args or {}))
    try:
        assert "isn't running" in call("list_notes")["content"][0]["text"]
        app = start("--notes-fixture")
        ready = read(app)
        assert ready["status"]["listening"], ready
        assert request("initialize", {"protocolVersion":"2025-06-18", "clientInfo":{"name":"codex-mcp-client"}})["protocolVersion"] == "2025-06-18"
        assert len(request("tools/list")["tools"]) == 3
        found = call("search_notes", {"query":"acceptance"})
        assert not found["isError"], found
        note = json.loads(found["content"][0]["text"])["notes"][0]
        assert note["id"] == ready["id"]
        body = call("read_note", {"id":note["id"]})
        assert json.loads(body["content"][0]["text"])["body"] == "Ship Notes safely."
        assert call("read_note", {"id":"missing"})["isError"]
        send(app,"off")
        status = read(app)
        assert not status["listening"]
        assert status["clients"][0]["name"] == "Codex"
        assert status["clients"][0]["reads"] == 2
        off = call("list_notes")
        assert off["isError"] and "isn't letting" in off["content"][0]["text"]
        send(app,"on")
        assert read(app)["listening"]
        assert not call("list_notes")["isError"]
        for agent in ready["status"]["agents"]:
            if not agent["installed"]:
                print(agent["name"] + ": unavailable; registration untested")
                continue
            send(app,"add " + agent["id"])
            registration = read(app)
            assert registration["ok"], registration
            if agent["id"] == "claude":
                saved = json.loads(pathlib.Path(folder,"claude",".claude.json").read_text(encoding="utf-8"))
                assert saved["mcpServers"]["sayzen-notes"]["args"] == ["mcp"]
                assert pathlib.Path(saved["mcpServers"]["sayzen-notes"]["command"]) == pathlib.Path(exe)
                send(app,"add claude")
                assert read(app)["already"]
            print(agent["name"] + ": registered through engine into temporary configuration")
        send(app,"off")
        assert not read(app)["listening"]
        app.stdin.close()
        app.wait(timeout=10)
        foreign = pathlib.Path(folder, "other-install")
        foreign.mkdir()
        shutil.copy2(exe, foreign / "Sayzen.exe")
        for dll in pathlib.Path(exe).parent.glob("*.dll"):
            shutil.copy2(dll, foreign / dll.name)
        app = subprocess.Popen([str(foreign / "Sayzen.exe"), "--notes-fixture"],
                               stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                               text=True, encoding="utf-8", env=env, creationflags=subprocess.CREATE_NO_WINDOW)
        assert read(app)["status"]["listening"]
        refused = call("list_notes")
        assert refused["isError"] and "trusted copy" in refused["content"][0]["text"], refused
        send(app, "off")
        assert read(app)["clients"] == []
        print("PASS: rejected same-user pipe server from a different install path")
        print("PASS: GUI-subsystem stdio, initialize, tools/list, search/read/list, missing note, client counts, off/on, registration")
    finally:
        for process in [shim, app]:
            if process:
                process.stdin.close()
                try:
                    process.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
                error = process.stderr.read()
                if process.returncode:
                    print(error, file=sys.stderr)
