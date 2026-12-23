//! The evaluating process. It holds no token and an empty environment, and before it reads a
//! byte of the source it gives up what it does not need.
//!
//! What it can still do after a fault of the engine is in the head of `lib.rs`.

use crate::engine::{Files, Loaded, run};
use crate::folder::No;
use crate::limits::TIME;
use crate::refusal::{Code, Position, Refusal};
use crate::strip::{Script, json, typescript};
use rustix::process::{Resource, Rlimit, getrlimit, setrlimit};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value as Json};
use std::collections::BTreeMap;
use std::io::{self, BufRead, Write};
use std::process::ExitCode;

/// The first line the child is given.
#[derive(Serialize, Deserialize)]
pub struct Start {
    pub entry: String,
    pub kinds: Vec<(String, Option<String>)>,
}

/// A line the child writes. A `Read` is answered with a line, a `Result<String, No>`.
#[derive(Serialize, Deserialize)]
pub enum Said {
    Read(String),
    Refused(Vec<Refusal>),
    Declared(Vec<Object>),
}

#[derive(Serialize, Deserialize)]
pub struct Object {
    pub kind: String,
    pub name: String,
    pub fields: Map<String, Json>,
    pub at: Option<Position>,
    pub over: BTreeMap<String, Position>,
}

/// Sets a limit to `n`, or leaves it where the person's own is lower.
fn limit(r: Resource, n: u64) -> io::Result<()> {
    let n = getrlimit(r).maximum.map_or(n, |most| most.min(n));
    let limit = Rlimit {
        current: Some(n),
        maximum: Some(n),
    };
    Ok(setrlimit(r, limit)?)
}

/// Fails if a descriptor came with the process beside the three pipes. The parent let none
/// pass; this is for a system where that did not work.
fn alone() -> io::Result<()> {
    let open = if cfg!(target_os = "linux") {
        "/proc/self/fd"
    } else {
        "/dev/fd"
    };
    for entry in std::fs::read_dir(open)? {
        // The folder being read is itself open, at the lowest number that was free.
        let ours = ["0", "1", "2", "3"]
            .iter()
            .any(|n| entry.as_ref().is_ok_and(|e| e.file_name() == *n));
        if !ours {
            return Err(io::ErrorKind::PermissionDenied.into());
        }
    }
    Ok(())
}

fn confine() -> io::Result<()> {
    alone()?;
    // No new descriptor: no file and no socket. The three pipes stay.
    limit(Resource::Nofile, 0)?;
    limit(Resource::Fsize, 0)?;
    limit(Resource::Core, 0)?;
    // The parent ends it sooner; this is for a parent that is gone.
    limit(Resource::Cpu, 2 * TIME.as_secs())?;
    #[cfg(target_os = "linux")]
    {
        limit(Resource::As, 1 << 30)?;
        rustix::thread::set_no_new_privs(true)?;
        rustix::process::set_dumpable_behavior(rustix::process::DumpableBehavior::NotDumpable)?;
    }
    Ok(())
}

/// The path that `from`, written in `base`, names, or why it names none.
fn target(base: &str, from: &str) -> Result<String, &'static str> {
    if !(from.starts_with("./") || from.starts_with("../")) {
        return Err("an import names a file of this folder, such as \"./base\"");
    }
    let mut path: Vec<&str> = base.split('/').collect();
    path.pop();
    for part in from.split('/') {
        match part {
            "" | "." => {}
            ".." => {
                path.pop().ok_or("it is outside the file's folder")?;
            }
            name => path.push(name),
        }
    }
    let path = path.join("/");
    let name = path.rsplit('/').next().unwrap_or_default();
    match name.rsplit_once('.') {
        None if !name.is_empty() => Ok(path + ".ts"),
        Some((_, "ts" | "json")) => Ok(path),
        Some(_) | None => Err("only .ts and .json files can be imported"),
    }
}

struct Pipe {
    input: io::StdinLock<'static>,
    output: io::Stdout,
}

impl Pipe {
    fn say(&mut self, said: &Said) -> io::Result<()> {
        let mut line = serde_json::to_vec(said)?;
        line.push(b'\n');
        self.output.write_all(&line)?;
        self.output.flush()
    }

    fn hear<T: for<'a> Deserialize<'a>>(&mut self) -> io::Result<T> {
        let mut line = String::new();
        self.input.read_line(&mut line)?;
        Ok(serde_json::from_str(&line)?)
    }

    fn read(&mut self, path: &str) -> io::Result<Result<String, No>> {
        self.say(&Said::Read(path.to_owned()))?;
        self.hear()
    }

    /// The entry file and all it imports. Every file an import names is run, whether or not its
    /// names are used.
    fn gather(&mut self, entry: &str) -> io::Result<Result<Files, Vec<Refusal>>> {
        let mut files = Files::new();
        let mut next = vec![(entry.to_owned(), None::<(String, Position)>)];
        while let Some((path, by)) = next.pop() {
            if files.contains_key(&path) {
                continue;
            }
            let whole = Position {
                file: path.clone(),
                line: 0,
                column: 0,
                text: String::new(),
            };
            let text = match self.read(&path)? {
                Ok(text) => text,
                Err(no) => {
                    let (code, why) = match no {
                        No::Refused(why) => (
                            if by.is_some() {
                                Code::T0102
                            } else {
                                Code::T0101
                            },
                            why,
                        ),
                        No::Limit(why) => (Code::T0205, format!("evaluation stopped: {why}")),
                    };
                    let refusal = match by {
                        Some((from, at)) if code == Code::T0102 => not_imported(&from, &why, at),
                        Some((_, at)) => Refusal::new(code, why, Some(at)),
                        None => Refusal::new(code, why, Some(whole)),
                    };
                    return Ok(Err(vec![refusal]));
                }
            };
            let script = if path.ends_with(".json") {
                json(&path, &text)
            } else {
                typescript(&path, text)
            };
            let Script {
                js,
                imports,
                calls,
                loops,
            } = match script {
                Ok(script) => script,
                Err(refusals) => return Ok(Err(refusals)),
            };
            let mut named = Vec::new();
            for import in imports {
                match target(&path, &import.from) {
                    Ok(target) => {
                        next.push((
                            target.clone(),
                            Some((import.from.clone(), import.at.clone())),
                        ));
                        named.push((import, target));
                    }
                    Err(why) => return Ok(Err(vec![not_imported(&import.from, why, import.at)])),
                }
            }
            files.insert(
                path,
                Loaded {
                    js,
                    imports: named,
                    calls,
                    loops,
                },
            );
        }
        Ok(Ok(files))
    }

    fn serve(&mut self) -> io::Result<()> {
        let Start { entry, kinds } = self.hear()?;
        let declared = self
            .gather(&entry)?
            .and_then(|files| run(files, &entry, &kinds));
        self.say(&match declared {
            Err(refusals) => Said::Refused(refusals),
            Ok(objects) => Said::Declared(
                objects
                    .into_iter()
                    .map(|o| Object {
                        kind: o.kind,
                        name: o.name,
                        fields: o.fields,
                        at: o.at,
                        over: o.over,
                    })
                    .collect(),
            ),
        })
    }
}

fn not_imported(from: &str, why: &str, at: Position) -> Refusal {
    Refusal::new(
        Code::T0102,
        format!("the file may not import {from:?}: {why}"),
        Some(at),
    )
}

/// The whole of the evaluating process.
pub fn child() -> ExitCode {
    if confine().is_err() {
        return ExitCode::FAILURE;
    }
    // A stack of its own size, whatever the person's shell allows. No other thread or process
    // follows it.
    let work = || {
        limit(Resource::Nproc, 0)?;
        Pipe {
            input: io::stdin().lock(),
            output: io::stdout(),
        }
        .serve()
    };
    let done = std::thread::Builder::new()
        .stack_size(64 << 20)
        .spawn(work)
        .map(std::thread::JoinHandle::join);
    match done {
        Ok(Ok(Ok(()))) => ExitCode::SUCCESS,
        Ok(Ok(Err(_)) | Err(_)) | Err(_) => ExitCode::FAILURE,
    }
}

#[cfg(test)]
mod tests {
    use super::target;

    #[test]
    fn an_import_names_a_file_of_the_folder() {
        for (base, from, want) in [
            ("page.ts", "./base", "base.ts"),
            ("page.ts", ".//sub/./x.json", "sub/x.json"),
            ("sub/page.ts", "../base.ts", "base.ts"),
        ] {
            assert_eq!(target(base, from), Ok(want.to_owned()), "{from}");
        }
        for from in [
            "../x",
            "./sub/../../x",
            "/etc/passwd",
            "fs",
            "node:fs",
            "https://x.example/a.ts",
            "./a.js",
            "./.ts/..",
            "",
            "./",
        ] {
            assert!(target("page.ts", from).is_err(), "{from}");
        }
    }
}
