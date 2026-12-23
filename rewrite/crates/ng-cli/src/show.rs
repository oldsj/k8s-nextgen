//! What a person reads of the API's answers. The words about a reference, a rejection or an
//! outcome are the control plane's own.

use crate::Out;
use ng_apitypes::{ChangeOp, Changed, Json, Kind, Object, RefState, RefTo, Rejection, State};
use ng_author::printable;

/// The kinds, for the values a person writes with a unit: the API gives bytes and milliseconds.
pub struct Units(pub Vec<Kind>);

impl Units {
    /// A value on one line, as JSON writes it.
    pub fn value(&self, kind: &str, field: &str, v: &Json) -> String {
        printable(&self.json(kind, field, v).to_string())
    }

    pub fn json(&self, kind: &str, field: &str, v: &Json) -> Json {
        let kind = self.0.iter().find(|k| k.name == kind);
        let field = kind.and_then(|k| k.fields.iter().find(|f| f["name"] == field));
        field.map_or_else(|| v.clone(), |f| with_units(&f["type"], v))
    }
}

fn with_units(kind: &Json, v: &Json) -> Json {
    const BYTES: [(u64, &str); 4] = [
        (1 << 40, "Ti"),
        (1 << 30, "Gi"),
        (1 << 20, "Mi"),
        (1 << 10, "Ki"),
    ];
    const TIME: [(u64, &str); 4] = [(3_600_000, "h"), (60_000, "m"), (1000, "s"), (1, "ms")];
    let base = kind["base"].as_str();
    match v {
        Json::Number(n) if base == Some("quantity") => {
            let units = match kind["unit"].as_str() {
                Some("bytes") => &BYTES[..],
                Some("duration") => &TIME[..],
                Some(_) | None => &[],
            };
            let whole = |n: u64| {
                units
                    .iter()
                    .find(|(size, _)| n > 0 && n.is_multiple_of(*size))
                    .map(|(size, unit)| format!("{}{unit}", n / size))
            };
            n.as_u64()
                .and_then(whole)
                .map_or_else(|| v.clone(), Json::String)
        }
        Json::Array(items) => items.iter().map(|v| with_units(&kind["elem"], v)).collect(),
        Json::Object(fields) => {
            let of = |name: &String| match kind["fields"].as_array() {
                Some(fields) => fields
                    .iter()
                    .find(|f| f["name"] == *name)
                    .map_or(&Json::Null, |f| &f["type"]),
                None => &kind["elem"],
            };
            Json::Object(
                fields
                    .iter()
                    .map(|(name, v)| (name.clone(), with_units(of(name), v)))
                    .collect(),
            )
        }
        Json::Null | Json::Bool(_) | Json::Number(_) | Json::String(_) => v.clone(),
    }
}

pub fn state(s: State) -> &'static str {
    match s {
        State::Live => "live",
        State::Retiring => "retiring",
        State::Retired => "retired",
    }
}

pub fn count(n: usize, what: &str) -> String {
    format!("{n} {what}{}", if n == 1 { "" } else { "s" })
}

/// Objects as a plan or a difference shows them: `+` made, `~` changed, `-` gone.
pub fn changes(out: &Out, units: &Units, objects: &[Changed]) {
    for o in objects {
        let (mark, note) = match o.op {
            ChangeOp::Insert => ("+", " (new)"),
            ChangeOp::Update => ("~", ""),
            ChangeOp::Retire => ("-", ""),
        };
        out.line(printable(&format!("{mark} {} {}{note}", o.kind, o.name)));
        let value = |field: &str, v| units.value(&o.kind, field, v);
        for f in &o.fields {
            let default = match f.default {
                Some(true) => "  (default)",
                Some(false) => "  (was the default, now yours)",
                None => "",
            };
            out.line(match &f.old {
                Some(old) => format!(
                    "    {}: {} -> {}{default}",
                    printable(&f.name),
                    value(&f.name, old),
                    value(&f.name, &f.new)
                ),
                None => format!(
                    "    {}: {}{default}",
                    printable(&f.name),
                    value(&f.name, &f.new)
                ),
            });
        }
    }
}

/// What the control plane warns of, and does all the same.
pub fn warnings(out: &Out, all: &[Rejection]) {
    for w in all {
        let mut message = w.message.lines().map(printable);
        let first = message.next().unwrap_or_default();
        let of = printable(&format!("[{}] {} {}", w.code, w.kind, w.object));
        out.line(format!("warning{of}: {first}"));
        message.for_each(|line| out.line(format!("  {line}")));
    }
}

pub fn plan(out: &Out, units: &Units, tenant: &str, plan: &ng_apitypes::Plan) {
    out.line(format!(
        "plan for {}, read at index {}",
        printable(tenant),
        plan.read_at
    ));
    changes(out, units, &plan.objects);
    if plan.objects.is_empty() && plan.rejections.is_empty() {
        out.line("  no change: every object is as asked already");
    }
    if !plan.references.is_empty() {
        out.line("references");
    }
    for r in &plan.references {
        let state = || {
            let state = match r.state {
                RefState::New => "new",
                RefState::Resolved => "resolved",
                RefState::Unresolved => "unresolved",
                RefState::Withheld => "withheld",
            };
            let tenant = r.tenant.as_ref().map(|t| format!(" in {t}"));
            format!("{state}{}", tenant.unwrap_or_default())
        };
        // A line the control plane wrote about it stands as it is.
        let said = r.message.clone().unwrap_or_else(state);
        let line = format!("  {}, {} -> {}: {said}", r.object, r.field, r.target);
        out.line(printable(&line));
    }
    warnings(out, &plan.warnings);
}

pub fn object(out: &Out, units: &Units, o: &Object) {
    out.line(printable(&format!(
        "{} {} in {}, {}",
        o.kind,
        o.name,
        o.tenant,
        state(o.state)
    )));
    out.line(printable(&format!(
        "  revision {} at index {}, written by {}",
        o.rev, o.index, o.writer
    )));
    if let Some(changeset) = &o.changeset {
        out.line(format!("  changeset {changeset}"));
    }
    out.line(format!("  id {}", o.id));
    let wide = o
        .fields
        .iter()
        .map(|f| f.name.chars().count())
        .max()
        .unwrap_or(0);
    for f in &o.fields {
        out.line(format!(
            "    {:wide$}  {}",
            printable(&f.name),
            units.value(&o.kind, &f.name, &f.value)
        ));
    }
    if !o.refs.is_empty() {
        out.line("  references");
    }
    for r in &o.refs {
        let to = match &r.to {
            RefTo::Withheld { .. } => "withheld".to_owned(),
            RefTo::Target { target: Some(id) } => id.to_string(),
            RefTo::Target { target: None } => "unresolved".to_owned(),
        };
        out.line(printable(&format!(
            "    {}[{}] -> {} in {}: {to}",
            r.field, r.pos, r.name, r.tenant
        )));
    }
}

#[cfg(test)]
mod tests {
    use super::with_units;
    use serde_json::json;

    #[test]
    fn a_quantity_reads_back_as_the_same_number() {
        let (bytes, time) = (
            json!({"base": "quantity", "unit": "bytes"}),
            json!({"base": "quantity", "unit": "duration"}),
        );
        for (kind, n, want) in [
            (&bytes, 134_217_728, json!("128Mi")),
            (&bytes, 1025, json!(1025)),
            (&bytes, 0, json!(0)),
            (&time, 90_000, json!("90s")),
            (&time, 3_600_000, json!("1h")),
            (&time, 1500, json!("1500ms")),
        ] {
            assert_eq!(with_units(kind, &json!(n)), want);
        }
        assert_eq!(
            with_units(&json!({"base": "int"}), &json!(1024)),
            json!(1024)
        );
    }
}
