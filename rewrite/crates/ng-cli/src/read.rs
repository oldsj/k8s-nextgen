//! The commands that read what is declared, now and before.

use crate::api::Api;
use crate::args::Args;
use crate::fail::Fail;
use crate::show::Units;
use crate::{Out, show};
use ng_apitypes::{Changeset, Diff, Kinds, Object, path};
use ng_author::printable;

/// Which object: by kind and name in a tenant, or by identity.
pub fn which(args: &Args, api: &Api) -> Result<Vec<(&'static str, String)>, Fail> {
    if let Some(id) = args.get("--id") {
        args.exactly::<0>("")?;
        return match args.get("--tenant") {
            None => Ok(vec![("id", id.to_owned())]),
            Some(_) => Err(Fail::usage(
                "--id names the object by itself: leave out --tenant",
            )),
        };
    }
    let [kind, name] = args.exactly("KIND NAME, such as: workload web")?;
    Ok(vec![
        ("tenant", api.tenant(args)?),
        ("kind", kind.to_owned()),
        ("name", name.to_owned()),
    ])
}

pub fn borrowed<'a>(query: &'a [(&'static str, String)]) -> Vec<(&'static str, &'a str)> {
    query
        .iter()
        .map(|(name, value)| (*name, value.as_str()))
        .collect()
}

pub fn get(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    let api = Api::open(args)?;
    let mut query = which(args, &api)?;
    query.extend(args.get("--at").map(|at| ("at", at.to_owned())));
    let answer = api.get::<Object>(path::OBJECT, &borrowed(&query))?;
    let object = &answer.value;
    let units = api.units(&object.tenant.to_string(), out)?;
    let Some(name) = args.get("--field") else {
        show::object(out, &units, object);
        out.whole(answer.json);
        return Ok(0);
    };
    let Some(field) = object.fields.iter().find(|f| f.name == name) else {
        let has: Vec<&str> = object.fields.iter().map(|f| f.name.as_str()).collect();
        return Err(Fail::usage(printable(&format!(
            "{} {} has no such field; it has {}",
            object.kind,
            object.name,
            has.join(", ")
        ))));
    };
    // Text alone, with no quotes, for a script to use.
    let value = units.json(&object.kind, name, &field.value);
    out.line(printable(
        &value
            .as_str()
            .map_or_else(|| value.to_string(), str::to_owned),
    ));
    out.whole(field.value.clone());
    Ok(0)
}

pub fn list(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    let [kind] = args.exactly("KIND, such as: workload")?;
    let api = Api::open(args)?;
    let tenant = api.tenant(args)?;
    let mut query = vec![("tenant", tenant.as_str()), ("kind", kind)];
    query.extend(args.get("--at").map(|at| ("at", at)));
    let answer = api.get::<Vec<Object>>(path::OBJECTS, &query)?;
    let wide = answer
        .value
        .iter()
        .map(|o| o.name.chars().count())
        .max()
        .unwrap_or(0);
    for o in &answer.value {
        let line = format!(
            "{:wide$}  {}  revision {} by {}",
            o.name,
            show::state(o.state),
            o.rev,
            o.writer
        );
        out.line(printable(&line));
    }
    if answer.value.is_empty() {
        out.line(printable(&format!("no {kind} in {tenant}")));
    }
    out.whole(answer.json);
    Ok(0)
}

/// Oldest first, each revision with what it changed.
pub fn history(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    let api = Api::open(args)?;
    let query = which(args, &api)?;
    let answer = api.get::<Vec<Object>>(path::HISTORY, &borrowed(&query))?;
    let units = match answer.value.first() {
        Some(o) => api.units(&o.tenant.to_string(), out)?,
        None => Units(Vec::new()),
    };
    let mut before: Option<&Object> = None;
    for o in answer.value.iter().rev() {
        out.line(printable(&format!(
            "revision {} at index {} by {}, {}",
            o.rev,
            o.index,
            o.writer,
            show::state(o.state)
        )));
        let old = |name: &str| before.and_then(|b| b.fields.iter().find(|f| f.name == name));
        for f in o
            .fields
            .iter()
            .filter(|f| old(&f.name).map(|f| &f.value) != Some(&f.value))
        {
            let lines = match old(&f.name) {
                Some(was) if !was.withheld && !f.withheld => {
                    units.change(&o.kind, &f.name, &was.value, &f.value)
                }
                Some(was) => vec![format!("{} -> {}", units.of(&o.kind, was), units.of(&o.kind, f))],
                None => vec![units.of(&o.kind, f)],
            };
            for line in lines {
                out.line(format!("    {}: {line}", printable(&f.name)));
            }
        }
        let gone = before
            .into_iter()
            .flat_map(|b| &b.fields)
            .filter(|f| !o.fields.iter().any(|now| now.name == f.name));
        for f in gone {
            out.line(format!(
                "    {}: {} -> no value",
                printable(&f.name),
                units.of(&o.kind, f)
            ));
        }
        before = Some(o);
    }
    out.whole(answer.json);
    Ok(0)
}

pub fn diff(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    args.exactly::<0>("")?;
    let from = args.need("--from", "INDEX, such as 1.42")?;
    let api = Api::open(args)?;
    let tenant = api.tenant(args)?;
    let mut query = vec![("tenant", tenant.as_str()), ("from", from)];
    query.extend(args.get("--to").map(|to| ("to", to)));
    let answer = api.get::<Diff>(path::DIFF, &query)?;
    let units = api.units(&answer.value.tenant, out)?;
    let Diff {
        tenant,
        from,
        to,
        objects,
    } = &answer.value;
    out.line(format!(
        "{} from index {} to {}",
        printable(tenant),
        from.index,
        to.index
    ));
    show::changes(out, &units, objects);
    if objects.is_empty() {
        out.line("  no change");
    }
    out.whole(answer.json);
    Ok(0)
}

pub fn changesets(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    args.exactly::<0>("")?;
    let api = Api::open(args)?;
    let tenant = api.tenant(args)?;
    let answer = api.get::<Vec<Changeset>>(path::CHANGESETS, &[("tenant", &tenant)])?;
    for c in &answer.value {
        let line = format!(
            "{}  at index {}  {} by {}",
            c.id,
            c.index,
            show::count(usize::try_from(c.changes).unwrap_or(usize::MAX), "change"),
            c.actor
        );
        out.line(printable(&line));
    }
    if answer.value.is_empty() {
        out.line(printable(&format!("nothing was written to {tenant}")));
    }
    out.whole(answer.json);
    Ok(0)
}

pub fn kinds(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    args.exactly::<0>("")?;
    let api = Api::open(args)?;
    let tenant = api.tenant(args)?;
    let answer = api.get::<Kinds>(path::KINDS, &[("tenant", &tenant)])?;
    let declared = answer.value.kinds.iter().filter(|k| k.class == "declared");
    if let Some(folder) = args.get("--types") {
        let file = std::path::Path::new(folder).join("kinds.d.ts");
        let text = ng_author::declarations(&tenant, &answer.value.kinds);
        std::fs::create_dir_all(folder)
            .and_then(|()| std::fs::write(&file, text))
            .map_err(|e| Fail::usage(format!("{} cannot be written: {e}", file.display())))?;
        out.line(format!(
            "wrote {}, with {} of {}",
            file.display(),
            show::count(declared.count(), "kind"),
            printable(&tenant)
        ));
        out.line("next: a source file beside that folder begins with");
        out.line(format!("  /// <reference path=\"{}\" />", file.display()));
    } else {
        for k in declared {
            out.line(printable(&format!("{}  of {}", k.name, k.tenant)));
        }
    }
    out.whole(answer.json);
    Ok(0)
}
