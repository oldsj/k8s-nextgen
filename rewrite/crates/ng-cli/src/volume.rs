//! The commands about volumes.

use crate::api::Api;
use crate::args::Args;
use crate::fail::Fail;
use crate::show::field;
use crate::view::explained;
use crate::{Out, restore, write};
use ng_apitypes::{Backups, Change, Object, path};
use ng_author::printable;
use serde_json::json;

pub fn list(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    args.exactly::<0>("")?;
    let api = Api::open(args)?;
    let tenant = api.tenant(args)?;
    let query = [("tenant", tenant.as_str()), ("kind", "volume")];
    let answer = api.get::<Vec<Object>>(args.command().route, &query)?;
    let units = api.units(&tenant, out)?;
    let backups = api
        .get::<Backups>(path::BACKUPS, &[("tenant", &tenant)])?
        .value
        .volumes;
    for v in &answer.value {
        let text = |name: &str| {
            let value = units.json(&v.kind, name, field(v, name));
            value
                .as_str()
                .map_or_else(|| value.to_string(), str::to_owned)
        };
        // One that was made between the two answers is not in the second.
        let backup = backups.iter().find(|b| b.id == v.id);
        out.line(printable(&format!(
            "{}  {}  {}  {}",
            v.name,
            text("class"),
            text("size"),
            backup.map_or("", |b| &b.words)
        )));
    }
    if let Some(v) = answer.value.first() {
        out.line(printable(&format!(
            "next: nextgen volume show {} --tenant {tenant}",
            v.name
        )));
    } else {
        out.line(printable(&format!("no volume in {tenant}")));
    }
    out.whole(answer.json);
    Ok(0)
}

pub fn show(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    let [name] = args.exactly("NAME")?;
    let api = Api::open(args)?;
    let tenant = api.tenant(args)?;
    let query = [
        ("tenant", tenant.as_str()),
        ("kind", "volume"),
        ("name", name),
    ];
    explained(&api, args, &query, out)
}

/// Raises `replacements` by one, which the control plane takes only for a volume that is lost. One that is
/// being made from a backup has no data yet: an empty one comes in its place.
pub fn replace(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    let [name] = args.exactly("NAME")?;
    if !args.has("--empty") {
        return Err(Fail::usage(
            "volume replace needs --empty: the new volume has nothing in it, and nothing brings the data back",
        ));
    }
    let api = Api::open(args)?;
    let tenant = api.tenant(args)?;
    let query = [
        ("tenant", tenant.as_str()),
        ("kind", "volume"),
        ("name", name),
    ];
    let now = api.get::<Object>(path::OBJECT, &query)?;
    if let Some(changes) = restore::given_up(&api, &tenant, &now.value)? {
        if field(&now.value, "from_copy")
            .as_str()
            .is_none_or(str::is_empty)
        {
            out.line(printable(&format!(
                "what the restore replaced stays set aside: nextgen volume restore {name} --undo --tenant {tenant} puts it back"
            )));
        }
        let next = printable(&format!(
            "nextgen volume show {name} --tenant {tenant} says whether it is written"
        ));
        return write::several(args, changes, &next, out);
    }
    let raised = field(&now.value, "replacements").as_i64().unwrap_or(0) + 1;
    let mut fields = write::authored(&api, &now.value)?;
    fields.insert("replacements".to_owned(), json!(raised));
    let put = Change::Put {
        kind: "volume".to_owned(),
        name: name.to_owned(),
        fields,
        made_from: Some((&now.value).into()),
    };
    let next = printable(&format!(
        "nextgen get volume {name} --tenant {tenant} --field replacements prints {raised} if it was written"
    ));
    write::one_once(args, put, &next, out)
}
