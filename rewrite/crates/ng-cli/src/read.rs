//! The commands that read: `get`, `list`, `history`, `diff`.

use crate::api::Api;
use crate::args::Args;
use crate::fail::Fail;
use crate::show::Units;
use crate::{Out, show};
use ng_apitypes::{Diff, Object, path};
use ng_author::printable;

/// Which object: by kind and name in a tenant, or by identity.
fn which(args: &Args, api: &Api) -> Result<Vec<(&'static str, String)>, Fail> {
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

fn borrowed<'a>(query: &'a [(&'static str, String)]) -> Vec<(&'static str, &'a str)> {
    query
        .iter()
        .map(|(name, value)| (*name, value.as_str()))
        .collect()
}

pub fn get(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    let api = Api::open()?;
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
    let api = Api::open()?;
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
    let api = Api::open()?;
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
        let old = |name: &str| {
            before
                .and_then(|b| b.fields.iter().find(|f| f.name == name))
                .map(|f| &f.value)
        };
        for f in o.fields.iter().filter(|f| old(&f.name) != Some(&f.value)) {
            let was = old(&f.name)
                .map(|v| format!("{} -> ", units.value(&o.kind, &f.name, v)))
                .unwrap_or_default();
            out.line(format!(
                "    {}: {was}{}",
                printable(&f.name),
                units.value(&o.kind, &f.name, &f.value)
            ));
        }
        let gone = before
            .into_iter()
            .flat_map(|b| &b.fields)
            .filter(|f| !o.fields.iter().any(|now| now.name == f.name));
        for f in gone {
            out.line(format!(
                "    {}: {} -> no value",
                printable(&f.name),
                units.value(&o.kind, &f.name, &f.value)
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
    let api = Api::open()?;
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
