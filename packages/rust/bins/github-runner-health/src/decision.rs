use crate::sample::{Sample, Unit};
use std::collections::HashMap;

#[derive(Debug, PartialEq)]
pub enum Decision {
    Warn(String),
    Healthy,
    Wait,
    Listener,
    Recover,
}

#[derive(Default)]
struct Starts {
    latest: u64,
    changes: usize,
}

pub struct Observation {
    deadline: u64,
    window: u64,
    starts: HashMap<String, Starts>,
}

impl Observation {
    pub fn new(now: u64, window: u64) -> Self {
        Self {
            deadline: now + window,
            window,
            starts: HashMap::new(),
        }
    }

    pub fn observe(&mut self, sample: Sample, now: u64) -> Decision {
        let units = match sample {
            Ok(units) => units,
            Err(reason) => return Decision::Warn(reason),
        };
        let cutoff = now.saturating_sub(self.window) * 1_000_000;
        let active = |u: &Unit| u.state == "active";
        let stable = units
            .iter()
            .any(|u| active(u) && u.entered > 0 && u.entered <= cutoff);
        let recent = units
            .iter()
            .any(|u| u.retries > 0 && u.started > 0 && u.started >= cutoff);
        let down = units
            .iter()
            .all(|u| matches!(u.state.as_str(), "failed" | "activating"));
        if stable || (!down && !recent) {
            return Decision::Healthy;
        }
        let listening = units.iter().any(active);
        let failed = units.iter().any(|u| u.state == "failed" || !u.success);
        if !listening && (!down || failed) {
            return Decision::Recover;
        }
        self.record(&units);
        if now < self.deadline {
            Decision::Wait
        } else if listening && self.starts.values().all(|s| s.changes < 2) {
            Decision::Listener
        } else {
            Decision::Recover
        }
    }

    fn record(&mut self, units: &[Unit]) {
        for unit in units {
            let starts = self.starts.entry(unit.id.clone()).or_default();
            if unit.started > starts.latest {
                // The first positive timestamp establishes the baseline.
                starts.changes += usize::from(starts.latest > 0);
                starts.latest = unit.started;
            }
        }
    }
}

pub fn cooling_down(now: i64, last_attempt: Option<i64>, cooldown: i64) -> bool {
    last_attempt.is_some_and(|last| now - last < cooldown)
}
