//! One source file, made ready for the engine: its types become blanks, so every line and
//! column stays the file's own, and what it imports is found with its place.

use crate::refusal::{Code, Position, Refusal};
use std::collections::HashMap;
use std::sync::{Arc, Mutex, PoisonError};
use swc_common::errors::{DiagnosticBuilder, Emitter, Handler};
use swc_common::sync::Lrc;
use swc_common::{BytePos, FileName, SourceFile, SourceMap, Span, Spanned};
use swc_ecma_parser::lexer::Lexer;
use swc_ecma_parser::unstable::Capturing;
use swc_ecma_parser::{EsSyntax, Parser, StringInput, Syntax};
use swc_ts_fast_strip::{Mode, Options, operate};

/// A source file in the engine's language.
pub struct Script {
    pub js: String,
    pub imports: Vec<Import>,
    pub calls: Vec<Range>,
    pub loops: Vec<Range>,
}

/// A call by a plain name, or a loop, from its first word to its last. The engine notes the
/// place of a call's arguments and not the call's own, and of a loop it notes nothing.
pub struct Range {
    pub word: String,
    /// A call's first argument as written, if it is one word: `"web"`.
    pub first: String,
    /// Line and column.
    pub from: (usize, usize),
    pub to: (usize, usize),
}

pub struct Import {
    /// As written: `./base`.
    pub from: String,
    /// The names it takes, but for a default and a namespace.
    pub names: Vec<String>,
    pub at: Position,
}

/// What the stripper has to say, and where.
type Said = Vec<(String, Option<BytePos>)>;

struct Collect(Arc<Mutex<Said>>);

impl Emitter for Collect {
    fn emit(&mut self, db: &mut DiagnosticBuilder<'_>) {
        let said = (db.message(), db.span.primary_span().map(|s| s.lo));
        self.0
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .push(said);
    }
}

fn place(cm: &SourceMap, file: &str, at: BytePos) -> Position {
    let p = cm.lookup_char_pos(at);
    Position {
        file: file.to_owned(),
        line: p.line,
        column: p.col.0 + 1,
        text: String::new(),
    }
}

fn refuse(message: impl Into<String>, at: Position) -> Refusal {
    Refusal::new(Code::T0101, message, Some(at))
}

type Read<'a> = Parser<Capturing<Lexer<'a>>>;

/// A parser of `source` that keeps the words it reads.
fn parser(source: &SourceFile) -> Read<'_> {
    let syntax = Syntax::Es(EsSyntax {
        import_attributes: true,
        ..EsSyntax::default()
    });
    Parser::new_from(Capturing::new(Lexer::new(
        syntax,
        Default::default(),
        StringInput::from(source),
        None,
    )))
}

/// The words `parser` has read, each with its place. A word is the text as written.
fn words<'a>(parser: &mut Read<'_>, source: &'a SourceFile) -> Vec<(&'a str, BytePos)> {
    let tokens = parser.input_mut().iter_mut().take();
    let at = |p: BytePos| (p - source.start_pos).0 as usize;
    let word = |s: Span| source.src.get(at(s.lo)..at(s.hi)).unwrap_or_default();
    tokens.iter().map(|t| (word(t.span), t.span.lo)).collect()
}

/// Whether a closing bracket answers this word. A template's text ends in `${` where it opens.
fn opens(word: &str) -> bool {
    matches!(word, "(" | "[" | "{") || word.ends_with("${")
}

/// Keys written twice in one object literal: the engine would keep the last and say nothing. A
/// spread and a key after it are no such pair, and neither are computed keys.
fn twice(cm: &SourceMap, file: &str, words: &[(&str, BytePos)]) -> Vec<Refusal> {
    let word = |i: usize| words.get(i).map_or("", |w| w.0);
    let mut refusals = Vec::new();
    // The brackets that are open, each with the keys seen in it and what it has to say. What
    // closes with `=` after it takes an object apart, where a key may stand twice.
    let mut open: Vec<(HashMap<String, BytePos>, Vec<Refusal>)> = Vec::new();
    // Where each of them opened.
    let mut opened: Vec<usize> = Vec::new();
    for (i, (text, at)) in words.iter().enumerate() {
        let starts = i > 0 && matches!(word(i - 1), "{" | ",");
        let mut key = (starts && matches!(word(i + 1), ":" | "," | "}")).then_some(i);
        if opens(text) {
            open.push(Default::default());
            opened.push(i);
            continue;
        }
        if matches!(*text, ")" | "]" | "}") {
            let from = opened.pop().unwrap_or_default();
            if let Some((_, said)) = open.pop()
                && word(i + 1) != "="
            {
                refusals.extend(said);
            }
            // Parameters with a body after them belong to a method, whose name is a key.
            let named = *text == ")" && word(i + 1) == "{" && from > 1;
            key = (named && matches!(word(from - 2), "{" | ",")).then(|| from - 1);
        }
        if opened.last().is_none_or(|o| word(*o) != "{") {
            continue;
        }
        let Some((key, at)) =
            key.and_then(|k| Some((name(word(k))?, words.get(k).map_or(*at, |w| w.1))))
        else {
            continue;
        };
        let Some((keys, said)) = open.last_mut() else {
            continue;
        };
        if let Some(first) = keys.insert(key.clone(), at) {
            let why = format!(
                "the key {key:?} is written twice in one object, and only the last would count"
            );
            let mut refusal = refuse(why, place(cm, file, at));
            refusal.also = Some(("first written".to_owned(), place(cm, file, first)));
            said.push(refusal);
        }
    }
    refusals
}

/// The key that a word names, if it is a word that can be one.
fn name(word: &str) -> Option<String> {
    match word.chars().next()? {
        '"' => serde_json::from_str(word).ok(),
        '\'' => Some(word.trim_matches('\'').to_owned()),
        c if c.is_alphanumeric() || matches!(c, '_' | '$') => Some(word.to_owned()),
        _ => None,
    }
}

/// Data: a module whose default is what the file holds.
pub fn json(file: &str, text: &str) -> Result<Script, Vec<Refusal>> {
    let read =
        serde_json::from_str::<serde_json::Value>(text).and_then(|_| serde_json::to_string(text));
    let quoted = read.map_err(|e| {
        let at = Position {
            file: file.to_owned(),
            line: e.line(),
            column: e.column().max(1),
            text: String::new(),
        };
        vec![refuse("the file is not JSON", at)]
    })?;
    // JSON is an expression of the language, so the same reader finds its keys.
    let cm = SourceMap::default();
    let source = cm.new_source_file(Lrc::new(FileName::Anon), text.to_owned());
    let mut parser = parser(&source);
    let failed = parser.parse_expr().err();
    let mut refusals = twice(&cm, file, &words(&mut parser, &source));
    if let Some(e) = failed
        && refusals.is_empty()
    {
        refusals.push(refuse(e.kind().msg(), place(&cm, file, e.span().lo)));
    }
    if !refusals.is_empty() {
        return Err(refusals);
    }
    Ok(Script {
        // A string of JSON is a string of the engine's language too.
        js: format!("export default JSON.parse({quoted});"),
        imports: Vec::new(),
        calls: Vec::new(),
        loops: Vec::new(),
    })
}

pub fn typescript(file: &str, text: String) -> Result<Script, Vec<Refusal>> {
    let cm = Lrc::new(SourceMap::default());
    let said = Arc::new(Mutex::new(Said::new()));
    let handler = Handler::with_emitter(false, false, Box::new(Collect(Arc::clone(&said))));
    let options = Options {
        module: Some(true),
        mode: Mode::StripOnly,
        ..serde_json::from_str("{}").unwrap_or_default()
    };
    let js = match operate(&cm, &handler, text, options) {
        Ok(out) => out.code,
        Err(e) => {
            let said = said.lock().unwrap_or_else(PoisonError::into_inner);
            let refusal = |(message, at): &(String, Option<BytePos>)| {
                Refusal::new(
                    Code::T0101,
                    message.clone(),
                    at.map(|at| place(&cm, file, at)),
                )
            };
            let all: Vec<Refusal> = said.iter().map(refusal).collect();
            return Err(if all.is_empty() {
                vec![Refusal::new(Code::T0101, e.message, None)]
            } else {
                all
            });
        }
    };

    // Read once more with the types gone, so what is found is what will run.
    let cm = SourceMap::default();
    let source = cm.new_source_file(Lrc::new(FileName::Anon), js.clone());
    let mut parser = parser(&source);
    let module = parser.parse_module();
    let mut errors = parser.take_errors();
    let module = match module {
        Ok(module) if errors.is_empty() => module,
        Ok(_) => {
            return Err(errors
                .into_iter()
                .map(|e| refuse(e.kind().msg(), place(&cm, file, e.span().lo)))
                .collect());
        }
        Err(e) => {
            errors.insert(0, e);
            return Err(errors
                .into_iter()
                .map(|e| refuse(e.kind().msg(), place(&cm, file, e.span().lo)))
                .collect());
        }
    };

    // Nothing in a source file waits, so nothing in it is left half done; and what it imports is
    // known before it runs.
    let tokens = words(&mut parser, &source);
    let refusals = twice(&cm, file, &tokens);
    if !refusals.is_empty() {
        return Err(refusals);
    }
    let word = |i: usize| tokens.get(i).map(|t| t.0);
    let range = |from: usize, to: usize| {
        let at = |i: usize| {
            tokens.get(i).map_or((usize::MAX, 0), |t| {
                let p = cm.lookup_char_pos(t.1);
                (p.line, p.col.0 + 1)
            })
        };
        let word = |i| word(i).unwrap_or_default().to_owned();
        Range {
            word: word(from),
            first: word(from + 2),
            from: at(from),
            to: at(to),
        }
    };
    // The token that closes what opens at `i`.
    let close = |i: usize| {
        let mut depth = 0_usize;
        for j in i..tokens.len() {
            match word(j) {
                Some(w) if opens(w) => depth += 1,
                Some(")" | "]" | "}") => depth = depth.saturating_sub(1),
                Some(_) | None => {}
            }
            if depth == 0 {
                return j;
            }
        }
        tokens.len()
    };
    let (mut calls, mut loops) = (Vec::new(), Vec::new());
    for (i, token) in tokens.iter().enumerate() {
        let member = i > 0 && matches!(word(i - 1), Some("." | "?."));
        let at = || place(&cm, file, token.1);
        match word(i) {
            Some("await") if !member && word(i + 1) != Some(":") => {
                return Err(vec![refuse(
                    "await: a source file runs once, to its end, and waits for nothing",
                    at(),
                )]);
            }
            Some("import") if !member && word(i + 1) == Some("(") => {
                return Err(vec![Refusal::new(
                    Code::T0102,
                    "the file may not use import(): an import stands at the top, by name",
                    Some(at()),
                )]);
            }
            Some("while" | "for") if !member && word(i + 1) == Some("(") => {
                let body = close(i + 1) + 1;
                let ends = |j: &usize| matches!(word(*j), Some(";") | None);
                let end = if word(body) == Some("{") {
                    close(body)
                } else {
                    (body..).find(ends).unwrap_or(body)
                };
                loops.push(range(i, end));
            }
            Some("do") if !member && word(i + 1) == Some("{") => loops.push(range(i, close(i + 1))),
            Some(_) if !member && word(i + 1) == Some("(") => calls.push(range(i, close(i + 1))),
            Some(_) | None => {}
        }
    }

    let mut imports = Vec::new();
    for decl in module.body.iter().filter_map(|item| item.as_module_decl()) {
        let (src, with, names) = if let Some(d) = decl.as_import() {
            let named = d.specifiers.iter().filter_map(|s| s.as_named());
            let name = named.map(|n| {
                n.imported
                    .as_ref()
                    .map_or(n.local.sym.to_string(), |i| i.atom().to_string())
            });
            (&d.src, &d.with, name.collect())
        } else if let Some(d) = decl.as_export_all() {
            (&d.src, &d.with, Vec::new())
        } else if let Some((d, src)) = decl
            .as_export_named()
            .and_then(|d| Some((d, d.src.as_ref()?)))
        {
            (src, &d.with, Vec::new())
        } else {
            continue;
        };
        let at = place(&cm, file, src.span.lo);
        let from = src.value.to_string_lossy().into_owned();
        if let Some(with) = with {
            let span = with.span();
            let text = js
                .get(
                    (span.lo - source.start_pos).0 as usize
                        ..(span.hi - source.start_pos).0 as usize,
                )
                .unwrap_or("");
            let plain: String = text.chars().filter(|c| !c.is_whitespace()).collect();
            let json = matches!(
                plain.trim_end_matches([',', '}']),
                "{type:\"json\"" | "{type:'json'"
            );
            if !json || !from.ends_with(".json") {
                let why = format!(
                    "the file may not import {from:?} so: the one import attribute is {{ type: \"json\" }}, on a .json file"
                );
                return Err(vec![Refusal::new(Code::T0102, why, Some(at))]);
            }
        }
        imports.push(Import { from, names, at });
    }
    Ok(Script {
        js,
        imports,
        calls,
        loops,
    })
}

#[cfg(test)]
mod tests {
    use super::{json, typescript};

    #[test]
    fn a_key_stands_once_in_an_object() {
        for (text, places) in [
            ("f({ a: 1,\n b: { a: 1 },\n a: 2 })", Some((3, 1))),
            ("f({ a: 1, \"a\": 2 })", Some((1, 1))),
            ("f({ 'a': `x${{ a: 1 }}`, b, a() {} })", Some((1, 1))),
            ("const a = 1; f({ a,\n a })", Some((2, 1))),
            ("f({ a: 1 as any,\n a: 2 satisfies number })", Some((2, 1))),
            (
                "f({ ...{ a: 1 }, a: 2 }, { a: 3 }, [{ a: 1 }, { a: 2 }])",
                None,
            ),
            (
                "f({ a: x ? b : c, b: 1, c: g(0, a, a, 1), d: [0, a, a, 1] })",
                None,
            ),
            ("const { a: x, a: y } = o; { f(a), f(a); }", None),
            ("switch (a) { case b: case b: }", None),
        ] {
            let refusals = typescript("page.ts", text.to_owned()).err();
            let got = refusals.map(|all| {
                assert_eq!(all.len(), 1, "{text}");
                (
                    all[0].at.as_ref().map_or(0, |at| at.line),
                    all[0].also.as_ref().map_or(0, |(_, at)| at.line),
                )
            });
            assert_eq!(got, places, "{text}");
        }
        assert!(
            json(
                "a.json",
                r#"[{"a": {"b": 1}, "b": 2}, {"a": 1}, -1.5e3, null]"#
            )
            .is_ok()
        );
        assert!(json("a.json", "{\"a\": 1,\n\"\\u0061\": 2}").is_err());
    }
}
