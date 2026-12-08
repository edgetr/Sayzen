//! Platform-independent meeting recognition and transcript rules (MeetingsTests.swift).
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
#[derive(Clone, Debug)]
pub struct Service {
    pub id: &'static str,
    pub name: &'static str,
    pub executables: &'static [&'static str],
    pub hosts: &'static [&'static str],
}
pub const SERVICES: &[Service] = &[
    Service {
        id: "zoom",
        name: "Zoom",
        executables: &["zoom.exe"],
        hosts: &["zoom.us", "zoom.com"],
    },
    Service {
        id: "teams",
        name: "Microsoft Teams",
        executables: &["ms-teams.exe", "teams.exe"],
        hosts: &[
            "teams.microsoft.com",
            "teams.live.com",
            "teams.cloud.microsoft",
        ],
    },
    Service {
        id: "meet",
        name: "Google Meet",
        executables: &[],
        hosts: &["meet.google.com"],
    },
    Service {
        id: "slack",
        name: "Slack",
        executables: &["slack.exe"],
        hosts: &["app.slack.com"],
    },
    Service {
        id: "facetime",
        name: "FaceTime",
        executables: &[],
        hosts: &["facetime.apple.com"],
    },
    Service {
        id: "webex",
        name: "Webex",
        executables: &["webex.exe", "ciscocollabhost.exe", "atmgr.exe"],
        hosts: &["webex.com"],
    },
    Service {
        id: "discord",
        name: "Discord",
        executables: &["discord.exe"],
        hosts: &["discord.com"],
    },
    Service {
        id: "whatsapp",
        name: "WhatsApp",
        executables: &["whatsapp.root.exe"],
        hosts: &["web.whatsapp.com"],
    },
];
pub fn service(id: &str) -> Option<&'static Service> {
    SERVICES.iter().find(|s| s.id == id)
}
pub fn site(address: &str, title: &str) -> Option<&'static Service> {
    if !address.is_empty() {
        let u = url::Url::parse(address).ok()?;
        if !["https", "http"].contains(&u.scheme()) {
            return None;
        }
        let host = u.host_str()?;
        let path = u.path();
        SERVICES.iter().find(|s| {
            s.hosts
                .iter()
                .any(|h| host == *h || host.ends_with(&format!(".{h}")))
                && path != "/"
                && !path.is_empty()
                && match s.id {
                    "slack" => path.starts_with("/huddle"),
                    "discord" => path.starts_with("/channels"),
                    _ => true,
                }
        })
    } else if title.starts_with("Meet - ") {
        service("meet")
    } else if title.ends_with(" | Microsoft Teams") {
        service("teams")
    } else {
        None
    }
}
#[derive(Clone, Debug, PartialEq)]
pub struct Sighting {
    pub service: String,
    pub app: String,
    pub pid: u32,
    pub page: Option<String>,
}
impl Sighting {
    pub fn snapshot(&self, state: &str) -> Value {
        let Some(s) = service(&self.service) else { return Value::Null };
        json!({"state":state,"service":s.id,"serviceName":s.name,"appName":app_name(&self.app),"site":!s.executables.contains(&self.app.as_str())})
    }
}
#[derive(Default)]
pub struct Detector {
    candidate: Option<(Sighting, i64)>,
    active: Option<Sighting>,
    missing: Option<i64>,
}
#[derive(Debug, PartialEq)]
pub enum Detection {
    Began(Sighting),
    Ended(Sighting),
}
impl Detector {
    pub fn observe(&mut self, seen: Option<Sighting>, now: i64) -> Option<Detection> {
        if let Some(active) = &self.active {
            if seen.as_ref().is_some_and(|s| s.service == active.service) {
                self.missing = None;
                return None;
            }
            let missing = *self.missing.get_or_insert(now);
            if now - missing < 15000 {
                return None;
            }
            let ended = self.active.take().unwrap();
            self.candidate = None;
            self.missing = None;
            return Some(Detection::Ended(ended));
        }
        match seen {
            None => self.candidate = None,
            Some(s) => {
                if self
                    .candidate
                    .as_ref()
                    .is_none_or(|(c, _)| c.service != s.service)
                {
                    self.candidate = Some((s.clone(), now));
                }
                if now - self.candidate.as_ref().unwrap().1 >= 4000 {
                    self.active = Some(s.clone());
                    self.candidate = None;
                    return Some(Detection::Began(s));
                }
            }
        }
        None
    }
}
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Turn {
    pub speaker: String,
    pub start: f64,
    pub end: f64,
    pub text: String,
}
fn words(s: &str) -> Vec<String> {
    use unicode_normalization::{char::is_combining_mark, UnicodeNormalization};
    s.nfd()
        .filter(|c| !is_combining_mark(*c))
        .collect::<String>()
        .to_lowercase()
        .split(|c: char| !c.is_alphanumeric())
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .collect()
}
pub fn merge(turns: Vec<Turn>) -> Vec<Turn> {
    merge_with_envelopes(turns, &[])
}
pub fn merge_with_envelopes(turns: Vec<Turn>, envelopes: &[Vec<f32>]) -> Vec<Turn> {
    let cleaned: Vec<_> = turns
        .into_iter()
        .enumerate()
        .filter_map(|(index, mut t)| {
            t.text = t.text.trim().into();
            t.start = (t.start.max(0.) * 100.).round() / 100.;
            t.end = (t.end.max(t.start) * 100.).round() / 100.;
            let s = &t.text;
            (!words(s).is_empty()
                && !(s.starts_with('[') && s.ends_with(']')
                    || s.starts_with('(') && s.ends_with(')')))
            .then_some((t, envelopes.get(index)))
        })
        .collect();
    let mut kept: Vec<_> = cleaned
        .iter()
        .filter(|(mine, a)| {
            mine.speaker != "you"
                || !cleaned
                    .iter()
                    .filter(|(t, _)| t.speaker == "them")
                    .any(|(theirs, b)| {
                        let acoustic = a.and_then(|a| {
                            b.and_then(|b| correlation(a, mine.start, b, theirs.start))
                        });
                        is_echo(mine, theirs, acoustic)
                    })
        })
        .map(|(t, _)| t.clone())
        .collect();
    kept.sort_by(|a, b| a.start.total_cmp(&b.start));
    let mut out: Vec<Turn> = vec![];
    for t in kept {
        if let Some(last) = out.last_mut().filter(|l| {
            l.speaker == t.speaker && t.start - l.end <= 2. && l.text.len() + t.text.len() < 1200
        }) {
            last.text.push(' ');
            last.text.push_str(&t.text);
            last.end = last.end.max(t.end)
        } else {
            out.push(t)
        }
    }
    out
}
pub fn transcript(turns: &[Turn]) -> String {
    turns
        .iter()
        .map(|t| {
            format!(
                "[{}:{:02}] {}: {}",
                t.start as u64 / 60,
                t.start as u64 % 60,
                if t.speaker == "you" { "You" } else { "Them" },
                t.text
            )
        })
        .collect::<Vec<_>>()
        .join("\n")
}
pub fn segmenter() -> super::super::conversation::segmenter::Segmenter {
    let mut s = super::super::conversation::segmenter::Segmenter::default();
    s.pause_seconds = 0.7;
    s.maximum_seconds = 28.0;
    s.minimum_speech_seconds = 0.3;
    s
}
pub fn message(key: &str) -> String {
    let strings: Value = serde_json::from_str(include_str!("../../../../i18n/en/meetings.json"))
        .expect("bundled meeting strings");
    strings[key].as_str().unwrap_or_default().into()
}
pub fn fallback(failed: bool, them: bool) -> String {
    format!(
        "{}{}",
        if them {
            String::new()
        } else {
            format!("{}\n\n", message("microphone_only"))
        },
        message(if failed {
            "summary_failed"
        } else {
            "no_engine"
        })
    )
}

pub fn is_echo(mine: &Turn, theirs: &Turn, acoustic: Option<f64>) -> bool {
    if (mine.start - theirs.start).abs() > 1.
        || mine.end > theirs.end + 1.
        || mine.end <= theirs.start
    {
        return false;
    }
    if negations(&mine.text) != negations(&theirs.text)
        || numbers(&mine.text) != numbers(&theirs.text)
    {
        return false;
    }
    let a = words(&mine.text);
    let b = words(&theirs.text);
    if a.is_empty() || b.is_empty() {
        return false;
    }
    let precision = a.iter().filter(|w| b.contains(w)).count() as f64 / a.len() as f64;
    let recall = b.iter().filter(|w| a.contains(w)).count() as f64 / b.len() as f64;
    precision >= 0.9 && recall >= 0.75 && acoustic.map(|v| v >= 0.6).unwrap_or(a.len() >= 3)
}
pub(super) fn negations(text: &str) -> usize {
    text.to_lowercase()
        .replace('\u{2019}', "'")
        .replace("cannot", "can not")
        .split(|c: char| !c.is_alphabetic() && c != '\'')
        .filter(|w| {
            [
                "not", "no", "never", "nothing", "nobody", "none", "neither", "nor", "nowhere",
                "without",
            ]
            .contains(w)
                || w.ends_with("n't")
        })
        .count()
}
fn number_word(w: &str) -> Option<f64> {
    let small = [
        "zero",
        "one",
        "two",
        "three",
        "four",
        "five",
        "six",
        "seven",
        "eight",
        "nine",
        "ten",
        "eleven",
        "twelve",
        "thirteen",
        "fourteen",
        "fifteen",
        "sixteen",
        "seventeen",
        "eighteen",
        "nineteen",
    ];
    small
        .iter()
        .position(|x| *x == w)
        .map(|i| i as f64)
        .or_else(|| match w {
            "twenty" => Some(20.),
            "thirty" => Some(30.),
            "forty" => Some(40.),
            "fifty" => Some(50.),
            "sixty" => Some(60.),
            "seventy" => Some(70.),
            "eighty" => Some(80.),
            "ninety" => Some(90.),
            "hundred" => Some(100.),
            "thousand" => Some(1000.),
            "million" => Some(1000000.),
            _ => None,
        })
}
pub(super) fn numbers(text: &str) -> Vec<f64> {
    fn flush(spoken: &mut Vec<String>, values: &mut Vec<f64>) {
        if spoken.len() >= 2
            && spoken
                .iter()
                .all(|w| w == "oh" || number_word(w).is_some_and(|n| n < 10.))
        {
            let digits = spoken
                .iter()
                .map(|w| number_word(w).unwrap_or(0.) as u8)
                .map(|v| char::from(b'0' + v))
                .collect::<String>();
            if let Ok(n) = digits.parse() {
                values.push(n)
            }
        } else {
            let (mut total, mut current, mut started) = (0., 0., false);
            for w in spoken.iter() {
                let Some(v) = number_word(w) else { continue };
                let small = current % 100.;
                let closes = if v == 100. {
                    started && small == 0. && current > 0.
                } else if v >= 1000. {
                    false
                } else {
                    started && !(small == 0. || (v < 10. && small >= 20. && small % 10. == 0.))
                };
                if closes {
                    values.push(total + current);
                    total = 0.;
                    current = 0.;
                }
                if v == 100. {
                    current = (current - current % 100.) + (current % 100.).max(1.) * 100.;
                } else if v >= 1000. {
                    total += current.max(1.) * v;
                    current = 0.;
                } else {
                    current += v;
                }
                started = true;
            }
            if started {
                values.push(total + current)
            }
        }
        spoken.clear();
    }
    // Cleanup's number guard ignores protected snippet markers and thousands separators.
    let bare = regex::Regex::new(r"\x{27e6}[^\x{27e7}]*\x{27e7}")
        .unwrap()
        .replace_all(text, " ")
        .to_lowercase();
    let bare = fancy_regex::Regex::new(r"(?<=\d),(?=\d{3}\b)")
        .unwrap()
        .replace_all(&bare, "");
    let mut values = vec![];
    let mut spoken = vec![];
    for t in bare
        .split(|c: char| !c.is_alphanumeric() && c != '.')
        .map(|t| t.trim_matches('.'))
        .filter(|t| !t.is_empty())
    {
        if number_word(t).is_some() || ((t == "and" || t == "oh") && !spoken.is_empty()) {
            spoken.push(t.to_owned());
            continue;
        }
        flush(&mut spoken, &mut values);
        if t.starts_with(|c: char| c.is_numeric()) {
            if let Ok(n) = t
                .chars()
                .take_while(|c| c.is_numeric() || *c == '.')
                .collect::<String>()
                .parse()
            {
                values.push(n)
            }
        }
    }
    flush(&mut spoken, &mut values);
    values.sort_by(f64::total_cmp);
    values
}
pub fn envelope(samples: &[f32]) -> Vec<f32> {
    samples
        .chunks(160)
        .map(|c| (c.iter().map(|v| v * v).sum::<f32>() / c.len() as f32).sqrt())
        .collect()
}
pub fn correlation(a: &[f32], at: f64, b: &[f32], bt: f64) -> Option<f64> {
    let shift = ((at - bt) * 100.).round() as isize;
    let mut best: Option<f64> = None;
    for lag in -20..=80 {
        let pairs: Vec<_> = a
            .iter()
            .enumerate()
            .filter_map(|(i, v)| {
                let j = i as isize + shift - lag;
                if j >= 0 {
                    b.get(j as usize).map(|w| (*v as f64, *w as f64))
                } else {
                    None
                }
            })
            .collect();
        if pairs.len() < 50 {
            continue;
        }
        let n = pairs.len() as f64;
        let ma = pairs.iter().map(|p| p.0).sum::<f64>() / n;
        let mb = pairs.iter().map(|p| p.1).sum::<f64>() / n;
        let (mut cov, mut va, mut vb) = (0., 0., 0.);
        for (a, b) in pairs {
            cov += (a - ma) * (b - mb);
            va += (a - ma).powi(2);
            vb += (b - mb).powi(2)
        }
        if va > 1e-12 && vb > 1e-12 {
            let v = cov / (va * vb).sqrt();
            best = Some(best.unwrap_or(-1.).max(v))
        }
    }
    best
}
pub fn mask(
    u: &super::Utterance,
    ranges: &[(f64, f64)],
    open: Option<f64>,
) -> Vec<super::Utterance> {
    let mut cuts: Vec<_> = ranges
        .iter()
        .map(|(a, b)| (a - 0.5, b + 0.3))
        .chain(open.map(|a| (a - 0.5, f64::INFINITY)))
        .filter(|(a, b)| *b > u.start && *a < u.end)
        .collect();
    if cuts.is_empty() {
        return vec![u.clone()];
    }
    cuts.sort_by(|a, b| a.0.total_cmp(&b.0));
    let mut kept = vec![];
    let mut cursor = u.start;
    for (a, b) in cuts {
        if a > cursor {
            kept.push((cursor, a.min(u.end)))
        }
        cursor = cursor.max(b)
    }
    if cursor < u.end {
        kept.push((cursor, u.end))
    }
    kept.into_iter()
        .filter_map(|(start, end)| {
            let first = (((start - u.start) * 16000.).round() as usize).min(u.samples.len());
            let last = (((end - u.start) * 16000.).round() as usize)
                .min(u.samples.len())
                .max(first);
            (last - first >= 8000).then(|| super::Utterance {
                samples: u.samples[first..last].to_vec(),
                start,
                end,
            })
        })
        .collect()
}

/// Names for the executable catalog used by detection; executable IDs remain stable in records.
pub fn app_name(exe: &str) -> &str {
    match exe {
        "chrome.exe" => "Google Chrome", "msedge.exe" => "Microsoft Edge",
        "brave.exe" => "Brave", "firefox.exe" => "Firefox", "comet.exe" => "Comet",
        _ => SERVICES.iter().find(|s| s.executables.contains(&exe)).map(|s| s.name).unwrap_or(exe),
    }
}
