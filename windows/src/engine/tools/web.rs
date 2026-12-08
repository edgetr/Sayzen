//! Sayzen's web tools reach only the public internet (`PublicWeb` in Sources/Sayzen/BuiltinTools.swift): HTTPS, no
//! credentials in the address, no local names, no IP literal at all (docs/agents/security.md: "IP literals … are refused"), and a host whose every address
//! is public, checked again on each redirect. The connection then goes only to the addresses that were checked, so
//! a name can't resolve to a public address for the check and a private one for the request.

use super::BoxFuture;
use crate::engine::error::CommandError;
use regex::Regex;
use reqwest::Url;
use serde_json::{json, Value};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::sync::{Arc, LazyLock};
use std::time::Duration;

const PAGE_LIMIT: usize = 3_000_000;
const REDIRECT_LIMIT: usize = 10;

fn failure(message: &str) -> CommandError { CommandError::invalid(message) }

/// A public HTTPS address: no credentials, no local names, and no IP literal. The URL parser already reads decimal,
/// octal and hex spellings (`134744072`, `010.010.010.010`) and IPv4-mapped IPv6 as addresses, so they land here too.
pub fn allowed(url: &Url) -> bool {
    if url.scheme() != "https" || !url.username().is_empty() || url.password().is_some() { return false; }
    match url.host() {
        Some(url::Host::Ipv4(_) | url::Host::Ipv6(_)) => false,
        Some(url::Host::Domain(name)) => {
            let host = name.to_ascii_lowercase();
            let host = host.trim_end_matches('.');
            // A bare name like "router" never means a public site. (A lone number such as 2130706433 was already
            // read as the IPv4 address it spells.)
            if host.is_empty() || host == "localhost" || !host.contains('.') { return false; }
            ![".localhost", ".local", ".internal", ".home.arpa", ".lan"].iter().any(|suffix| host.ends_with(suffix))
        }
        None => false,
    }
}

pub fn is_public(address: IpAddr) -> bool {
    match address {
        IpAddr::V4(v4) => is_public_v4(v4),
        IpAddr::V6(v6) => {
            let b = v6.octets();
            // IPv4-mapped (::ffff:a.b.c.d) and NAT64 (64:ff9b::a.b.c.d) addresses are judged by their IPv4 part.
            if b[..10].iter().all(|x| *x == 0) && b[10] == 0xff && b[11] == 0xff { return is_public_v4(Ipv4Addr::new(b[12], b[13], b[14], b[15])); }
            if b[0] == 0x00 && b[1] == 0x64 && b[2] == 0xff && b[3] == 0x9b && b[4..12].iter().all(|x| *x == 0) {
                return is_public_v4(Ipv4Addr::new(b[12], b[13], b[14], b[15]));
            }
            if v6 == Ipv6Addr::UNSPECIFIED || v6 == Ipv6Addr::LOCALHOST { return false; }
            if b[0] & 0xfe == 0xfc { return false; }                    // fc00::/7 unique local
            if b[0] == 0xfe && b[1] & 0xc0 == 0x80 { return false; }    // fe80::/10 link local
            if b[0] == 0xff { return false; }                           // multicast
            !(b[0] == 0x20 && b[1] == 0x01 && b[2] == 0x0d && b[3] == 0xb8) // documentation
        }
    }
}

fn is_public_v4(address: Ipv4Addr) -> bool {
    let [a, b, c, _] = address.octets();
    match a {
        0 | 10 | 127 => false,
        100 if b & 0xc0 == 64 => false,                               // 100.64.0.0/10 shared
        169 if b == 254 => false,
        172 if b & 0xf0 == 16 => false,                               // 172.16.0.0/12
        192 if b == 168 || (b == 0 && c == 0) || (b == 0 && c == 2) => false,
        198 if b & 0xfe == 18 || (b == 51 && c == 100) => false,      // benchmarking, documentation
        203 if b == 0 && c == 113 => false,
        224..=255 => false,                                           // multicast, reserved, broadcast
        _ => true,
    }
}

/// The addresses a host name resolves to.
pub type Resolver = Arc<dyn Fn(String) -> BoxFuture<Vec<IpAddr>> + Send + Sync>;
/// One request without following redirects, to exactly these addresses: (status, Location, body).
pub type Fetcher = Arc<dyn Fn(Url, Vec<SocketAddr>) -> BoxFuture<Result<(u16, Option<String>, Vec<u8>), CommandError>> + Send + Sync>;

pub fn system_resolver() -> Resolver {
    Arc::new(|host: String| Box::pin(async move {
        tokio::net::lookup_host((host.as_str(), 443)).await.map(|found| found.map(|a| a.ip()).collect()).unwrap_or_default()
    }))
}

pub fn http_fetcher() -> Fetcher {
    Arc::new(|url: Url, addresses: Vec<SocketAddr>| Box::pin(async move {
        let host = url.host_str().unwrap_or("").to_owned();
        let mut builder = reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            // No proxy from the environment, as on the Mac (`--noproxy "*"`): a proxy would resolve the name itself,
            // and the connection must go only to the addresses that were checked.
            .no_proxy()
            .timeout(Duration::from_secs(30))
            .user_agent(concat!("Mozilla/5.0 Sayzen/", env!("CARGO_PKG_VERSION")));
        // Domains connect only to the addresses just checked; IP literals already are one.
        if url.domain().is_some() { builder = builder.resolve_to_addrs(&host, &addresses); }
        let client = builder.build().map_err(|_| failure("The public page could not be read."))?;
        let mut response = client.get(url).send().await.map_err(|_| failure("The public page could not be read."))?;
        let status = response.status().as_u16();
        let location = response.headers().get(reqwest::header::LOCATION).and_then(|v| v.to_str().ok()).map(str::to_owned);
        let mut body = Vec::new();
        while let Some(chunk) = response.chunk().await.map_err(|_| failure("The public page could not be read."))? {
            body.extend_from_slice(&chunk);
            if body.len() > PAGE_LIMIT { return Err(failure("The page exceeds the text size limit.")); }
        }
        Ok((status, location, body))
    }))
}

/// Reads a public page as text, following redirects through the same checks.
pub async fn read(raw: &str) -> Result<String, CommandError> { read_with(raw, &system_resolver(), &http_fetcher()).await }

pub async fn read_with(raw: &str, resolve: &Resolver, fetch: &Fetcher) -> Result<String, CommandError> {
    let mut url = Url::parse(raw).map_err(|_| failure("Provide a public HTTPS URL."))?;
    for _ in 0..=REDIRECT_LIMIT {
        if !allowed(&url) { return Err(failure("Provide a public HTTPS URL.")); }
        let addresses: Vec<IpAddr> = match url.host() {
            Some(url::Host::Domain(name)) => resolve(name.to_owned()).await,
            Some(url::Host::Ipv4(address)) => vec![IpAddr::V4(address)],
            Some(url::Host::Ipv6(address)) => vec![IpAddr::V6(address)],
            None => vec![],
        };
        if addresses.is_empty() || !addresses.iter().all(|a| is_public(*a)) { return Err(failure("That address is not on the public internet.")); }
        let port = url.port_or_known_default().unwrap_or(443);
        let (status, location, body) = fetch(url.clone(), addresses.iter().map(|a| SocketAddr::new(*a, port)).collect()).await?;
        if [301, 302, 303, 307, 308].contains(&status) {
            let next = location.and_then(|l| url.join(&l).ok()).ok_or_else(|| failure("The public page could not be read."))?;
            url = next;
            continue;
        }
        if !(200..300).contains(&status) { return Err(failure("The public page could not be read.")); }
        return String::from_utf8(body).map_err(|_| failure("The page did not return UTF-8 text."));
    }
    Err(failure("The public page could not be read."))
}

static NUMERIC: LazyLock<Regex> = LazyLock::new(|| Regex::new("&#(x[0-9a-fA-F]+|[0-9]+);").unwrap());
static HIDDEN: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?is)<script\b.*?</script>|<style\b.*?</style>|<noscript\b.*?</noscript>").unwrap());
static TAG: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"<[^>]+>").unwrap());
static SPACE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"\s+").unwrap());

pub fn entities(value: &str) -> String {
    let text = value.replace("&amp;", "&").replace("&lt;", "<").replace("&gt;", ">").replace("&quot;", "\"").replace("&#39;", "'").replace("&nbsp;", " ");
    NUMERIC.replace_all(&text, |captures: &regex::Captures| {
        let raw = &captures[1];
        let code = match raw.strip_prefix('x') { Some(hex) => u32::from_str_radix(hex, 16).ok(), None => raw.parse().ok() };
        code.and_then(char::from_u32).map(String::from).unwrap_or_else(|| captures[0].to_owned())
    }).into_owned()
}

/// A page's readable text: scripts and styles dropped, tags removed, entities read, spaces collapsed.
pub fn text(html: &str) -> String {
    let visible = HIDDEN.replace_all(html, " ");
    let plain = entities(&TAG.replace_all(&visible, " "));
    SPACE.replace_all(&plain, " ").trim().to_owned()
}

pub fn prefix(text: &str, characters: usize) -> String { text.chars().take(characters).collect() }

#[derive(Debug, Clone, PartialEq)]
pub struct SearchResult { pub url: Url, pub title: String, pub snippet: String }

static ANCHOR: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?is)<a\b([^>]*)>(.*?)</a>").unwrap());
static ATTRIBUTE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r#"(?is)([\w-]+)\s*=\s*(?:"([^"]*)"|'([^']*)')"#).unwrap());

/// DuckDuckGo's HTML results. Search markup is untrusted: attribute order, quoting and redirect links vary.
pub fn parse_search(html: &str) -> Vec<SearchResult> {
    let base = Url::parse("https://html.duckduckgo.com").expect("fixed address");
    let mut results: Vec<SearchResult> = Vec::new();
    let mut seen = std::collections::HashSet::new();
    for anchor in ANCHOR.captures_iter(html) {
        let mut fields = std::collections::HashMap::new();
        for attribute in ATTRIBUTE.captures_iter(&anchor[1]) {
            let value = attribute.get(2).or_else(|| attribute.get(3)).map(|m| m.as_str()).unwrap_or("");
            fields.insert(attribute[1].to_lowercase(), entities(value));
        }
        let classes: Vec<&str> = fields.get("class").map(|c| c.split_whitespace().collect()).unwrap_or_default();
        if classes.contains(&"result__snippet") {
            if let Some(last) = results.last_mut().filter(|last| last.snippet.is_empty()) { last.snippet = text(&anchor[2]); }
            continue;
        }
        if !classes.contains(&"result__a") || results.len() >= 5 { continue; }
        let Some(encoded) = fields.get("href").and_then(|href| base.join(href).ok()) else { continue };
        let target = encoded.query_pairs().find(|(name, _)| name == "uddg").and_then(|(_, value)| Url::parse(&value).ok());
        let url = target.unwrap_or(encoded);
        if !allowed(&url) || !seen.insert(url.to_string()) { continue; }
        let title = text(&anchor[2]);
        if title.is_empty() { continue; }
        results.push(SearchResult { url, title, snippet: String::new() });
    }
    results
}

pub type Reader = Arc<dyn Fn(String) -> BoxFuture<Result<String, CommandError>> + Send + Sync>;

pub fn public_reader() -> Reader { Arc::new(|url: String| Box::pin(async move { read(&url).await })) }

fn query_checked(query: &str) -> Result<(), CommandError> {
    if query.trim().is_empty() { return Err(failure("Enter a search query.")); }
    if query.len() > 4_000 { return Err(failure("The search query is too long.")); }
    Ok(())
}

/// Searches the public web and reads the first `pages` results in full, up to `characters` each.
pub async fn search(query: &str, read_pages: bool, pages: usize, characters: usize, reader: &Reader) -> Result<String, CommandError> {
    query_checked(query)?;
    let mut address = Url::parse("https://html.duckduckgo.com/html/").expect("fixed address");
    address.query_pairs_mut().append_pair("q", query);
    let html = reader(address.to_string()).await?;
    let inputs = parse_search(&html).into_iter().enumerate().collect();
    let results = crate::engine::async_work::try_map_ordered(inputs, 4, |(index, result)| async move {
        let mut row = json!({"url": result.url.as_str(), "title": result.title, "snippet": result.snippet});
        if read_pages && index < pages {
            match reader(result.url.to_string()).await {
                Ok(source) => row["text"] = prefix(&text(&source), characters).into(),
                Err(_) => row["read_error"] = "This result page could not be read.".into(),
            }
        }
        Ok::<_, CommandError>(row)
    }).await?;
    if results.is_empty() { return Err(failure("The search service returned no readable results. Try a direct page URL.")); }
    Ok(super::builtin::json_text(&json!({"query": query, "results": results})))
}

/// Sayzen's documentation pages, found through the site's sitemap and ranked by how often they mention the question.
pub mod docs {
    use super::*;

    pub const SITE: &str = "https://sayzen-app.vercel.app";

    pub struct Page { pub url: Url, pub title: String, pub text: String }

    static TITLE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?is)<title[^>]*>(.*?)</title>").unwrap());
    static MAIN: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?is)<main\b.*?</main>").unwrap());
    static LOC: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"<loc>\s*([^<\s]+)\s*</loc>").unwrap());

    impl Page {
        pub fn new(url: Url, html: &str) -> Self {
            let title = TITLE.find(html).map(|m| super::text(m.as_str())).unwrap_or_default();
            let title = if title.is_empty() { url.path_segments().and_then(|mut s| s.next_back().map(str::to_owned)).unwrap_or_default() } else { title };
            // The navigation repeats on every page, so only the page's own content is ranked and returned.
            let main = MAIN.find(html).map(|m| m.as_str()).unwrap_or(html);
            Self { url, title, text: super::text(main) }
        }
    }

    /// The documentation pages the sitemap lists: on the site's own host, under /docs.
    pub fn pages(sitemap: &str, site: &Url) -> Vec<Url> {
        let mut seen = std::collections::HashSet::new();
        LOC.captures_iter(sitemap).filter_map(|captures| {
            let url = Url::parse(&entities(&captures[1])).ok()?;
            let same = url.scheme() == "https" && url.host_str().map(str::to_lowercase) == site.host_str().map(str::to_lowercase);
            let docs = url.path() == "/docs" || url.path().starts_with("/docs/");
            (same && docs && seen.insert(url.to_string())).then_some(url)
        }).take(40).collect()
    }

    const IGNORED: &[&str] = &["the", "and", "for", "how", "does", "what", "when", "where", "why", "which", "who", "can", "with", "work", "works", "use",
        "using", "into", "from", "about", "this", "that", "there", "you", "your", "sayzen"];

    pub fn terms(query: &str) -> Vec<String> {
        let lower = query.to_lowercase();
        let mut words: Vec<String> = lower.split(|c: char| !c.is_alphanumeric()).filter(|w| w.chars().count() >= 3 && !IGNORED.contains(w))
            // A long word is matched by its start, so "transcription" also finds "transcribe".
            .map(|w| if w.chars().count() > 7 { w.chars().take(7).collect() } else { w.to_owned() }).collect();
        words.sort();
        words.dedup();
        words
    }

    /// Best first; pages that tie keep the sitemap's order.
    pub fn rank(query: &str, pages: Vec<Page>) -> Vec<Page> {
        let words = terms(query);
        let mut scored: Vec<(usize, usize, Page)> = pages.into_iter().enumerate().map(|(index, page)| {
            let (title, text) = (page.title.to_lowercase(), page.text.to_lowercase());
            let score = words.iter().map(|w| if title.contains(w.as_str()) { 6 } else { 0 } + text.matches(w.as_str()).count().min(10)).sum();
            (index, score, page)
        }).collect();
        scored.sort_by(|a, b| b.1.cmp(&a.1).then(a.0.cmp(&b.0)));
        scored.into_iter().map(|(_, _, page)| page).collect()
    }

    pub async fn search(query: &str, site: &str, reader: &Reader) -> Result<String, CommandError> {
        query_checked(query)?;
        let site = Url::parse(site).expect("fixed address");
        let sitemap = reader(site.join("sitemap.xml").expect("fixed path").to_string()).await?;
        let urls = pages(&sitemap, &site);
        if urls.is_empty() { return Err(failure("The documentation could not be listed. Try again later.")); }
        let reads = urls.into_iter().map(|url| { let reader = reader.clone(); async move { reader(url.to_string()).await.ok().map(|html| Page::new(url, &html)) } });
        let found: Vec<Page> = futures_util::future::join_all(reads).await.into_iter().flatten().collect();
        if found.is_empty() { return Err(failure("The documentation could not be read. Try again later.")); }
        let ranked = rank(query, found);
        let matches: Vec<Value> = ranked.iter().take(3).map(|p| json!({"url": p.url.as_str(), "title": p.title, "text": prefix(&p.text, 10_000)})).collect();
        let others: Vec<Value> = ranked.iter().skip(3).map(|p| json!({"url": p.url.as_str(), "title": p.title})).collect();
        Ok(super::super::builtin::json_text(&json!({"query": query, "results": matches, "other_pages": others})))
    }

}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;
    use std::sync::Mutex;

    #[tokio::test]
    async fn search_reads_overlap_and_keep_order_and_page_limit() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        let started = Arc::new(AtomicUsize::new(0));
        let release = Arc::new(tokio::sync::Semaphore::new(0));
        let reader: Reader = Arc::new({
            let started = started.clone(); let release = release.clone();
            move |address| {
                let started = started.clone(); let release = release.clone();
                Box::pin(async move {
                    let address = Url::parse(&address).unwrap();
                    if address.host_str() == Some("html.duckduckgo.com") {
                        return Ok((0..3).map(|i| format!("<a class=\"result__a\" href=\"https://example.com/{i}\">Result {i}</a>")).collect::<String>());
                    }
                    started.fetch_add(1, Ordering::SeqCst);
                    let _permit = release.acquire().await.unwrap();
                    Ok(format!("<p>{}</p>", address.path()))
                })
            }
        });
        let work = tokio::spawn(async move { search("fixture", true, 2, 100, &reader).await });
        let overlap = tokio::time::timeout(Duration::from_millis(250), async {
            while started.load(Ordering::SeqCst) < 2 { tokio::task::yield_now().await; }
        }).await;
        release.add_permits(3);
        let text = work.await.unwrap().unwrap();
        assert!(overlap.is_ok(), "both pages must start before either is released");
        let result: Value = serde_json::from_str(&text).unwrap();
        assert_eq!(result["results"][0]["text"], "/0");
        assert_eq!(result["results"][1]["text"], "/1");
        assert!(result["results"][2].get("text").is_none());
        assert_eq!(started.load(Ordering::SeqCst), 2);
    }

    fn url(text: &str) -> Url { Url::parse(text).unwrap() }

    #[tokio::test]
    async fn cancelling_documentation_search_drops_its_page_reads() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        struct Read(Arc<AtomicUsize>);
        impl Drop for Read { fn drop(&mut self) { self.0.fetch_add(1, Ordering::SeqCst); } }
        let started = Arc::new(AtomicUsize::new(0));
        let ended = Arc::new(AtomicUsize::new(0));
        let reader: Reader = Arc::new({
            let started = started.clone(); let ended = ended.clone();
            move |address| {
                let started = started.clone(); let ended = ended.clone();
                Box::pin(async move {
                    if address.ends_with("sitemap.xml") {
                        return Ok("<loc>https://example.com/docs/one</loc><loc>https://example.com/docs/two</loc>".into());
                    }
                    started.fetch_add(1, Ordering::SeqCst);
                    let _read = Read(ended);
                    std::future::pending().await
                })
            }
        });
        let work = tokio::spawn(async move { docs::search("fixture", "https://example.com", &reader).await });
        tokio::time::timeout(Duration::from_secs(1), async {
            while started.load(Ordering::SeqCst) < 2 { tokio::task::yield_now().await; }
        }).await.expect("both page reads started");
        work.abort();
        assert!(work.await.unwrap_err().is_cancelled());
        assert_eq!(ended.load(Ordering::SeqCst), 2, "no detached reads survive their caller");
    }

    #[test]
    fn literals_local_names_and_credentials_are_refused() {
        for blocked in ["http://example.com", "https://localhost/", "https://printer.local/", "https://router/", "https://a.home.arpa/",
                        "https://127.0.0.1/", "https://2130706433/", "https://0x7f.1/", "https://10.1.2.3/", "https://172.20.0.1/", "https://192.168.1.1/",
                        "https://169.254.169.254/latest", "https://100.64.0.1/", "https://[::1]/", "https://[fe80::1]/", "https://[fd00::1]/",
                        "https://[::ffff:10.0.0.1]/", "https://[64:ff9b::a00:1]/", "https://[2001:db8::1]/", "https://user:pw@example.com/",
                        "https://example.internal./", "https://224.0.0.1/",
                        // Public addresses too, in every spelling: IP literals are refused outright.
                        "https://8.8.8.8/", "https://134744072/", "https://010.010.010.010/", "https://93.184.216.34/",
                        "https://[2606:4700::1111]/", "https://[::ffff:8.8.8.8]/"] {
            assert!(!allowed(&url(blocked)), "{blocked} should be refused");
        }
        for open in ["https://example.com/", "https://EXAMPLE.com./a"] {
            assert!(allowed(&url(open)), "{open} should be allowed");
        }
    }

    /// A fake internet: names resolve as listed, and each address answers with a canned response.
    fn fake(names: &[(&str, &str)], pages: Vec<(&str, u16, Option<&str>, &str)>) -> (Resolver, Fetcher, Arc<Mutex<Vec<String>>>) {
        let names: HashMap<String, Vec<IpAddr>> = names.iter().map(|(n, a)| (n.to_string(), vec![a.parse().unwrap()])).collect();
        let resolve: Resolver = Arc::new(move |host| { let found = names.get(&host).cloned().unwrap_or_default(); Box::pin(async move { found }) });
        let visited = Arc::new(Mutex::new(Vec::new()));
        let seen = visited.clone();
        let pages: HashMap<String, (u16, Option<String>, String)> = pages.into_iter().map(|(u, s, l, b)| (u.to_owned(), (s, l.map(str::to_owned), b.to_owned()))).collect();
        let fetch: Fetcher = Arc::new(move |url, addresses| {
            seen.lock().unwrap().push(format!("{url} via {:?}", addresses.iter().map(|a| a.ip()).collect::<Vec<_>>()));
            let page = pages.get(url.as_str()).cloned();
            Box::pin(async move { let (s, l, b) = page.ok_or_else(|| failure("no page"))?; Ok((s, l, b.into_bytes())) })
        });
        (resolve, fetch, visited)
    }

    #[tokio::test]
    async fn names_that_resolve_privately_are_refused_before_any_request() {
        let (resolve, fetch, visited) = fake(&[("intranet.example.com", "10.0.0.5"), ("mixed.example.com", "192.168.0.2")], vec![]);
        let error = read_with("https://intranet.example.com/", &resolve, &fetch).await.unwrap_err();
        assert_eq!(error.message, "That address is not on the public internet.");
        assert!(read_with("https://unknown.example.com/", &resolve, &fetch).await.is_err());
        assert!(visited.lock().unwrap().is_empty());
    }

    #[tokio::test]
    async fn redirects_are_checked_like_the_first_request() {
        let (resolve, fetch, visited) = fake(
            &[("start.example.com", "93.184.216.34"), ("next.example.com", "93.184.216.35"), ("inside.example.com", "10.1.1.1")],
            vec![
                ("https://start.example.com/", 302, Some("https://next.example.com/page"), ""),
                ("https://next.example.com/page", 200, None, "<p>Hello &amp; welcome</p>"),
                ("https://start.example.com/private", 301, Some("https://inside.example.com/"), ""),
                ("https://start.example.com/loopback", 307, Some("https://127.0.0.1/admin"), ""),
                ("https://start.example.com/plain", 308, Some("http://next.example.com/"), ""),
            ]);
        assert_eq!(read_with("https://start.example.com/", &resolve, &fetch).await.unwrap(), "<p>Hello &amp; welcome</p>");
        assert!(visited.lock().unwrap()[1].contains("93.184.216.35"), "the request goes to the checked address");
        for path in ["private", "loopback", "plain"] {
            let before = visited.lock().unwrap().len();
            assert!(read_with(&format!("https://start.example.com/{path}"), &resolve, &fetch).await.is_err(), "{path}");
            assert_eq!(visited.lock().unwrap().len(), before + 1, "nothing is requested after a refused redirect");
        }
    }

    #[test]
    fn pages_become_text_and_search_results_are_parsed() {
        assert_eq!(text("<html><script>x()</script><style>p{}</style><p>Merhaba&nbsp;d&#252;nya &#x2014; ok</p></html>"), "Merhaba dünya — ok");
        let html = r#"<a rel="nofollow" class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fexample.com%2Fa&rut=x">Example <b>A</b></a>
            <a class="result__snippet" href="x">First &amp; best</a>
            <a class='result__a' href='https://127.0.0.1/'>Local</a>
            <a class="result__a" href="https://example.org/b">B</a>"#;
        let results = parse_search(html);
        assert_eq!(results.len(), 2);
        assert_eq!(results[0].url.as_str(), "https://example.com/a");
        assert_eq!((results[0].title.as_str(), results[0].snippet.as_str()), ("Example A", "First & best"));
        assert_eq!(results[1].url.as_str(), "https://example.org/b");
    }

    #[test]
    fn docs_are_listed_from_the_sitemap_and_ranked() {
        let site = url(docs::SITE);
        let sitemap = "<loc>https://sayzen-app.vercel.app/docs</loc><loc>https://sayzen-app.vercel.app/docs/dictation</loc><loc>https://evil.example/docs/x</loc><loc>https://sayzen-app.vercel.app/privacy</loc>";
        let pages = docs::pages(sitemap, &site);
        assert_eq!(pages.len(), 2);
        assert_eq!(docs::terms("How does Sayzen transcription work?"), vec!["transcr"]);
        let ranked = docs::rank("transcription", vec![
            docs::Page::new(pages[0].clone(), "<title>Overview</title><main>Start here.</main>"),
            docs::Page::new(pages[1].clone(), "<title>Dictation</title><main>Sayzen transcribes on this PC.</main>"),
        ]);
        assert_eq!(ranked[0].title, "Dictation");
    }
}
