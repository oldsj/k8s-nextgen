//! The commands that write: `apply`, `plan`, `delete`, and the wait for what became of it.

use crate::api::{Api, Unanswered};
use crate::args::Args;
use crate::fail::{Fail, NOT_CONVERGED, Placed, UNDECIDED};
use crate::show::Units;
use crate::{Out, show};
use ng_apitypes::{
    Applied, Change, Changes, ChangesetRequest, Id, Kinds, Outcome, OutcomeState, Outcomes, Plan,
    PlanRequest, Rejection, WrittenOp, path,
};
use ng_author::{Source, printable};
use std::collections::BTreeMap;
use std::path::Path;
use std::time::{Duration, Instant};

/// How long `--wait` waits when `--timeout` does not say.
const WAIT: Duration = Duration::from_secs(300);
/// One question of the wait: the control plane answers sooner when all is decided.
const ROUND: Duration = Duration::from_secs(2);
/// The diagnoses that another start can end by itself, as when a database is not up yet. The
/// wait goes on past these and ends at any other.
const MAY_MEND: [&str; 2] = ["R0102", "R0119"];

pub fn apply(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    from_file(args, without_plan(args), out)
}

pub fn plan(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    from_file(
        args,
        Some("nextgen apply with the same arguments writes it"),
        out,
    )
}

fn without_plan(args: &Args) -> Option<&'static str> {
    args.has("--plan")
        .then_some("the same command without --plan writes it")
}

fn from_file(args: &Args, plan_only: Option<&'static str>, out: &mut Out) -> Result<u8, Fail> {
    args.exactly::<0>("")?;
    let file = args.need("-f", "FILE.ts")?;
    if !file.ends_with(".ts") {
        return Err(Fail::usage("-f takes a TypeScript source file, FILE.ts"));
    }
    let write = Write::new(args, plan_only)?;
    let kinds = write
        .api
        .get::<Kinds>(path::KINDS, &[("tenant", &write.tenant)])?
        .value
        .kinds;
    let source = ng_author::evaluate(Path::new(file), &kinds).map_err(Fail::Source)?;
    write.run(&Units(kinds), source.changes.clone(), Some(&source), out)
}

pub fn delete(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    let [kind, name] = args.exactly("KIND NAME, such as: workload web")?;
    let gone = Change::Delete {
        kind: kind.to_owned(),
        name: name.to_owned(),
    };
    let write = Write::new(args, without_plan(args))?;
    let units = write.api.units(&write.tenant, out)?;
    write.run(
        &units,
        Changes {
            changes: vec![gone],
        },
        None,
        out,
    )
}

/// One changeset on its way.
struct Write {
    api: Api,
    tenant: String,
    /// Said after the tenant when the command did not name it.
    whose: &'static str,
    /// Print the plan and no more; then, what would write it.
    plan_only: Option<&'static str>,
    wait: Option<Duration>,
    request: Id,
    /// The person gave the request's identity: it may have been written already.
    again: bool,
}

impl Write {
    fn new(args: &Args, plan_only: Option<&'static str>) -> Result<Write, Fail> {
        let given = args.get("--request-id").map(|id| {
            id.parse::<Id>().map_err(|_| {
                Fail::usage("--request-id takes the identity that an earlier apply printed")
            })
        });
        let given = given.transpose()?;
        if plan_only.is_some() && (args.has("--wait") || given.is_some()) {
            return Err(Fail::usage(
                "--plan writes nothing: leave out --wait and --request-id",
            ));
        }
        if args.get("--timeout").is_some() && !args.has("--wait") {
            return Err(Fail::usage("--timeout goes with --wait"));
        }
        let wait = args.duration("--timeout", WAIT)?;
        let api = Api::open()?;
        let tenant = api.tenant(args)?;
        let request = match given {
            Some(id) => id,
            None => new_id()?,
        };
        Ok(Write {
            api,
            tenant,
            whose: if args.has("--tenant") {
                ""
            } else {
                " (the credential's tenant)"
            },
            plan_only,
            wait: args.has("--wait").then_some(wait),
            request,
            again: given.is_some(),
        })
    }

    /// Shows the plan, and applies it.
    fn run(
        &self,
        units: &Units,
        changeset: Changes,
        source: Option<&Source>,
        out: &mut Out,
    ) -> Result<u8, Fail> {
        let ask = PlanRequest {
            tenant: self.tenant.clone(),
            changeset,
        };
        let planned = self
            .api
            .ask::<Plan>(path::PLAN, &ask)
            .map_err(|e| refused(e, source))?;
        out.part("plan", planned.json.clone());
        // An earlier request may have changed what a plan says now, as a delete does. The
        // apply is then the judge, and gives that request's answer again.
        if planned.value.rejections.is_empty() || !self.again {
            show::plan(
                out,
                units,
                &format!("{}{}", self.tenant, self.whose),
                &planned.value,
                &planned.json,
            );
        }
        if !planned.value.rejections.is_empty() && !self.again {
            return Err(Fail::Rejected(placed(planned.value.rejections, source)));
        }
        if let Some(next) = self.plan_only {
            out.line(format!("nothing was written\nnext: {next}"));
            return Ok(0);
        }

        let ask = ChangesetRequest {
            tenant: self.tenant.clone(),
            request_id: self.request,
            changeset: ask.changeset,
        };
        let applied = self.api.write::<Applied>(path::APPLY, &ask).map_err(|e| match e {
            Unanswered::Failed(fail) => refused(fail, source),
            Unanswered::Lost(why) => Fail::Connection(format!(
                "nextgen: the connection was lost after the changeset was sent, so it may be written or not: {why}\n\
                 next: the same command with --request-id {}, which writes it once at most",
                self.request
            )),
        })?;
        out.part("applied", applied.json);
        self.done(&applied.value, out)
    }

    fn done(&self, applied: &Applied, out: &mut Out) -> Result<u8, Fail> {
        let Some(changeset) = applied.changeset else {
            out.line(format!(
                "nothing to write: every object is as asked already, at index {}",
                applied.index
            ));
            return Ok(0);
        };
        let earlier = if applied.replayed {
            ", by the earlier request with this identity"
        } else {
            ""
        };
        out.line(format!(
            "applied at index {}{earlier}: changeset {changeset}",
            applied.index
        ));
        for o in &applied.objects {
            let did = match o.op {
                WrittenOp::Insert => "made",
                WrittenOp::Update => "changed",
                WrittenOp::Retired => "deleted",
            };
            out.line(printable(&format!(
                "  {did} {} {}, revision {}",
                o.kind, o.name, o.rev
            )));
        }
        if let Some(limit) = self.wait {
            return self.wait_for(changeset, limit, out);
        }
        if let Some(o) = applied.objects.iter().find(|o| o.op != WrittenOp::Retired) {
            out.line(printable(&format!(
                "next: nextgen get {} {} --tenant {}",
                o.kind, o.name, self.tenant
            )));
        }
        Ok(0)
    }

    fn wait_for(&self, changeset: Id, limit: Duration, out: &mut Out) -> Result<u8, Fail> {
        let start = Instant::now();
        out.line(format!(
            "waiting at most {} s; Ctrl-C ends the wait, and the changeset stays",
            limit.as_secs_f32()
        ));
        let id = changeset.to_string();
        let mut shown: BTreeMap<String, String> = BTreeMap::new();
        loop {
            let (asked, left) = (Instant::now(), limit.saturating_sub(start.elapsed()));
            let round = left.min(ROUND);
            let ms = round.as_millis().to_string();
            let answer = self
                .api
                .get::<Outcomes>(path::OUTCOMES, &[("changeset", &id), ("wait_ms", &ms)]);
            let answer = answer.map_err(|fail| self.unread(fail, changeset))?;
            for o in &answer.value.outcomes {
                let line = said(o);
                let name = format!("{} {}", o.kind, o.name);
                if shown.get(&name) != Some(&line) {
                    out.line(format!("  {}: {line}", printable(&name)));
                    shown.insert(name, line);
                }
            }
            let ended = answer
                .value
                .outcomes
                .iter()
                .all(|o| o.state != OutcomeState::Progressing || stuck(o));
            if ended || left.is_zero() {
                out.part("outcomes", answer.json);
                return Ok(self.verdict(&answer.value, limit, out));
            }
            // A control plane that answers at once is not asked in a tight loop.
            std::thread::sleep(
                round
                    .min(Duration::from_millis(500))
                    .saturating_sub(asked.elapsed()),
            );
        }
    }

    fn unread(&self, fail: Fail, changeset: Id) -> Fail {
        let note = format!(
            "\nchangeset {changeset} is written and stays; what became of it is not known here\nnext: the same command with --request-id {} waits again",
            self.request
        );
        match fail {
            Fail::Connection(e) => Fail::Connection(e + &note),
            Fail::Server {
                status,
                mut refused,
            } => {
                refused.error += &note;
                Fail::Server { status, refused }
            }
            other @ (Fail::Local(_) | Fail::Source(_) | Fail::Rejected(_)) => other,
        }
    }

    fn verdict(&self, all: &Outcomes, limit: Duration, out: &Out) -> u8 {
        let bad = |o: &&Outcome| {
            matches!(o.state, OutcomeState::Failed | OutcomeState::Superseded)
                || o.diagnosis.is_some() && o.state == OutcomeState::Progressing
        };
        let bad: Vec<&Outcome> = all.outcomes.iter().filter(bad).collect();
        let open = all
            .outcomes
            .iter()
            .filter(|o| o.state == OutcomeState::Progressing)
            .count();
        let total = show::count(all.outcomes.len(), "outcome");
        if let Some(first) = bad.first() {
            out.line(format!(
                "not converged: {} of {total}; changeset {} stays",
                bad.len(),
                all.changeset
            ));
            let look = printable(&format!(
                "nextgen get {} {} --tenant {}",
                first.kind, first.name, self.tenant
            ));
            out.line(format!(
                "next: correct the file and apply it again; {look} shows what is there now"
            ));
            return NOT_CONVERGED;
        }
        if open > 0 {
            out.line(format!(
                "not decided after {} s: {open} of {total}; it goes on without this command",
                limit.as_secs_f32()
            ));
            out.line(format!(
                "next: the same command with --request-id {} waits again",
                self.request
            ));
            return UNDECIDED;
        }
        out.line(format!("converged: {total} of changeset {}", all.changeset));
        0
    }
}

/// A new identity, random but for the bits that say so.
fn new_id() -> Result<Id, Fail> {
    let mut b = ng_crypto::random::<16>().map_err(Fail::usage)?;
    b[6] = b[6] & 0x0f | 0x40;
    b[8] = b[8] & 0x3f | 0x80;
    let hex: String = b.iter().map(|b| format!("{b:02x}")).collect();
    let text = [
        &hex[..8],
        &hex[8..12],
        &hex[12..16],
        &hex[16..20],
        &hex[20..],
    ]
    .join("-");
    text.parse().map_err(Fail::usage)
}

/// Whether the wait gains nothing by going on.
fn stuck(o: &Outcome) -> bool {
    o.diagnosis
        .as_deref()
        .is_some_and(|code| !MAY_MEND.contains(&code))
}

fn said(o: &Outcome) -> String {
    let state = match o.state {
        OutcomeState::Progressing => "progressing",
        OutcomeState::Converged => "converged",
        OutcomeState::Failed => "failed",
        OutcomeState::Superseded => "superseded",
    };
    let code = o
        .diagnosis
        .as_ref()
        .map(|c| format!(" {c}"))
        .unwrap_or_default();
    let why = if o.why.is_empty() {
        String::new()
    } else {
        format!(": {}", o.why)
    };
    printable(&format!("{state}{code}{why}"))
}

fn placed(rejections: Vec<Rejection>, source: Option<&Source>) -> Vec<Placed> {
    let place = |rejection: Rejection| {
        let place = source.map(|s| {
            s.place(
                &rejection.kind,
                &rejection.object,
                rejection.field.as_deref(),
            )
        });
        let (at, declared) = place.map_or((None, None), |(at, declared)| (Some(at), declared));
        Placed {
            rejection,
            at,
            declared,
        }
    };
    rejections.into_iter().map(place).collect()
}

/// A refusal of objects gets their places in the file.
fn refused(fail: Fail, source: Option<&Source>) -> Fail {
    match fail {
        Fail::Server { refused, .. } if !refused.rejections.is_empty() => {
            Fail::Rejected(placed(refused.rejections, source))
        }
        other @ (Fail::Server { .. }
        | Fail::Local(_)
        | Fail::Source(_)
        | Fail::Rejected(_)
        | Fail::Connection(_)) => other,
    }
}
