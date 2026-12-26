//! The program `nextgen`, the command line.
//!
//! Each command prints for a person: what happened first, then the next step. With `--json` it
//! prints one JSON document and nothing else, a refusal included. The exit code says the same
//! to a script (`fail.rs`).
#![forbid(unsafe_code)]

mod api;
mod args;
mod backup;
mod cluster;
mod credential;
mod fail;
mod http;
mod machine;
mod raise;
mod read;
mod restore;
mod secret;
mod show;
mod table;
mod terminal;
mod view;
mod volume;
mod write;

use args::Args;
use fail::Fail;
use ng_apitypes::{Json, Map};
use std::io::Write;
use std::process::ExitCode;

/// Where a command prints.
pub struct Out {
    json: bool,
    document: Json,
}

impl Out {
    /// A line for a person.
    pub fn line(&self, text: impl AsRef<str>) {
        if !self.json {
            put(&credential::as_typed(text.as_ref()));
        }
    }

    /// One part of the document for a program.
    pub fn part(&mut self, name: &str, value: Json) {
        if let Json::Object(parts) = &mut self.document {
            parts.insert(name.to_owned(), value);
        }
    }

    /// Puts all parts so far into one of this name, for a command that writes twice.
    pub fn gather(&mut self, name: &str) {
        let parts = std::mem::replace(&mut self.document, Json::Object(Map::new()));
        self.part(name, parts);
    }

    /// The whole of it.
    pub fn whole(&mut self, value: Json) {
        self.document = value;
    }
}

/// Prints a line. Nobody reads any more when it fails, as after `| head`: the command ends
/// there, and before anything it has yet to write.
fn put(text: &str) {
    if writeln!(std::io::stdout(), "{text}").is_err() {
        std::process::exit(1);
    }
}

fn run(words: &[String], out: &mut Out) -> Result<u8, Fail> {
    if let Some((command, n)) = table::find(words) {
        return (command.run)(&Args::parse(command, &words[n..])?, out);
    }
    // The word is not repeated: it may be a token typed in the wrong place.
    let near = words
        .first()
        .map(|w| table::commands(w))
        .unwrap_or_default();
    Err(Fail::usage(if near.is_empty() {
        "there is no such command; `nextgen help` lists them".to_owned()
    } else {
        format!("there is no such command; there are\n{near}")
    }))
}

/// The help of the command that these words name, else of all.
fn help(words: &[String]) -> String {
    let one = || words.first().and_then(|w| table::only(w));
    match (
        table::find(words)
            .map(|(c, _)| c)
            .filter(|c| c.is_here())
            .or_else(one),
        words.first().map(|w| table::commands(w)),
    ) {
        (Some(command), _) => command.usage(),
        (None, Some(group)) if !group.is_empty() => group,
        (None, _) => table::usage(),
    }
}

fn main() -> ExitCode {
    let mut words: Vec<String> = Vec::new();
    for word in std::env::args_os().skip(1) {
        match word.into_string() {
            Ok(word) => words.push(word),
            Err(_) => {
                eprintln!("nextgen: an argument is not text in UTF-8");
                return ExitCode::from(1);
            }
        }
    }
    let Some(command) = words.first().cloned() else {
        eprintln!("{}", table::usage());
        return ExitCode::from(1);
    };
    if command == ng_author::CHILD {
        return ng_author::child();
    }
    if matches!(command.as_str(), "help" | "--help" | "-h") {
        put(&help(&words[1..]));
        return ExitCode::SUCCESS;
    }
    if words.iter().any(|w| w == "--help" || w == "-h") {
        put(&help(&words));
        return ExitCode::SUCCESS;
    }
    let json = words.iter().any(|w| w == "--json");
    words.retain(|w| w != "--json");
    let mut out = Out {
        json,
        document: Json::Object(Map::new()),
    };
    let code = run(&words, &mut out).unwrap_or_else(|fail| {
        if json {
            for (name, value) in fail.json() {
                out.part(&name, value);
            }
        } else {
            eprintln!("{}", credential::as_typed(&fail.to_string()));
        }
        fail.code()
    });
    if json {
        put(&serde_json::to_string_pretty(&out.document).unwrap_or_default());
    }
    ExitCode::from(code)
}
