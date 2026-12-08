//! Calls to Anthropic, OpenAI and OpenRouter, straight from this PC: `AnthropicClient` (Sources/Sayzen/Providers.swift)
//! and `ChatCompletionClient` (Sources/Sayzen/ChatCompletionClient.swift) in one client.
//!
//! A request goes in (messages plus tools), a stream of [`ChatEvent`]s comes out, and dropping or cancelling the
//! [`ChatStream`] stops the request. Keys go only into their provider's header: never a URL, a log, an event or an
//! error, and a redirect is never followed, so a key can't be sent on to another host.

use super::anthropic;
use super::chat_completions;
use super::messages;
use super::reasoning::{self, Levels};
use super::sse::{Decoder, Event};
use crate::engine::error::CommandError;
use reqwest::header::{HeaderMap, HeaderValue, ACCEPT, AUTHORIZATION, CONTENT_TYPE};
use serde_json::{json, Value};
use std::collections::{HashSet, VecDeque};
use std::fmt;
use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::mpsc;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Provider { Anthropic, OpenAI, OpenRouter }

impl Provider {
    pub const ALL: [Provider; 3] = [Provider::Anthropic, Provider::OpenAI, Provider::OpenRouter];
    pub fn id(self) -> &'static str {
        match self { Provider::Anthropic => "anthropic", Provider::OpenAI => "openai", Provider::OpenRouter => "openrouter" }
    }
    pub fn parse(value: &str) -> Option<Self> { Self::ALL.into_iter().find(|p| p.id() == value) }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ChatError {
    MissingApiKey,
    MissingModel,
    InvalidResponse,
    HttpStatus(u16),
    StreamError,
    InterruptedStream,
    EmptyResponse,
    InvalidToolInput,
    ToolLimitReached,
    ResponseTooLarge,
    IncompleteResponse,
    /// The provider couldn't be reached. The transport's own text is not kept: it can name hosts and addresses.
    Network,
    Cancelled,
}

impl ChatError {
    /// The Mac's wording: `ProviderError` for Anthropic, `ChatCompletionError` for the others.
    pub fn message(&self, provider: Provider) -> String {
        let anthropic = provider == Provider::Anthropic;
        let text = match self {
            ChatError::MissingApiKey => "Add the selected provider's API key in Settings.",
            ChatError::MissingModel => "Choose a model in Settings.",
            ChatError::InvalidResponse => "The provider returned an unexpected response.",
            ChatError::HttpStatus(401) if anthropic => "Anthropic rejected this API key. Check it in Settings.",
            ChatError::HttpStatus(401) => "The provider rejected this API key. Check it in Settings.",
            ChatError::HttpStatus(402) if !anthropic => "The provider's credit balance is insufficient.",
            ChatError::HttpStatus(403) if anthropic => "This API key does not have permission to use the selected model.",
            ChatError::HttpStatus(403) => "This key does not have permission to use the selected model.",
            ChatError::HttpStatus(404) if anthropic => "The selected Anthropic model is unavailable. Refresh models in Settings.",
            ChatError::HttpStatus(404) => "The selected model is unavailable. Refresh models in Settings.",
            ChatError::HttpStatus(429) if anthropic => "Anthropic's usage or rate limit was reached. Try again shortly.",
            ChatError::HttpStatus(429) => "The provider's usage or rate limit was reached. Try again shortly.",
            ChatError::HttpStatus(code) if anthropic => return format!("Anthropic could not complete the request (HTTP {code})."),
            ChatError::HttpStatus(code) => return format!("The provider could not complete the request (HTTP {code})."),
            ChatError::StreamError if anthropic => "Anthropic interrupted the answer. Please try again.",
            ChatError::StreamError => "The provider interrupted the answer. Please try again.",
            ChatError::InterruptedStream => "The connection ended before the answer completed. Please try again.",
            ChatError::EmptyResponse if anthropic => "Anthropic returned no answer. Please try again.",
            ChatError::EmptyResponse => "The provider returned no answer. Please try again.",
            ChatError::InvalidToolInput if anthropic => "Anthropic returned an incomplete or invalid tool request. Please try again.",
            ChatError::InvalidToolInput => "The provider returned an incomplete or invalid tool request. Please try again.",
            ChatError::ToolLimitReached => "This request reached the tool limit. Ask a follow-up to continue.",
            ChatError::ResponseTooLarge => "The provider response exceeded the size limit. Try a smaller request.",
            ChatError::IncompleteResponse => "The provider stopped before completing the answer. Try a shorter request or another model.",
            ChatError::Network => "Sayzen couldn't reach the provider. Check the connection and try again.",
            ChatError::Cancelled => "The request was cancelled.",
        };
        text.to_owned()
    }

    /// As a page receives it: the Mac sends errors that aren't its own `LocalCommandError` as system failures.
    pub fn command_error(&self, provider: Provider) -> CommandError {
        CommandError { message: self.message(provider), kind: "system", code: "sayzen_command_failed", retryable: false }
    }
}

/// What one request used. For Anthropic, from message_start and message_delta, cache writes and reads counted apart
/// (input is only what was neither); for OpenRouter, its usage frame, with what the request cost.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Usage {
    pub input_tokens: u64,
    pub cache_creation_input_tokens: u64,
    pub cache_read_input_tokens: u64,
    pub output_tokens: u64,
    pub cost_usd: Option<f64>,
}

/// A tool the model asked for: its arguments as streamed, and parsed.
#[derive(Debug, Clone, PartialEq)]
pub struct ToolCall {
    pub id: String,
    pub name: String,
    pub arguments: String,
    pub input: Value,
}

/// A saved API key. It prints as `[key]`, so a request can be logged or debugged without it.
#[derive(Clone, PartialEq, Eq)]
pub struct ApiKey(String);

impl ApiKey {
    pub fn new(key: impl Into<String>) -> Self { Self(key.into()) }
    /// Trimmed, and refused when empty or when it would break a header.
    fn header(&self, prefix: &str) -> Result<HeaderValue, ChatError> {
        let key = self.0.trim();
        if key.is_empty() || key.contains(['\n', '\r']) { return Err(ChatError::MissingApiKey); }
        let mut value = HeaderValue::from_str(&format!("{prefix}{key}")).map_err(|_| ChatError::MissingApiKey)?;
        value.set_sensitive(true);
        Ok(value)
    }
}

impl fmt::Debug for ApiKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result { f.write_str("[key]") }
}

/// One request to a model.
#[derive(Debug, Clone)]
pub struct ChatRequest {
    pub provider: Provider,
    pub api_key: ApiKey,
    /// The model ID sent to the provider, `latest:` choices already resolved.
    pub model: String,
    /// What stays the same from one request to the next; it is cached.
    pub system: String,
    /// What changes per request (the time, the snippets said). It follows `system` word for word, after the marker.
    pub system_context: String,
    /// The conversation, in the neutral shape `messages` checks.
    pub messages: Vec<Value>,
    /// Anthropic-shaped definitions (`name`, `description`, `input_schema`). Offered only with an executor.
    pub tools: Vec<Value>,
    pub levels: Levels,
    /// A Commands answer may call tools 12 times; a conversation turn, which can start and check tasks, more.
    pub max_tool_calls: usize,
    /// A single prompt to Anthropic (`AnthropicClient.stream`): its message isn't cache-marked.
    plain_prompt: bool,
}

impl ChatRequest {
    /// A conversation that may use tools (`run` on the Mac).
    pub fn conversation(provider: Provider, api_key: ApiKey, model: &str, system: &str, messages: Vec<Value>, tools: Vec<Value>, levels: Levels) -> Self {
        Self { provider, api_key, model: model.into(), system: system.into(), system_context: String::new(), messages, tools, levels, max_tool_calls: 12, plain_prompt: false }
    }

    /// One prompt and its answer (`stream` on the Mac): dictation cleanup, a typed question.
    pub fn prompt(provider: Provider, api_key: ApiKey, model: &str, system: &str, system_context: &str, prompt: &str, levels: Levels) -> Self {
        let mut request = Self::conversation(provider, api_key, model, system, vec![json!({"role": "user", "content": prompt})], vec![], levels);
        request.system_context = system_context.into();
        request.plain_prompt = true;
        request
    }
}

/// A tool call's card, as the Mac hands `onTool`: `running`, then `completed` or `error` with the result.
#[derive(Debug, Clone, PartialEq)]
pub struct ToolCard {
    pub id: String,
    pub name: String,
    pub input: Value,
    pub status: &'static str,
    pub result: String,
}

#[derive(Debug, Clone, PartialEq)]
pub enum ChatEvent {
    /// Answer text as it arrives. Rounds after a tool call start with a blank line.
    Text(String),
    Tool(ToolCard),
    /// After each provider round.
    Usage(Usage),
    /// The whole answer; nothing follows.
    Done(String),
    /// The request failed; nothing follows.
    Failed(ChatError),
}

pub type ToolFuture = Pin<Box<dyn Future<Output = String> + Send>>;
/// Runs a tool the model asked for (its call id, name and input) and returns its result. It owns approval: the
/// client never acts on a tool's input itself.
pub type ToolExecutor = Arc<dyn Fn(String, String, Value) -> ToolFuture + Send + Sync>;

/// The events of one request. Dropping it, or [`ChatStream::cancel`], stops the request where it is.
pub struct ChatStream {
    events: mpsc::Receiver<ChatEvent>,
    task: tokio::task::AbortHandle,
}

impl ChatStream {
    pub async fn next(&mut self) -> Option<ChatEvent> { self.events.recv().await }

    #[cfg(test)]
    pub fn cancel(&self) { self.task.abort(); }

    /// Waits for the answer, passing over the events before it.
    pub async fn finish(mut self) -> Result<String, ChatError> {
        while let Some(event) = self.next().await {
            match event {
                ChatEvent::Done(answer) => return Ok(answer),
                ChatEvent::Failed(error) => return Err(error),
                _ => {}
            }
        }
        Err(ChatError::Cancelled)
    }
}

impl Drop for ChatStream {
    fn drop(&mut self) { self.task.abort(); }
}

#[derive(Debug, Clone)]
struct Endpoints { anthropic: String, openai: String, openrouter: String }

impl Default for Endpoints {
    fn default() -> Self {
        Self { anthropic: "https://api.anthropic.com/v1/".into(), openai: "https://api.openai.com/v1/".into(), openrouter: "https://openrouter.ai/api/v1/".into() }
    }
}

const RESPONSE_LIMIT: usize = 16_000_000;

#[derive(Clone)]
pub struct ChatClient {
    http: reqwest::Client,
    endpoints: Arc<Endpoints>,
}

impl ChatClient {
    pub fn new() -> Self { Self::with_endpoints(Endpoints::default()) }

    fn with_endpoints(endpoints: Endpoints) -> Self {
        let http = reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .connect_timeout(Duration::from_secs(30))
            // As URLSession's timeoutInterval: the longest wait for the next bytes, not for the whole answer.
            .read_timeout(Duration::from_secs(120))
            .user_agent(concat!("Sayzen/", env!("CARGO_PKG_VERSION"), " (Windows)"))
            .build()
            .expect("the HTTP client's settings are fixed");
        Self { http, endpoints: Arc::new(endpoints) }
    }

    /// Starts a request. `executor` runs the tools the model asks for; without one, no tools are offered.
    pub fn stream(&self, request: ChatRequest, executor: Option<ToolExecutor>) -> ChatStream {
        let (sender, events) = mpsc::channel(256);
        let client = self.clone();
        let task = tokio::spawn(async move {
            let last = match client.run(request, executor, &sender).await { Ok(answer) => ChatEvent::Done(answer), Err(error) => ChatEvent::Failed(error) };
            let _ = sender.send(last).await;
        });
        ChatStream { events, task: task.abort_handle() }
    }

    async fn run(&self, mut request: ChatRequest, executor: Option<ToolExecutor>, events: &mpsc::Sender<ChatEvent>) -> Result<String, ChatError> {
        if request.model.trim().is_empty() { return Err(ChatError::MissingModel); }
        // Same rule on every provider: tools are offered only when something can run them.
        if executor.is_none() { request.tools.clear(); }
        match request.provider {
            Provider::Anthropic if request.plain_prompt => self.anthropic_prompt(&request, events).await,
            Provider::Anthropic => self.anthropic_conversation(&request, executor, events).await,
            _ => self.chat_completions(&request, executor, events).await,
        }
    }

    fn anthropic_post(&self, request: &ChatRequest, body: &Value) -> Result<reqwest::RequestBuilder, ChatError> {
        let mut headers = HeaderMap::new();
        headers.insert("x-api-key", request.api_key.header("")?);
        headers.insert("anthropic-version", HeaderValue::from_static("2023-06-01"));
        headers.insert(CONTENT_TYPE, HeaderValue::from_static("application/json"));
        headers.insert(ACCEPT, HeaderValue::from_static("text/event-stream"));
        let body = serde_json::to_vec(body).map_err(|_| ChatError::InvalidResponse)?;
        Ok(self.http.post(format!("{}messages", self.endpoints.anthropic)).headers(headers).body(body))
    }

    async fn anthropic_prompt(&self, request: &ChatRequest, events: &mpsc::Sender<ChatEvent>) -> Result<String, ChatError> {
        let body = anthropic::body(&request.model, &request.system, &request.system_context, &request.messages, &[], false, &request.levels);
        let mut reader = open_events(self.anthropic_post(request, &body)?).await?;
        let mut state = anthropic::TextState::default();
        while let Some(event) = reader.next().await? {
            if let Some(fragment) = state.consume(&event)? { send(events, ChatEvent::Text(fragment)).await?; }
            if state.completed { break; }
        }
        send(events, ChatEvent::Usage(state.usage.clone())).await?;
        state.result()
    }

    async fn anthropic_conversation(&self, request: &ChatRequest, executor: Option<ToolExecutor>, events: &mpsc::Sender<ChatEvent>) -> Result<String, ChatError> {
        let allowed: HashSet<&str> = request.tools.iter().filter_map(|t| t.get("name").and_then(Value::as_str)).collect();
        let mut conversation = messages::anthropic(&request.messages)?;
        let (mut answer, mut executed, mut seen) = (String::new(), 0usize, HashSet::new());
        let limit = request.max_tool_calls.max(1);
        for iteration in 0..limit {
            let body = anthropic::body(&request.model, &request.system, &request.system_context, &conversation, &request.tools, true, &request.levels);
            let mut reader = open_events(self.anthropic_post(request, &body)?).await?;
            let mut state = anthropic::ToolState::default();
            let mut separator = !answer.is_empty();
            while let Some(event) = reader.next().await? {
                if let Some(fragment) = state.consume(&event)?.filter(|f| !f.is_empty()) {
                    if std::mem::take(&mut separator) { answer.push_str("\n\n"); send(events, ChatEvent::Text("\n\n".into())).await?; }
                    answer.push_str(&fragment);
                    send(events, ChatEvent::Text(fragment)).await?;
                }
                if state.completed { break; }
            }
            send(events, ChatEvent::Usage(state.usage.clone())).await?;
            let round = state.result()?;

            if round.tools.is_empty() {
                if answer.trim().is_empty() { return Err(ChatError::EmptyResponse); }
                return Ok(answer);
            }
            if iteration >= limit - 1 || executed + round.tools.len() > limit { return Err(ChatError::ToolLimitReached); }
            // The whole round is checked before any tool can start.
            for tool in &round.tools { if !seen.insert(tool.id.clone()) { return Err(ChatError::InvalidToolInput); } }
            conversation.push(json!({"role": "assistant", "content": round.content}));
            let mut results = Vec::new();
            for tool in round.tools {
                let mut card = ToolCard { id: tool.id.clone(), name: tool.name.clone(), input: tool.input.clone(), status: "running", result: String::new() };
                let (result, failed) = match executor.as_ref().filter(|_| allowed.contains(tool.name.as_str())) {
                    Some(execute) => {
                        send(events, ChatEvent::Tool(card.clone())).await?;
                        let result = execute(tool.id.clone(), tool.name.clone(), tool.input.clone()).await;
                        let failed = messages::is_tool_error(&result);
                        (result, failed)
                    }
                    None => ("Error: This tool is not enabled for this request.".to_owned(), true),
                };
                executed += 1;
                card.status = if failed { "error" } else { "completed" };
                card.result = result.clone();
                send(events, ChatEvent::Tool(card)).await?;
                results.push(json!({"type": "tool_result", "tool_use_id": tool.id, "content": result, "is_error": failed}));
            }
            conversation.push(json!({"role": "user", "content": results}));
        }
        Err(ChatError::ToolLimitReached)
    }

    fn chat_post(&self, request: &ChatRequest, body: Vec<u8>) -> Result<reqwest::RequestBuilder, ChatError> {
        let mut headers = HeaderMap::new();
        headers.insert(AUTHORIZATION, request.api_key.header("Bearer ")?);
        headers.insert(CONTENT_TYPE, HeaderValue::from_static("application/json"));
        headers.insert(ACCEPT, HeaderValue::from_static("text/event-stream"));
        Ok(self.http.post(format!("{}chat/completions", self.base(request.provider))).headers(headers).body(body))
    }

    fn base(&self, provider: Provider) -> &str {
        match provider { Provider::OpenAI => &self.endpoints.openai, Provider::OpenRouter => &self.endpoints.openrouter, Provider::Anthropic => &self.endpoints.anthropic }
    }

    async fn chat_completions(&self, request: &ChatRequest, executor: Option<ToolExecutor>, events: &mpsc::Sender<ChatEvent>) -> Result<String, ChatError> {
        let provider = request.provider;
        let mut conversation = chat_completions::convert_messages(&request.messages)?;
        if let Some(system) = chat_completions::system_message(provider, &request.model, &request.system, &request.system_context) { conversation.insert(0, system); }
        let definitions = chat_completions::convert_tools(&request.tools)?;
        let allowed: HashSet<&str> = request.tools.iter().filter_map(|t| t.get("name").and_then(Value::as_str)).collect();
        let (mut answer, mut executed, mut seen) = (String::new(), 0usize, HashSet::new());
        let limit = request.max_tool_calls.max(1);
        for iteration in 0..limit {
            let mut state = chat_completions::State::new(provider == Provider::OpenRouter);
            let mut separator = !answer.is_empty();
            let mut effort = if provider == Provider::OpenAI { request.levels.openai_effort(&request.model) } else { None };
            let mut retry_effort = None;
            loop {
                let body = chat_completions::body(provider, &request.model, &conversation, &definitions, effort.as_deref());
                let body = serde_json::to_vec(&body).map_err(|_| ChatError::InvalidResponse)?;
                if body.len() > 32_000_000 { return Err(ChatError::ResponseTooLarge); }
                let mut reader = match open_events(self.chat_post(request, body)?).await {
                    // A model that doesn't take a reasoning effort is asked again without one, and from now on.
                    Err(ChatError::HttpStatus(400)) if effort.is_some() => {
                        retry_effort = effort.take();
                        continue;
                    }
                    other => other?,
                };
                while let Some(event) = reader.next().await? {
                    if let Some(fragment) = state.consume(&event)? {
                        if std::mem::take(&mut separator) { answer.push_str("\n\n"); send(events, ChatEvent::Text("\n\n".into())).await?; }
                        answer.push_str(&fragment);
                        send(events, ChatEvent::Text(fragment)).await?;
                        if answer.len() > 1_000_000 { return Err(ChatError::ResponseTooLarge); }
                    }
                    if state.completed { break; }
                }
                break;
            }
            if let Some(usage) = state.usage.clone() { send(events, ChatEvent::Usage(usage)).await?; }
            let round = state.result()?;
            if round.tools.is_empty() {
                if answer.trim().is_empty() { return Err(ChatError::EmptyResponse); }
                if let Some(level) = retry_effort { reasoning::refuse(&request.model, &level); }
                return Ok(answer);
            }
            if iteration >= limit - 1 || executed + round.tools.len() > limit { return Err(ChatError::ToolLimitReached); }
            for tool in &round.tools { if !seen.insert(tool.id.clone()) { return Err(ChatError::InvalidToolInput); } }
            if let Some(level) = retry_effort { reasoning::refuse(&request.model, &level); }
            conversation.push(round.assistant);
            for tool in round.tools {
                let mut card = ToolCard { id: tool.id.clone(), name: tool.name.clone(), input: tool.input.clone(), status: "running", result: String::new() };
                send(events, ChatEvent::Tool(card.clone())).await?;
                let result = match executor.as_ref().filter(|_| allowed.contains(tool.name.as_str())) {
                    Some(execute) => execute(tool.id.clone(), tool.name.clone(), tool.input.clone()).await,
                    None => "Error: This tool was not enabled for the request.".to_owned(),
                };
                if result.len() > 512_000 { return Err(ChatError::ResponseTooLarge); }
                card.status = if messages::is_tool_error(&result) { "error" } else { "completed" };
                card.result = result.clone();
                send(events, ChatEvent::Tool(card)).await?;
                conversation.push(json!({"role": "tool", "tool_call_id": tool.id, "content": result}));
                executed += 1;
            }
        }
        Err(ChatError::ToolLimitReached)
    }

    // Model lists.

    /// Every model an Anthropic key can use, following the list's pages: (id, display name, created_at).
    pub async fn anthropic_models(&self, key: &ApiKey) -> Result<Vec<(String, String, Option<String>)>, ChatError> {
        let mut all: Vec<(String, String, Option<String>)> = Vec::new();
        let mut cursor: Option<String> = None;
        let mut seen_cursors = HashSet::new();
        loop {
            let mut query = vec![("limit", "1000".to_owned())];
            if let Some(cursor) = &cursor { query.push(("after_id", cursor.clone())); }
            let request = self.http.get(format!("{}models", self.endpoints.anthropic)).query(&query)
                .header("x-api-key", key.header("")?).header("anthropic-version", "2023-06-01").header(CONTENT_TYPE, "application/json");
            let page: Value = serde_json::from_slice(&download(request).await?).map_err(|_| ChatError::InvalidResponse)?;
            for model in page["data"].as_array().ok_or(ChatError::InvalidResponse)? {
                let id = model["id"].as_str().ok_or(ChatError::InvalidResponse)?.to_owned();
                let name = model["display_name"].as_str().unwrap_or(&id).to_owned();
                all.push((id, name, model["created_at"].as_str().map(str::to_owned)));
            }
            if page["has_more"].as_bool().ok_or(ChatError::InvalidResponse)? {
                let last = page["last_id"].as_str().filter(|l| !l.is_empty() && seen_cursors.insert(l.to_string())).ok_or(ChatError::InvalidResponse)?;
                cursor = Some(last.to_owned());
            } else { break; }
        }
        let mut seen = HashSet::new();
        all.retain(|(id, _, _)| seen.insert(id.clone()));
        Ok(all)
    }

    /// OpenAI's models: (id, created).
    pub async fn openai_models(&self, key: &ApiKey) -> Result<Vec<(String, i64)>, ChatError> {
        let request = self.http.get(format!("{}models", self.endpoints.openai)).header(AUTHORIZATION, key.header("Bearer ")?).header(CONTENT_TYPE, "application/json");
        let list: Value = serde_json::from_slice(&download(request).await?).map_err(|_| ChatError::InvalidResponse)?;
        let data = list["data"].as_array().ok_or(ChatError::InvalidResponse)?;
        data.iter().map(|m| Ok((m["id"].as_str().ok_or(ChatError::InvalidResponse)?.to_owned(), m["created"].as_i64().unwrap_or(0))))
            .collect::<Result<Vec<_>, _>>().map(|models| models.into_iter().filter(|(id, _)| !id.is_empty()).collect())
    }

    /// OpenRouter's public model list. It needs no key, so none is sent, and no cookies either.
    pub async fn openrouter_public_models(&self) -> Result<Vec<u8>, ChatError> {
        download(self.http.get(format!("{}models", self.endpoints.openrouter)).header(ACCEPT, "application/json")).await
    }

    /// Token use per model per day from OpenRouter's public rankings dataset (CC BY 4.0): (permaslug, tokens).
    pub async fn openrouter_rankings(&self, key: &ApiKey, days: i64, now_unix: i64) -> Result<Vec<(String, f64)>, ChatError> {
        let end = now_unix - 86_400;
        let start = end - (days - 1) * 86_400;
        let url = format!("{}datasets/rankings-daily?start_date={}&end_date={}", self.endpoints.openrouter, utc_date(start), utc_date(end));
        let request = self.http.get(url).header(AUTHORIZATION, key.header("Bearer ")?).header(CONTENT_TYPE, "application/json");
        let value: Value = serde_json::from_slice(&download(request).await?).map_err(|_| ChatError::InvalidResponse)?;
        value["data"].as_array().ok_or(ChatError::InvalidResponse)?.iter().map(|row| {
            let slug = row["model_permaslug"].as_str().ok_or(ChatError::InvalidResponse)?.to_owned();
            let tokens = row["total_tokens"].as_str().ok_or(ChatError::InvalidResponse)?.parse().unwrap_or(0.0);
            Ok((slug, tokens))
        }).collect()
    }
}

impl Default for ChatClient {
    fn default() -> Self { Self::new() }
}

/// `yyyy-MM-dd` in UTC for seconds since 1970 (Howard Hinnant's civil-from-days).
fn utc_date(unix: i64) -> String {
    let days = unix.div_euclid(86_400);
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = yoe + era * 400 + i64::from(month <= 2);
    format!("{year:04}-{month:02}-{day:02}")
}

async fn send(events: &mpsc::Sender<ChatEvent>, event: ChatEvent) -> Result<(), ChatError> {
    events.send(event).await.map_err(|_| ChatError::Cancelled)
}

fn transport(error: reqwest::Error) -> ChatError {
    if error.is_body() || error.is_decode() { ChatError::InterruptedStream } else { ChatError::Network }
}

fn check(response: &reqwest::Response) -> Result<(), ChatError> {
    let status = response.status().as_u16();
    if (200..300).contains(&status) { Ok(()) } else { Err(ChatError::HttpStatus(status)) }
}

async fn download(request: reqwest::RequestBuilder) -> Result<Vec<u8>, ChatError> {
    let mut response = request.send().await.map_err(transport)?;
    check(&response)?;
    let mut data = Vec::new();
    while let Some(chunk) = response.chunk().await.map_err(transport)? {
        data.extend_from_slice(&chunk);
        if data.len() > RESPONSE_LIMIT { return Err(ChatError::ResponseTooLarge); }
    }
    Ok(data)
}

/// The events of a streamed response, read as they arrive.
struct EventReader {
    response: reqwest::Response,
    decoder: Decoder,
    ready: VecDeque<Event>,
    ended: bool,
}

async fn open_events(request: reqwest::RequestBuilder) -> Result<EventReader, ChatError> {
    let response = request.send().await.map_err(transport)?;
    check(&response)?;
    let mime = response.headers().get(CONTENT_TYPE).and_then(|v| v.to_str().ok()).unwrap_or("");
    if !mime.split(';').next().unwrap_or("").trim().eq_ignore_ascii_case("text/event-stream") { return Err(ChatError::InvalidResponse); }
    Ok(EventReader { response, decoder: Decoder::default(), ready: VecDeque::new(), ended: false })
}

impl EventReader {
    async fn next(&mut self) -> Result<Option<Event>, ChatError> {
        loop {
            if let Some(event) = self.ready.pop_front() { return Ok(Some(event)); }
            if self.ended { return Ok(None); }
            match self.response.chunk().await.map_err(transport)? {
                Some(chunk) => self.ready.extend(self.decoder.feed(&chunk)?),
                None => { self.ended = true; self.ready.extend(self.decoder.finish()?); }
            }
        }
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use std::sync::Mutex;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;

    /// A request as the fake provider got it: its request line, headers (names lowercased) and JSON body.
    pub type Received = (String, Vec<(String, String)>, Value);

    /// A provider on 127.0.0.1 that answers each request with the next canned response and keeps what it was sent.
    pub struct FakeServer {
        pub requests: Arc<Mutex<Vec<Received>>>,
        pub base: String,
    }

    pub async fn serve(responses: Vec<(u16, &'static str, String)>) -> FakeServer {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = format!("http://{}/", listener.local_addr().unwrap());
        let requests = Arc::new(Mutex::new(Vec::new()));
        let kept = requests.clone();
        tokio::spawn(async move {
            for (status, content_type, body) in responses {
                let Ok((mut socket, _)) = listener.accept().await else { return };
                let mut raw = Vec::new();
                let mut buffer = [0u8; 8192];
                let (head, length) = loop {
                    let read = socket.read(&mut buffer).await.unwrap();
                    raw.extend_from_slice(&buffer[..read]);
                    if let Some(end) = raw.windows(4).position(|w| w == b"\r\n\r\n") {
                        let head = String::from_utf8_lossy(&raw[..end]).to_string();
                        let length = head.lines().find_map(|l| l.to_ascii_lowercase().strip_prefix("content-length:").map(|v| v.trim().parse::<usize>().unwrap())).unwrap_or(0);
                        raw.drain(..end + 4);
                        break (head, length);
                    }
                };
                while raw.len() < length { let read = socket.read(&mut buffer).await.unwrap(); raw.extend_from_slice(&buffer[..read]); }
                let mut lines = head.lines();
                let path = lines.next().unwrap_or("").to_owned();
                let headers = lines.filter_map(|l| l.split_once(':').map(|(k, v)| (k.trim().to_ascii_lowercase(), v.trim().to_owned()))).collect();
                kept.lock().unwrap().push((path, headers, serde_json::from_slice(&raw).unwrap_or(Value::Null)));
                let reply = format!("HTTP/1.1 {status} X\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
                let _ = socket.write_all(reply.as_bytes()).await;
                let _ = socket.shutdown().await;
            }
        });
        FakeServer { requests, base }
    }

    pub fn client_for(base: &str) -> ChatClient {
        ChatClient::with_endpoints(Endpoints { anthropic: base.into(), openai: base.into(), openrouter: base.into() })
    }

    pub fn anthropic_text(text: &str) -> String {
        format!("event: message_start\ndata: {{\"type\":\"message_start\",\"message\":{{\"usage\":{{\"input_tokens\":5,\"output_tokens\":1}}}}}}\n\n\
event: content_block_start\ndata: {{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"text\",\"text\":\"\"}}}}\n\n\
event: content_block_delta\ndata: {{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"text_delta\",\"text\":{}}}}}\n\n\
event: content_block_stop\ndata: {{\"type\":\"content_block_stop\",\"index\":0}}\n\n\
event: message_delta\ndata: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"end_turn\"}},\"usage\":{{\"output_tokens\":7}}}}\n\n\
event: message_stop\ndata: {{\"type\":\"message_stop\"}}\n\n", serde_json::to_string(text).unwrap())
    }

    fn header<'a>(headers: &'a [(String, String)], name: &str) -> Option<&'a str> {
        headers.iter().find(|(k, _)| k == name).map(|(_, v)| v.as_str())
    }

    #[tokio::test]
    async fn an_anthropic_prompt_streams_text_and_usage_with_the_key_only_in_its_header() {
        let server = serve(vec![(200, "text/event-stream; charset=utf-8", anthropic_text("Merhaba."))]).await;
        let request = ChatRequest::prompt(Provider::Anthropic, ApiKey::new(" sk-ant-secret \n"), "claude-haiku-5-5", "Be brief.", "", "Selam", Levels::default());
        assert!(!format!("{request:?}").contains("sk-ant-secret"));
        let mut stream = client_for(&server.base).stream(request, None);
        let mut seen = Vec::new();
        while let Some(event) = stream.next().await { seen.push(event); }
        assert_eq!(seen[0], ChatEvent::Text("Merhaba.".into()));
        assert!(matches!(&seen[1], ChatEvent::Usage(u) if u.input_tokens == 5 && u.output_tokens == 7));
        assert_eq!(seen[2], ChatEvent::Done("Merhaba.".into()));
        let requests = server.requests.lock().unwrap();
        let (path, headers, body) = &requests[0];
        assert!(path.starts_with("POST /messages "));
        assert_eq!(header(headers, "x-api-key"), Some("sk-ant-secret"));
        assert_eq!(header(headers, "anthropic-version"), Some("2023-06-01"));
        assert_eq!(header(headers, "accept"), Some("text/event-stream"));
        assert!(!path.contains("sk-ant") && !body.to_string().contains("sk-ant"));
        assert_eq!(body, &json!({"model": "claude-haiku-5-5", "max_tokens": 16000, "stream": true, "output_config": {"effort": "medium"},
            "system": [{"type": "text", "text": "Be brief.", "cache_control": {"type": "ephemeral"}}],
            "messages": [{"role": "user", "content": "Selam"}]}));
    }

    #[tokio::test]
    async fn a_tool_round_runs_the_executor_and_replays_the_round() {
        let tool_round = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":3}}}\n\n\
event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"clock\",\"input\":{}}}\n\n\
event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"zone\\\":\\\"UTC\\\"}\"}}\n\n\
event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n\
event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"}}\n\n\
event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n";
        let server = serve(vec![(200, "text/event-stream", tool_round.into()), (200, "text/event-stream", anthropic_text("It is noon."))]).await;
        let tools = vec![json!({"name": "clock", "description": "Time", "input_schema": {"type": "object"}})];
        let request = ChatRequest::conversation(Provider::Anthropic, ApiKey::new("k"), "claude-haiku-5-5", "S", vec![json!({"role": "user", "content": "time?"})], tools, Levels::default());
        let executor: ToolExecutor = Arc::new(|_id, name, input| Box::pin(async move { format!("{name} {}", input["zone"].as_str().unwrap_or("")) }));
        let mut stream = client_for(&server.base).stream(request, Some(executor));
        let mut cards = Vec::new();
        let mut done = None;
        while let Some(event) = stream.next().await {
            match event { ChatEvent::Tool(card) => cards.push(card), ChatEvent::Done(answer) => done = Some(answer), _ => {} }
        }
        assert_eq!(done.as_deref(), Some("It is noon."));
        assert_eq!(cards.iter().map(|c| c.status).collect::<Vec<_>>(), vec!["running", "completed"]);
        assert_eq!(cards[1].result, "clock UTC");
        let requests = server.requests.lock().unwrap();
        let second = &requests[1].2;
        assert_eq!(second["messages"][1], json!({"role": "assistant", "content": [{"type": "tool_use", "id": "t1", "name": "clock", "input": {"zone": "UTC"}}]}));
        assert_eq!(second["messages"][2]["content"][0], json!({"type": "tool_result", "tool_use_id": "t1", "content": "clock UTC", "is_error": false, "cache_control": {"type": "ephemeral"}}));
        assert_eq!(second["tools"][0]["cache_control"], json!({"type": "ephemeral"}));
    }

    #[tokio::test]
    async fn openai_retries_without_an_effort_the_model_refuses() {
        let answer = "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Hi\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n";
        let server = serve(vec![(400, "application/json", "{\"error\":{}}".into()), (200, "text/event-stream", answer.into())]).await;
        let request = ChatRequest::prompt(Provider::OpenAI, ApiKey::new("sk-openai"), "gpt-9-luna", "", "", "hello", Levels::default());
        let answer = client_for(&server.base).stream(request, None).finish().await.unwrap();
        assert_eq!(answer, "Hi");
        assert!(Levels::default().openai_effort("gpt-9-luna").is_none());
        let requests = server.requests.lock().unwrap();
        assert_eq!(requests[0].2["reasoning_effort"], "medium");
        assert!(requests[1].2.get("reasoning_effort").is_none());
        assert_eq!(header(&requests[1].1, "authorization"), Some("Bearer sk-openai"));
        assert_eq!(requests[1].2["messages"], json!([{"role": "user", "content": "hello"}]));
        assert_eq!(requests[1].2["store"], false);
    }

    #[tokio::test]
    async fn failed_effort_retry_does_not_poison_model() {
        let model="gpt-9-sol-audit-retry";
        let server=serve(vec![(400,"application/json","{}".into()),(400,"application/json","{}".into())]).await;
        let request=ChatRequest::prompt(Provider::OpenAI,ApiKey::new("test-key"),model,"","","hello",Levels::default());
        assert!(matches!(client_for(&server.base).stream(request,None).finish().await,Err(ChatError::HttpStatus(400))));
        assert_eq!(Levels::default().openai_effort(model).as_deref(),Some("medium"));
    }

    #[tokio::test]
    async fn empty_effort_retry_does_not_poison_model() {
        let model="gpt-9-sol-empty-retry";
        let empty="data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n";
        let server=serve(vec![(400,"application/json","{}".into()),(200,"text/event-stream",empty.into())]).await;
        let request=ChatRequest::prompt(Provider::OpenAI,ApiKey::new("test-key"),model,"","","hello",Levels::default());
        assert!(client_for(&server.base).stream(request,None).finish().await.is_err());
        assert_eq!(Levels::default().openai_effort(model).as_deref(),Some("medium"));
    }

    #[tokio::test]
    async fn redirects_errors_and_wrong_content_are_refused() {
        let server = serve(vec![
            (307, "text/plain", String::new()),
            (401, "application/json", "{}".into()),
            (200, "application/json", "{}".into()),
        ]).await;
        let client = client_for(&server.base);
        let ask = || ChatRequest::prompt(Provider::OpenRouter, ApiKey::new("k"), "openrouter/free", "", "", "x", Levels::default());
        assert_eq!(client.stream(ask(), None).finish().await, Err(ChatError::HttpStatus(307)));
        let error = client.stream(ask(), None).finish().await.unwrap_err();
        assert_eq!(error.message(Provider::OpenRouter), "The provider rejected this API key. Check it in Settings.");
        assert_eq!(error.message(Provider::Anthropic), "Anthropic rejected this API key. Check it in Settings.");
        assert_eq!(client.stream(ask(), None).finish().await, Err(ChatError::InvalidResponse));
        let blank = ChatRequest::prompt(Provider::OpenAI, ApiKey::new("  "), "gpt-6-luna", "", "", "x", Levels::default());
        assert_eq!(client.stream(blank, None).finish().await, Err(ChatError::MissingApiKey));
        let no_model = ChatRequest::prompt(Provider::OpenAI, ApiKey::new("k"), " ", "", "", "x", Levels::default());
        assert_eq!(client.stream(no_model, None).finish().await, Err(ChatError::MissingModel));
    }

    #[tokio::test]
    async fn cancelling_stops_the_request() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = format!("http://{}/", listener.local_addr().unwrap());
        // Answers with headers and one fragment, then never finishes.
        tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut buffer = [0u8; 8192];
            let _ = socket.read(&mut buffer).await;
            let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n";
            let event = "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Hel\"}}]}\n\n";
            let _ = socket.write_all(format!("{head}{:x}\r\n{event}\r\n", event.len()).as_bytes()).await;
            tokio::time::sleep(Duration::from_secs(30)).await;
        });
        let request = ChatRequest::prompt(Provider::OpenRouter, ApiKey::new("k"), "openrouter/free", "", "", "x", Levels::default());
        let mut stream = client_for(&base).stream(request, None);
        assert_eq!(stream.next().await, Some(ChatEvent::Text("Hel".into())));
        stream.cancel();
        let ended = tokio::time::timeout(Duration::from_secs(2), stream.next()).await.expect("the stream ends once cancelled");
        assert_eq!(ended, None);
    }

    #[test]
    fn dates_are_utc_days() {
        assert_eq!(utc_date(0), "1970-01-01");
        assert_eq!(utc_date(1_793_404_800), "2026-10-31");
        assert_eq!(utc_date(951_782_400), "2000-02-29");
    }
}
