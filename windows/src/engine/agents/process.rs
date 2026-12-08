//! The agents' side of the programs Sayzen owns (Claude Code, Codex, git, gh and `t3`): the platform starts each one
//! through the one launcher (`crate::engine::process`, a job object that ends its whole tree and no console window on
//! Windows); this module talks to it. Stderr is drained and dropped: it can carry sign-in links, tokens or private tool
//! output, and never becomes a log (`AgentCLITransport.swift`, `LocalProcess` in MacActions.swift).

use super::failure;
use crate::engine::error::CommandError;
pub use crate::engine::process::{Launch, ProcessResult, ProcessTree};
use crate::engine::Platform;
use serde_json::{json, Value};
use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, AtomicI64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::process::ChildStdin;
use tokio::sync::{mpsc, oneshot, watch};

fn exit_code(status: std::io::Result<std::process::ExitStatus>) -> i32 {
    let Ok(status) = status else { return -1 };
    if let Some(code) = status.code() { return code; }
    #[cfg(unix)]
    { use std::os::unix::process::ExitStatusExt; if let Some(signal) = status.signal() { return 128 + signal; } }
    -1
}

/// Runs a program to its end with `input` on standard input, keeping at most `limit` bytes of each output. Past
/// `timeout` it is stopped and the result says so; whatever it left running goes with it. A run abandoned (its future
/// dropped, Sayzen quitting) ends the program with it.
pub async fn run(platform: &dyn Platform, launch: &Launch, input: Option<&str>, timeout: Duration, limit: usize) -> Result<ProcessResult, CommandError> {
    let owned = platform.spawn(launch)
        .map_err(|_| CommandError { message: "The program could not be started.".into(), kind: "system", code: "start_failed", retryable: false })?;
    Ok(crate::engine::process::run(owned, input, timeout, limit).await)
}

/// One JSON object per line. The bound applies to an unfinished line too: a broken child can't grow it forever.
pub struct LineDecoder { limit: usize, buffer: Vec<u8> }

impl LineDecoder {
    pub fn new(limit: usize) -> Self { Self { limit, buffer: Vec::new() } }

    pub fn append(&mut self, data: &[u8]) -> Result<Vec<Value>, CommandError> {
        let mut messages = Vec::new();
        for &byte in data {
            if byte == b'\n' {
                if self.buffer.last() == Some(&b'\r') { self.buffer.pop(); }
                if !self.buffer.is_empty() {
                    match serde_json::from_slice::<Value>(&self.buffer) {
                        Ok(value) if value.is_object() => messages.push(value),
                        _ => return Err(failure("protocol", "The agent returned invalid JSON.")),
                    }
                }
                self.buffer.clear();
            } else {
                if self.buffer.len() >= self.limit { return Err(failure("output_limit", "The agent response exceeded the local limit.")); }
                self.buffer.push(byte);
            }
        }
        Ok(messages)
    }

    pub fn finish(&mut self) -> Result<Vec<Value>, CommandError> {
        if self.buffer.is_empty() { return Ok(vec![]); }
        self.append(b"\n")
    }
}

/// What a running agent says besides answers to Sayzen's own requests.
#[derive(Debug)]
pub enum Event {
    Message(Value),
    /// The exit status; a task ends the same way whatever it is.
    Exit(#[cfg_attr(not(test), allow(dead_code, reason = "a task ends the same way whatever the status"))] i32),
    Failure(#[cfg_attr(not(test), allow(dead_code, reason = "the task says the stream couldn't be read, whatever broke it"))] CommandError),
}

type Pending = HashMap<i64, oneshot::Sender<Result<Value, CommandError>>>;

/// A running agent over its standard input and output: Codex's JSON-RPC requests are matched to their answers here;
/// everything else (Claude's stream, Codex's notifications and requests) arrives as an [`Event`].
pub struct Channel {
    stdin: tokio::sync::Mutex<Option<ChildStdin>>,
    pending: Mutex<Pending>,
    next_id: AtomicI64,
    closed: AtomicBool,
    tree: Arc<dyn ProcessTree>,
    stopped: watch::Receiver<bool>,
    events: mpsc::UnboundedSender<Event>,
}

pub fn cancelled() -> CommandError { failure("cancelled", "The agent request was cancelled.") }

impl Channel {
    pub fn start(platform: &dyn Platform, launch: &Launch) -> Result<(Arc<Self>, mpsc::UnboundedReceiver<Event>), CommandError> {
        let mut owned = platform.spawn(launch).map_err(|error| match error.kind() {
            std::io::ErrorKind::NotFound if launch.directory.as_ref().is_some_and(|d| !d.is_dir()) => failure("start_failed", "Could not open the agent working folder."),
            _ => failure("start_failed", "The agent process could not start."),
        })?;
        let tree = owned.tree();
        let (events, receiver) = mpsc::unbounded_channel();
        let (stopped_sender, stopped) = watch::channel(false);
        let channel = Arc::new(Self {
            stdin: tokio::sync::Mutex::new(owned.child.stdin.take()), pending: Mutex::new(HashMap::new()), next_id: AtomicI64::new(1),
            closed: AtomicBool::new(false), tree: tree.clone(), stopped, events,
        });
        if let Some(mut errors) = owned.child.stderr.take() { tokio::spawn(async move { let _ = tokio::io::copy(&mut errors, &mut tokio::io::sink()).await; }); }
        let mut stdout = owned.child.stdout.take();
        let reader = channel.clone();
        tokio::spawn(async move {
            let mut decoder = LineDecoder::new(4 * 1024 * 1024);
            let mut buffer = vec![0u8; 64 * 1024];
            let (mut received, mut eof, mut exit) = (0usize, stdout.is_none(), None::<i32>);
            let mut drain = tokio::time::Instant::now() + Duration::from_secs(86_400 * 365);
            let outcome = loop {
                if eof && exit.is_some() { break Ok(()); }
                tokio::select! {
                    read = async { stdout.as_mut().expect("stdout").read(&mut buffer).await }, if !eof => match read {
                        Ok(0) | Err(_) => {
                            eof = true;
                            match decoder.finish() { Ok(messages) => reader.deliver(messages), Err(error) => break Err(error) }
                        }
                        Ok(n) => {
                            received += n;
                            if received > 64 * 1024 * 1024 { break Err(failure("output_limit", "The agent output exceeded the local limit.")); }
                            match decoder.append(&buffer[..n]) { Ok(messages) => reader.deliver(messages), Err(error) => break Err(error) }
                        }
                    },
                    status = owned.child.wait(), if exit.is_none() => {
                        // What it left running goes with it; a descendant holding the pipe gets half a second to let go.
                        tree.kill();
                        exit = Some(exit_code(status));
                        drain = tokio::time::Instant::now() + Duration::from_millis(500);
                    },
                    _ = tokio::time::sleep_until(drain), if exit.is_some() && !eof => break Ok(()),
                }
            };
            match outcome {
                Ok(()) => {
                    reader.finish(failure("crashed", "The agent process exited."));
                    if !reader.closed.swap(true, Ordering::SeqCst) { let _ = reader.events.send(Event::Exit(exit.unwrap_or(-1))); }
                }
                Err(error) => {
                    reader.finish(error.clone());
                    if !reader.closed.swap(true, Ordering::SeqCst) { let _ = reader.events.send(Event::Failure(error)); }
                    tree.kill();
                    if exit.is_none() { let _ = owned.child.wait().await; }
                }
            }
            let _ = stopped_sender.send(true);
        });
        Ok((channel, receiver))
    }

    fn deliver(&self, messages: Vec<Value>) {
        for message in messages {
            if self.closed.load(Ordering::SeqCst) { return; }
            // Requests from the agent have their own ids: an id with a method is never an answer to Sayzen's.
            if message.get("method").and_then(Value::as_str).is_none() {
                if let Some(id) = message.get("id").and_then(Value::as_i64) {
                    if let Some(waiter) = self.pending.lock().unwrap().remove(&id) {
                        let result = if message.get("error").is_some() { Err(failure("agent", "The agent rejected the request.")) }
                            else if let Some(result) = message.get("result").filter(|r| r.is_object()) { Ok(result.clone()) }
                            else { Err(failure("protocol", "The agent response was incomplete.")) };
                        let _ = waiter.send(result);
                        continue;
                    }
                }
            }
            let _ = self.events.send(Event::Message(message));
        }
    }

    fn finish(&self, error: CommandError) {
        let pending: Vec<_> = self.pending.lock().unwrap().drain().collect();
        for (_, waiter) in pending { let _ = waiter.send(Err(error.clone())); }
    }

    pub fn is_closed(&self) -> bool { self.closed.load(Ordering::SeqCst) }

    pub async fn send(&self, message: &Value) -> Result<(), CommandError> {
        if self.is_closed() { return Err(failure("crashed", "The agent session is closed.")); }
        let mut data = serde_json::to_vec(message).map_err(|_| failure("invalid_request", "The agent input could not be written."))?;
        if data.len() > 4 * 1024 * 1024 { return Err(failure("invalid_request", "The agent input exceeded the local limit.")); }
        data.push(b'\n');
        let mut stdin = self.stdin.lock().await;
        let pipe = stdin.as_mut().ok_or_else(|| failure("crashed", "The agent process is unavailable."))?;
        pipe.write_all(&data).await.map_err(|_| failure("crashed", "The agent input stream closed."))?;
        pipe.flush().await.map_err(|_| failure("crashed", "The agent input stream closed."))
    }

    /// A JSON-RPC request and its answer's `result`.
    pub async fn request(&self, method: &str, params: Value, timeout: Duration) -> Result<Value, CommandError> {
        if self.is_closed() { return Err(cancelled()); }
        let id = self.next_id.fetch_add(1, Ordering::SeqCst);
        let (sender, receiver) = oneshot::channel();
        self.pending.lock().unwrap().insert(id, sender);
        struct Forget<'a>(&'a Mutex<Pending>, i64);
        impl Drop for Forget<'_> { fn drop(&mut self) { self.0.lock().unwrap().remove(&self.1); } }
        let _forget = Forget(&self.pending, id);
        self.send(&json!({"id": id, "method": method, "params": params})).await?;
        match tokio::time::timeout(timeout, receiver).await {
            Ok(Ok(result)) => result,
            Ok(Err(_)) => Err(cancelled()),
            Err(_) => Err(failure("timedOut", "The agent request timed out.")),
        }
    }

    /// Stops the agent and everything it started; requests waiting for an answer fail at once.
    pub fn close(&self) {
        self.closed.store(true, Ordering::SeqCst);
        self.finish(cancelled());
        self.tree.kill();
        if let Ok(mut stdin) = self.stdin.try_lock() { stdin.take(); }
    }

    pub async fn wait_until_stopped(&self) {
        let mut stopped = self.stopped.clone();
        let _ = stopped.wait_for(|done| *done).await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lines_split_anywhere_and_stay_bounded() {
        let mut decoder = LineDecoder::new(4 * 1024 * 1024);
        let mut rows = Vec::new();
        for byte in "{\"text\":\"Grüße🙂\"}\r\n\n{\"id\":2}\n{\"last\":true}".as_bytes() { rows.extend(decoder.append(&[*byte]).unwrap()); }
        rows.extend(decoder.finish().unwrap());
        assert_eq!(rows, [json!({"text": "Grüße🙂"}), json!({"id": 2}), json!({"last": true})]);
        assert_eq!(LineDecoder::new(8).append(&[b'A'; 9]).unwrap_err().code, "output_limit");
        assert_eq!(LineDecoder::new(64).append(b"not json\n").unwrap_err().code, "protocol");
        assert_eq!(LineDecoder::new(64).append(b"[1]\n").unwrap_err().code, "protocol", "one object per line");
        let mut partial = LineDecoder::new(64);
        partial.append(b"{\"partial\":").unwrap();
        assert!(partial.finish().is_err());
    }

    #[cfg(unix)]
    fn shell(script: &str) -> Launch {
        Launch { program: "/bin/sh".into(), arguments: vec!["-c".into(), script.into()], directory: Some(std::env::temp_dir()),
                 environment: vec![("PATH".into(), "/usr/bin:/bin".into())] }
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn a_split_final_frame_arrives_before_the_exit() {
        let (platform, _engine, dir) = crate::engine::tests::engine();
        let (channel, mut events) = Channel::start(platform.as_ref(), &shell(r#"printf '{"type":"result",'; sleep 0.05; printf '"result":"fixture final"}\n'"#)).unwrap();
        assert!(matches!(events.recv().await, Some(Event::Message(m)) if m["result"] == "fixture final"));
        assert!(matches!(events.recv().await, Some(Event::Exit(0))));
        channel.wait_until_stopped().await;
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn a_descendant_holding_the_pipe_doesnt_hold_the_exit() {
        let (platform, _engine, dir) = crate::engine::tests::engine();
        let started = std::time::Instant::now();
        let (_channel, mut events) = Channel::start(platform.as_ref(), &shell(r#"(sleep 3) & printf '{"result":"parent final"}\n'; exit 0"#)).unwrap();
        assert!(matches!(events.recv().await, Some(Event::Message(m)) if m["result"] == "parent final"));
        assert!(matches!(events.recv().await, Some(Event::Exit(0))));
        assert!(started.elapsed() < Duration::from_secs(2));
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn requests_match_their_answers_and_the_rest_are_events() {
        let (platform, _engine, dir) = crate::engine::tests::engine();
        // Answers the first request, then asks one of its own with a colliding id, then answers the second wrongly.
        let script = r#"read a; printf '{"id":1,"result":{"ok":true}}\n'; printf '{"id":2,"method":"execCommandApproval","params":{}}\n'; read b; printf '{"id":2,"error":{"code":1}}\n'; read c; sleep 5"#;
        let (channel, mut events) = Channel::start(platform.as_ref(), &shell(script)).unwrap();
        assert_eq!(channel.request("initialize", json!({}), Duration::from_secs(5)).await.unwrap(), json!({"ok": true}));
        assert!(matches!(events.recv().await, Some(Event::Message(m)) if m["method"] == "execCommandApproval"));
        assert_eq!(channel.request("thread/start", json!({}), Duration::from_secs(5)).await.unwrap_err().code, "agent");
        assert_eq!(channel.request("never", json!({}), Duration::from_millis(100)).await.unwrap_err().code, "timedOut");
        channel.close();
        channel.wait_until_stopped().await;
        assert!(channel.send(&json!({})).await.is_err());
        std::fs::remove_dir_all(dir).unwrap();
    }
}
