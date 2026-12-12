//! Reads a store the Go build made, from its files only, and checks every entry against what the
//! Go build wrote and reports: checksums, payload hashes, the hash chain recomputed from chain(0),
//! the raftpb bytes encoded again, the payload JSON written again in Go's encoding, and, for each
//! changeset, the canonical diff recomputed and hashed (internal/entry/canonical.go).

use crate::pb;
use crate::seg::{self, Hash};
use serde_json::{Map, Value};
use std::collections::HashMap;
use std::io::Write;
use std::path::Path;

/// Go's encoding/json string escaping on top of serde_json's: <, >, & and U+2028, U+2029.
pub struct GoFmt;

impl serde_json::ser::Formatter for GoFmt {
    fn write_string_fragment<W: ?Sized + std::io::Write>(&mut self, w: &mut W, fragment: &str) -> std::io::Result<()> {
        let mut start = 0;
        for (i, ch) in fragment.char_indices() {
            let esc: Option<&[u8]> = match ch {
                '<' => Some(b"\\u003c"),
                '>' => Some(b"\\u003e"),
                '&' => Some(b"\\u0026"),
                '\u{2028}' => Some(b"\\u2028"),
                '\u{2029}' => Some(b"\\u2029"),
                _ => None,
            };
            if let Some(e) = esc {
                w.write_all(fragment[start..i].as_bytes())?;
                w.write_all(e)?;
                start = i + ch.len_utf8();
            }
        }
        w.write_all(fragment[start..].as_bytes())
    }
}

pub fn go_json(v: &Value) -> Vec<u8> {
    let mut out = Vec::new();
    let mut ser = serde_json::Serializer::with_formatter(&mut out, GoFmt);
    serde::Serialize::serialize(v, &mut ser).unwrap();
    out
}

/// An object with Go's map key order: sorted.
fn obj(mut kv: Vec<(&str, Value)>) -> Value {
    kv.sort_by(|a, b| a.0.cmp(b.0));
    let mut m = Map::new();
    for (k, v) in kv {
        m.insert(k.to_string(), v);
    }
    Value::Object(m)
}

#[derive(Clone)]
struct Kr {
    kind: String,
    name: String,
    class: String,
}

/// What the store already holds that a canonical diff names: kind revisions and tenant paths.
#[derive(Default)]
struct Names {
    krs: HashMap<String, Kr>,
    kind_names: HashMap<String, String>,
    tenants: HashMap<String, String>,
}

fn s(v: &Value, k: &str) -> String {
    v.get(k).and_then(|x| x.as_str()).unwrap_or("").to_string()
}

fn arr<'a>(v: &'a Value, k: &str) -> &'a [Value] {
    v.get(k).and_then(|x| x.as_array()).map(|a| a.as_slice()).unwrap_or(&[])
}

fn num(v: &Value, k: &str) -> u64 {
    v.get(k).and_then(|x| x.as_u64()).unwrap_or(0)
}

impl Names {
    fn learn(&mut self, e: &Value) {
        for kr in arr(e, "krs") {
            let k = Kr { kind: s(kr, "kind"), name: s(kr, "name"), class: s(kr, "class") };
            self.kind_names.insert(k.kind.clone(), k.name.clone());
            self.krs.insert(s(kr, "id"), k);
        }
        for r in arr(e, "rows") {
            let is_tenant = self.krs.get(&s(r, "kr")).is_some_and(|k| k.name == "tenant");
            if is_tenant && s(r, "op") == "insert" {
                let (id, t, n) = (s(r, "id"), s(r, "t"), s(r, "n"));
                let path = if id == t { n } else { format!("{}/{}", self.tenants.get(&t).cloned().unwrap_or_default(), n) };
                self.tenants.insert(id, path);
            }
        }
    }
}

const ZERO_ID: &str = "00000000-0000-0000-0000-000000000000";

/// canonical.go's Canonical, over the entry as JSON. Returns the diff's bytes, and how many
/// pairs of objects tie on (tenant, kind, name), where Go's unstable sort may order differently.
fn canonical(e: &Value, names: &Names) -> Result<(Vec<u8>, usize), String> {
    let mut new_ids: HashMap<String, String> = HashMap::new();
    let mut krs: HashMap<String, Kr> = HashMap::new();
    let mut kind_names: HashMap<String, String> = HashMap::new();
    for kr in arr(e, "krs") {
        new_ids.insert(s(kr, "id"), s(kr, "name"));
        let k = Kr { kind: s(kr, "kind"), name: s(kr, "name"), class: s(kr, "class") };
        kind_names.insert(k.kind.clone(), k.name.clone());
        krs.insert(s(kr, "id"), k);
    }
    for r in arr(e, "rows") {
        if s(r, "op") == "insert" {
            new_ids.insert(s(r, "id"), s(r, "n"));
        }
    }
    let kind_rev = |id: &str| -> Result<Kr, String> {
        krs.get(id).or_else(|| names.krs.get(id)).cloned().ok_or(format!("canonical diff: no kind revision {id}"))
    };
    let kind_name = |id: &str| -> Result<String, String> {
        kind_names.get(id).or_else(|| names.kind_names.get(id)).cloned().ok_or(format!("canonical diff: no kind {id}"))
    };
    let tenant_path = |id: &str| -> Result<String, String> {
        if let Some(p) = names.tenants.get(id) {
            return Ok(p.clone());
        }
        for r in arr(e, "rows") {
            let Ok(kr) = kind_rev(&s(r, "kr")) else { continue };
            if kr.name != "tenant" || s(r, "id") != id {
                continue;
            }
            if s(r, "t") == s(r, "id") {
                return Ok(s(r, "n"));
            }
            if let Some(p) = names.tenants.get(&s(r, "t")) {
                return Ok(format!("{p}/{}", s(r, "n")));
            }
        }
        Err(format!("canonical diff: no tenant {id}"))
    };
    let id_or_new = |id: &str| -> Value {
        if new_ids.contains_key(id) { Value::from("new") } else { Value::from(id) }
    };

    struct Obj {
        tenant: String,
        kind: String,
        name: String,
        m: Vec<(&'static str, Value)>,
        refs: Option<Vec<Value>>,
        has_refs: bool,
    }
    let mut objs: Vec<Obj> = Vec::new();
    let mut by_id: HashMap<String, usize> = HashMap::new();
    for r in arr(e, "rows") {
        let kr = kind_rev(&s(r, "kr"))?;
        if kr.class == "decision" || s(r, "op") == "tombstone" {
            continue;
        }
        let tp = tenant_path(&s(r, "t"))?;
        let mut fields: Vec<(String, Value)> = Vec::new();
        if let Some(set) = r.get("set").and_then(|x| x.as_object()) {
            for (fid, v) in set {
                let mut fd = vec![("new", v.clone())];
                if let Some(old) = r.get("old").and_then(|o| o.get(fid)) {
                    fd.push(("old", old.clone()));
                }
                fields.push((fid.clone(), obj(fd)));
            }
        }
        fields.sort_by(|a, b| a.0.cmp(&b.0));
        let mut fm = Map::new();
        for (k, v) in fields {
            fm.insert(k, v);
        }
        let m = vec![
            ("op", Value::from(s(r, "op"))),
            ("tenant", Value::from(tp.clone())),
            ("kind", Value::from(kr.name.clone())),
            ("kind_id", id_or_new(&kr.kind)),
            ("kind_rev", id_or_new(&s(r, "kr"))),
            ("name", Value::from(s(r, "n"))),
            ("id", id_or_new(&s(r, "id"))),
            ("fields", Value::Object(fm)),
        ];
        by_id.insert(s(r, "id"), objs.len());
        objs.push(Obj { tenant: tp, kind: kr.name.clone(), name: s(r, "n"), m, refs: None, has_refs: false });
    }
    for rs in arr(e, "refs") {
        let from = s(rs, "from");
        let k = *by_id.get(&from).ok_or(format!("canonical diff: references from {from}, which no row writes"))?;
        let field = rs.get("f").cloned().unwrap_or(Value::from(0));
        let mut refs = objs[k].refs.take();
        for r in arr(rs, "refs") {
            let tp = tenant_path(&s(r, "t"))?;
            let kn = kind_name(&s(r, "k"))?;
            let target = s(r, "to");
            let to = if target.is_empty() || target == ZERO_ID {
                Value::from("unresolved")
            } else if let Some(n) = new_ids.get(&target) {
                obj(vec![("new", Value::from(n.clone()))])
            } else {
                obj(vec![("id", Value::from(target))])
            };
            refs.get_or_insert_with(Vec::new).push(obj(vec![
                ("field", field.clone()),
                ("pos", r.get("pos").cloned().unwrap_or(Value::from(0))),
                ("tenant", Value::from(tp)),
                ("kind", Value::from(kn)),
                ("name", Value::from(s(r, "n"))),
                ("to", to),
            ]));
        }
        if let Some(v) = refs.as_mut() {
            v.sort_by_key(|x| (num(x, "field"), num(x, "pos"))); // stable, as sort.SliceStable
        }
        objs[k].refs = refs;
        objs[k].has_refs = true;
    }
    objs.sort_by(|a, b| (&a.tenant, &a.kind, &a.name).cmp(&(&b.tenant, &b.kind, &b.name)));
    let ties = objs.windows(2).filter(|w| (&w[0].tenant, &w[0].kind, &w[0].name) == (&w[1].tenant, &w[1].kind, &w[1].name)).count();
    let objects: Vec<Value> = objs
        .into_iter()
        .map(|o| {
            let mut m = o.m;
            if o.has_refs {
                m.push(("refs", o.refs.map(Value::from).unwrap_or(Value::Null)));
            }
            obj(m)
        })
        .collect();

    let mut res: Vec<&Value> = arr(e, "res").iter().collect();
    res.sort_by(|a, b| (s(a, "from"), num(a, "f"), num(a, "pos")).cmp(&(s(b, "from"), num(b, "f"), num(b, "pos"))));
    let resolves: Vec<Value> = res
        .into_iter()
        .map(|r| {
            let target = s(r, "to");
            let to = match new_ids.get(&target) {
                Some(n) => obj(vec![("new", Value::from(n.clone()))]),
                None => obj(vec![("id", Value::from(target))]),
            };
            obj(vec![
                ("from", Value::from(s(r, "from"))),
                ("field", r.get("f").cloned().unwrap_or(Value::from(0))),
                ("pos", r.get("pos").cloned().unwrap_or(Value::from(0))),
                ("to", to),
            ])
        })
        .collect();
    let top = obj(vec![
        ("objects", Value::from(objects)),
        ("resolves", Value::from(resolves)),
        ("policies", Value::Array(vec![])),
        ("checks", Value::from("passed")),
    ]);
    Ok((go_json(&top), ties))
}

fn type_name(t: u64) -> &'static str {
    match t {
        0 => "EntryNormal",
        1 => "EntryConfChange",
        2 => "EntryConfChangeV2",
        _ => "?",
    }
}

/// `rstore golog --dir D [--verify verify.txt] [--read read.jsonl] [--out entries.tsv]`
pub fn run(dir: &Path, verify_txt: Option<&Path>, read_jsonl: Option<&Path>, out: Option<&Path>) -> Result<(), String> {
    let rd = seg::read_dir(dir)?;
    let mut chains: HashMap<u64, Hash> = HashMap::new();
    chains.insert(0, [0u8; 32]);
    let mut ents: Vec<pb::Entry> = Vec::new();
    let mut chain_of: HashMap<u64, Hash> = HashMap::new();
    let (mut n_entry, mut n_hs, mut pb_same, mut hs_same) = (0, 0, 0, 0);
    for r in &rd.records {
        match r.typ {
            seg::REC_ENTRY => {
                n_entry += 1;
                let (ph, chain, body) = (&r.body[0..32], &r.body[32..64], &r.body[64..]);
                let e = pb::Entry::decode(body).map_err(|x| format!("{}: offset {}: {x}", r.path.display(), r.offset))?;
                let i = e.index.unwrap_or(0);
                if seg::sha256(e.data()) != ph {
                    return Err(format!("index {i}: payload hash does not match"));
                }
                let prev = chains.get(&(i - 1)).ok_or(format!("index {i}: no chain at {}", i - 1))?;
                let c = seg::chain_next(prev, i, e.term.unwrap_or(0), e.typ.unwrap_or(0) as u8, ph.try_into().unwrap());
                if c != chain {
                    return Err(format!("index {i}: recomputed chain {} differs from the stored {}", hex::encode(c), hex::encode(chain)));
                }
                if e.encode() == body {
                    pb_same += 1;
                }
                chains.retain(|k, _| *k < i);
                chains.insert(i, c);
                chain_of.insert(i, c);
                // A later record at an index replaces every earlier one at or above it.
                ents.retain(|x| x.index.unwrap_or(0) < i);
                ents.push(e);
            }
            seg::REC_HARD_STATE => {
                n_hs += 1;
                let h = pb::HardState::decode(&r.body)?;
                if h.encode() == r.body {
                    hs_same += 1;
                }
            }
            t => return Err(format!("unknown record type {t}")),
        }
    }
    println!(
        "segments {}, {} bytes; {} entry records, {} hard-state records; torn tail: {}",
        rd.segments.len(),
        rd.bytes,
        n_entry,
        n_hs,
        rd.torn.as_ref().map(|(p, o)| format!("{} at {o}", p.display())).unwrap_or("none".into())
    );
    println!("checksums, payload hashes and the chain from chain(0): checked for {n_entry} of {n_entry} entry records");
    println!("raftpb encoded again, byte for byte: entries {pb_same} of {n_entry}, hard states {hs_same} of {n_hs}");

    let mut names = Names::default();
    let (mut json_same, mut json_n, mut cs_n, mut cs_same, mut ties_total) = (0, 0, 0, 0, 0);
    let mut lines = Vec::new();
    let mut payloads: HashMap<u64, Vec<u8>> = HashMap::new();
    for e in &ents {
        let i = e.index.unwrap_or(0);
        let d = e.data();
        let mut kind = String::new();
        let mut note = String::new();
        if e.typ.unwrap_or(0) == 0 && d.len() > 17 && d[0] == 1 {
            let payload = &d[17..];
            payloads.insert(i, payload.to_vec());
            let v: Value = serde_json::from_slice(payload).map_err(|x| format!("index {i}: payload: {x}"))?;
            json_n += 1;
            if go_json(&v) == payload {
                json_same += 1;
            } else {
                note.push_str(" json-differs");
            }
            kind = s(&v, "type");
            if kind == "changeset" {
                cs_n += 1;
                let want = v.get("cs").map(|c| s(c, "diff")).unwrap_or_default();
                let (diff, ties) = canonical(&v, &names)?;
                ties_total += ties;
                let got = format!("sha256:{}", hex::encode(seg::sha256(&diff)));
                if got == want {
                    cs_same += 1;
                    note.push_str(" diff-ok");
                } else {
                    note.push_str(&format!(" diff-differs got {got} want {want}"));
                }
            }
            names.learn(&v);
        } else if e.typ.unwrap_or(0) == 1 {
            let c = pb::ConfChange::decode(d)?;
            kind = format!("confchange type {} node {}", c.typ.unwrap_or(0), c.node_id.unwrap_or(0));
        } else if d.is_empty() {
            kind = "empty".into();
        }
        lines.push(format!("{i}\t{}\t{}\t{}\t{}\t{kind}{note}", e.term.unwrap_or(0), type_name(e.typ.unwrap_or(0)), d.len(), hex::encode(chain_of[&i])));
    }
    println!("payload JSON written again in Go's encoding, byte for byte: {json_same} of {json_n}");
    println!("changesets whose canonical diff, recomputed, hashes to the entry's diff: {cs_same} of {cs_n} (ties in the object order: {ties_total})");
    let last = ents.last().map(|e| e.index.unwrap_or(0)).unwrap_or(0);
    let last_chain = chain_of.get(&last).map(hex::encode).unwrap_or_default();
    println!("indexes 1..{last}; chain({last}) {last_chain}");

    if let Some(p) = verify_txt {
        let t = std::fs::read_to_string(p).map_err(|e| e.to_string())?;
        let want = format!("chain({last}) {last_chain}");
        if t.contains(&want) {
            println!("nextgen log verify printed the same chain({last})");
        } else {
            return Err(format!("nextgen log verify printed: {}", t.trim()));
        }
    }
    if let Some(p) = read_jsonl {
        #[derive(serde::Deserialize)]
        struct Line<'a> {
            index: u64,
            term: u64,
            #[serde(rename = "type")]
            typ: String,
            #[serde(borrow)]
            entry: Option<&'a serde_json::value::RawValue>,
        }
        let t = std::fs::read_to_string(p).map_err(|e| e.to_string())?;
        let (mut same, mut n) = (0, 0);
        for (k, l) in t.lines().enumerate() {
            let line: Line = serde_json::from_str(l).map_err(|e| format!("read.jsonl line {}: {e}", k + 1))?;
            n += 1;
            let e = ents.get(k).ok_or("read.jsonl has more lines than entries")?;
            let ok = e.index == Some(line.index)
                && e.term.unwrap_or(0) == line.term
                && type_name(e.typ.unwrap_or(0)) == line.typ
                && match line.entry {
                    Some(raw) => payloads.get(&line.index).is_some_and(|p| p.as_slice() == raw.get().as_bytes()),
                    None => !payloads.contains_key(&line.index),
                };
            if ok {
                same += 1;
            } else {
                println!("differs from nextgen log read at index {}", line.index);
            }
        }
        println!("index, term, type and payload bytes equal to nextgen log read: {same} of {n} entries");
    }
    if let Some(p) = out {
        let mut f = std::fs::File::create(p).map_err(|e| e.to_string())?;
        writeln!(f, "index\tterm\ttype\tdata_bytes\tchain\tkind").unwrap();
        for l in lines {
            writeln!(f, "{l}").unwrap();
        }
    }
    Ok(())
}
