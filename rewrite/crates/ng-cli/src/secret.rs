//! The commands about secrets. A value comes from a file, the input or the terminal, goes into one
//! request, and is in no argument, no message and no output.

use crate::api::{Answer, Api};
use crate::args::Args;
use crate::fail::Fail;
use crate::show::field;
use crate::{Out, show, terminal, write};
use ng_apitypes::{
    Change, FieldChange, Id, Json, Object, Referrers, Secret, SecretChange, SecretChanged,
    SecretValue, path,
};
use ng_author::printable;
use serde_json::json;
use std::collections::BTreeMap;
use std::fs::File;
use std::io::Read;

/// The most that is read of a value: more than a field may have, so what is cut is refused.
const MOST: u64 = 1 << 20;

fn read(from: impl Read, what: &str) -> Result<Vec<u8>, Fail> {
    let mut value = Vec::new();
    from.take(MOST)
        .read_to_end(&mut value)
        .map_err(|e| Fail::usage(format!("{what} cannot be read: {e}")))?;
    Ok(value)
}

fn file(name: &str) -> Result<Vec<u8>, Fail> {
    let open = File::open(name).map_err(|e| Fail::usage(format!("{name} cannot be read: {e}")))?;
    read(open, name)
}

type Values = BTreeMap<String, SecretValue>;

/// The values of the fields that these words name.
fn values(words: &[String], exact: bool, out: &Out) -> Result<Values, Fail> {
    let mut all = Values::new();
    let mut input = false;
    for word in words {
        let (field, mut value) = match word.split_once('=') {
            None => (word.as_str(), terminal::hidden(word)?.into_bytes()),
            Some((field, "-")) => {
                if std::mem::replace(&mut input, true) {
                    return Err(Fail::usage("the input is one field's value: FIELD=- once"));
                }
                (field, read(std::io::stdin(), "the input")?)
            }
            Some((field, from)) => match from.strip_prefix('@') {
                Some(name) => (field, file(name)?),
                None => {
                    return Err(Fail::usage(
                        "a value on the command line is refused: every user of this machine can see it, and the shell keeps it. \
                         Give FIELD alone to type it, FIELD=@FILE or FIELD=-",
                    ));
                }
            },
        };
        if !exact && value.last() == Some(&b'\n') {
            value.pop();
            out.line(printable(&format!(
                "the newline at the end of {field} is left out; --exact keeps it"
            )));
        }
        if all
            .insert(field.to_owned(), SecretValue::new(value))
            .is_some()
        {
            return Err(Fail::usage("a field is given twice"));
        }
    }
    Ok(all)
}

/// The fields of a file of `NAME=VALUE` lines. No message holds any of a line.
fn env_file(text: &str) -> Result<Values, String> {
    let mut all = Values::new();
    for (n, line) in text.lines().enumerate() {
        let line = line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let bad = |why: &str| format!("line {} {why}", n + 1);
        let line = line.strip_prefix("export ").unwrap_or(line);
        let (name, value) = line
            .split_once('=')
            .ok_or_else(|| bad("is no NAME=VALUE"))?;
        let quoted = |q: char| value.strip_prefix(q).map(|v| (q, v.strip_suffix(q)));
        let value = match quoted('"').or_else(|| quoted('\'')) {
            None => value,
            Some((_, None)) => return Err(bad("has a quote that does not end")),
            Some(('"', Some(v))) if v.contains('\\') => {
                return Err(bad(
                    "has a backslash in double quotes, which every tool reads in its own way: set that field from a file of its own",
                ));
            }
            Some((_, Some(v))) => v,
        };
        let value = SecretValue::new(value.as_bytes().to_vec());
        if all.insert(name.trim().to_owned(), value).is_some() {
            return Err(bad("gives a field that an earlier line gave"));
        }
    }
    Ok(all)
}

/// Asks for a change of the secret `name`, or with `--plan` for what it would do.
fn change(
    args: &Args,
    name: &str,
    out: &mut Out,
    with: impl FnOnce(SecretChange) -> SecretChange,
) -> Result<u8, Fail> {
    if args.has("--plan") && args.has("--request-id") {
        return Err(Fail::usage("--plan writes nothing: leave out --request-id"));
    }
    let api = Api::open(args)?;
    let tenant = api.tenant(args)?;
    let empty = |request_id: Id| SecretChange {
        tenant: tenant.clone(),
        name: name.to_owned(),
        request_id,
        set: Values::new(),
        unset: Vec::new(),
        generate: Vec::new(),
        imported: false,
        stage: args.has("--stage"),
        destroy: None,
    };
    let answer: Answer<SecretChanged> = if args.has("--plan") {
        let ask = with(empty(crate::api::new_id()?));
        api.ask(path::SECRET_PLAN, &ask)
            .map_err(|fail| write::refused(fail, None))?
    } else {
        api.change(args, |id| with(empty(id)))?
    };
    let c = &answer.value;
    if !c.plan.rejections.is_empty() {
        let rejections = c.plan.rejections.clone();
        return Err(Fail::Rejected(write::placed(rejections, None)));
    }
    out.line(printable(&format!(
        "secret {name} in {tenant}, version {}{}",
        c.version,
        if c.staged { ", staged" } else { "" }
    )));
    for f in &c.fields {
        let what = match f.what {
            FieldChange::Set => "given",
            FieldChange::Generated => "made by the cluster, and shown to nobody",
            FieldChange::Carried => "as the version before has it",
            FieldChange::Removed => "left out",
        };
        let bytes = f.bytes.map(|n| format!(", {n} bytes")).unwrap_or_default();
        out.line(printable(&format!("  {}: {what}{bytes}", f.field)));
    }
    let units = api.units(&tenant, out)?;
    show::plan(out, &units, &tenant, &c.plan);
    match c.index {
        None => out.line("nothing was written\nnext: the same command without --plan"),
        Some(index) => {
            let earlier = if c.replayed {
                ", by the earlier request with this identity"
            } else {
                ""
            };
            out.line(format!("done at index {index}{earlier}"));
            out.line(printable(&if c.staged {
                format!(
                    "next: nextgen secret roll {name} --tenant {tenant}, which moves what reads it"
                )
            } else {
                format!("next: nextgen secret show {name} --tenant {tenant}")
            }));
        }
    }
    out.whole(answer.json);
    Ok(0)
}

const FIELDS: &str = "NAME FIELD..., such as: db password";

pub fn set(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    given(args, args.has("--stage"), out)
}

pub fn stage(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    given(args, true, out)
}

fn given(args: &Args, stage: bool, out: &mut Out) -> Result<u8, Fail> {
    let (name, fields) = args.first_and_more(FIELDS)?;
    let set = values(fields, args.has("--exact"), out)?;
    change(args, name, out, |c| SecretChange { set, stage, ..c })
}

pub fn generate(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    let (name, fields) = args.first_and_more(FIELDS)?;
    let generate = fields.to_vec();
    change(args, name, out, |c| SecretChange { generate, ..c })
}

pub fn unset(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    let (name, fields) = args.first_and_more(FIELDS)?;
    let unset = fields.to_vec();
    change(args, name, out, |c| SecretChange { unset, ..c })
}

pub fn import(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    let [name] = args.exactly("NAME")?;
    let from = args.need("--env-file", "FILE")?;
    let text = String::from_utf8(file(from)?)
        .map_err(|_| Fail::usage(format!("{from} is not text in UTF-8")))?;
    let set = env_file(&text).map_err(|why| Fail::usage(format!("{from}: {why}")))?;
    change(args, name, out, |c| SecretChange {
        set,
        imported: true,
        ..c
    })
}

pub fn roll(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    let [name] = args.exactly("NAME")?;
    change(args, name, out, |c| c)
}

pub fn destroy(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    let [name] = args.exactly("NAME")?;
    let version = args.number("--version", "N")?;
    change(args, name, out, |c| SecretChange {
        destroy: Some(version),
        ..c
    })
}

/// Declares the version at each place where a workload reads the secret.
pub fn hold(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    let [name] = args.exactly("NAME")?;
    let workload = args.need("--workload", "NAME, which reads the secret")?;
    let version = args.number("--version", "N")?;
    let api = Api::open(args)?;
    let tenant = api.tenant(args)?;
    let query = [
        ("tenant", tenant.as_str()),
        ("kind", "workload"),
        ("name", workload),
    ];
    let read = api.get::<Object>(path::OBJECT, &query)?;
    let mut held = false;
    let mut fields = write::authored(&api, &read.value)?;
    let reads = fields.get_mut("secrets").and_then(Json::as_array_mut);
    for one in reads.into_iter().flatten().filter_map(Json::as_object_mut) {
        if one.get("secret").and_then(Json::as_str) == Some(name) {
            one.insert("version".to_owned(), json!(version));
            held = true;
        }
    }
    if !held {
        return Err(Fail::usage(printable(&format!(
            "workload {workload} in {tenant} reads no secret {name}"
        ))));
    }
    let put = Change::Put {
        kind: "workload".to_owned(),
        name: workload.to_owned(),
        fields,
    };
    write::one(args, put, out)
}

pub fn show(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    let [name] = args.exactly("NAME")?;
    let api = Api::open(args)?;
    let tenant = api.tenant(args)?;
    let query = [
        ("tenant", tenant.as_str()),
        ("kind", "secret"),
        ("name", name),
    ];
    let secret = api.get::<Object>(path::OBJECT, &query)?;
    let referrers = api.get::<Referrers>(path::REFERRERS, &query)?;
    out.line(printable(&format!(
        "secret {name} in {}, version {}",
        secret.value.tenant,
        field(&secret.value, "version")
    )));
    for v in field(&secret.value, "versions")
        .as_array()
        .into_iter()
        .flatten()
    {
        let text = |name: &str| v[name].as_str().unwrap_or_default();
        let agent = match text("agent") {
            "" => String::new(),
            agent => format!(" by agent {agent}"),
        };
        let mut line = format!(
            "  version {}: {} by {}{agent} at {}, fields {}",
            v["n"],
            text("how"),
            text("by"),
            text("at"),
            text("fields").replace(',', ", ")
        );
        if !text("destroyed_at").is_empty() {
            line += &format!(
                "; destroyed at {} by {}",
                text("destroyed_at"),
                text("destroyed_by")
            );
        }
        out.line(printable(&line));
    }
    let mut readers = Vec::new();
    for r in &referrers.value.referrers {
        let reader = api.get::<Object>(path::OBJECT, &[("id", &r.object.id.to_string())])?;
        let version = &field(&reader.value, "secret_versions")[name];
        out.line(printable(&format!(
            "  read by {} {}, at version {version}",
            r.object.kind, r.object.name
        )));
        readers.push(reader.json);
    }
    if referrers.value.referrers.is_empty() {
        out.line("  nothing reads it");
    }
    if referrers.value.truncated {
        out.line(format!("  of {} that read it", referrers.value.total));
    }
    out.part("secret", secret.json);
    out.part("referrers", referrers.json);
    out.part("readers", Json::Array(readers));
    Ok(0)
}

pub fn list(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    args.exactly::<0>("")?;
    let api = Api::open(args)?;
    let tenant = api.tenant(args)?;
    let answer = api.get::<Vec<Secret>>(args.command().route, &[("tenant", &tenant)])?;
    for s in &answer.value {
        out.line(printable(&format!(
            "{}  version {}, fields {}",
            s.name,
            s.version,
            s.fields.join(", ")
        )));
    }
    if answer.value.is_empty() {
        out.line(printable(&format!("no secret in {tenant}")));
    }
    out.whole(answer.json);
    Ok(0)
}

#[cfg(test)]
mod tests {
    use super::env_file;

    #[test]
    fn a_file_of_variables_is_read_and_never_said() {
        let text = "# a comment\n\nexport A=one\nB=\"two words\"\nC='$x \\n'\nD=a=b #c\nE=\n";
        let all = env_file(text).expect("read");
        let all: Vec<(&str, &[u8])> = all.iter().map(|(n, v)| (n.as_str(), v.expose())).collect();
        let want: [(&str, &[u8]); 5] = [
            ("A", b"one"),
            ("B", b"two words"),
            ("C", b"$x \\n"),
            ("D", b"a=b #c"),
            ("E", b""),
        ];
        assert_eq!(all, want);
        for bad in [
            "s3cret",
            "A=\"s3cret",
            "A=\"s3c\\ret\"",
            "A=s3cret\nA=s3cret",
            "A='",
        ] {
            let why = env_file(bad).expect_err(bad);
            assert!(!why.contains("s3c"), "{why}");
        }
    }
}
