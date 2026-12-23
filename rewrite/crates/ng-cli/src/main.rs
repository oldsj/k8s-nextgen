//! The program `nextgen`, the command line.
//!
//! Each command prints for a person: what happened first, then the next step. With `--json` it
//! prints one JSON document and nothing else, a refusal included. The exit code says the same
//! to a script (`fail.rs`).
#![forbid(unsafe_code)]

mod api;
mod args;
mod credential;
mod fail;
mod http;
mod read;
mod show;
mod write;

// Linked before anything here names it, so that the gate reads this program's real tree.
use ng_install as _;

use args::Args;
use fail::Fail;
use ng_apitypes::{Json, Map};
use std::io::Write;
use std::process::ExitCode;

const USAGE: &str = "nextgen, the command line of a cluster

  nextgen apply -f FILE.ts --tenant T [--plan] [--wait [--timeout 5m]] [--request-id ID]
  nextgen plan -f FILE.ts --tenant T            the same as apply --plan
  nextgen delete KIND NAME --tenant T [--plan] [--wait]
  nextgen list KIND --tenant T [--at INDEX]
  nextgen get KIND NAME --tenant T [--at INDEX] [--field NAME]
  nextgen history KIND NAME --tenant T
  nextgen diff --from INDEX [--to INDEX] --tenant T

  --json                 one JSON document in place of text, on every command
  --id ID                in place of KIND NAME and --tenant, for get and history
  --tenant T             may be left out when the credential file names a tenant
  NEXTGEN_CREDENTIAL     the credential file, else ~/.config/nextgen/credential

  Exit codes: 0 done, 1 an error, 2 refused, 3 over the tenant's share of writes,
  4 no connection; with --wait also 5 an object failed or was replaced, and 6 the wait
  ended before all was decided.";

/// Where a command prints.
pub struct Out {
    json: bool,
    document: Json,
}

impl Out {
    /// A line for a person.
    pub fn line(&self, text: impl AsRef<str>) {
        if !self.json {
            put(text.as_ref());
        }
    }

    /// One part of the document for a program.
    pub fn part(&mut self, name: &str, value: Json) {
        if let Json::Object(parts) = &mut self.document {
            parts.insert(name.to_owned(), value);
        }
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

fn run(command: &str, words: &[String], out: &mut Out) -> Result<u8, Fail> {
    let args = |values: &[&str], switches: &[&str]| Args::parse(command, words, values, switches);
    match command {
        "apply" => write::apply(
            &args(
                &["-f", "--tenant", "--timeout", "--request-id"],
                &["--plan", "--wait"],
            )?,
            out,
        ),
        "plan" => write::plan(&args(&["-f", "--tenant"], &[])?, out),
        "delete" => write::delete(
            &args(
                &["--tenant", "--timeout", "--request-id"],
                &["--plan", "--wait"],
            )?,
            out,
        ),
        "get" => read::get(&args(&["--tenant", "--at", "--field", "--id"], &[])?, out),
        "list" => read::list(&args(&["--tenant", "--at"], &[])?, out),
        "history" => read::history(&args(&["--tenant", "--id"], &[])?, out),
        "diff" => read::diff(&args(&["--tenant", "--from", "--to"], &[])?, out),
        // Not repeated: the word may be a token typed in the wrong place.
        _ => Err(Fail::usage(
            "there is no such command; `nextgen help` lists them",
        )),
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
        eprintln!("{USAGE}");
        return ExitCode::from(1);
    };
    if command == ng_author::CHILD {
        return ng_author::child();
    }
    if matches!(command.as_str(), "help" | "--help" | "-h")
        || words.iter().any(|w| w == "--help" || w == "-h")
    {
        put(USAGE);
        return ExitCode::SUCCESS;
    }
    let json = words.iter().any(|w| w == "--json");
    words.retain(|w| w != "--json");
    let mut out = Out {
        json,
        document: Json::Object(Map::new()),
    };
    let code = run(&command, &words[1..], &mut out).unwrap_or_else(|fail| {
        if json {
            for (name, value) in fail.json() {
                out.part(&name, value);
            }
        } else {
            eprintln!("{fail}");
        }
        fail.code()
    });
    if json {
        put(&serde_json::to_string_pretty(&out.document).unwrap_or_default());
    }
    ExitCode::from(code)
}
