//! The seed: the declared kinds this slice serves, in the definition form of the first
//! build's `internal/kinds/seed.go`, cut to what the cases touch. The kinds are parsed and
//! checked at start by `kinds::check_kind`; they are data, not Rust types.
//!
//! Left out against the first build: the kind that describes kinds as an object in the store,
//! the decision kinds, actors and grants, diagnoses, effects, a workload's `files` and
//! `secret_versions`, and the identity provider.

use crate::kinds::{Kind, check_kind};
use std::collections::BTreeMap;

/// (name, root only, definition)
const SEED: &[(&str, bool, &str)] = &[
    ("tenant", false, r#"{"fields":[
        {"name":"description","type":{"base":"string","max_len":1024}},
        {"name":"gateway","type":{"base":"ref","ref":"gateway"}},
        {"name":"write_budget","type":{"base":"int","min":0,"max":1099511627776},"default":0},
        {"name":"hostnames","type":{"base":"list","elem":{"base":"string","max_len":253}},"default":[]},
        {"name":"memory","type":{"base":"quantity","unit":"bytes","min":0,"max":17592186044416},"default":0}]}"#),
    ("node", true, r#"{"fields":[
        {"name":"actor","type":{"base":"string","max_len":36},"required":true}]}"#),
    ("secret", false, r#"{"fields":[
        {"name":"version","type":{"base":"int","min":1},"required":true},
        {"name":"provider","type":{"base":"enum","values":["file"]},"default":"file"}]}"#),
    ("volume", false, r#"{"fields":[
        {"name":"class","type":{"base":"enum","values":["portable","pinned","shared"]},"required":true},
        {"name":"size","type":{"base":"quantity","unit":"bytes","min":67108864,"max":17592186044416},"required":true}]}"#),
    ("workload", false, r#"{"fields":[
        {"name":"image","type":{"base":"string","max_len":512},"required":true},
        {"name":"command","type":{"base":"list","elem":{"base":"string"}}},
        {"name":"ports","type":{"base":"list","elem":{"base":"record","fields":[
            {"name":"port","type":{"base":"int","min":1,"max":65535},"required":true},
            {"name":"protocol","type":{"base":"enum","values":["tcp"]},"default":"tcp"}]}}},
        {"name":"calls","type":{"base":"list","elem":{"base":"ref","ref":"workload"}},"default":[]},
        {"name":"isolation","type":{"base":"enum","values":["sandbox"]},"default":"sandbox"},
        {"name":"lifecycle","type":{"base":"enum","values":["service","job"]},"default":"service"},
        {"name":"memory","type":{"base":"quantity","unit":"bytes","min":33554432,"max":68719476736},"default":"256Mi"},
        {"name":"ready_within","type":{"base":"quantity","unit":"duration","min":1000,"max":600000},"default":"10s"},
        {"name":"env","type":{"base":"map","elem":{"base":"string"}},"default":{}},
        {"name":"stop_grace","type":{"base":"quantity","unit":"duration","max":300000},"default":"10s"},
        {"name":"mounts","type":{"base":"list","elem":{"base":"record","fields":[
            {"name":"volume","type":{"base":"ref","ref":"volume"},"required":true},
            {"name":"path","type":{"base":"string","max_len":255},"required":true}]}},"default":[]},
        {"name":"secrets","type":{"base":"list","elem":{"base":"record","fields":[
            {"name":"secret","type":{"base":"ref","ref":"secret"},"required":true},
            {"name":"field","type":{"base":"string","max_len":63}},
            {"name":"version","type":{"base":"int","min":1}},
            {"name":"deliver","type":{"base":"enum","values":["file","environment"]},"default":"file"},
            {"name":"path","type":{"base":"string","max_len":255}},
            {"name":"variable","type":{"base":"string","max_len":255}},
            {"name":"mode","type":{"base":"string","max_len":4},"default":"0400"},
            {"name":"user","type":{"base":"int","min":0,"max":4294967294}}]}},"default":[]},
        {"name":"outside","type":{"base":"list","elem":{"base":"record","fields":[
            {"name":"destination","type":{"base":"string","max_len":253},"required":true},
            {"name":"port","type":{"base":"int","min":1,"max":65535},"required":true},
            {"name":"protocol","type":{"base":"enum","values":["tcp"]},"default":"tcp"}]}},"default":[]},
        {"name":"user","type":{"base":"string","max_len":21}},
        {"name":"hold","type":{"base":"enum","values":["none","recovering"]},"default":"none"}]}"#),
    ("gateway", true, r#"{"fields":[
        {"name":"class","type":{"base":"enum","values":["built-in"]},"default":"built-in"},
        {"name":"node","type":{"base":"ref","ref":"node"},"required":true},
        {"name":"address","type":{"base":"string","max_len":45},"required":true},
        {"name":"reach","type":{"base":"enum","values":["private"]},"default":"private"},
        {"name":"sign_in_host","type":{"base":"string","max_len":253},"default":""}]}"#),
    ("route", false, r#"{"fields":[
        {"name":"host","type":{"base":"string","max_len":253},"required":true},
        {"name":"to","type":{"base":"ref","ref":"workload"},"required":true},
        {"name":"port","type":{"base":"int","min":1,"max":65535},"required":true},
        {"name":"gateway","type":{"base":"ref","ref":"gateway"}},
        {"name":"who","type":{"base":"enum","values":["public","signed-in","members"]},"default":"members"},
        {"name":"where","type":{"base":"enum","values":["private","internet"]},"default":"private"},
        {"name":"certificate","type":{"base":"enum","values":["shared","own","supplied","cluster"]},"default":"shared"},
        {"name":"groups","type":{"base":"list","elem":{"base":"string","max_len":128}},"default":[]}]}"#),
    ("domain", true, r#"{"fields":[
        {"name":"domain","type":{"base":"string","max_len":253},"required":true},
        {"name":"dns","type":{"base":"enum","values":["rfc2136","cloudflare"]}},
        {"name":"credential","type":{"base":"ref","ref":"secret"}},
        {"name":"dns_server","type":{"base":"string","max_len":255},"default":""},
        {"name":"dns_key_name","type":{"base":"string","max_len":253},"default":""},
        {"name":"certificates","type":{"base":"enum","values":["dns-challenge","none","cluster"]},"default":"dns-challenge"},
        {"name":"records","type":{"base":"enum","values":["none","dns"]},"default":"none"},
        {"name":"directory","type":{"base":"string","max_len":512},"default":"https://acme-v02.api.letsencrypt.org/directory"},
        {"name":"contact","type":{"base":"string","max_len":254},"default":""},
        {"name":"zone","type":{"base":"string","max_len":253},"default":""}]}"#),
];

/// References a person's object must resolve at once, by a rule of the release that stands in
/// for policy (ADR 0008): a workload's secrets and volumes. Every other reference may wait.
pub const MUST_RESOLVE: &[(&str, &str, &str)] =
    &[("workload", "secrets.secret", "P0501"), ("workload", "mounts.volume", "P0502")];

pub fn kinds() -> Result<BTreeMap<String, Kind>, String> {
    let mut out = BTreeMap::new();
    for (name, root_only, def) in SEED {
        let j: serde_json::Value = serde_json::from_str(def).map_err(|e| format!("seed {name}: {e}"))?;
        out.insert((*name).to_owned(), check_kind(name, &j, *root_only)?);
    }
    Ok(out)
}
