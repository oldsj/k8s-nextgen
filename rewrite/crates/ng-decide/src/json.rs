//! JSON text as Go's `encoding/json` writes it, for the values a decision carries: a string,
//! and a map of strings with its keys in byte order. The first build's decisions are written
//! by `json.Marshal`, so its escapes are copied: `<`, `>` and `&` as `\u003c`, `\u003e` and
//! `\u0026`, U+2028 and U+2029 escaped, `\b`, `\f`, `\n`, `\r` and `\t` by letter, any other
//! control character as `\u00XX` in lowercase hexadecimal, everything else as it is.

use alloc::collections::BTreeMap;
use alloc::string::String;

const HEX: &[u8; 16] = b"0123456789abcdef";

/// Appends `s` as a JSON string.
pub fn string(s: &str, out: &mut String) {
    out.push('"');
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\u{8}' => out.push_str("\\b"),
            '\u{c}' => out.push_str("\\f"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            '\u{2028}' => out.push_str("\\u2028"),
            '\u{2029}' => out.push_str("\\u2029"),
            '<' | '>' | '&' => escape_byte(c as u8, out),
            c if (c as u32) < 0x20 => escape_byte(c as u8, out),
            c => out.push(c),
        }
    }
    out.push('"');
}

fn escape_byte(b: u8, out: &mut String) {
    out.push_str("\\u00");
    out.push(char::from(HEX[usize::from(b >> 4)]));
    out.push(char::from(HEX[usize::from(b & 0xf)]));
}

/// Appends a map of strings as a JSON object, its keys in byte order as Go sorts them.
pub fn map(m: &BTreeMap<String, String>, out: &mut String) {
    out.push('{');
    for (i, (k, v)) in m.iter().enumerate() {
        if i > 0 {
            out.push(',');
        }
        string(k, out);
        out.push(':');
        string(v, out);
    }
    out.push('}');
}

/// `s` as a JSON string, on its own.
pub fn quoted(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    string(s, &mut out);
    out
}
