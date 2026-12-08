"""Local updater regression. Builds an isolated-ID installer from the shipping recipe.
Usage: python windows/tests/notes_update_acceptance.py <ISCC.exe> <old Sayzen.exe>
Run scripts/windows/build.ps1 first. Never publishes or touches the installed app.
"""
import hashlib, json, os, pathlib, re, shutil, subprocess, sys, tempfile, time

ROOT = pathlib.Path(__file__).resolve().parents[2]
STAGE = ROOT / 'dist/windows/app'
ENV = dict(os.environ, SAYZEN_SILENT='1', WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS='--mute-audio')
POWERSHELL = pathlib.Path(os.environ['SystemRoot']) / 'System32/WindowsPowerShell/v1.0/powershell.exe'

def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()

def processes(path):
    # The path comes only from TemporaryDirectory; quote it as a literal PowerShell string.
    literal = str(path).replace("'", "''")
    script = f"@(Get-CimInstance Win32_Process -Filter \"name='Sayzen.exe'\" | Where-Object ExecutablePath -eq '{literal}' | Select-Object -ExpandProperty ProcessId) | ConvertTo-Json -Compress"
    output = subprocess.check_output([str(POWERSHELL), '-NoProfile', '-Command', script], env=ENV, creationflags=subprocess.CREATE_NO_WINDOW).decode('utf-8-sig').strip()
    value = json.loads(output) if output else []
    return value if isinstance(value, list) else [value]

with tempfile.TemporaryDirectory(prefix='sayzen-notes-update-') as directory:
    folder = pathlib.Path(directory)
    ENV['SAYZEN_DATA_DIR'] = str(folder / 'data')
    recipe = (ROOT / 'windows/installer/sayzen.iss').read_text(encoding='utf-8')
    # Isolate installer registration and shortcuts; keep the shipping close/relaunch code.
    recipe = recipe.replace('AppId=Sayzen', 'AppId=SayzenNotesUpdateAcceptance')
    recipe = re.sub(r'\[Icons\].*?\[Run\]', '[Run]', recipe, flags=re.S)
    (folder / 'test.iss').write_text(recipe, encoding='utf-8')
    subprocess.run([sys.argv[1], '/DAppVersion=2.1.0', f'/DStageDir={STAGE}',
                    f'/DOutputDir={folder}', f'/DMessagesFile={ROOT / "dist/windows/messages.iss"}',
                    str(folder / 'test.iss')], check=True, stdout=subprocess.DEVNULL, env=ENV)
    app = folder / 'app'
    shutil.copytree(STAGE, app)
    exe = app / 'Sayzen.exe'
    shutil.copy2(sys.argv[2], exe)
    before, expected = digest(exe), digest(STAGE / 'Sayzen.exe')
    assert before != expected, 'Need a different old executable to prove replacement'
    shim = subprocess.Popen([str(exe), 'mcp'], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, env=ENV, creationflags=subprocess.CREATE_NO_WINDOW)
    try:
        shim.stdin.write(b'{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}\n')
        shim.stdin.flush()
        assert json.loads(shim.stdout.readline())['result']['serverInfo']['name'] == 'sayzen-notes'
        assert shim.poll() is None
        source = (ROOT / 'windows/src/win/platform.rs').read_text(encoding='utf-8')
        update = source[source.index('fn install_update('):source.index('fn screen_picture(')]
        switches = re.findall(r'"([^"\n]+)"', update[update.index('.args(['):update.index('])', update.index('.args(['))])
        assert '/FORCECLOSEAPPLICATIONS' in switches
        log = ROOT / 'dist/windows/notes-update-acceptance.log'
        result = subprocess.run([str(folder / 'Sayzen-2.1.0-setup.exe'), f'/DIR={app}', *switches, f'/LOG={log}'],
                                env=ENV, creationflags=subprocess.CREATE_NO_WINDOW, timeout=120)
        assert result.returncode == 0, (result.returncode, log)
        shim.wait(timeout=10)
        assert digest(exe) == expected
        deadline = time.monotonic() + 30
        relaunched = []
        while time.monotonic() < deadline:
            relaunched = processes(exe)
            if relaunched: break
            time.sleep(.2)
        assert relaunched, 'Installer replaced the file but did not relaunch'
        evidence = dict(old_sha256=before, new_sha256=expected, shim_pid=shim.pid,
                        shim_exit=shim.returncode, installer_exit=result.returncode, relaunched_pids=relaunched)
        print(json.dumps(evidence, indent=2))
        (ROOT / 'dist/windows/notes-update-acceptance.json').write_text(json.dumps(evidence, indent=2))
    finally:
        if shim.poll() is None: shim.kill(); shim.wait()
        for pid in processes(exe):
            subprocess.run([str(POWERSHELL), '-NoProfile', '-Command', f'Stop-Process -Id {int(pid)} -Force'], env=ENV, creationflags=subprocess.CREATE_NO_WINDOW, check=True)
        uninstaller = app / 'unins000.exe'
        if uninstaller.exists():
            subprocess.run([str(uninstaller), '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART'], env=ENV, creationflags=subprocess.CREATE_NO_WINDOW, check=True)
