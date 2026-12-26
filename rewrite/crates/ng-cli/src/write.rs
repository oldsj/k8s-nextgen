//! The commands that write declared objects, and the wait for what becomes of them.

use crate::api::{Answer, Api, Unanswered, new_id};
use crate::args::Args;
use crate::fail::{Fail, NOT_CONVERGED, Placed, UNDECIDED};
use crate::show::Units;
use crate::{Out, show, terminal};
use ng_apitypes::{
    Applied, ApproveRequest, Approved, ApprovedRequest, Change, Changes, ChangesetRequest, Id,
    Json, Kind, Kinds, Map, Object, Outcome, OutcomeState, Outcomes, Plan, PlanRequest, Rejection,
    WrittenOp, path,
};
use ng_author::{Source, printable};
use serde::Serialize;
use std::collections::BTreeMap;
use std::path::Path;
use std::time::{Duration, Instant};

/// How long a wait lasts at most when `--timeout` does not say.
const WAIT: Duration = Duration::from_secs(300);
/// One question of the wait: the control plane answers sooner when all is decided.
const ROUND: Duration = Duration::from_secs(2);
/// A wait with no news says after this long that it goes on.
const QUIET: Duration = Duration::from_secs(30);
/// The diagnoses that another start can end by itself, as when a database is not up yet. The
/// wait goes on past these and ends at any other.
const MAY_MEND: [&str; 2] = ["R0102", "R0119"];

pub fn apply(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    let Some(approval) = args.get("--approval") else {
        return from_file(args, without_plan(args), out);
    };
    args.exactly::<0>("")?;
    if args.has("-f") || args.has("--plan") {
        return Err(Fail::usage(
            "--approval applies what was approved, as it was planned then: leave out -f and --plan",
        ));
    }
    let bad = |_| Fail::usage("--approval takes the identity that nextgen approve printed");
    let approval = approval.parse::<Id>().map_err(bad)?;
    let write = Write::new(args, None)?;
    let ask = ApprovedRequest {
        tenant: write.tenant.clone(),
        request_id: write.request,
        approval,
    };
    write.send(&ask, None, out)
}

/// Approves what the file changes now. Nothing is written but the approval.
pub fn approve(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    let file = source_file(args)?;
    let api = Api::open(args)?;
    let tenant = api.tenant(args)?;
    let (kinds, source) = evaluated(&api, &tenant, file)?;
    let ask = PlanRequest {
        tenant: tenant.clone(),
        changeset: source.changes.clone(),
    };
    let planned = api
        .ask::<Plan>(path::PLAN, &ask)
        .map_err(|e| refused(e, Some(&source)))?;
    out.part("plan", planned.json);
    show::plan(out, &Units(kinds), &tenant, &planned.value);
    if !planned.value.rejections.is_empty() {
        return Err(Fail::Rejected(placed(
            planned.value.rejections,
            Some(&source),
        )));
    }
    let approved: Answer<Approved> = api.change(args, |request_id| ApproveRequest {
        tenant: ask.tenant,
        request_id,
        changeset: ask.changeset,
        for_person: args.get("--for").map(str::to_owned),
    })?;
    let id = approved.value.approval;
    out.line(format!("approved at index {}", approved.value.index));
    out.line(printable(&format!(
        "next: nextgen apply --approval {id} --tenant {tenant}"
    )));
    out.part("approved", approved.json);
    Ok(0)
}

fn source_file(args: &Args) -> Result<&Path, Fail> {
    args.exactly::<0>("")?;
    let file = args.need("-f", "FILE.ts")?;
    if !file.ends_with(".ts") {
        return Err(Fail::usage("-f takes a TypeScript source file, FILE.ts"));
    }
    Ok(Path::new(file))
}

/// What the file declares, by the kinds that the tenant sees.
fn evaluated(api: &Api, tenant: &str, file: &Path) -> Result<(Vec<Kind>, Source), Fail> {
    let kinds = api.get::<Kinds>(path::KINDS, &[("tenant", tenant)])?;
    let kinds = kinds.value.kinds;
    let source = ng_author::evaluate(file, &kinds).map_err(Fail::Source)?;
    Ok((kinds, source))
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
    let file = source_file(args)?;
    let write = Write::new(args, plan_only)?;
    let (kinds, source) = evaluated(&write.api, &write.tenant, file)?;
    write.run(
        &Units(kinds),
        source.changes.clone(),
        Some(&source),
        &write.again(),
        out,
    )
}

pub fn delete(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    let [kind, name] = args.exactly("KIND NAME, such as: workload web")?;
    let gone = Change::Delete {
        kind: kind.to_owned(),
        name: name.to_owned(),
        made_from: None,
    };
    one(args, gone, out)
}

/// Writes a change of one object that a command makes.
pub fn one(args: &Args, change: Change, out: &mut Out) -> Result<u8, Fail> {
    let write = Write::new(args, without_plan(args))?;
    let units = write.api.units(&write.tenant, out)?;
    let changes = Changes {
        changes: vec![change],
    };
    write.run(&units, changes, None, &write.again(), out)
}

/// The same for a change that is another each time it is made, so what `next` says is to be done
/// when its answer is lost.
pub fn one_once(args: &Args, change: Change, next: &str, out: &mut Out) -> Result<u8, Fail> {
    several(args, vec![change], next, out)
}

/// The same for more than one.
pub fn several(
    args: &Args,
    changes: Vec<Change>,
    next: &str,
    out: &mut Out,
) -> Result<u8, Fail> {
    let write = Write::new(args, without_plan(args))?;
    let units = write.api.units(&write.tenant, out)?;
    write.run(&units, Changes { changes }, None, next, out)
}

/// Writes the changeset of a restore once whoever types it agrees. It waits for nothing: how far the
/// volumes are is asked by its own command.
pub fn restore(
    args: &Args,
    changes: Vec<Change>,
    question: &str,
    next: &str,
    out: &mut Out,
) -> Result<u8, Fail> {
    let mut write = Write::new(args, without_plan(args))?;
    write.wait = None;
    write.question = (!args.has("--yes")).then(|| question.to_owned());
    let units = write.api.units(&write.tenant, out)?;
    write.run(&units, Changes { changes }, None, next, out)
}

/// The object as a source file would declare it now, for a command that changes one field: a put
/// takes back what somebody had set and it does not say.
pub fn authored(api: &Api, o: &Object) -> Result<Map<String, Json>, Fail> {
    let mut fields: Map<String, Json> = o
        .fields
        .iter()
        // The control plane alone writes which versions of its secrets an object reads, and the node
        // that a volume is made on from a backup.
        .filter(|f| !f.default && !f.value.is_null())
        .filter(|f| f.name != "secret_versions" && f.name != "from_node")
        .map(|f| (f.name.clone(), stated(&f.value)))
        .collect();
    // A file is shown by its content's name, and declared with its bytes.
    let files = fields.get_mut("files").and_then(Json::as_array_mut);
    for file in files.into_iter().flatten().filter_map(Json::as_object_mut) {
        file.remove("size");
        let content = file.remove("content");
        let name = content.as_ref().and_then(Json::as_str).unwrap_or_default();
        let query = [
            ("tenant", o.tenant.as_str()),
            ("kind", "file_content"),
            ("name", name),
        ];
        let content = api.get::<Object>(path::OBJECT, &query)?.value;
        // The one that is not empty has the bytes; both are for a file with nothing in it.
        let form = |form: &str| {
            let given = show::field(&content, form).as_str().unwrap_or_default();
            (form.to_owned(), Json::from(given))
        };
        let (text, base64) = (form("text"), form("base64"));
        file.extend([if base64.1 == "" { text } else { base64 }]);
    }
    Ok(fields)
}

/// A value without the places in it that hold none.
fn stated(v: &Json) -> Json {
    match v {
        Json::Array(all) => all.iter().map(stated).collect(),
        Json::Object(all) => {
            let some = all.iter().filter(|(_, v)| !v.is_null());
            some.map(|(k, v)| (k.clone(), stated(v))).collect()
        }
        Json::Null | Json::Bool(_) | Json::Number(_) | Json::String(_) => v.clone(),
    }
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
    /// Asked at the terminal once the plan was shown.
    question: Option<String>,
}

impl Write {
    fn new(args: &Args, plan_only: Option<&'static str>) -> Result<Write, Fail> {
        let given = args.request()?;
        if plan_only.is_some()
            && (args.has("--no-wait") || args.has("--timeout") || given.is_some())
        {
            return Err(Fail::usage(
                "--plan writes nothing: leave out --no-wait, --timeout and --request-id",
            ));
        }
        if args.has("--timeout") && args.has("--no-wait") {
            return Err(Fail::usage("--timeout is of a wait: leave out --no-wait"));
        }
        let wait = args.duration("--timeout", WAIT)?;
        let api = Api::open(args)?;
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
            wait: (!args.has("--no-wait")).then_some(wait),
            request,
            again: given.is_some(),
            question: None,
        })
    }

    /// What to do when the answer to this write is lost.
    fn again(&self) -> String {
        format!(
            "the same command with --request-id {}, which writes it once at most",
            self.request
        )
    }

    /// Shows the plan, and applies it. `next` is what to do when the answer is lost.
    fn run(
        &self,
        units: &Units,
        changeset: Changes,
        source: Option<&Source>,
        next: &str,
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
            );
        }
        if !planned.value.rejections.is_empty() && !self.again {
            return Err(Fail::Rejected(placed(planned.value.rejections, source)));
        }
        if let Some(next) = self.plan_only {
            out.line(format!("nothing was written\nnext: {next}"));
            return Ok(0);
        }
        if let Some(question) = &self.question
            && !terminal::agreed(question)?
        {
            return Err(Fail::usage("nothing was written: the answer was not yes"));
        }

        let ask = ChangesetRequest {
            tenant: self.tenant.clone(),
            request_id: self.request,
            changeset: ask.changeset,
        };
        let applied = self.sent(&ask, source, next, out)?;
        self.done(&applied, out)
    }

    /// Sends an apply whose request may be sent again, and whose plan was not shown.
    fn send(
        &self,
        ask: &impl Serialize,
        source: Option<&Source>,
        out: &mut Out,
    ) -> Result<u8, Fail> {
        let applied = self.sent(ask, source, &self.again(), out)?;
        show::notes(out, &applied.notes);
        self.done(&applied, out)
    }

    fn sent(
        &self,
        ask: &impl Serialize,
        source: Option<&Source>,
        next: &str,
        out: &mut Out,
    ) -> Result<Applied, Fail> {
        let applied = self.api.write::<Applied>(path::APPLY, ask).map_err(|e| match e {
            Unanswered::Failed(fail) => refused(fail, source),
            Unanswered::Lost(why) => Fail::Connection(format!(
                "nextgen: the connection was lost after the changeset was sent, so it may be written or not: {why}\n\
                 next: {next}"
            )),
        })?;
        out.part("applied", applied.json);
        Ok(applied.value)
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
            return wait_for(&self.api, changeset, limit, out);
        }
        if let Some(o) = applied.objects.iter().find(|o| o.op != WrittenOp::Retired) {
            out.line(printable(&format!(
                "next: nextgen get {} {} --tenant {}",
                o.kind, o.name, self.tenant
            )));
        }
        Ok(0)
    }
}

/// What became of a changeset, now or when all of it is decided.
pub fn outcomes(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    let [id] = args.exactly("CHANGESET, the identity that apply printed")?;
    let id = id.parse::<Id>().map_err(|_| {
        Fail::usage("outcomes takes the identity of a changeset, as apply prints it")
    })?;
    let limit = args.duration("--timeout", WAIT)?;
    if args.has("--timeout") && !args.has("--wait") {
        return Err(Fail::usage("--timeout goes with --wait"));
    }
    let api = Api::open(args)?;
    if args.has("--wait") {
        return wait_for(&api, id, limit, out);
    }
    let answer = api.get::<Outcomes>(args.command().route, &[("changeset", &id.to_string())])?;
    for o in &answer.value.outcomes {
        out.line(format!(
            "  {}: {}",
            printable(&format!("{} {}", o.kind, o.name)),
            said(o)
        ));
    }
    out.part("outcomes", answer.json);
    Ok(verdict(&answer.value, out))
}

fn wait_for(api: &Api, changeset: Id, limit: Duration, out: &mut Out) -> Result<u8, Fail> {
    let start = Instant::now();
    out.line(format!(
        "waiting at most {} s; Ctrl-C ends the wait, and the changeset stays",
        limit.as_secs_f32()
    ));
    let id = changeset.to_string();
    let mut shown: BTreeMap<String, String> = BTreeMap::new();
    let mut last_said = start;
    loop {
        let (asked, left) = (Instant::now(), limit.saturating_sub(start.elapsed()));
        let round = left.min(ROUND);
        let ms = round.as_millis().to_string();
        let answer = api.get::<Outcomes>(path::OUTCOMES, &[("changeset", &id), ("wait_ms", &ms)]);
        let answer = answer.map_err(|fail| unread(fail, changeset))?;
        for o in &answer.value.outcomes {
            let line = said(o);
            let name = format!("{} {}", o.kind, o.name);
            if shown.get(&name) != Some(&line) {
                out.line(format!("  {}: {line}", printable(&name)));
                shown.insert(name, line);
                last_said = Instant::now();
            }
        }
        let ended = answer
            .value
            .outcomes
            .iter()
            .all(|o| o.state != OutcomeState::Progressing || stuck(o));
        if ended || left.is_zero() {
            out.part("outcomes", answer.json);
            return Ok(verdict(&answer.value, out));
        }
        if last_said.elapsed() >= QUIET {
            let waited = start.elapsed().as_secs();
            out.line(format!("  no change, after {waited} s"));
            last_said = Instant::now();
        }
        // A control plane that answers at once is not asked in a tight loop.
        std::thread::sleep(
            round
                .min(Duration::from_millis(500))
                .saturating_sub(asked.elapsed()),
        );
    }
}

fn unread(fail: Fail, changeset: Id) -> Fail {
    let note = format!(
        "\nchangeset {changeset} is written and stays; what became of it is not known here\nnext: nextgen outcomes {changeset} --wait"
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
        other @ (Fail::Local(_) | Fail::Source(_) | Fail::Rejected(_) | Fail::Stopped(_)) => other,
    }
}

/// Says what it all comes to, and gives the exit code of that.
fn verdict(all: &Outcomes, out: &Out) -> u8 {
    let bad = |o: &&Outcome| {
        matches!(o.state, OutcomeState::Failed | OutcomeState::Superseded)
            || o.diagnosis.is_some() && o.state == OutcomeState::Progressing
    };
    let bad: Vec<&Outcome> = all.outcomes.iter().filter(bad).collect();
    let progressing = |o: &&Outcome| o.state == OutcomeState::Progressing;
    let open = all.outcomes.iter().filter(progressing).count();
    let total = show::count(all.outcomes.len(), "outcome");
    if let Some(first) = bad.first() {
        out.line(format!(
            "not converged: {} of {total}; changeset {} stays",
            bad.len(),
            all.changeset
        ));
        out.line(format!(
            "next: nextgen explain --id {}; then correct the file and apply it again",
            first.id
        ));
        return NOT_CONVERGED;
    }
    if open > 0 {
        out.line(format!(
            "not decided yet: {open} of {total}; it goes on without this command"
        ));
        out.line(format!("next: nextgen outcomes {} --wait", all.changeset));
        return UNDECIDED;
    }
    out.line(format!("converged: {total} of changeset {}", all.changeset));
    0
}

/// Whether the wait gains nothing by going on.
fn stuck(o: &Outcome) -> bool {
    o.diagnosis
        .as_deref()
        .is_some_and(|code| !MAY_MEND.contains(&code))
}

pub fn said(o: &Outcome) -> String {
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
    let not_known = o
        .not_known
        .iter()
        .map(|n| format!(" ({n})"))
        .collect::<String>();
    printable(&format!("{state}{code}{why}{not_known}"))
}

pub fn placed(rejections: Vec<Rejection>, source: Option<&Source>) -> Vec<Placed> {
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
pub fn refused(fail: Fail, source: Option<&Source>) -> Fail {
    match fail {
        Fail::Server { refused, .. } if !refused.rejections.is_empty() => {
            Fail::Rejected(placed(refused.rejections, source))
        }
        other @ (Fail::Server { .. }
        | Fail::Local(_)
        | Fail::Source(_)
        | Fail::Rejected(_)
        | Fail::Stopped(_)
        | Fail::Connection(_)) => other,
    }
}
