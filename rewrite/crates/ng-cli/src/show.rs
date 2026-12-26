//! What a person reads of the API's answers. The words about a reference, a rejection or an
//! outcome are the control plane's own.

use crate::Out;
use ng_apitypes::{
    ChangeOp, Changed, Field, Json, Kind, Note, Object, RefState, RefTo, Rejection, State,
};
use ng_author::printable;
use std::collections::BTreeSet;

/// The kinds, for the values a person writes with a unit: the API gives bytes and milliseconds.
pub struct Units(pub Vec<Kind>);

impl Units {
    /// A value on one line, as JSON writes it.
    pub fn value(&self, kind: &str, field: &str, v: &Json) -> String {
        printable(&self.json(kind, field, v).to_string())
    }

    /// An object's field, or that it is not for whoever asked.
    pub fn of(&self, kind: &str, f: &Field) -> String {
        if f.withheld {
            return "withheld".to_owned();
        }
        self.value(kind, &f.name, &f.value)
    }

    /// What became of a value: one line, or of a map one for each name that differs.
    pub fn change(&self, kind: &str, field: &str, old: &Json, new: &Json) -> Vec<String> {
        let (old, new) = (self.json(kind, field, old), self.json(kind, field, new));
        let mut lines = differ(&old, &new);
        if lines.is_empty() {
            lines.push(format!("{old} -> {new}"));
        }
        lines.iter().map(|line| printable(line)).collect()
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

/// The value of an object's field, `null` if it has none.
pub fn field<'a>(o: &'a Object, name: &str) -> &'a Json {
    let field = o.fields.iter().find(|f| f.name == name);
    field.map_or(&Json::Null, |f| &f.value)
}

pub fn state(s: State) -> &'static str {
    match s {
        State::Live => "live",
        State::Retiring => "retiring",
        State::Retired => "retired",
    }
}

/// A time by the wall clock, given in milliseconds since 1970.
pub fn time(ms: i64) -> String {
    let s = ms.div_euclid(1000);
    let (days, s) = (s.div_euclid(86_400), s.rem_euclid(86_400));
    // The day in years that begin in March, so that a leap day is the last of its year.
    let days = days + 719_468;
    let (era, day) = (days.div_euclid(146_097), days.rem_euclid(146_097));
    let year = (day - day / 1_460 + day / 36_524 - day / 146_096) / 365;
    let day = day - (365 * year + year / 4 - year / 100);
    let month = (5 * day + 2) / 153;
    let (day, month) = (
        day - (153 * month + 2) / 5 + 1,
        if month < 10 { month + 3 } else { month - 9 },
    );
    let year = year + era * 400 + i64::from(month <= 2);
    format!(
        "{year:04}-{month:02}-{day:02} {:02}:{:02}:{:02} UTC",
        s / 3600,
        s / 60 % 60,
        s % 60
    )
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
        for f in &o.fields {
            if f.withheld {
                out.line(format!("    {}: withheld", printable(&f.name)));
                continue;
            }
            if (o.kind.as_str(), f.name.as_str()) == ("secret", "versions") {
                let old = f.old.as_ref().and_then(Json::as_array);
                let is_new = |v: &&Json| old.is_none_or(|old| !old.contains(v));
                for v in f.new.as_array().into_iter().flatten().filter(is_new) {
                    out.line(printable(&format!("    {}", version(v))));
                }
                continue;
            }
            let default = match f.default {
                Some(true) => "  (default)",
                Some(false) => "  (was the default, now yours)",
                None => "",
            };
            let name = printable(&f.name);
            let lines = match &f.old {
                Some(old) => units.change(&o.kind, &f.name, old, &f.new),
                None => vec![units.value(&o.kind, &f.name, &f.new)],
            };
            for line in lines {
                out.line(format!("    {name}: {line}{default}"));
            }
        }
    }
}

/// Of two maps, such as an environment before and after, the names that differ and no others.
fn differ(old: &Json, new: &Json) -> Vec<String> {
    let (Json::Object(was), Json::Object(is)) = (old, new) else {
        return Vec::new();
    };
    let of = |v: Option<&Json>| v.map_or_else(|| "(not there)".to_owned(), Json::to_string);
    let names: BTreeSet<&String> = was.keys().chain(is.keys()).collect();
    names
        .into_iter()
        .filter(|n| was.get(*n) != is.get(*n))
        .map(|n| format!("{n}: {} -> {}", of(was.get(n)), of(is.get(n))))
        .collect()
}

/// One of a secret's versions, as its object has it. One that is only planned has no time yet.
pub fn version(v: &Json) -> String {
    let text = |name: &str| v[name].as_str().unwrap_or_default();
    let some = |before: &str, name: &str| match text(name) {
        "" => String::new(),
        text => format!("{before}{text}"),
    };
    let mut line = format!(
        "version {}: {}{}{}{}, fields {}",
        v["n"],
        text("how"),
        some(" by ", "by"),
        some(" by agent ", "agent"),
        some(" at ", "at"),
        text("fields").replace(',', ", ")
    );
    if !text("destroyed_at").is_empty() {
        line += &format!(
            "; destroyed at {}{}",
            text("destroyed_at"),
            some(" by ", "destroyed_by")
        );
    }
    line
}

/// What the control plane warns of, and does all the same.
pub fn warnings(out: &Out, all: &[Rejection]) {
    for w in all {
        // Its first line begins with the code and the object.
        let mut message = w.message.lines().map(printable);
        out.line(message.next().unwrap_or_default());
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
    notes(out, &plan.notes);
}

/// What a person needs to know of a write: a hosts line for each device, whom to trust there.
pub fn notes(out: &Out, all: &[Note]) {
    for n in all {
        out.line(printable(&format!("note[{}] {}", n.code, n.object)));
        for line in n.words.lines() {
            out.line(format!("  {}", printable(line)));
        }
    }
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
            units.of(&o.kind, f)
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
    use super::{time, with_units};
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

    #[test]
    fn a_time_is_said_as_a_calendar_has_it() {
        for (s, want) in [
            (0, "1970-01-01 00:00:00 UTC"),
            (951_782_400, "2000-02-29 00:00:00 UTC"),
            (1_798_761_599, "2026-12-31 23:59:59 UTC"),
            (4_107_542_400, "2100-03-01 00:00:00 UTC"),
        ] {
            assert_eq!(time(s * 1000), want);
        }
    }
}
