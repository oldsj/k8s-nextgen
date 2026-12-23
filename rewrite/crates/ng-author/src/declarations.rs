//! What an editor reads to know the kinds of a tenant: TypeScript declarations of everything a
//! source file is given (`prelude.js`), with each kind's fields, limits and defaults. They hold a file
//! to nothing: the control plane judges it.

use crate::lower::function;
use ng_apitypes::Kind;
use serde_json::Value as Json;
use std::fmt::Write;

const HEAD: &str = r#"
/** A number of bytes, or digits and a unit, such as "256Mi". */
type Bytes = number | `${number}${"k" | "M" | "G" | "T" | "Ki" | "Mi" | "Gi" | "Ti"}`;
/** A number of milliseconds, or digits and a unit, such as "10s". */
type Duration = number | `${number}${"ms" | "s" | "m" | "h"}`;

/** Leads to an object of the kind K. */
interface Ref<K extends string> {
  readonly ref: { readonly kind: K; readonly name: string };
}
/** An object of the kind K that this file declares. It stands wherever a reference to it does. */
interface Handle<K extends keyof Kinds> extends Ref<K> {
  readonly name: string;
  /** What the file has given it so far, with no defaults. */
  readonly fields: Readonly<Kinds[K]>;
}

/** Declares an object of any kind. */
declare function declare<K extends keyof Kinds>(kind: K, name: string, fields: Kinds[K]): Handle<K>;
/** Replaces whole fields of an object that this evaluation declared, a list or a map included. */
declare function override<K extends keyof Kinds>(target: Handle<K>, fields: Partial<Kinds[K]>): void;
/** The objects of a kind that are declared so far, in order. */
declare function objects<K extends keyof Kinds>(kind: K): Handle<K>[];
/** Leads to an object that this file does not declare. */
declare function ref<K extends string>(kind: K, name: string): Ref<K>;
"#;

/// The declarations for these kinds. The same kinds give the same text.
pub fn declarations(tenant: &str, kinds: &[Kind]) -> String {
    let mut declared: Vec<&Kind> = kinds.iter().filter(|k| k.class == "declared").collect();
    declared.sort_by(|a, b| a.name.cmp(&b.name));
    let mut out = format!(
        "// The kinds of {}, written by `nextgen kinds --types`. Write it again when they change.\n{HEAD}",
        comment(tenant)
    );
    for kind in &declared {
        if let Some(call) = function(kind) {
            let name = quoted(&kind.name);
            let _ = writeln!(
                out,
                "declare function {call}(name: string, fields: Kinds[{name}]): Handle<{name}>;"
            );
        }
    }
    out.push_str(
        "\n/** The fields of each kind, as a source file writes them. */\ninterface Kinds {\n",
    );
    for kind in &declared {
        let _ = writeln!(
            out,
            "  {}: {};",
            quoted(&kind.name),
            record(&kind.fields, 1)
        );
    }
    out.push_str("}\n");
    out
}

fn quoted(s: &str) -> String {
    Json::from(s).to_string()
}

/// `s` inside a comment, which it does not end.
fn comment(s: &str) -> String {
    crate::printable(s).replace("*/", "*\\/")
}

fn record(fields: &[Json], depth: usize) -> String {
    let pad = "  ".repeat(depth);
    let mut out = "{\n".to_owned();
    for f in fields {
        let about = about(f);
        if !about.is_empty() {
            let _ = writeln!(out, "{pad}  /** {} */", comment(&about));
        }
        let name = quoted(f["name"].as_str().unwrap_or_default());
        let maybe = if f["required"] == true { "" } else { "?" };
        let _ = writeln!(
            out,
            "{pad}  {name}{maybe}: {};",
            written(&f["type"], depth + 1)
        );
    }
    out + &pad + "}"
}

/// A type as a source file writes a value of it.
fn written(t: &Json, depth: usize) -> String {
    match t["base"].as_str().unwrap_or_default() {
        "string" => "string".to_owned(),
        "int" => "number".to_owned(),
        "bool" => "boolean".to_owned(),
        "quantity" if t["unit"] == "duration" => "Duration".to_owned(),
        "quantity" => "Bytes".to_owned(),
        "enum" => {
            let values = t["values"].as_array().into_iter().flatten();
            values.map(Json::to_string).collect::<Vec<_>>().join(" | ")
        }
        "ref" => format!("Ref<{}>", t["ref"]),
        "list" => format!("Array<{}>", written(&t["elem"], depth)),
        "map" => format!("{{ [name: string]: {} }}", written(&t["elem"], depth)),
        // A record that names no fields is checked by the control plane's own code.
        "record" => match t["fields"].as_array().filter(|f| !f.is_empty()) {
            Some(fields) => record(fields, depth),
            None => "{ [name: string]: unknown }".to_owned(),
        },
        // A later release's.
        _ => "unknown".to_owned(),
    }
}

/// What the type of a field does not say.
fn about(field: &Json) -> String {
    let t = &field["type"];
    let mut out = Vec::new();
    let unit = match t["unit"].as_str() {
        Some("duration") => " ms",
        Some(_) => " bytes",
        None => "",
    };
    match (t.get("min"), t.get("max")) {
        (Some(min), Some(max)) => out.push(format!("From {min} to {max}{unit}.")),
        (Some(min), None) => out.push(format!("At least {min}{unit}.")),
        (None, Some(max)) => out.push(format!("At most {max}{unit}.")),
        (None, None) => {}
    }
    if let Some(most) = t.get("max_len") {
        out.push(format!("At most {most} bytes long."));
    }
    if let Some(default) = field.get("default") {
        out.push(format!("Default {default}."));
    }
    match field["effect"].as_str() {
        Some("live") => out.push("A change restarts nothing.".to_owned()),
        Some("restart") => out.push("A change restarts the instance.".to_owned()),
        Some("replace") => out.push("A change replaces the instance.".to_owned()),
        Some(_) | None => {}
    }
    out.join(" ")
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn a_tenants_own_kind_is_declared_and_ends_no_comment() {
        let kind = |name: &str, class: &str, fields: Json| {
            let id = "00000000-0000-4000-8000-000000000001";
            serde_json::from_value::<Kind>(json!({"id": format!("{id}/1"), "kind_id": id, "name": name, "tenant": "root/home", "n": 1,
                "class": class, "converges": "commit", "fields": fields, "next_field": 9, "accepts": 0}))
            .expect("a kind")
        };
        let kinds = [
            kind("placement", "decision", json!([])),
            kind(
                "print-job",
                "declared",
                json!([
                    {"id": 1, "name": "on", "type": {"base": "ref", "ref": "workload"}, "required": true},
                    {"id": 2, "name": "paper", "type": {"base": "enum", "values": ["a4", "letter"]}, "default": "*/ evil(); /*"},
                    {"id": 3, "name": "trays", "type": {"base": "list", "elem": {"base": "record", "fields": [{"id": 4, "name": "size", "type": {"base": "quantity", "unit": "bytes", "min": 1}, "required": true}]}}},
                ]),
            ),
            kind("print_job", "declared", json!([])),
        ];
        let text = declarations("root/home", &kinds);
        for line in [
            "declare function printJob(name: string, fields: Kinds[\"print_job\"]): Handle<\"print_job\">;",
            "  \"print-job\": {",
            "    \"on\": Ref<\"workload\">;",
            "    \"paper\"?: \"a4\" | \"letter\";",
            "    \"trays\"?: Array<{",
            "      \"size\": Bytes;",
        ] {
            assert!(text.lines().any(|l| l == line), "{line}\n{text}");
        }
        assert!(
            !text.contains("*/ evil") && !text.contains("placement"),
            "{text}"
        );
    }
}
