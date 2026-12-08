//! User-only, local named-pipe transport. The shim never opens the store or starts the app.
use crate::engine::{notes_access as core, Engine};
use std::{
    io::{self, BufRead, Write},
    os::windows::io::AsRawHandle,
    sync::Arc,
    time::Duration,
};
use tokio::{
    io::{AsyncBufReadExt, AsyncRead, AsyncReadExt, AsyncWriteExt, BufReader},
    net::windows::named_pipe::{ClientOptions, ServerOptions},
};
use windows::{
    core::{w, HSTRING},
    Win32::{
        Foundation::{CloseHandle, LocalFree, HANDLE, HLOCAL},
        Security::{
            Authorization::{
                ConvertSidToStringSidW, ConvertStringSecurityDescriptorToSecurityDescriptorW,
                SDDL_REVISION_1,
            },
            EqualSid, GetSidSubAuthority, GetSidSubAuthorityCount, GetTokenInformation,
            TokenIntegrityLevel, TokenIsAppContainer, TokenUser, PSECURITY_DESCRIPTOR,
            SECURITY_ATTRIBUTES, TOKEN_MANDATORY_LABEL, TOKEN_QUERY, TOKEN_USER,
        },
        System::{
            Pipes::{GetNamedPipeClientProcessId, GetNamedPipeServerProcessId},
            Threading::{
                GetCurrentProcess, OpenMutexW, OpenProcess, OpenProcessToken,
                QueryFullProcessImageNameW, PROCESS_NAME_WIN32, PROCESS_QUERY_LIMITED_INFORMATION,
                SYNCHRONIZATION_SYNCHRONIZE,
            },
        },
    },
};
struct Handle(HANDLE);
impl Drop for Handle {
    fn drop(&mut self) {
        unsafe {
            let _ = CloseHandle(self.0);
        }
    }
}
fn token_user(process: HANDLE) -> anyhow::Result<Vec<usize>> {
    unsafe {
        let mut token = HANDLE::default();
        OpenProcessToken(process, TOKEN_QUERY, &mut token)?;
        let token = Handle(token);
        let mut size = 0;
        let _ = GetTokenInformation(token.0, TokenUser, None, 0, &mut size);
        let mut data = vec![0usize; (size as usize).div_ceil(std::mem::size_of::<usize>())];
        GetTokenInformation(
            token.0,
            TokenUser,
            Some(data.as_mut_ptr().cast()),
            size,
            &mut size,
        )?;
        Ok(data)
    }
}
fn sid(data: &[usize]) -> windows::Win32::Security::PSID {
    unsafe { (*(data.as_ptr() as *const TOKEN_USER)).User.Sid }
}
fn identity() -> anyhow::Result<String> {
    unsafe {
        let data = token_user(GetCurrentProcess())?;
        let mut out = windows::core::PWSTR::null();
        ConvertSidToStringSidW(sid(&data), &mut out)?;
        let value = out.to_string()?;
        LocalFree(Some(HLOCAL(out.0.cast())));
        Ok(value)
    }
}
fn name() -> anyhow::Result<String> {
    Ok(format!(r"\\.\pipe\sayzen-notes-{}", identity()?))
}
/// A shim must only send requests to this installed executable at normal desktop trust.
fn trusted_server(process: HANDLE) -> bool {
    unsafe {
        let mut token = HANDLE::default();
        if OpenProcessToken(process, TOKEN_QUERY, &mut token).is_err() {
            return false;
        }
        let token = Handle(token);
        let mut size = 0;
        let mut container = 1u32;
        if GetTokenInformation(
            token.0,
            TokenIsAppContainer,
            Some((&mut container as *mut u32).cast()),
            4,
            &mut size,
        )
        .is_err()
            || container != 0
        {
            return false;
        }
        let _ = GetTokenInformation(token.0, TokenIntegrityLevel, None, 0, &mut size);
        let mut data = vec![0usize; (size as usize).div_ceil(std::mem::size_of::<usize>())];
        if GetTokenInformation(
            token.0,
            TokenIntegrityLevel,
            Some(data.as_mut_ptr().cast()),
            size,
            &mut size,
        )
        .is_err()
        {
            return false;
        }
        let label = &*(data.as_ptr() as *const TOKEN_MANDATORY_LABEL);
        let count = *GetSidSubAuthorityCount(label.Label.Sid);
        if count == 0 || *GetSidSubAuthority(label.Label.Sid, u32::from(count - 1)) < 0x2000 {
            return false;
        }
        let mut path = vec![0u16; 32768];
        let mut length = path.len() as u32;
        if QueryFullProcessImageNameW(
            process,
            PROCESS_NAME_WIN32,
            windows::core::PWSTR(path.as_mut_ptr()),
            &mut length,
        )
        .is_err()
        {
            return false;
        }
        let Ok(ours) = std::env::current_exe() else {
            return false;
        };
        std::path::PathBuf::from(String::from_utf16_lossy(&path[..length as usize])) == ours
    }
}
fn peer(handle: HANDLE, client: bool) -> bool {
    unsafe {
        let mut pid = 0;
        let r = if client {
            GetNamedPipeClientProcessId(handle, &mut pid)
        } else {
            GetNamedPipeServerProcessId(handle, &mut pid)
        };
        if r.is_err() {
            return false;
        }
        let Ok(p) = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid) else {
            return false;
        };
        let p = Handle(p);
        let (Ok(theirs), Ok(ours)) = (token_user(p.0), token_user(GetCurrentProcess())) else {
            return false;
        };
        EqualSid(sid(&theirs), sid(&ours)).is_ok() && (client || trusted_server(p.0))
    }
}
#[cfg(test)]
static FAIL_CREATE: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
fn pipe(first: bool) -> anyhow::Result<tokio::net::windows::named_pipe::NamedPipeServer> {
    #[cfg(test)]
    if !first && FAIL_CREATE.swap(false, std::sync::atomic::Ordering::SeqCst) {
        return Err(io::Error::other("Injected transient pipe creation failure").into());
    }
    unsafe {
        let descriptor = HSTRING::from(format!("D:P(A;;GRGW;;;{})", identity()?));
        let mut sd = PSECURITY_DESCRIPTOR::default();
        ConvertStringSecurityDescriptorToSecurityDescriptorW(
            &descriptor,
            SDDL_REVISION_1,
            &mut sd,
            None,
        )?;
        let attr = SECURITY_ATTRIBUTES {
            nLength: std::mem::size_of::<SECURITY_ATTRIBUTES>() as u32,
            lpSecurityDescriptor: sd.0,
            bInheritHandle: false.into(),
        };
        let result = ServerOptions::new()
            .first_pipe_instance(first)
            .max_instances(8)
            .reject_remote_clients(true)
            .create_with_security_attributes_raw(name()?, &attr as *const _ as *mut _);
        LocalFree(Some(HLOCAL(sd.0)));
        Ok(result?)
    }
}
async fn line(reader: impl AsyncRead + Unpin, limit: usize) -> io::Result<Vec<u8>> {
    let mut bytes = Vec::new();
    BufReader::new(reader.take(limit as u64 + 1))
        .read_until(b'\n', &mut bytes)
        .await?;
    if bytes.len() > limit || bytes.last() != Some(&b'\n') {
        return Err(io::Error::other("Invalid or oversized notes line"));
    }
    Ok(bytes)
}
pub async fn apply(e: &Arc<Engine>) {
    let _gate = e.notes_access_gate.lock().await;
    // Serializes start/stop so an old listener cannot survive a quick off/on.
    let enabled = e.settings()["notes_agent_access"] == true;
    let (task, stop) = {
        let mut state = e.notes_access.lock().unwrap();
        if enabled == state.listening
            && (enabled || (state.task.is_none() && state.error.is_none()))
        {
            return;
        }
        state.listening = false;
        state.error = None;
        (state.task.take(), state.stop.take())
    };
    if let Some(stop) = stop {
        let _ = stop.send(());
    }
    if let Some(task) = task {
        let _ = task.await;
    }
    let mut state = e.notes_access.lock().unwrap();
    if enabled {
        match pipe(true) {
            Err(err) => {
                state.error = Some(
                    if err
                        .downcast_ref::<io::Error>()
                        .is_some_and(|e| e.raw_os_error() == Some(5))
                    {
                        "Another copy of Sayzen is already serving notes to coding agents.".into()
                    } else {
                        err.to_string()
                    },
                )
            }
            Ok(mut listener) => {
                let weak = Arc::downgrade(e);
                state.listening = true;
                let (stop, mut stopped) = tokio::sync::oneshot::channel();
                state.stop = Some(stop);
                state.task = Some(tokio::spawn(async move {
                    // Own every child future: dropping this set on off closes all connected instances too.
                    let mut clients = tokio::task::JoinSet::new();
                    loop {
                        tokio::select! {
                            _ = &mut stopped => break,
                            result = listener.connect(), if clients.len() < 7 => {
                                if result.is_err() {
                                    // A failed instance is discarded; retain existing connections and retry.
                                    drop(listener);
                                    loop {
                                        tokio::select! {
                                            _ = &mut stopped => { clients.shutdown().await; return; },
                                            _ = tokio::time::sleep(Duration::from_millis(100)) => {}
                                        }
                                        if let Ok(next) = pipe(false) { listener = next; break; }
                                    }
                                    continue;
                                }
                                // Keep the connected handle alive while creation is retried so the
                                // first-instance guard cannot be stolen in between instances.
                                let next = loop {
                                    match pipe(false) {
                                        Ok(next) => break next,
                                        Err(_) => tokio::select! {
                                            _ = &mut stopped => { clients.shutdown().await; return; },
                                            _ = tokio::time::sleep(Duration::from_millis(100)) => {}
                                        }
                                    }
                                };
                                let connected = std::mem::replace(&mut listener, next);
                                let weak = weak.clone();
                                clients.spawn(async move {
                                    let mut connected = connected;
                                    if !peer(HANDLE(connected.as_raw_handle()), true) { return; }
                                    let _ = tokio::time::timeout(Duration::from_secs(5), async {
                                        let Ok(bytes) = line(&mut connected, core::REQUEST).await else { return; };
                                        let Ok(request) = serde_json::from_slice(&bytes) else { return; };
                                        let Some(e) = weak.upgrade() else { return; };
                                        let response = core::answer(&e, &request);
                                        let _ = connected.write_all(&core::encode(&response)).await;
                                    }).await;
                                });
                            },
                            _ = clients.join_next(), if !clients.is_empty() => {}
                        }
                    }
                    clients.shutdown().await;
                    drop(listener);
                }));
            }
        }
    }
    drop(state);
    core::changed(e)
}
async fn forward(
    tool: &str,
    args: &serde_json::Value,
    client: &str,
) -> anyhow::Result<serde_json::Value> {
    let request = serde_json::to_vec(
        &serde_json::json!({"v":1,"tool":tool,"arguments":args,"client":client}),
    )?;
    anyhow::ensure!(
        request.len() < core::REQUEST,
        "Those arguments are too long."
    );
    let mut pipe = loop {
        match ClientOptions::new().open(name()?) {
            // ERROR_PIPE_BUSY: the outer 30-second timeout includes waiting for a free instance.
            Err(err) if err.raw_os_error() == Some(231) => {
                tokio::time::sleep(Duration::from_millis(50)).await;
                continue;
            }
            Ok(p) => break p,
            Err(err) if err.raw_os_error() == Some(2) => {
                let running = unsafe {
                    OpenMutexW(
                        SYNCHRONIZATION_SYNCHRONIZE,
                        false,
                        w!("Local\\SayzenSingleInstance"),
                    )
                }
                .ok()
                .map(Handle);
                anyhow::bail!(if running.is_some() {
                    core::OFF
                } else {
                    "Sayzen isn't running. Open Sayzen with coding agents' notes access on."
                })
            }
            Err(err) => return Err(err.into()),
        }
    };
    anyhow::ensure!(
        peer(HANDLE(pipe.as_raw_handle()), false),
        "Sayzen's pipe is not a trusted copy of Sayzen."
    );
    pipe.write_all(&request).await?;
    pipe.write_all(b"\n").await?;
    let bytes = line(&mut pipe, core::RESPONSE).await?;
    let v: serde_json::Value = serde_json::from_slice(&bytes)?;
    anyhow::ensure!(
        v["ok"] == true,
        "{}",
        v["error"]
            .as_str()
            .unwrap_or("Sayzen couldn't read your notes.")
    );
    Ok(v["result"].clone())
}
pub fn stdio() {
    let Ok(rt) = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    else {
        return;
    };
    let mut protocol = core::Protocol::default();
    // Bound input before allocating, including a client that never sends a newline.
    let stdin = io::stdin();
    let mut input = stdin.lock();
    let mut output = io::stdout().lock();
    loop {
        let mut bytes = Vec::new();
        let mut oversized = false;
        loop {
            let Ok(buf) = input.fill_buf() else { return };
            if buf.is_empty() {
                break;
            }
            let n = buf
                .iter()
                .position(|b| *b == b'\n')
                .map(|n| n + 1)
                .unwrap_or(buf.len());
            if bytes.len() + n <= 1024 * 1024 {
                bytes.extend_from_slice(&buf[..n])
            } else {
                oversized = true
            }
            let done = buf[n - 1] == b'\n';
            input.consume(n);
            if done {
                break;
            }
        }
        if bytes.is_empty() && !oversized {
            break;
        }
        let line = String::from_utf8_lossy(&bytes);
        if line.trim().is_empty() && !oversized {
            continue;
        }
        let text = if oversized { "invalid" } else { line.trim() };
        let answer = protocol.handle(text, &mut |tool, args, client| match rt.block_on(async {
            tokio::time::timeout(Duration::from_secs(30), forward(tool, args, client)).await
        }) {
            Ok(Ok(v)) => (v.to_string(), false),
            Ok(Err(err)) => (err.to_string(), true),
            Err(_) => (
                "Sayzen didn't answer. It may be closing; try again.".into(),
                true,
            ),
        });
        if let Some(answer) = answer {
            if writeln!(output, "{answer}")
                .and_then(|_| output.flush())
                .is_err()
            {
                break;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[tokio::test(flavor = "multi_thread")]
    async fn owner_pipe_lifecycle_bounds_and_reads() {
        let dir = std::env::temp_dir().join(format!("notes-pipe-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let e = Engine::new(
            Arc::new(crate::engine::tests::FakePlatform::default()),
            dir.clone(),
        );
        assert!(ClientOptions::new().open(name().unwrap()).is_err());
        e.invoke("update_settings_intent",json!({"intent":{"type":"set_boolean_preference","key":"notes_agent_access","enabled":true}}),crate::engine::Surface::Main).await.unwrap();
        apply(&e).await;
        assert!(core::status(&e)["listening"] == true);
        assert!(pipe(true).is_err(), "first-instance guard");
        FAIL_CREATE.store(true, std::sync::atomic::Ordering::SeqCst);
        let n = e.notes.create(Some("Plan"), Some("Ship it"), None).unwrap();
        assert_eq!(
            forward("read_note", &json!({"id":n.id}), "claude-code")
                .await
                .unwrap()["body"],
            "Ship it"
        );
        assert!(
            forward("read_note", &json!({"id":"missing"}), "claude-code")
                .await
                .is_err()
        );
        assert_eq!(core::status(&e)["clients"][0]["reads"], 1);
        assert_eq!(core::status(&e)["clients"][0]["name"], "Claude Code");
        for i in 0..25 {
            core::answer(
                &e,
                &json!({"v":1,"tool":"list_notes","arguments":{},"client":format!("client {i}")}),
            );
        }
        assert_eq!(core::status(&e)["clients"].as_array().unwrap().len(), 20);
        // Occupy all instances, then make one available while forward is waiting.
        let mut held = Vec::new();
        loop {
            match ClientOptions::new().open(name().unwrap()) {
                Ok(p) => held.push(p),
                Err(e) if e.raw_os_error() == Some(231) => break,
                Err(e) => panic!("{e}"),
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        let pending =
            tokio::spawn(async { forward("list_notes", &json!({}), "busy client").await });
        tokio::time::sleep(Duration::from_millis(150)).await;
        assert!(!pending.is_finished());
        drop(held);
        assert!(tokio::time::timeout(Duration::from_secs(7), pending)
            .await
            .unwrap()
            .unwrap()
            .is_ok());
        let mut big = ClientOptions::new().open(name().unwrap()).unwrap();
        let _ = big.write_all(&vec![b'x'; core::REQUEST + 10]).await;
        assert!(line(&mut big, 100).await.is_err());
        drop(big);
        let mut idle = ClientOptions::new().open(name().unwrap()).unwrap();
        let start = std::time::Instant::now();
        assert!(line(&mut idle, 100).await.is_err());
        assert!(start.elapsed() < Duration::from_secs(7));
        drop(idle);
        let mut inflight = ClientOptions::new().open(name().unwrap()).unwrap();
        e.invoke("update_settings_intent",json!({"intent":{"type":"set_boolean_preference","key":"notes_agent_access","enabled":false}}),crate::engine::Surface::Main).await.unwrap();
        apply(&e).await;
        assert!(!core::status(&e)["listening"].as_bool().unwrap());
        assert!(ClientOptions::new().open(name().unwrap()).is_err());
        assert!(line(&mut inflight, 100).await.is_err());
        assert_eq!(core::answer(&e, &json!({}))["error"], core::OFF);
        e.invoke("update_settings_intent",json!({"intent":{"type":"set_boolean_preference","key":"notes_agent_access","enabled":true}}),crate::engine::Surface::Main).await.unwrap();
        apply(&e).await;
        assert_eq!(
            forward("list_notes", &json!({}), "Codex").await.unwrap()["notes"]
                .as_array()
                .unwrap()
                .len(),
            1
        );
        e.invoke("update_settings_intent",json!({"intent":{"type":"set_boolean_preference","key":"notes_agent_access","enabled":false}}),crate::engine::Surface::Main).await.unwrap();
        apply(&e).await;
        drop(e);
        let _ = std::fs::remove_dir_all(dir);
    }
    #[test]
    fn server_identity_accepts_self_and_rejects_another_executable() {
        use std::os::windows::process::CommandExt;
        assert!(trusted_server(unsafe { GetCurrentProcess() }));
        let mut child = std::process::Command::new(std::env::var("ComSpec").unwrap())
            .args(["/c", "more"])
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::null())
            .creation_flags(0x08000000)
            .spawn()
            .unwrap();
        let p = Handle(unsafe {
            OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, child.id()).unwrap()
        });
        assert!(!trusted_server(p.0));
        let _ = child.kill();
        let _ = child.wait();
    }
    #[test]
    fn token_sid_comparison_rejects_another_sid() {
        unsafe {
            use windows::Win32::Security::Authorization::ConvertStringSidToSidW;
            let ours = token_user(GetCurrentProcess()).unwrap();
            let mut other = windows::Win32::Security::PSID::default();
            ConvertStringSidToSidW(w!("S-1-5-21-1-2-3-9999"), &mut other).unwrap();
            assert!(EqualSid(sid(&ours), other).is_err());
            assert!(EqualSid(sid(&ours), sid(&ours)).is_ok());
            LocalFree(Some(HLOCAL(other.0)));
        }
    }
}
