//! What the controllers here share: the keys that they keep for themselves (ADR 0029), and the
//! diagnoses that they open and end. And how a system comes to a value that a step names.

use crate::cluster::{FIELD, SYSTEM};
use ng_apitypes::SecretValue;
use ng_control::{Answer, Decision, DecisionRow, Make, Seen, Took, View, id_text, parse_id, rev_text, time_ms};
use ng_decide::certificates::{Key, Version};
use ng_model::Read;
use ng_secrets::{NoValue, Secrets};
use serde_json::{Map, Value as Json, json};

/// A key of a controller's own, as its view has it.
pub(crate) struct Own<'v> {
    pub name: String,
    pub row: Option<&'v Seen>,
    pub key: Key,
    /// The last step with its newest version, if the authority answered.
    pub took: Option<&'v Took>,
}

impl<'v> Own<'v> {
    /// `domain`: what the steps have the key certified for, if they do.
    pub fn of(v: &'v View<'_>, controller: &str, name: String, domain: Option<&str>) -> Own<'v> {
        let row = v.all("secret").iter().find(|s| s.name == name);
        let versions = || row.and_then(|s| s.value("versions").as_array()).into_iter().flatten();
        let by = format!("controller:{controller}");
        let newest = versions().max_by_key(|e| e["n"].as_i64()).filter(|e| e["destroyed_at"].as_str().is_none_or(str::is_empty));
        let same = |t: &&Took, e: &Json| t.step["secret"].as_str() == row.map(|s| id_text(s.id)).as_deref() && t.step["version"] == e["n"] && t.step["domain"].as_str() == domain;
        let took = newest.and_then(|e| v.took(SYSTEM).filter(|t| t.unanswered().is_none() && same(t, e)));
        let look = took.and_then(|t| if t.said["here"] == true { Some((t.at, true)) } else { t.said["lost"].is_string().then_some((t.at, false)) });
        let version = |e: &Json| {
            let n = e["n"].as_i64()?;
            let before = versions().filter(|e| e["n"].as_i64().is_some_and(|other| other < n)).max_by_key(|e| e["n"].as_i64());
            Some(Version { n, before: before.and_then(|e| time_ms(e["at"].as_str()?)), look })
        };
        Own { key: Key { newest: newest.and_then(version), taken: versions().any(|e| e["by"] != by.as_str()) }, name, row, took }
    }

    /// The step that looks for its newest version.
    pub fn step(&self, mut more: Json) -> Json {
        more["secret"] = json!(self.row.map(|s| id_text(s.id)));
        more["version"] = json!(self.key.newest.map(|v| v.n));
        more
    }

    /// The next version. Those before it are over, but for one that is still served.
    pub fn next(&self, make: Make, serves: Option<i64>) -> ng_control::Own {
        ng_control::Own { name: self.name.clone(), field: FIELD.into(), make, used: serves.and_then(|n| u64::try_from(n).ok()).into_iter().collect() }
    }

    pub fn taken(&self) -> String {
        format!("the secret {} of the root tenant was written by a person, and the cluster keeps a key of its own under that name", self.name)
    }
}

/// The rows by which an object's diagnoses come to say what is so.
pub(crate) struct Told<'v> {
    v: &'v View<'v>,
    rows: Vec<DecisionRow>,
    reads: Vec<Read>,
}

impl<'v> Told<'v> {
    pub fn new(v: &'v View<'v>) -> Told<'v> {
        Told { v, rows: Vec::new(), reads: Vec::new() }
    }

    /// Has a diagnosis open with these facts, or with none ended. One of an object that is deleted goes.
    pub fn is(&mut self, code: &str, facts: Option<Json>) {
        let (v, o) = (self.v, self.v.object());
        let row = v.its("diagnosis").find(|d| d.text("code") == code);
        let open = row.is_some_and(|d| d.text("state") == "open");
        let is = match (row, &facts) {
            (Some(d), _) if !o.live() => DecisionRow::End { id: d.id, prev: d.rev },
            (Some(d), Some(f)) if !open || d.value("facts") != f => {
                DecisionRow::Update { id: d.id, prev: d.rev, fields: object(json!({"target_rev": rev_text(o.rev), "state": "open", "facts": f, "end_reason": null})) }
            }
            (Some(d), None) if open => DecisionRow::Update { id: d.id, prev: d.rev, fields: object(json!({"state": "ended", "end_reason": "lifted"})) },
            (None, Some(f)) if o.live() => {
                let fields = json!({"target": id_text(o.id), "code": code, "target_rev": rev_text(o.rev), "state": "open", "facts": f});
                let id = v.fresh(u8::try_from(self.rows.len()).unwrap_or(u8::MAX));
                DecisionRow::Insert { id, kind: "diagnosis".into(), name: format!("{}/{}", o.name, code.to_lowercase()), about: None, fields: object(fields) }
            }
            (Some(_) | None, _) => return,
        };
        self.rows.push(is);
        self.reads.extend(row.map(read));
    }

    /// None: they say it already.
    pub fn write(self, reason: &str) -> Option<Answer> {
        if self.rows.is_empty() {
            return None;
        }
        let reads = [read(self.v.object())].into_iter().chain(self.reads).collect();
        Some(Answer::Write(Decision { reason: reason.to_owned(), reads, rows: self.rows, own: Vec::new() }))
    }
}

/// What an open diagnosis of the object says is wrong, for as long as nothing newer is known.
pub(crate) fn still(v: &View<'_>, code: &str) -> Option<String> {
    v.its("diagnosis").find(|d| d.text("code") == code && d.text("state") == "open").and_then(|d| d.value("facts")["error"].as_str()).map(str::to_owned)
}

/// A field of the version of a secret that a step names. None: its value is not here.
pub(crate) async fn value(secrets: &Secrets, secret: &Json, version: &Json, field: &'static str) -> Result<Option<SecretValue>, String> {
    let (secret, version) = secret.as_str().and_then(parse_id).zip(version.as_u64()).ok_or("the step names no version of a secret")?;
    let secrets = secrets.clone();
    let read = tokio::task::spawn_blocking(move || secrets.delivered(secret, version));
    match read.await.map_err(|_| "the read of a secret came to a fault in its code")? {
        Ok(fields) => Ok(fields.into_iter().find(|f| f.name == field).map(|f| f.value)),
        Err(NoValue::Missing | NoValue::Failed(_)) => Ok(None),
    }
}

/// Another's words, on one line and no longer than a diagnosis can have them.
pub(crate) fn clipped(words: &str) -> String {
    const MOST: usize = 600;
    let line: String = words.chars().map(|c| if c.is_control() { ' ' } else { c }).collect();
    if line.len() > MOST { format!("{} ...", &line[..line.floor_char_boundary(MOST)]) } else { line }
}

pub(crate) fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

pub(crate) fn read(o: &Seen) -> Read {
    Read { id: o.id, rev: o.rev }
}

pub(crate) fn object(j: Json) -> Map<String, Json> {
    if let Json::Object(m) = j { m } else { Map::new() }
}
