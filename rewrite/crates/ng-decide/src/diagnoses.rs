//! controller:diagnoses: why a workload does not run, as a code with its figures. B1 has two: its
//! image cannot be had (R0101), and its process ends before it was ever ready (R0102). One is open
//! at a time. It is written when it opens and when it ends, and not again for each try.

use alloc::collections::BTreeMap;
use alloc::format;
use alloc::string::{String, ToString};

#[derive(Clone, Debug)]
pub struct View {
    pub name: String,
    /// False once it is deleted.
    pub live: bool,
    pub image: String,
    /// The workload's revision that the current generation runs. None: nothing is placed.
    pub runs_rev: Option<String>,
    pub open: Option<Open>,
    /// In a backoff: the end that led to it.
    pub ended: Option<Ended>,
    /// What the instance's node says of the current generation. None: it has not been heard.
    pub seen: Option<Seen>,
}

#[derive(Clone, Debug)]
pub struct Open {
    pub code: String,
    /// The revision it is about.
    pub rev: String,
}

#[derive(Clone, Debug)]
pub struct Ended {
    /// The exit code, or 128 and the signal. None: it is not known.
    pub code: Option<i64>,
    pub ran_ms: i64,
    pub was_ready: bool,
}

#[derive(Clone, Debug)]
pub enum Seen {
    Ready,
    NotReady,
    /// Its image cannot be had, and what the node's tool said.
    NoImage { error: String },
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Answer {
    Nothing(String),
    Open { code: &'static str, facts: BTreeMap<String, String>, why: String },
    /// The open one ends, for the reason its field `end_reason` has.
    End { reason: &'static str, why: String },
    /// The workload is gone, and so is all that was said of it.
    Forget(String),
}

fn cause(v: &View) -> Option<(&'static str, BTreeMap<String, String>)> {
    let mut facts = BTreeMap::new();
    facts.insert("workload".to_string(), v.name.clone());
    match (&v.seen, &v.ended) {
        (Some(Seen::NoImage { error }), _) => {
            facts.insert("image".to_string(), v.image.clone());
            facts.insert("error".to_string(), error.clone());
            Some(("R0101", facts))
        }
        (_, Some(Ended { code: Some(code), ran_ms, was_ready: false })) => {
            facts.insert("code".to_string(), code.to_string());
            facts.insert("ran".to_string(), ran_ms.to_string());
            Some(("R0102", facts))
        }
        (_, _) => None,
    }
}

pub fn decide(v: &View) -> Answer {
    if !v.live {
        return Answer::Forget(format!("{} is deleted", v.name));
    }
    match (cause(v), &v.open) {
        (Some((code, _)), Some(open)) if open.code == code && v.runs_rev.as_ref() == Some(&open.rev) => {
            Answer::Nothing(format!("{}: {code} is open, and still so", v.name))
        }
        (Some((code, _)), Some(open)) => Answer::End { reason: "replaced", why: format!("{}: {code} is in place of {}", v.name, open.code) },
        (Some((code, facts)), None) => Answer::Open { code, facts, why: format!("{}: {code}", v.name) },
        (None, None) => Answer::Nothing(format!("{}: nothing is known to be wrong", v.name)),
        (None, Some(open)) => match v.seen {
            Some(Seen::Ready) => Answer::End { reason: "ready", why: format!("{} is ready", v.name) },
            Some(Seen::NotReady | Seen::NoImage { .. }) | None if v.runs_rev.as_ref().is_some_and(|r| *r != open.rev) => {
                Answer::End { reason: "replaced", why: format!("{}: another revision runs", v.name) }
            }
            Some(Seen::NotReady | Seen::NoImage { .. }) | None => Answer::Nothing(format!("{}: {} stays open until it is ready", v.name, open.code)),
        },
    }
}
