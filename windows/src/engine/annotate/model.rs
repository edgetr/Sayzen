//! Pure ink and frame selection rules, shared with Annotate.swift.
use serde::{Deserialize, Serialize};
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Point {
    pub x: f64,
    pub y: f64,
    pub t: f64,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Stroke {
    pub points: Vec<Point>,
}
impl Stroke {
    pub fn start(&self) -> f64 {
        self.points.first().map_or(0., |p| p.t)
    }
    pub fn end(&self) -> f64 {
        self.points.last().map_or(0., |p| p.t)
    }
    pub fn opacity(&self, now: f64) -> f64 {
        (1. - (now - self.end() - 1.6) / 0.7).clamp(0., 1.)
    }
}
pub fn in_frame(strokes: &[Stroke], time: f64) -> Vec<Stroke> {
    strokes
        .iter()
        .filter(|s| s.start() <= time && time - s.end() <= 6.)
        .filter_map(|s| {
            let points: Vec<_> = s.points.iter().filter(|p| p.t <= time).cloned().collect();
            (!points.is_empty()).then_some(Stroke { points })
        })
        .collect()
}
pub fn marks(strokes: &[Stroke]) -> Vec<(f64, f64)> {
    let mut sorted: Vec<_> = strokes.iter().filter(|s| !s.points.is_empty()).collect();
    sorted.sort_by(|a, b| a.start().total_cmp(&b.start()));
    let mut out: Vec<(f64, f64)> = vec![];
    for s in sorted {
        if let Some(last) = out.last_mut().filter(|m| s.start() - m.1 <= 1.4) {
            last.1 = last.1.max(s.end())
        } else {
            out.push((s.start(), s.end()))
        }
    }
    out
}
pub fn distance(a: &[u8], b: &[u8]) -> f64 {
    if a.is_empty() || a.len() != b.len() {
        1.
    } else {
        a.iter()
            .zip(b)
            .map(|(a, b)| a.abs_diff(*b) as f64)
            .sum::<f64>()
            / a.len() as f64
            / 255.
    }
}
#[derive(Default)]
pub struct Keeper {
    last: Option<(f64, Vec<u8>)>,
    pub ink: bool,
}
impl Keeper {
    pub fn decide(&mut self, time: f64, signature: Vec<u8>) -> Option<(&'static str, f64)> {
        let (reason, change) = if let Some((t, s)) = &self.last {
            let d = distance(s, &signature);
            (
                if self.ink {
                    "ink"
                } else if d >= 0.035 {
                    "change"
                } else if time - t >= 8. {
                    "interval"
                } else {
                    return None;
                },
                d,
            )
        } else {
            ("start", 1.)
        };
        self.last = Some((time, signature));
        self.ink = false;
        Some((reason, change))
    }
}
#[derive(Clone, Debug, PartialEq)]
pub struct Keyframe {
    pub time: f64,
    pub reason: &'static str,
}
pub fn select(
    frames: &[(f64, f64)],
    marks: &[(f64, f64)],
    speech: &[(f64, f64)],
    duration: f64,
    maximum: usize,
) -> Vec<Keyframe> {
    if maximum == 0 {
        return vec![];
    }
    let mut c: Vec<(Keyframe, u8, f64)> = marks
        .iter()
        .map(|(s, e)| {
            (
                Keyframe {
                    time: duration.min(e + 0.3),
                    reason: "ink",
                },
                3,
                e - s,
            )
        })
        .collect();
    c.extend(
        frames
            .iter()
            .skip(1)
            .filter(|(_, d)| *d >= 0.06)
            .map(|(t, d)| {
                (
                    Keyframe {
                        time: *t,
                        reason: "change",
                    },
                    2,
                    *d,
                )
            }),
    );
    let mut speech = speech.to_vec();
    speech.sort_by(|a, b| a.0.total_cmp(&b.0));
    for (i, (s, e)) in speech.iter().enumerate() {
        if speech.get(i + 1).map_or(duration, |p| p.0) - e >= 0.6 {
            c.push((
                Keyframe {
                    time: duration.min(*e),
                    reason: "pause",
                },
                1,
                e - s,
            ))
        }
    }
    c.sort_by(|a, b| a.0.time.total_cmp(&b.0.time));
    let mut merged: Vec<(Keyframe, u8, f64)> = vec![];
    for x in c {
        if let Some(m) = merged
            .iter_mut()
            .rev()
            .find(|m| (m.0.time - x.0.time).abs() < 1.5)
        {
            if x.1 > m.1 || (x.1 == m.1 && x.2 > m.2) {
                *m = x
            }
        } else {
            merged.push(x)
        }
    }
    let mut out = vec![];
    for rank in [3, 2, 1] {
        let kind: Vec<_> = merged.iter().filter(|m| m.1 == rank).collect();
        let count = (maximum - out.len()).min(kind.len());
        for i in 0..count {
            let index = if count == kind.len() {
                i
            } else if count == 1 {
                kind.len() / 2
            } else {
                (i as f64 * (kind.len() - 1) as f64 / (count - 1) as f64).round() as usize
            };
            out.push(kind[index].0.clone())
        }
    }
    if out.is_empty() && !frames.is_empty() {
        out.push(Keyframe {
            time: (duration - 0.5).max(0.).min(duration),
            reason: "end",
        })
    }
    out.sort_by(|a, b| a.time.total_cmp(&b.time));
    out
}
pub fn clock(seconds: f64) -> String {
    let n = seconds.max(0.) as u64;
    format!("{}:{:02}", n / 60, n % 60)
}
