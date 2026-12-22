//! The Rust half of scripts/twin.sh. It reads the inputs of each case the Go half printed, one
//! line each on standard input, builds the view, the observations and the due times as values,
//! asks `ng_decide::outcomes::decide`, and prints the line again with what it said, in the form
//! the Go half prints. This program is the runtime's stand-in: it is the one that resolves an
//! instance's placement, and it fails on input it cannot read.
//!
//!     cut -f1 go.txt | twin > rust.txt
//!
//! A line is space-separated `key=v1,v2,...` tokens; a value has `+` for a space and `%XX` for
//! `%`, `+`, `,`, `=` and any byte outside printable ASCII.

use std::collections::BTreeMap;
use std::io::{self, BufRead, BufWriter, Write};
use std::process::ExitCode;

use ng_decide::json;
use ng_decide::outcomes::{
    Answer, Decision, Diagnosis, Fact, Hold, Instance, Object, Observed, OutcomeRow, Report, Rev, Said, State, Times,
    Timing, View, Wait, decide,
};

fn unesc(s: &str) -> Result<String, String> {
    let b = s.as_bytes();
    let mut out = Vec::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        match b[i] {
            b'+' => out.push(b' '),
            b'%' => {
                let hex = s.get(i + 1..i + 3).ok_or_else(|| format!("a cut escape in {s:?}"))?;
                out.push(u8::from_str_radix(hex, 16).map_err(|e| format!("{hex:?}: {e}"))?);
                i += 2;
            }
            c => out.push(c),
        }
        i += 1;
    }
    String::from_utf8(out).map_err(|e| format!("{s:?}: {e}"))
}

fn esc(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for &c in s.as_bytes() {
        match c {
            b' ' => out.push('+'),
            b'%' | b'+' | b',' | b'=' | 0..=0x1f | 0x7f..=0xff => out.push_str(&format!("%{c:02X}")),
            c => out.push(char::from(c)),
        }
    }
    out
}

fn tok(key: &str, vals: &[&str]) -> String {
    let vals: Vec<String> = vals.iter().map(|v| esc(v)).collect();
    format!("{key}={}", vals.join(","))
}

fn num<T: std::str::FromStr>(s: &str) -> Result<T, String> {
    s.parse().map_err(|_| format!("not a number: {s:?}"))
}

fn rev(s: &str) -> Result<Rev, String> {
    let (g, n) = s.split_once('.').ok_or_else(|| format!("not a revision: {s:?}"))?;
    Ok(Rev { generation: num(g)?, n: num(n)? })
}

fn state(s: &str) -> Result<State, String> {
    match s {
        "live" => Ok(State::Live),
        "retiring" => Ok(State::Retiring),
        "retired" => Ok(State::Retired),
        _ => Err(format!("not a state: {s:?}")),
    }
}

fn fact(tag: &str, val: &str) -> Result<Fact, String> {
    match tag {
        "a" => Ok(Fact::Absent),
        "i" => Ok(Fact::Int(num(val)?)),
        "s" => Ok(Fact::Str(val.to_string())),
        "j" => Ok(Fact::Json(val.to_string())),
        _ => Err(format!("not a fact tag: {tag:?}")),
    }
}

fn want<'a>(v: &'a [String], n: usize, key: &str) -> Result<&'a [String], String> {
    if v.len() == n { Ok(v) } else { Err(format!("{key}= has {} values, wants {n}", v.len())) }
}

struct Case {
    view: View,
    observed: Observed,
    times: Times,
}

fn read(line: &str) -> Result<Case, String> {
    let mut object = None;
    let mut timing = None;
    let mut now = None;
    let mut readiness = Report::default();
    let mut history = Vec::new();
    let mut outcomes = Vec::new();
    let mut instances: Vec<(Instance, String)> = Vec::new();
    let mut placements: BTreeMap<String, Vec<(String, Fact)>> = BTreeMap::new();
    let mut wfacts = Vec::new();
    let mut diagnoses: Vec<Diagnosis> = Vec::new();
    let mut holds = Vec::new();
    for t in line.split(' ') {
        let (key, rest) = t.split_once('=').ok_or_else(|| format!("not a token: {t:?}"))?;
        let v = rest.split(',').map(unesc).collect::<Result<Vec<_>, _>>()?;
        match key {
            "case" => {}
            "t" => {
                let v = want(&v, 5, key)?;
                timing = Some(Timing {
                    settle: num(&v[0])?,
                    progress_deadline: num(&v[1])?,
                    ping: num(&v[2])?,
                    expiry: num(&v[3])?,
                    reconnect_cap: num(&v[4])?,
                });
            }
            "obj" => {
                let v = want(&v, 7, key)?;
                object = Some(Object {
                    id: v[0].clone(),
                    name: v[1].clone(),
                    rev: rev(&v[2])?,
                    changeset: v[3].clone(),
                    state: state(&v[4])?,
                    workload: v[5] == "1",
                    hold: v[6].clone(),
                    facts: Vec::new(),
                });
            }
            "wf" => {
                let v = want(&v, 3, key)?;
                wfacts.push((v[0].clone(), fact(&v[1], &v[2])?));
            }
            "hist" => history.push(want(&v, 1, key)?[0].clone()),
            "out" => {
                let v = want(&v, 7, key)?;
                outcomes.push(OutcomeRow {
                    changeset: v[0].clone(),
                    id: v[1].clone(),
                    rev: rev(&v[2])?,
                    target: v[3].clone(),
                    state: v[4].clone(),
                    target_rev: v[5].clone(),
                    made_ms: num(&v[6])?,
                });
            }
            "pl" => {
                placements.insert(want(&v, 1, key)?[0].clone(), Vec::new());
            }
            "pf" => {
                let v = want(&v, 4, key)?;
                let f = fact(&v[2], &v[3])?;
                placements.get_mut(&v[0]).ok_or_else(|| format!("pf= before its pl=: {}", v[0]))?.push((v[1].clone(), f));
            }
            "inst" => {
                let v = want(&v, 10, key)?;
                instances.push((
                    Instance {
                        id: v[0].clone(),
                        name: v[1].clone(),
                        state: state(&v[2])?,
                        generation: num(&v[3])?,
                        phase: v[4].clone(),
                        node: v[5].clone(),
                        placement: Vec::new(),
                        end_code: v[7].clone(),
                        end_node: v[8].clone(),
                        end_session: v[9].clone(),
                    },
                    v[6].clone(),
                ));
            }
            "diag" => {
                let v = want(&v, 5, key)?;
                diagnoses.push(Diagnosis {
                    id: v[0].clone(),
                    state: v[2].clone(),
                    code: v[3].clone(),
                    target_rev: v[4].clone(),
                    facts: Vec::new(),
                });
            }
            "fact" => {
                let v = want(&v, 3, key)?;
                let d = diagnoses.iter_mut().find(|d| d.id == v[0]).ok_or_else(|| format!("fact= of no diag=: {}", v[0]))?;
                d.facts.push((v[1].clone(), v[2].clone()));
            }
            "hold" => {
                let v = want(&v, 7, key)?;
                holds.push(Hold {
                    kind: v[0].clone(),
                    name: v[1].clone(),
                    id: v[2].clone(),
                    tenant: v[3].clone(),
                    state: v[4].clone(),
                    through: v[5].clone(),
                    why: v[6].clone(),
                });
            }
            "health" => {
                let v = want(&v, 7, key)?;
                readiness = Report {
                    state: v[0].clone(),
                    node: v[1].clone(),
                    session: (num(&v[2])?, num(&v[3])?, num(&v[4])?),
                    seq: num(&v[5])?,
                    ready_for_ms: num(&v[6])?,
                };
            }
            "now" => {
                let v = want(&v, 2, key)?;
                now = Some((num(&v[0])?, num(&v[1])?));
            }
            _ => return Err(format!("unknown token {key}=")),
        }
    }
    let mut object = object.ok_or("no obj=")?;
    object.facts = wfacts;
    let timing = timing.ok_or("no t=")?;
    let (running, resume) = now.ok_or("no now=")?;
    // The runtime resolves each instance's placement before the call: a store read.
    let instances = instances
        .into_iter()
        .map(|(mut i, pl)| {
            i.placement = placements.get(&pl).cloned().ok_or_else(|| format!("instance {} names no pl= {pl}", i.id))?;
            Ok(i)
        })
        .collect::<Result<Vec<_>, String>>()?;
    Ok(Case {
        view: View { object, history, outcomes, instances, diagnoses, holds },
        observed: Observed { readiness },
        times: Times { running, resume, timing },
    })
}

fn decision(d: &Decision) -> String {
    let reason = d.reason.as_deref().map_or_else(|| String::from("-"), json::quoted);
    let evidence = d.evidence.as_ref().map_or_else(
        || String::from("-"),
        |m| {
            let mut s = String::new();
            json::map(m, &mut s);
            s
        },
    );
    tok("d", &[&d.outcome, &d.prev.to_string(), &json::quoted(d.state), &reason, &evidence, &d.why])
}

fn wait(w: &Wait) -> String {
    tok("due", &[&w.at.to_string(), w.kind, w.field, w.form, &w.reason])
}

fn said(s: &Said) -> String {
    let mut out = vec![tok("obs", &[if s.read_readiness { "1" } else { "0" }])];
    match &s.answer {
        Answer::Decide(ds, due) => {
            out.extend(ds.iter().map(decision));
            out.extend(due.iter().map(wait));
        }
        Answer::Nothing(why) => out.push(tok("idle", &[why])),
        Answer::Wait(ws) => out.extend(ws.iter().map(wait)),
    }
    out.join(" ")
}

fn main() -> ExitCode {
    let stdin = io::stdin();
    let mut out = BufWriter::new(io::stdout().lock());
    for (n, line) in stdin.lock().lines().enumerate() {
        let line = match line {
            Ok(l) => l,
            Err(e) => {
                eprintln!("twin: line {}: {e}", n + 1);
                return ExitCode::FAILURE;
            }
        };
        let input = line.split('\t').next().unwrap_or_default();
        let c = match read(input) {
            Ok(c) => c,
            Err(e) => {
                eprintln!("twin: line {}: {e}", n + 1);
                return ExitCode::FAILURE;
            }
        };
        let s = decide(&c.view, &c.observed, &c.times);
        if writeln!(out, "{input}\t{}", said(&s)).is_err() {
            return ExitCode::FAILURE;
        }
    }
    if out.flush().is_err() {
        return ExitCode::FAILURE;
    }
    ExitCode::SUCCESS
}
