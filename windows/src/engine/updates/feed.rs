use base64::{engine::general_purpose::STANDARD, Engine as _};
use ed25519_dalek::{Signature, VerifyingKey};
use regex::Regex;
use serde_json::{json, Value};
use std::cmp::Ordering;

pub const NS: &str = "http://www.andymatuschak.org/xml-namespaces/sparkle";
#[derive(Clone, Debug)]
pub struct Item {
    pub version: String,
    pub display: String,
    pub url: String,
    pub length: usize,
    pub signature: String,
    pub notes: Vec<Value>,
}

// Sparkle's standard comparator balances numeric prefixes and sorts prerelease strings before a release.
pub fn compare(a: &str, b: &str) -> Ordering {
    fn kind(c: char) -> u8 {
        if c.is_ascii_digit() {
            0
        } else if c == '.' {
            1
        } else if c.is_whitespace() || c.is_ascii_punctuation() {
            2
        } else {
            3
        }
    }
    fn parts(s: &str) -> Vec<String> {
        let mut out: Vec<String> = vec![];
        for c in s.split('-').next().unwrap_or("").chars() {
            if let Some(last) = out.last_mut() {
                if kind(c) == kind(last.chars().next().unwrap()) && [0, 3].contains(&kind(c)) {
                    last.push(c);
                    continue;
                }
            }
            out.push(c.to_string());
        }
        out
    }
    let (mut a, mut b) = (parts(a), parts(b));
    let (na, nb) = (
        a.iter()
            .take_while(|p| kind(p.chars().next().unwrap()) <= 1)
            .count(),
        b.iter()
            .take_while(|p| kind(p.chars().next().unwrap()) <= 1)
            .count(),
    );
    if na < nb {
        for i in na..nb {
            a.insert(i, if b[i] == "." { "." } else { "0" }.into());
        }
    }
    if nb < na {
        for i in nb..na {
            b.insert(i, if a[i] == "." { "." } else { "0" }.into());
        }
    }
    for (x, y) in a.iter().zip(&b) {
        let (kx, ky) = (
            kind(x.chars().next().unwrap()),
            kind(y.chars().next().unwrap()),
        );
        let order = if kx == 0 && ky == 0 {
            x.parse::<i64>()
                .unwrap_or(i64::MAX)
                .cmp(&y.parse::<i64>().unwrap_or(i64::MAX))
        } else if kx == 3 && ky == 3 {
            x.cmp(y)
        } else if kx == 3 {
            Ordering::Less
        } else if ky == 3 {
            Ordering::Greater
        } else if kx == 0 && ky != 0 {
            Ordering::Greater
        } else if ky == 0 && kx != 0 {
            Ordering::Less
        } else {
            Ordering::Equal
        };
        if order != Ordering::Equal {
            return order;
        }
    }
    let n = a.len().min(b.len());
    if a.len() == b.len() {
        Ordering::Equal
    } else {
        let extra = if a.len() > b.len() { &a[n] } else { &b[n] };
        let order = a.len().cmp(&b.len());
        if kind(extra.chars().next().unwrap()) == 3 {
            order.reverse()
        } else {
            order
        }
    }
}

pub fn notes(html: &str, installed: &str) -> Vec<Value> {
    let tags = Regex::new(r"(?is)<(h[1-6]|li|p)\b[^>]*>(.*?)</(?:h[1-6]|li|p)\s*>").unwrap();
    let breaks = Regex::new(r"(?is)<br\s*/?>").unwrap();
    let strip = Regex::new(r"(?is)<[^>]*>").unwrap();
    let mut blocks = vec![];
    for c in tags.captures_iter(html) {
        let fragment = breaks.replace_all(&c[2], " ");
        let mut text = strip.replace_all(&fragment, "").to_string();
        for (from, to) in [
            ("&lt;", "<"),
            ("&gt;", ">"),
            ("&quot;", "\""),
            ("&#39;", "'"),
            ("&apos;", "'"),
            ("&nbsp;", " "),
            ("&amp;", "&"),
        ] {
            text = text.replace(from, to);
        }
        text = text.split_whitespace().collect::<Vec<_>>().join(" ");
        if text.is_empty() {
            continue;
        }
        let tag = c[1].to_lowercase();
        let version = tag == "h2"
            && text.strip_prefix("Sayzen ").is_some_and(|s| {
                !s.is_empty() && s.chars().all(|c| c.is_ascii_digit() || c == '.')
            });
        let kind = if version {
            text = text[7..].to_owned();
            "version"
        } else if tag == "li" {
            "item"
        } else if tag == "p" {
            "text"
        } else {
            "heading"
        };
        blocks.push(json!({"kind":kind, "text":text.chars().take(400).collect::<String>()}));
        if blocks.len() == 120 {
            break;
        }
    }
    if !blocks.iter().any(|b| b["kind"] == "version") {
        return blocks;
    }
    let mut keep = false;
    blocks
        .into_iter()
        .filter(|b| {
            if b["kind"] == "version" {
                keep = compare(b["text"].as_str().unwrap(), installed).is_gt();
            }
            keep
        })
        .collect()
}

pub fn parse(xml: &str, installed: &str) -> anyhow::Result<Option<Item>> {
    let doc = roxmltree::Document::parse(xml)?;
    let mut items = vec![];
    for node in doc.descendants().filter(|n| n.has_tag_name("item")) {
        let field = |name| {
            node.children()
                .find(|n| n.has_tag_name((NS, name)))
                .and_then(|n| n.text())
        };
        for enc in node
            .children()
            .filter(|n| n.has_tag_name("enclosure") && n.attribute((NS, "os")) == Some("windows"))
        {
            let version = field("version")
                .or_else(|| enc.attribute((NS, "version")))
                .unwrap_or("");
            if version.is_empty() || !compare(version, installed).is_gt() {
                continue;
            }
            let required = |name| {
                enc.attribute(name)
                    .ok_or_else(|| anyhow::anyhow!("Missing enclosure {name}"))
            };
            let length = required("length")?.parse::<usize>()?;
            anyhow::ensure!(
                length > 0 && length <= 512 * 1024 * 1024,
                "Invalid installer length"
            );
            let description = node
                .children()
                .find(|n| n.has_tag_name("description"))
                .and_then(|n| n.text())
                .unwrap_or("");
            items.push(Item {
                version: version.into(),
                display: field("shortVersionString")
                    .or_else(|| enc.attribute((NS, "shortVersionString")))
                    .unwrap_or(version)
                    .into(),
                url: required("url")?.into(),
                length,
                signature: enc
                    .attribute((NS, "edSignature"))
                    .ok_or_else(|| anyhow::anyhow!("Missing signature"))?
                    .into(),
                notes: notes(description, installed),
            });
        }
    }
    Ok(items
        .into_iter()
        .max_by(|a, b| compare(&a.version, &b.version)))
}

pub fn verify(data: &[u8], length: usize, signature: &str, key: &str) -> anyhow::Result<()> {
    anyhow::ensure!(data.len() == length, "Installer length mismatch");
    let key: [u8; 32] = STANDARD
        .decode(key)?
        .try_into()
        .map_err(|_| anyhow::anyhow!("Invalid public key"))?;
    let signature = Signature::from_slice(&STANDARD.decode(signature)?)?;
    VerifyingKey::from_bytes(&key)?.verify_strict(data, &signature)?;
    Ok(())
}
