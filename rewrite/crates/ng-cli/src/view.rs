//! The commands that say what runs and what is wrong. Every sentence is the control plane's.

use crate::api::Api;
use crate::args::Args;
use crate::fail::{Fail, NOT_CONVERGED};
use crate::read::{borrowed, which};
use crate::write::said;
use crate::{Out, show};
use ng_apitypes::{Asked, Explained, InstanceNow, Page, Problem, Problems, Says, WhatIf};
use ng_author::printable;
use serde_json::json;
use std::io::{IsTerminal, Write};

/// How long the control plane is to wait for more output before it answers.
const PATIENCE_MS: &str = "25000";

/// The control plane's text, each line of it further in.
fn lines(out: &Out, gap: &str, text: &str) {
    for line in text.lines() {
        out.line(format!("{gap}{}", printable(line)));
    }
}

fn problem(out: &Out, p: &Problem) {
    out.line(printable(&format!(
        "{} {} {} in {}, since {}: {}",
        p.code,
        p.kind,
        p.name,
        p.tenant,
        show::time(p.since),
        p.title
    )));
    lines(out, "  ", &p.words);
    if let Some(not_known) = &p.not_known {
        lines(out, "  ", not_known);
    }
    if let Some(cause) = &p.cause {
        lines(out, "  ", &cause.words);
    }
    if let Some(help) = &p.help {
        lines(out, "  ", &format!("help: {help}"));
    }
    for next in &p.next {
        lines(out, "  ", &format!("next: {next}"));
    }
}

fn instances(out: &Out, all: &[InstanceNow]) {
    for i in all {
        lines(out, "  ", &format!("instance {}: {}", i.name, i.words));
    }
}

/// What each controller says. One that this release has no code for has nothing to say.
fn asked(out: &Out, all: &[Asked]) {
    for a in all.iter().filter(|a| a.now != Says::NotBuilt) {
        lines(out, "  ", &a.words);
    }
}

/// Every open diagnosis. A script reads from the exit code whether there is one.
pub fn problems(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    args.exactly::<0>("")?;
    let api = Api::open(args)?;
    let tenant = api.tenant(args)?;
    let mut answer = api.get::<Problems>(args.command().route, &[("tenant", &tenant)])?;
    let all = &answer.value.problems;
    all.iter().for_each(|p| problem(out, p));
    if all.is_empty() {
        out.line(printable(&format!("no problems in {tenant}")));
    }
    // Of this machine, if it is one of the cluster's: the control plane does not know it.
    let raise = ng_install::raise_that_is_open();
    if let Some(what) = &raise {
        out.line(what);
        out.line("next: sudo nextgen raise --go-on");
        answer.json["raise"] = what.as_str().into();
    }
    let code = if all.is_empty() && raise.is_none() {
        0
    } else {
        NOT_CONVERGED
    };
    out.whole(answer.json);
    Ok(code)
}

pub fn explain(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    let api = Api::open(args)?;
    let query = which(args, &api)?;
    explained(&api, args, &borrowed(&query), out)
}

/// What the control plane says of one object.
pub fn explained(
    api: &Api,
    args: &Args,
    query: &[(&str, &str)],
    out: &mut Out,
) -> Result<u8, Fail> {
    let mut answer = api.get::<Explained>(args.command().route, query)?;
    let e = &mut answer.value;
    // What was asked just now is no next step.
    let this = format!(
        "nextgen explain {} {} --tenant {}",
        e.object.kind, e.object.name, e.object.tenant
    );
    for p in &mut e.problems {
        p.next.retain(|next| *next != this);
    }
    out.line(printable(&format!(
        "{} {} in {}, {}, at index {}",
        e.object.kind,
        e.object.name,
        e.object.tenant,
        show::state(e.object.state),
        e.index
    )));
    if let Some(outcome) = &e.outcome {
        out.line(format!("  revision {}: {}", outcome.rev, said(outcome)));
    }
    instances(out, &e.instances);
    for v in &e.volumes {
        lines(out, "  ", &v.words);
    }
    if let Some(backup) = &e.backup {
        lines(out, "  ", &format!("backups: {}", backup.words));
    }
    if let Some(whom) = &e.lets_in {
        lines(out, "  ", &whom.words);
    }
    for left in &e.left_out {
        lines(out, "  ", &format!("not sent, {}: {}", left.item, left.why));
    }
    asked(out, &e.controllers);
    e.problems.iter().for_each(|p| problem(out, p));
    out.whole(answer.json);
    Ok(0)
}

/// The workload that a command is about.
fn workload(args: &Args) -> Result<(), Fail> {
    match args.words.first().map(String::as_str) {
        None | Some("workload") => Ok(()),
        Some(_) => Err(Fail::usage(format!(
            "{} is of a workload; nextgen explain KIND NAME is of any object",
            args.command().name
        ))),
    }
}

pub fn view(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    workload(args)?;
    let api = Api::open(args)?;
    let query = which(args, &api)?;
    let answer = api.get::<Page>(args.command().route, &borrowed(&query))?;
    let page = &answer.value;
    let units = api.units(&page.object.tenant, out)?;
    show::object(out, &units, &page.object);
    if let Some(outcome) = &page.outcome {
        out.line(format!("  {}", said(outcome)));
    }
    instances(out, &page.instances);
    asked(out, &page.held);
    page.problems.iter().for_each(|p| problem(out, p));
    out.whole(answer.json);
    Ok(0)
}

pub fn what_if(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    let [name] = args.exactly("NAME, a node's")?;
    let form = args.need("--form", "silent or rebooted")?;
    let api = Api::open(args)?;
    let answer = api.get::<WhatIf>(args.command().route, &[("node", name), ("form", form)])?;
    let w = &answer.value;
    for t in &w.objects {
        let of = format!("{} {} in {}, {}: ", t.kind, t.name, t.tenant, t.controller);
        lines(out, "", &format!("{of}{}", t.words));
    }
    if w.objects.is_empty() {
        out.line("nothing would be decided otherwise than now");
    }
    for (what, all) in [("would open", &w.opens), ("would end", &w.ends)] {
        for p in all {
            let of = format!("{what}: {} {} {} in {}: ", p.code, p.kind, p.name, p.tenant);
            lines(out, "", &format!("{of}{}", p.words));
        }
    }
    for o in &w.outcomes {
        let of = printable(&format!("{} {}", o.kind, o.name));
        out.line(format!("would come of {of}: {}", said(o)));
    }
    for limit in &w.limits {
        lines(out, "", &format!("not in this: {limit}"));
    }
    out.whole(answer.json);
    Ok(0)
}

/// A program's output, for whoever reads it. A terminal gets no control character that a tenant's
/// program wrote: one can move the cursor and forge what was there.
struct Printer {
    terminal: bool,
    /// The start of a character whose end has not come.
    held: Vec<u8>,
}

impl Printer {
    fn safe(&mut self, bytes: &[u8]) -> String {
        self.held.extend(bytes);
        let whole = match str::from_utf8(&self.held) {
            Err(e) if e.error_len().is_none() => e.valid_up_to(),
            Ok(_) | Err(_) => self.held.len(),
        };
        let text = String::from_utf8_lossy(&self.held[..whole]).into_owned();
        self.held.drain(..whole);
        let line = |l: &str| match l.strip_suffix('\n') {
            Some(l) => printable(l.strip_suffix('\r').unwrap_or(l)) + "\n",
            None => printable(l),
        };
        text.split_inclusive('\n').map(line).collect()
    }

    fn print(&mut self, bytes: &[u8]) {
        let mut to = std::io::stdout().lock();
        let done = if self.terminal {
            to.write_all(self.safe(bytes).as_bytes())
        } else {
            to.write_all(bytes)
        };
        // Nobody reads any more, as after `| head`.
        if done.and_then(|()| to.flush()).is_err() {
            std::process::exit(1);
        }
    }
}

pub fn logs(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    workload(args)?;
    let [_, name] = args.exactly("workload NAME")?;
    let follow = args.has("--follow");
    if follow && out.json {
        return Err(Fail::usage(
            "--json prints one document, and --follow has no end: leave one out",
        ));
    }
    let api = Api::open(args)?;
    let tenant = api.tenant(args)?;
    let base = [("tenant", tenant.as_str()), ("name", name)];
    let mut generation = None;
    if args.has("--previous") {
        let (head, _) = api.output(&[&base[..], &[("most", "1")]].concat())?;
        let before = head.value.newest.checked_sub(1).filter(|n| *n > 0);
        generation = Some(before.ok_or_else(|| {
            Fail::usage("it is in its first generation, so there is none before it")
        })?);
    }
    let mut from = args.get("--from").map(str::to_owned);
    // The last of the output is one answer; what follows a position may be more.
    let more = from.is_some() && !out.json;
    let mut printer = Printer {
        terminal: std::io::stdout().is_terminal(),
        held: Vec::new(),
    };
    let mut asked = false;
    loop {
        let of = generation.map(|g| g.to_string());
        let mut query = base.to_vec();
        query.extend(of.as_deref().map(|g| ("generation", g)));
        query.extend(from.as_deref().map(|from| ("from", from)));
        // The first answer to a follower is what there is already.
        if follow && generation.is_some() && from.is_some() {
            query.push(("wait_ms", PATIENCE_MS));
        }
        let (head, bytes) = api.output(&query)?;
        let (head, json) = (head.value, head.json);
        if out.json {
            let text = String::from_utf8_lossy(&bytes);
            out.whole(json!({ "head": json, "output": text }));
            return Ok(0);
        }
        if head.missing > 0 {
            eprintln!("nextgen: {} bytes before these are not kept", head.missing);
        }
        // A position further on may have nothing after it, and be past what was printed.
        if !asked && bytes.is_empty() && head.from == 0 && head.missing == 0 {
            eprintln!(
                "nextgen: generation {} has printed nothing{}",
                head.generation,
                if head.ended { "" } else { " yet" }
            );
        }
        asked = true;
        printer.print(&bytes);
        if head.ended && follow {
            eprintln!("nextgen: generation {} has ended", head.generation);
        }
        if head.ended || !follow && (!more || bytes.is_empty()) {
            return Ok(0);
        }
        // From here on it is this generation's, whatever is started meanwhile.
        generation = Some(head.generation);
        from = Some((head.from + bytes.len() as u64).to_string());
    }
}

#[cfg(test)]
mod tests {
    use super::Printer;

    #[test]
    fn a_terminal_gets_whole_characters_and_no_control() {
        let mut p = Printer {
            terminal: true,
            held: Vec::new(),
        };
        let e = "é".as_bytes();
        assert_eq!(p.safe(&[b"caf", &e[..1]].concat()), "caf");
        assert_eq!(
            p.safe(&[&e[1..], b"\r\n\x1b[2J\n"].concat()),
            "é\n\\u{1b}[2J\n"
        );
        assert_eq!(p.safe(b"\xffok\n"), "\u{fffd}ok\n");
    }
}
