//! Runs the scripts of one source file in QuickJS, within the limits.
//!
//! The engine is given the language and nothing beside it: no date, no timer, no shared memory,
//! no weak reference, no file and no socket. `prelude.js` seals the rest and adds the calls.

use crate::limits::{BYTES, MEMORY, OBJECTS, STACK, STEPS, STEPS_A_TICK};
use crate::refusal::{Code, Position, Refusal};
use crate::strip::{Import, Range};
use rquickjs::context::{EvalOptions, intrinsic};
use rquickjs::loader::{ImportAttributes, Loader, Resolver};
use rquickjs::module::Declared;
use rquickjs::{
    CatchResultExt, CaughtError, Coerced, Context, Ctx, Error, Function, Module, Runtime, Value,
};
use serde::Deserialize;
use serde_json::{Map, Value as Json};
use std::cell::{Cell, RefCell};
use std::collections::BTreeMap;
use std::hash::{DefaultHasher, Hash, Hasher};
use std::rc::Rc;

/// One file of the source, stripped, with the file that each import names.
pub struct Loaded {
    pub js: String,
    pub imports: Vec<(Import, String)>,
    pub calls: Vec<Range>,
    pub loops: Vec<Range>,
}

pub type Files = BTreeMap<String, Loaded>;

/// One object as it was declared, references still marked (`prelude.js`, `copy`).
pub struct Declaration {
    pub kind: String,
    pub name: String,
    pub fields: Map<String, Json>,
    pub at: Option<Position>,
    /// The fields an override wrote, and where.
    pub over: BTreeMap<String, Position>,
}

/// Imports were followed before anything ran, so the engine only looks them up.
struct Found(Rc<Files>);

impl Resolver for Found {
    fn resolve<'js>(
        &mut self,
        _: &Ctx<'js>,
        base: &str,
        name: &str,
        _: Option<ImportAttributes<'js>>,
    ) -> rquickjs::Result<String> {
        let imports = self.0.get(base).into_iter().flat_map(|f| &f.imports);
        let target = imports
            .into_iter()
            .find(|(i, _)| i.from == name)
            .map(|(_, target)| target.clone());
        target.ok_or_else(|| Error::new_resolving(base, name))
    }
}

impl Loader for Found {
    fn load<'js>(
        &mut self,
        ctx: &Ctx<'js>,
        name: &str,
        _: Option<ImportAttributes<'js>>,
    ) -> rquickjs::Result<Module<'js, Declared>> {
        let file = self.0.get(name).ok_or_else(|| Error::new_loading(name))?;
        Module::declare(ctx.clone(), name, file.js.as_str())
    }
}

/// An error as the engine gives it: its words, and the stack that says where.
struct Thrown {
    message: String,
    stack: String,
}

fn text(value: &Value<'_>) -> String {
    value
        .get::<Coerced<String>>()
        .map_or_else(|_| "a value that is no text".to_owned(), |c| c.0)
}

impl Thrown {
    fn new(error: CaughtError<'_>) -> Thrown {
        match error {
            CaughtError::Exception(e) => {
                let name: Option<Coerced<String>> = e.as_object().get("name").ok();
                let name = name.map_or_else(|| "Error".to_owned(), |n| n.0);
                Thrown {
                    message: format!("{name}: {}", e.message().unwrap_or_default()),
                    stack: e.stack().unwrap_or_default(),
                }
            }
            CaughtError::Value(v) => Thrown {
                message: text(&v),
                stack: String::new(),
            },
            CaughtError::Error(e) => Thrown {
                message: e.to_string(),
                stack: String::new(),
            },
        }
    }
}

/// The innermost place of a stack that is in the person's files. A frame is
/// `at NAME (FILE:LINE:COLUMN)`; the prelude's are `<prelude>`.
fn place(files: &Files, stack: &str) -> Option<Position> {
    stack.lines().find_map(|frame| {
        let mut parts = frame.trim_end().trim_end_matches(')').rsplitn(3, ':');
        let (column, line, head) = (
            parts.next()?.parse().ok()?,
            parts.next()?.parse().ok()?,
            parts.next()?,
        );
        let within = |f: &&String| {
            head.strip_suffix(f.as_str())
                .is_some_and(|h| h.ends_with('(') || h.ends_with("at "))
        };
        let file = files.keys().filter(within).max_by_key(|f| f.len())?;
        Some(Position {
            file: file.clone(),
            line,
            column,
            text: String::new(),
        })
    })
}

/// The place of the call by one of `words` that `stack` tells of: the prelude's own calls. When
/// one stands inside another, the object's name tells which.
fn call(files: &Files, stack: &str, words: &[&str], name: &str) -> Option<Position> {
    let mut at = place(files, stack)?;
    let here = (at.line, at.column);
    let around = |r: &&Range| words.contains(&r.word.as_str()) && r.from <= here && here <= r.to;
    let named = |r: &Range| r.first.get(1..r.first.len().saturating_sub(1)) == Some(name);
    let calls = files.get(&at.file).into_iter().flat_map(|f| &f.calls);
    // The last to begin is the innermost.
    if let Some(r) = calls.filter(around).max_by_key(|r| (named(r), r.from)) {
        (at.line, at.column) = r.from;
    }
    Some(at)
}

/// Where a run past its steps was. The engine knows the last call before that; an endless loop
/// that makes none begins after it.
fn endless(files: &Files, stack: &str) -> Option<Position> {
    let mut at = place(files, stack)?;
    let here = (at.line, at.column);
    let loops = &files.get(&at.file)?.loops;
    if !loops.iter().any(|r| r.from <= here && here <= r.to)
        && let Some(next) = loops
            .iter()
            .map(|r| r.from)
            .filter(|from| *from > here)
            .min()
    {
        (at.line, at.column) = next;
    }
    Some(at)
}

/// The import that asks a file for a name it does not export. The engine says which, and not
/// where.
fn missing_export(files: &Files, message: &str) -> Option<Refusal> {
    let rest = &message[message.find("Could not find export '")? + 23..];
    let (name, rest) = rest.split_once("' in module '")?;
    let module = rest.strip_suffix('\'')?;
    let imports = files.values().flat_map(|f| &f.imports);
    let (import, _) = imports
        .into_iter()
        .find(|(i, target)| target == module && i.names.iter().any(|n| n == name))?;
    let why = format!("{module} exports no {name:?}: if it is a type, write `import type`");
    Some(Refusal::new(Code::T0102, why, Some(import.at.clone())))
}

fn refusal(files: &Files, stopped: bool, thrown: &Thrown) -> Refusal {
    let at = if stopped {
        endless(files, &thrown.stack)
    } else {
        place(files, &thrown.stack)
    };
    let message = thrown.message.as_str();
    if stopped {
        return Refusal::new(
            Code::T0201,
            format!(
                "evaluation stopped: it ran past its limit of {} million steps",
                STEPS / 1_000_000
            ),
            at,
        );
    }
    match message {
        "InternalError: out of memory" => Refusal::new(
            Code::T0202,
            format!(
                "evaluation stopped: it used more than its {} MiB of memory",
                MEMORY >> 20
            ),
            at,
        ),
        "RangeError: Maximum call stack size exceeded" => Refusal::new(
            Code::T0203,
            "evaluation stopped: its calls went too deep",
            at,
        ),
        _ => match missing_export(files, message) {
            Some(refusal) => refusal,
            None if message.starts_with("SyntaxError: ") => {
                Refusal::new(Code::T0101, &message[13..], at)
            }
            None => Refusal::new(Code::T0103, format!("the source file threw: {message}"), at),
        },
    }
}

/// What the prelude hands over at the end.
#[derive(Deserialize)]
struct Finished {
    objects: Vec<Object>,
    refused: Vec<Refused>,
}

#[derive(Deserialize)]
struct Object {
    kind: String,
    name: String,
    fields: Map<String, Json>,
    stack: String,
    over: BTreeMap<String, String>,
}

#[derive(Deserialize)]
struct Refused {
    code: Code,
    message: String,
    stack: String,
    first: Option<String>,
}

/// Runs `entry` and what it imports. `kinds` are the names of the kinds, each with the name of
/// its function.
pub fn run(
    files: Files,
    entry: &str,
    kinds: &[(String, Option<String>)],
) -> Result<Vec<Declaration>, Vec<Refusal>> {
    let internal = |e: &dyn std::fmt::Display| {
        vec![Refusal::new(
            Code::T0206,
            format!("the engine did not start: {e}"),
            None,
        )]
    };
    let words = kinds.iter().filter_map(|(_, call)| call.as_deref());
    let words: Vec<&str> = words.chain(["declare"]).collect();
    let files = Rc::new(files);
    let runtime = Runtime::new().map_err(|e| internal(&e))?;
    runtime.set_max_stack_size(STACK);
    runtime.set_loader(Found(Rc::clone(&files)), Found(Rc::clone(&files)));
    // A promise rejected with nobody to handle it, by the hash of its identity.
    let unhandled: Rc<RefCell<Vec<(u64, Thrown)>>> = Rc::default();
    let keep = Rc::clone(&unhandled);
    runtime.set_host_promise_rejection_tracker(Some(Box::new(
        move |_, promise, reason, handled| {
            let mut hasher = DefaultHasher::new();
            promise.hash(&mut hasher);
            let id = hasher.finish();
            if handled {
                keep.borrow_mut().retain(|(other, _)| *other != id);
            } else {
                let error = match reason
                    .clone()
                    .into_object()
                    .and_then(rquickjs::Exception::from_object)
                {
                    Some(e) => CaughtError::Exception(e),
                    None => CaughtError::Value(reason),
                };
                keep.borrow_mut().push((id, Thrown::new(error)));
            }
        },
    )));
    let context = Context::builder()
        .with::<intrinsic::Eval>()
        .with::<intrinsic::RegExpCompiler>()
        .with::<intrinsic::RegExp>()
        .with::<intrinsic::Json>()
        .with::<intrinsic::MapSet>()
        .with::<intrinsic::Promise>()
        .build(&runtime)
        .map_err(|e| internal(&e))?;

    let (left, stopped) = (Cell::new(STEPS / STEPS_A_TICK), Rc::new(Cell::new(false)));
    let stop = Rc::clone(&stopped);
    runtime.set_interrupt_handler(Some(Box::new(move || {
        left.set(left.get().saturating_sub(1));
        stop.set(left.get() == 0);
        stop.get()
    })));
    runtime.set_memory_limit(MEMORY);

    context.with(|ctx| {
        let mut options = EvalOptions::default();
        options.filename = Some("<prelude>".to_owned());
        let install: Function = ctx
            .eval_with_options(include_str!("prelude.js"), options)
            .catch(&ctx)
            .map_err(|e| internal(&e))?;
        let kinds = serde_json::to_string(kinds).map_err(|e| internal(&e))?;
        let finish: Function = install
            .call((kinds, OBJECTS, BYTES))
            .catch(&ctx)
            .map_err(|e| internal(&e))?;

        let ran = (|| {
            let source = files.get(entry).map(|f| f.js.as_str()).unwrap_or_default();
            let (_, done) = Module::declare(ctx.clone(), entry, source)?.eval()?;
            // Callbacks of promises run before the end. One that throws rejects its promise,
            // which the tracker keeps, but for the stop at a limit.
            while ctx.drain_jobs().is_err() && !stopped.get() {}
            done.result::<()>().unwrap_or(Ok(()))
        })();
        let ran = ran.catch(&ctx).map_err(Thrown::new);
        let finished: Result<String, Thrown> = finish.call(()).catch(&ctx).map_err(Thrown::new);
        // What the prelude refused comes first: the file may have caught the error.
        let finished = finished.map(|json| serde_json::from_str::<Finished>(&json));
        if let Ok(Ok(Finished { refused, .. })) = &finished
            && let Some(r) = refused.first()
        {
            let mut refusal = Refusal::new(
                r.code,
                r.message.clone(),
                call(&files, &r.stack, &words, ""),
            );
            refusal.also = r
                .first
                .as_ref()
                .and_then(|s| call(&files, s, &words, ""))
                .map(|at| ("first declared".to_owned(), at));
            return Err(vec![refusal]);
        }
        if let Err(thrown) = &ran {
            return Err(vec![refusal(&files, stopped.get(), thrown)]);
        }
        if let Some((_, thrown)) = unhandled.borrow().first() {
            return Err(vec![refusal(&files, stopped.get(), thrown)]);
        }
        let finished = match finished {
            Ok(Ok(finished)) if !stopped.get() => finished,
            Ok(Ok(_)) => {
                return Err(vec![refusal(
                    &files,
                    true,
                    &Thrown {
                        message: String::new(),
                        stack: String::new(),
                    },
                )]);
            }
            Ok(Err(e)) => return Err(internal(&e)),
            Err(thrown) => return Err(vec![refusal(&files, stopped.get(), &thrown)]),
        };
        let declaration = |o: Object| {
            let over = o.over.iter().filter_map(|(field, stack)| {
                Some((field.clone(), call(&files, stack, &["override"], "")?))
            });
            Declaration {
                at: call(&files, &o.stack, &words, &o.name),
                over: over.collect(),
                kind: o.kind,
                name: o.name,
                fields: o.fields,
            }
        };
        Ok(finished.objects.into_iter().map(declaration).collect())
    })
}
