//! The end of an evaluation that the person's command holds: starts the child, gives it the
//! files it asks for, ends it at the time limit, and takes its answer as text from a stranger.

use crate::child::{Object, Said, Start};
use crate::folder::Folder;
use crate::limits::{BYTES, TIME};
use crate::refusal::{Code, Position, Refusal};
use crate::{CHILD, lower};
use ng_apitypes::{Change, Changes, Kind};
use std::collections::BTreeMap;
use std::io::{BufRead, BufReader, ErrorKind, Read, Write};
use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::sync::mpsc::{RecvTimeoutError, sync_channel};

/// The most the child may write. Its answer holds the changeset, whose text may grow sixfold in
/// JSON, and places.
const ANSWER: u64 = 64 << 20;

/// An evaluated source file: its changeset, and where each part of it was written.
pub struct Source {
    pub changes: Changes,
    file: String,
    objects: Vec<Object>,
}

impl Source {
    /// Where the file says what a rejection is about: the place, and the declaring call when
    /// the place is an override. A rejection of nothing in the file gets the file.
    pub fn place(
        &self,
        kind: &str,
        name: &str,
        field: Option<&str>,
    ) -> (Position, Option<Position>) {
        let whole = Position {
            file: self.file.clone(),
            line: 0,
            column: 0,
            text: String::new(),
        };
        let Some(object) = self
            .objects
            .iter()
            .find(|o| o.kind == kind && o.name == name)
        else {
            return (whole, None);
        };
        let declared = object.at.clone().unwrap_or(whole);
        match field.and_then(|f| lower::written(&object.over, f)) {
            Some(over) => (over, Some(declared)),
            None => (declared, None),
        }
    }
}

/// Evaluates `file` against the kinds its tenant sees.
pub fn evaluate(file: &Path, kinds: &[Kind]) -> Result<Source, Vec<Refusal>> {
    let typed = file.to_string_lossy().into_owned();
    let whole = Position {
        file: typed.clone(),
        line: 0,
        column: 0,
        text: String::new(),
    };
    let one = |code, message: String| vec![Refusal::new(code, message, Some(whole.clone()))];
    let (folder, entry) =
        Folder::of(file).map_err(|e| one(Code::T0101, format!("the file cannot be read: {e}")))?;
    let start = Start {
        entry,
        kinds: kinds
            .iter()
            .map(|k| (k.name.clone(), lower::function(k)))
            .collect(),
    };
    let mut child =
        spawn().map_err(|e| one(Code::T0206, format!("the evaluator did not start: {e}")))?;
    let (Some(input), Some(output)) = (child.stdin.take(), child.stdout.take()) else {
        return Err(one(Code::T0206, "the evaluator has no pipes".to_owned()));
    };

    // The talk is on a thread of its own, so that no pipe can hold this one past the limit.
    let (done, wait) = sync_channel(1);
    std::thread::spawn(move || {
        done.send(talk(
            folder,
            &start,
            input,
            BufReader::new(output.take(ANSWER)),
        ))
    });
    let said = wait.recv_timeout(TIME);
    let _ = child.kill();
    let status = child.wait();
    let (texts, said) = match said {
        Ok(Ok(said)) => said,
        Err(RecvTimeoutError::Timeout) => {
            let why = format!(
                "evaluation stopped: it was not done after {} s, in a built-in call that counts no steps",
                TIME.as_secs()
            );
            return Err(one(Code::T0201, why));
        }
        Ok(Err(_)) | Err(RecvTimeoutError::Disconnected) => {
            let how = status.map_or_else(|e| e.to_string(), |s| s.to_string());
            return Err(one(
                Code::T0206,
                format!("the evaluator ended without an answer ({how})"),
            ));
        }
    };

    // Places come with the file as typed, and with the line's own text.
    let folder = file.parent().unwrap_or(Path::new(""));
    let shown = |at: Position| place(&texts, folder, at);
    let objects = match said {
        Said::Declared(objects) => objects,
        Said::Refused(refusals) => {
            let shown = |r: Refusal| Refusal {
                at: r.at.map(shown),
                also: r.also.map(|(what, at)| (what, shown(at))),
                ..r
            };
            return Err(refusals.into_iter().map(shown).collect());
        }
        Said::Read(_) => {
            return Err(one(
                Code::T0206,
                "the evaluator asked past its end".to_owned(),
            ));
        }
    };
    let shown_object = |o: Object| Object {
        at: o.at.map(shown),
        over: o.over.into_iter().map(|(f, at)| (f, shown(at))).collect(),
        ..o
    };
    let objects: Vec<Object> = objects.into_iter().map(shown_object).collect();
    let (mut changes, mut refusals) = (Vec::new(), Vec::new());
    for o in &objects {
        match lower::fields(o, kinds.iter().find(|k| k.name == o.kind)) {
            Ok(fields) => changes.push(Change::Put {
                kind: o.kind.clone(),
                name: o.name.clone(),
                fields,
                // A file is the whole of what is wanted.
                made_from: None,
            }),
            Err(more) => refusals.extend(more),
        }
    }
    if !refusals.is_empty() {
        return Err(refusals);
    }
    let changes = Changes { changes };
    if serde_json::to_vec(&changes).map_or(0, |b| b.len()) > BYTES {
        return Err(one(
            Code::T0204,
            format!(
                "it declares more than {} MiB as JSON, which is what a changeset holds",
                BYTES >> 20
            ),
        ));
    }
    Ok(Source {
        changes,
        file: typed,
        objects,
    })
}

/// This program again, with no environment, in no folder of the person's.
fn spawn() -> std::io::Result<Child> {
    // What started this command may have left descriptors open for its children: a file, or the
    // pipe of a secret. None passes to the evaluator, which looks for itself (`child.rs`).
    close_fds::set_fds_cloexec(3, &[]);
    Command::new(std::env::current_exe()?)
        .arg(CHILD)
        .env_clear()
        .current_dir("/")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
}

type Texts = BTreeMap<String, String>;

fn talk(
    mut folder: Folder,
    start: &Start,
    mut input: impl Write,
    mut output: impl BufRead,
) -> std::io::Result<(Texts, Said)> {
    let mut say = |line: Vec<u8>| {
        input
            .write_all(&line)
            .and_then(|()| input.write_all(b"\n"))
            .and_then(|()| input.flush())
    };
    say(serde_json::to_vec(start)?)?;
    loop {
        let mut line = String::new();
        if output.read_line(&mut line)? == 0 {
            return Err(ErrorKind::UnexpectedEof.into());
        }
        match serde_json::from_str(&line)? {
            Said::Read(path) => say(serde_json::to_vec(&folder.read(&path))?)?,
            said @ (Said::Refused(_) | Said::Declared(_)) => return Ok((folder.texts, said)),
        }
    }
}

fn place(texts: &Texts, folder: &Path, at: Position) -> Position {
    let line = at
        .line
        .checked_sub(1)
        .and_then(|n| texts.get(&at.file)?.lines().nth(n))
        .unwrap_or_default();
    Position {
        file: folder.join(&at.file).to_string_lossy().into_owned(),
        text: line.trim().chars().take(120).collect(),
        ..at
    }
}
