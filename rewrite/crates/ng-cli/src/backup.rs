//! The commands about backups.

use crate::api::{Answer, Api, new_id};
use crate::args::Args;
use crate::fail::{Fail, NOT_CONVERGED, UNDECIDED};
use crate::{Out, show};
use ng_apitypes::{BackupAsked, BackupNow, BackupRun, Backups};
use ng_author::printable;
use std::time::{Duration, Instant};

/// How often an ask is sent again. The control plane forgets one that has not come for 30 s.
const AGAIN: Duration = Duration::from_secs(1);
/// How long a control plane that has taken the ask may be away, as while it is raised.
const AWAY: Duration = Duration::from_secs(300);

fn line(out: &Out, text: &str) {
    out.line(printable(text));
}

/// A run, and what became of each volume in it.
fn run(out: &Out, r: &BackupRun) {
    line(out, &format!("{}  {}", r.name, r.words));
    for v in &r.volumes {
        line(out, &format!("  {}: {}", v.name, v.words));
        if let Some(backup) = &v.backup {
            line(out, &format!("    backup {backup}"));
        }
    }
    for v in &r.left_out {
        line(out, &format!("  not in it, {}: {}", v.name, v.words));
    }
}

/// Asks for a backup until its run has ended. The ask has one identity, so the control plane makes one
/// run of it, also when it was started again in between.
pub fn now(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    let [volume] = args.exactly("VOLUME")?;
    if args.has("--timeout") && args.has("--no-wait") {
        return Err(Fail::usage("--timeout is of a wait: leave out --no-wait"));
    }
    let limit = args.duration("--timeout", Duration::MAX)?;
    let api = Api::open(args)?;
    let ask = BackupNow {
        tenant: api.tenant(args)?,
        volume: volume.to_owned(),
        ask: new_id()?,
    };
    let next = format!(
        "next: nextgen backup list --volume {volume} --tenant {}",
        ask.tenant
    );
    let start = Instant::now();
    let (mut heard, mut said) = (None, String::new());
    loop {
        let mut tell = |words: String| {
            if words != said {
                line(out, &words);
                said = words;
            }
        };
        match api.ask::<BackupAsked>(args.command().route, &ask) {
            Ok(Answer { value, json }) => {
                heard = Some(Instant::now());
                let goes = value.run.as_ref().is_none_or(|r| r.state == "ordered");
                match &value.run {
                    Some(r) if !goes => {
                        run(out, r);
                        out.whole(json);
                        return Ok(if r.state == "good" { 0 } else { NOT_CONVERGED });
                    }
                    Some(r) if args.has("--no-wait") => {
                        line(out, &format!("the run {} {}", r.name, r.words));
                        line(out, &next);
                        out.whole(json);
                        return Ok(0);
                    }
                    Some(r) => tell(format!("the run {} {}", r.name, r.words)),
                    None => tell(value.words),
                }
            }
            // It had taken the ask, and takes it again once it is there and has a turn free.
            Err(fail)
                if heard.is_some_and(|at: Instant| at.elapsed() < AWAY) && for_now(&fail) =>
            {
                tell("the control plane does not answer now; the ask is sent again".to_owned());
            }
            Err(fail) => return Err(fail),
        }
        if start.elapsed() >= limit {
            line(
                out,
                &format!(
                    "not ended after {} s: a run that is ordered goes on, and one that is not comes to nothing",
                    limit.as_secs()
                ),
            );
            line(out, &next);
            return Ok(UNDECIDED);
        }
        std::thread::sleep(AGAIN.min(limit.saturating_sub(start.elapsed())));
    }
}

/// Whether the same request may be answered in a while.
fn for_now(fail: &Fail) -> bool {
    match fail {
        Fail::Connection(_) => true,
        Fail::Server { status, .. } => matches!(status, 429 | 503),
        Fail::Local(_) | Fail::Source(_) | Fail::Rejected(_) | Fail::Stopped(_) => false,
    }
}

pub fn list(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    args.exactly::<0>("")?;
    let api = Api::open(args)?;
    let tenant = api.tenant(args)?;
    let mut query = vec![("tenant", tenant.as_str())];
    query.extend(args.get("--volume").map(|v| ("volume", v)));
    let answer = api.get::<Backups>(args.command().route, &query)?;
    let all = &answer.value;
    for v in &all.volumes {
        line(out, &format!("volume {}: {}", v.name, v.words));
    }
    all.runs.iter().for_each(|r| run(out, r));
    if all.older > 0 {
        let older = usize::try_from(all.older).unwrap_or(usize::MAX);
        line(out, &format!("and {}", show::count(older, "older run")));
    }
    if all.volumes.is_empty() && all.runs.is_empty() {
        line(
            out,
            &format!("no volume and no run of backups in {tenant}"),
        );
    }
    out.whole(answer.json);
    Ok(0)
}
