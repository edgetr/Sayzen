//! Calendar matching follows AssistantSchedule: first repeated time, next valid time across a DST gap.
use super::{invalid, text};
use crate::engine::error::CommandError;
use chrono::{DateTime, Datelike, Duration, LocalResult, NaiveTime, TimeZone, Utc};
use chrono_tz::Tz;
use serde_json::{json, Value};

pub fn iso(at: DateTime<Utc>) -> String {
    at.to_rfc3339_opts(chrono::SecondsFormat::Secs, true)
}
pub fn date(value: &Value) -> Option<DateTime<Utc>> {
    DateTime::parse_from_rfc3339(value.as_str()?)
        .ok()
        .map(|v| v.with_timezone(&Utc))
}
pub fn zone() -> Tz {
    iana_time_zone::get_timezone()
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(chrono_tz::UTC)
}

#[derive(Clone, Debug, PartialEq)]
pub enum Repeat {
    Daily {
        hour: u32,
        minute: u32,
        weekdays: Vec<u32>,
    },
    Interval(i64),
    Once(DateTime<Utc>),
}
impl Repeat {
    pub fn parse(v: &Value) -> Result<Self, CommandError> {
        match text(v, "kind") {
            "daily" | "weekly" | "weekdays" => {
                let parts: Vec<_> = text(v, "time")
                    .split(':')
                    .filter_map(|p| p.parse::<u32>().ok())
                    .collect();
                if parts.len() != 2 || parts[0] > 23 || parts[1] > 59 {
                    return Err(invalid("Give the time as HH:MM."));
                }
                let mut days: Vec<u32> = v["weekdays"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter_map(|v| v.as_u64().map(|n| n as u32))
                    .collect();
                if text(v, "kind") == "weekdays" && days.is_empty() {
                    days = vec![2, 3, 4, 5, 6];
                }
                if days.iter().any(|d| !(1..=7).contains(d)) {
                    return Err(invalid("Weekdays are 1 (Sunday) to 7 (Saturday)."));
                }
                days.sort();
                days.dedup();
                Ok(Self::Daily {
                    hour: parts[0],
                    minute: parts[1],
                    weekdays: days,
                })
            }
            "interval" => match v["minutes"].as_i64() {
                Some(n) if (15..=10080).contains(&n) => Ok(Self::Interval(n)),
                _ => Err(invalid("Repeat at most every 15 minutes.")),
            },
            "once" => date(&v["at"])
                .map(Self::Once)
                .ok_or_else(|| invalid("Give the moment as an ISO 8601 date.")),
            "" => Err(invalid("Say when it runs.")),
            _ => Err(invalid(
                "A schedule repeats daily, every so many minutes, or once.",
            )),
        }
    }
    pub fn payload(&self) -> Value {
        match self {
            Self::Daily {
                hour,
                minute,
                weekdays,
            } => {
                json!({"kind":"daily","time":format!("{hour:02}:{minute:02}"),"weekdays":weekdays})
            }
            Self::Interval(n) => json!({"kind":"interval","minutes":n}),
            Self::Once(at) => json!({"kind":"once","at":iso(*at)}),
        }
    }
    pub fn next(&self, after: DateTime<Utc>, tz: Tz) -> Option<DateTime<Utc>> {
        match self {
            Self::Once(at) => (*at > after).then_some(*at),
            Self::Interval(n) => after.checked_add_signed(Duration::minutes((*n).max(15))),
            Self::Daily {
                hour,
                minute,
                weekdays,
            } => {
                let local = after.with_timezone(&tz).date_naive();
                for offset in 0..=8 {
                    let day = local.checked_add_signed(Duration::days(offset))?;
                    if !weekdays.is_empty()
                        && !weekdays.contains(&day.weekday().number_from_sunday())
                    {
                        continue;
                    }
                    let mut candidate = day.and_time(NaiveTime::from_hms_opt(*hour, *minute, 0)?);
                    // Calendar.nextTime moves a nonexistent wall time to the end of the gap.
                    for _ in 0..=180 {
                        let found = match tz.from_local_datetime(&candidate) {
                            LocalResult::Single(at) => Some(at),
                            LocalResult::Ambiguous(first, _) => Some(first),
                            LocalResult::None => None,
                        };
                        if let Some(at) = found {
                            let at = at.with_timezone(&Utc);
                            if at > after {
                                return Some(at);
                            }
                            break;
                        }
                        candidate = candidate.checked_add_signed(Duration::minutes(1))?;
                    }
                }
                None
            }
        }
    }
}

#[derive(Clone)]
pub struct Schedule {
    pub id: String,
    pub title: String,
    pub prompt: String,
    pub repeats: Repeat,
    pub enabled: bool,
    pub created: DateTime<Utc>,
    pub last: Option<DateTime<Utc>>,
    pub outcome: Option<String>,
    pub result: Option<String>,
}
impl Schedule {
    pub fn parse(v: &Value) -> Result<Self, CommandError> {
        let prompt = text(v, "prompt").trim();
        let title = text(v, "title").trim();
        if prompt.is_empty() || prompt.chars().count() > 4000 {
            return Err(invalid("Say what to do, in at most 4000 characters."));
        }
        Ok(Self {
            id: v["id"]
                .as_str()
                .map(str::to_owned)
                .unwrap_or_else(|| uuid::Uuid::new_v4().to_string()),
            title: if title.is_empty() { prompt } else { title }
                .chars()
                .take(80)
                .collect(),
            prompt: prompt.into(),
            repeats: Repeat::parse(&v["repeat"])?,
            enabled: v["enabled"].as_bool().unwrap_or(true),
            created: date(&v["createdAt"]).unwrap_or_else(Utc::now),
            last: date(&v["lastRunAt"]),
            outcome: v["lastOutcome"].as_str().map(str::to_owned),
            result: v["lastResult"].as_str().map(str::to_owned),
        })
    }
    pub fn due(&self, now: DateTime<Utc>, tz: Tz) -> Option<DateTime<Utc>> {
        if !self.enabled {
            return None;
        }
        let since = self.last.unwrap_or(self.created);
        if let Repeat::Interval(n) = self.repeats {
            let step = n.max(15) * 60;
            let passed = (now - since).num_seconds().div_euclid(step);
            return (passed >= 1).then(|| since + Duration::seconds(passed * step));
        }
        let mut latest = self.repeats.next(since, tz)?;
        if latest > now {
            return None;
        }
        for _ in 0..400 {
            match self.repeats.next(latest, tz) {
                Some(next) if next <= now => latest = next,
                _ => break,
            }
        }
        Some(latest)
    }
    pub fn upcoming(&self, now: DateTime<Utc>, tz: Tz) -> Option<DateTime<Utc>> {
        if !self.enabled {
            return None;
        }
        if let Repeat::Interval(n) = self.repeats {
            return Some(
                (self.last.unwrap_or(self.created) + Duration::minutes(n.max(15))).max(now),
            );
        }
        if self
            .due(now, tz)
            .is_some_and(|d| (now - d).num_seconds() <= 21600)
        {
            return Some(now);
        }
        self.repeats.next(now, tz)
    }
    pub fn payload(&self, now: DateTime<Utc>, tz: Tz) -> Value {
        json!({"id":self.id,"title":self.title,"prompt":self.prompt,"repeat":self.repeats.payload(),"enabled":self.enabled,"createdAt":iso(self.created),"lastRunAt":self.last.map(iso),"lastOutcome":self.outcome,"lastResult":self.result,"nextRunAt":self.upcoming(now,tz).map(iso)})
    }
}
