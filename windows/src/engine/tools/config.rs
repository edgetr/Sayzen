//! `MCP\mcp.json` in Sayzen's storage folder: the person's servers, the built-in tools' approvals and switches,
//! "Run tools without asking", the web tools' options and the order Settings › Connections lists connections in.
//! Read and written with the Mac's field names (`MCPRuntime.parseServer` and `persist`).

use super::McpError;
use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::path::{Component, Path, PathBuf};

pub const RESERVED_IDS: [&str; 3] = ["sayzen", "system", "web"];

/// How Sayzen's web tools search, chosen in Settings › AI.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ToolOptions {
    /// Result pages read in full for each web search.
    pub search_pages: i64,
    /// Characters kept from each page a search reads.
    pub page_characters: i64,
    /// Web searches one answer may run; 0 leaves only the provider's tool limit.
    pub searches_per_answer: i64,
}

const PAGE_CHOICES: [i64; 5] = [1, 2, 3, 4, 5];
const CHARACTER_CHOICES: [i64; 3] = [5_000, 10_000, 20_000];
const SEARCH_CHOICES: [i64; 5] = [0, 1, 2, 3, 5];

impl Default for ToolOptions {
    fn default() -> Self { Self { search_pages: 3, page_characters: 10_000, searches_per_answer: 0 } }
}

impl ToolOptions {
    /// A hand-edited value outside the choices falls back to the default.
    pub fn from_raw(raw: Option<&Value>) -> Self {
        let mut options = Self::default();
        let field = |key: &str, choices: &[i64]| raw.and_then(|r| r.get(key)).and_then(Value::as_i64).filter(|v| choices.contains(v));
        if let Some(v) = field("search_pages", &PAGE_CHOICES) { options.search_pages = v; }
        if let Some(v) = field("page_characters", &CHARACTER_CHOICES) { options.page_characters = v; }
        if let Some(v) = field("searches_per_answer", &SEARCH_CHOICES) { options.searches_per_answer = v; }
        options
    }

    /// The change a page asks for, refused as a whole when any value is not one of the choices.
    pub fn updated(&self, raw: &Map<String, Value>) -> Result<Self, McpError> {
        let mut next = *self;
        let unknown = || McpError::InvalidConfiguration("Unknown tool option.".into());
        for (key, value) in raw {
            let number = value.as_i64().filter(|_| value.is_i64() || value.is_u64()).ok_or_else(unknown)?;
            match key.as_str() {
                "search_pages" if PAGE_CHOICES.contains(&number) => next.search_pages = number,
                "page_characters" if CHARACTER_CHOICES.contains(&number) => next.page_characters = number,
                "searches_per_answer" if SEARCH_CHOICES.contains(&number) => next.searches_per_answer = number,
                _ => return Err(unknown()),
            }
        }
        Ok(next)
    }

    pub fn raw(&self) -> Value {
        json!({"search_pages": self.search_pages, "page_characters": self.page_characters, "searches_per_answer": self.searches_per_answer})
    }
}

#[derive(Debug, Clone, PartialEq, Default)]
pub struct ServerConfig {
    pub id: String,
    pub name: String,
    pub command: String,
    pub args: Vec<String>,
    pub env: BTreeMap<String, String>,
    pub working_directory: Option<String>,
    pub url: Option<String>,
    pub headers: BTreeMap<String, String>,
    pub enabled: bool,
    pub tool_approval: BTreeMap<String, String>,
    pub tool_enabled: BTreeMap<String, bool>,
    pub folder: Option<String>,
    /// The Settings › Connections entry this server is (the catalog), or "custom" for one added by its address.
    pub connection: Option<String>,
    /// It signs in with OAuth: requests carry the connection's access token.
    pub oauth: bool,
}

impl ServerConfig {
    pub fn is_http(&self) -> bool { self.url.is_some() }

    /// Whether two configurations start or reach the same thing: an approved call runs only while this holds.
    pub fn execution_matches(&self, other: &Self) -> bool {
        self.id == other.id && self.command == other.command && self.args == other.args && self.env == other.env
            && self.working_directory == other.working_directory && self.url == other.url && self.headers == other.headers
            && self.connection == other.connection && self.oauth == other.oauth
    }
}

/// Everything mcp.json holds.
#[derive(Debug, Clone, PartialEq, Default)]
pub struct Configuration {
    pub servers: Vec<ServerConfig>,
    pub builtin_approval: BTreeMap<String, String>,
    pub builtin_enabled: BTreeMap<String, bool>,
    pub allow_all_tools: bool,
    pub options: ToolOptions,
    pub connection_order: Vec<String>,
}

fn string_map<T: Clone>(value: Option<&Value>, read: impl Fn(&Value) -> Option<T>) -> BTreeMap<String, T> {
    value.and_then(Value::as_object).map(|o| o.iter().filter_map(|(k, v)| read(v).map(|v| (k.clone(), v))).collect()).unwrap_or_default()
}

/// A path made absolute against `base`, `.` and `..` folded, as `standardizedFileURL` does.
fn absolute(base: &Path, value: &str) -> String {
    let mut path = PathBuf::new();
    for component in base.join(value).components() {
        match component {
            Component::ParentDir => { path.pop(); }
            Component::CurDir => {}
            other => path.push(other.as_os_str()),
        }
    }
    path.to_string_lossy().into_owned()
}

/// One server from its mcp.json entry. Relative commands and folders are read against the file's own folder.
pub fn parse_server(raw: &Value, id: &str, base: &Path, known_connection: impl Fn(&str) -> bool) -> Result<ServerConfig, McpError> {
    let valid_id = !id.is_empty() && id.chars().count() <= 80 && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-') && !RESERVED_IDS.contains(&id);
    if !valid_id { return Err(McpError::InvalidConfiguration("Use a unique server identifier containing letters, numbers, hyphens or underscores.".into())); }
    let command = raw.get("command").and_then(Value::as_str).unwrap_or("").to_owned();
    let url = raw.get("url").and_then(Value::as_str).map(str::to_owned);
    if url.is_none() && command.is_empty() { return Err(McpError::InvalidConfiguration("A command or URL is required.".into())); }
    let args: Vec<String> = raw.get("args").and_then(Value::as_array).map(|a| a.iter().filter_map(Value::as_str).map(str::to_owned).collect()).unwrap_or_default();
    let env = string_map(raw.get("env"), |v| v.as_str().map(str::to_owned));
    let headers = string_map(raw.get("headers"), |v| v.as_str().map(str::to_owned));
    let broken_header = headers.iter().any(|(k, v)| k.contains(['\r', '\n']) || v.contains(['\r', '\n']));
    if args.len() > 100 || env.len() > 100 || headers.len() > 100 || broken_header {
        return Err(McpError::InvalidConfiguration("Invalid command arguments or headers.".into()));
    }
    let mut cwd = raw.get("working_directory").and_then(Value::as_str).or_else(|| raw.get("cwd").and_then(Value::as_str)).map(str::to_owned);
    if let Some(value) = &cwd { if !Path::new(value).is_absolute() { cwd = Some(absolute(base, value)); } }
    let command = if command.contains(['/', '\\']) && !Path::new(&command).is_absolute() { absolute(base, &command) } else { command };
    let enabled = raw.get("enabled").and_then(Value::as_bool).unwrap_or(!raw.get("disabled").and_then(Value::as_bool).unwrap_or(false));
    let folder = raw.get("folder").and_then(Value::as_str).map(str::to_owned).or_else(|| cwd.clone()).or_else(|| Some(base.to_string_lossy().into_owned()));
    let connection = raw.get("connection").and_then(Value::as_str).filter(|c| *c == "custom" || known_connection(c)).map(str::to_owned);
    Ok(ServerConfig {
        id: id.to_owned(), name: raw.get("name").and_then(Value::as_str).unwrap_or(id).to_owned(), command, args, env, working_directory: cwd, url, headers,
        enabled, tool_approval: string_map(raw.get("tool_approval"), |v| v.as_str().map(str::to_owned)),
        tool_enabled: string_map(raw.get("tool_enabled"), Value::as_bool), folder, connection,
        oauth: raw.get("oauth").and_then(Value::as_bool).unwrap_or(false),
    })
}

/// Reads a configuration file, at most 1 MB, which must hold an `mcpServers` object.
pub fn read_raw(file: &Path) -> Result<Value, McpError> {
    let size = std::fs::metadata(file).map_err(|e| McpError::Io(e.kind()))?.len();
    if size > 1024 * 1024 { return Err(McpError::OutputLimit); }
    let data = std::fs::read(file).map_err(|e| McpError::Io(e.kind()))?;
    let raw: Value = serde_json::from_slice(&data).map_err(|_| McpError::InvalidConfiguration("Expected an mcpServers object.".into()))?;
    let servers_ok = raw.get("mcpServers").and_then(Value::as_object).is_some_and(|s| s.values().all(Value::is_object));
    if !raw.is_object() || !servers_ok { return Err(McpError::InvalidConfiguration("Expected an mcpServers object.".into())); }
    Ok(raw)
}

pub fn parse_servers(raw: &Value, base: &Path, known_connection: &dyn Fn(&str) -> bool) -> Result<Vec<ServerConfig>, McpError> {
    let values = raw.get("mcpServers").and_then(Value::as_object).ok_or_else(|| McpError::InvalidConfiguration("Expected an mcpServers object.".into()))?;
    if values.len() > 100 { return Err(McpError::OutputLimit); }
    let mut ids: Vec<&String> = values.keys().collect();
    ids.sort();
    ids.into_iter().map(|id| parse_server(&values[id], id, base, known_connection)).collect()
}

pub fn parse(raw: &Value, base: &Path, known_connection: &dyn Fn(&str) -> bool) -> Result<Configuration, McpError> {
    let mut order: Vec<String> = Vec::new();
    for key in raw.get("sayzenConnectionOrder").and_then(Value::as_array).into_iter().flatten().filter_map(Value::as_str) {
        if !order.iter().any(|k| k == key) { order.push(key.to_owned()); }
    }
    Ok(Configuration {
        servers: parse_servers(raw, base, known_connection)?,
        builtin_approval: string_map(raw.get("sayzenBuiltinApproval"), |v| v.as_str().map(str::to_owned)),
        builtin_enabled: string_map(raw.get("sayzenBuiltinEnabled"), Value::as_bool),
        allow_all_tools: raw.get("sayzenAllowAllTools").and_then(Value::as_bool).unwrap_or(false),
        options: ToolOptions::from_raw(raw.get("sayzenToolOptions")),
        connection_order: order,
    })
}

/// The file's contents, as the Mac writes them.
pub fn serialize(configuration: &Configuration) -> Value {
    let mut entries = Map::new();
    for server in &configuration.servers {
        let mut raw = json!({"name": server.name, "enabled": server.enabled, "tool_approval": server.tool_approval, "tool_enabled": server.tool_enabled});
        if let Some(url) = &server.url {
            raw["type"] = "streamableHttp".into();
            raw["url"] = url.clone().into();
            raw["headers"] = json!(server.headers);
        } else {
            raw["command"] = server.command.clone().into();
            raw["args"] = json!(server.args);
            raw["env"] = json!(server.env);
        }
        if let Some(value) = &server.working_directory { raw["working_directory"] = value.clone().into(); }
        if let Some(value) = &server.folder { raw["folder"] = value.clone().into(); }
        if let Some(value) = &server.connection { raw["connection"] = value.clone().into(); }
        if server.oauth { raw["oauth"] = true.into(); }
        entries.insert(server.id.clone(), raw);
    }
    sorted(&json!({
        "mcpServers": entries, "sayzenBuiltinApproval": configuration.builtin_approval, "sayzenBuiltinEnabled": configuration.builtin_enabled,
        "sayzenAllowAllTools": configuration.allow_all_tools, "sayzenToolOptions": configuration.options.raw(),
        "sayzenConnectionOrder": configuration.connection_order,
    }))
}

/// A copy with every object's keys sorted, as the Mac's `.sortedKeys` writes it.
pub fn sorted(value: &Value) -> Value {
    match value {
        Value::Object(map) => {
            let mut keys: Vec<&String> = map.keys().collect();
            keys.sort();
            Value::Object(keys.into_iter().map(|k| (k.clone(), sorted(&map[k]))).collect())
        }
        Value::Array(items) => Value::Array(items.iter().map(sorted).collect()),
        other => other.clone(),
    }
}

pub fn digest(data: &[u8]) -> String { Sha256::digest(data).iter().map(|b| format!("{b:02x}")).collect() }

/// A server id from a name: lowercase letters and digits joined by hyphens, at most 40 characters.
pub fn slug(value: &str) -> String {
    let mut out = String::new();
    for c in value.to_lowercase().chars() {
        if c.is_ascii_lowercase() || c.is_ascii_digit() { out.push(c); } else if !out.ends_with('-') { out.push('-'); }
    }
    let trimmed = out.trim_matches('-');
    let result = if trimmed.is_empty() { "server" } else { trimmed };
    result.chars().take(40).collect()
}

/// The name a tool has for the model: `mcp__<server>__<tool>`, made safe and at most 64 characters.
pub fn exported_name(server: &str, tool: &str) -> String {
    let original = format!("mcp__{server}__{tool}");
    let full: String = original.chars().map(|c| if c.is_ascii_alphanumeric() || c == '_' || c == '-' { c } else { '_' }).collect();
    if full.chars().count() <= 64 && full == original { return full; }
    let digest: String = Sha256::digest(original.as_bytes()).iter().take(5).map(|b| format!("{b:02x}")).collect();
    format!("{}_{digest}", full.chars().take(53).collect::<String>())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn known(id: &str) -> bool { ["notion", "gmail"].contains(&id) }

    #[test]
    fn servers_parse_with_relative_paths_made_absolute_and_save_back() {
        let base = std::env::temp_dir().join("sayzen-config-base");
        let raw = json!({"mcpServers": {
            "files": {"command": "./bin/server", "args": ["--root", "~"], "cwd": "data/../work", "env": {"A": "1"}, "tool_approval": {"delete": "deny"}},
            "notion": {"url": "https://mcp.notion.com/mcp", "connection": "notion", "oauth": true, "headers": {"X-Team": "a"}, "disabled": true},
            "other": {"url": "https://example.com/mcp", "connection": "made-up"}
        }, "sayzenAllowAllTools": true, "sayzenToolOptions": {"search_pages": 9, "page_characters": 5000}, "sayzenConnectionOrder": ["notion", "notion", "server:files"]});
        let configuration = parse(&raw, &base, &known).unwrap();
        let files = &configuration.servers[0];
        assert_eq!(files.command, base.join("bin").join("server").to_string_lossy());
        assert_eq!(files.working_directory.as_deref(), Some(base.join("work").to_string_lossy().as_ref()));
        assert_eq!(files.folder, files.working_directory);
        assert!(files.enabled);
        let notion = &configuration.servers[1];
        assert!(!notion.enabled && notion.oauth && notion.connection.as_deref() == Some("notion"));
        assert_eq!(configuration.servers[2].connection, None, "an unknown connection is dropped");
        assert_eq!(configuration.options, ToolOptions { search_pages: 3, page_characters: 5000, searches_per_answer: 0 });
        assert_eq!(configuration.connection_order, vec!["notion", "server:files"]);

        let saved = serialize(&configuration);
        assert_eq!(saved["mcpServers"]["notion"]["type"], "streamableHttp");
        assert_eq!(saved["mcpServers"]["files"]["tool_approval"]["delete"], "deny");
        let again = parse(&saved, &base, &known).unwrap();
        assert_eq!(again, configuration);
    }

    #[test]
    fn invalid_entries_are_refused() {
        let base = Path::new("/");
        for (id, raw) in [("web", json!({"command": "x"})), ("bad id", json!({"command": "x"})), ("ok", json!({})),
                          ("ok", json!({"url": "https://x", "headers": {"A": "1\r\nB: 2"}}))] {
            assert!(parse_server(&raw, id, base, |_| false).is_err(), "{id} {raw}");
        }
    }

    #[test]
    fn options_change_only_to_offered_values() {
        let options = ToolOptions::default();
        let next = options.updated(json!({"search_pages": 5, "searches_per_answer": 2}).as_object().unwrap()).unwrap();
        assert_eq!((next.search_pages, next.searches_per_answer), (5, 2));
        assert!(options.updated(json!({"search_pages": 7}).as_object().unwrap()).is_err());
        assert!(options.updated(json!({"colour": 1}).as_object().unwrap()).is_err());
        assert!(options.updated(json!({"search_pages": "3"}).as_object().unwrap()).is_err());
    }

    #[test]
    fn names_and_slugs_match_the_mac() {
        assert_eq!(slug("My GitHub Server!"), "my-github-server");
        assert_eq!(slug("---"), "server");
        assert_eq!(exported_name("web", "fetch_url"), "mcp__web__fetch_url");
        let long = exported_name("a-very-long-server-identifier-for-testing", "and.a.tool.name.with.dots.too");
        assert_eq!(long.len(), 64);
        assert!(long.starts_with("mcp__a-very-long-server-identifier-for-testing__and.") == false);
        assert_eq!(&long[53..54], "_");
    }
}
