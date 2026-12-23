//! The commands about the cluster itself: its nodes, who is signed in, its authority, and checks of
//! what it reaches outside.

use crate::api::{Answer, Api, new_id};
use crate::args::Args;
use crate::fail::{Fail, NOT_CONVERGED};
use crate::{Out, show, terminal};
use ng_apitypes::{
    Applied, Authority, CheckRequest, Checked, Json, NodeAdd, NodeAdded, NodeRemove, NodeRemoved,
    Object, Root, SignInAdmit, SignInAdmitted, SignInEnd, SignIns,
};
use ng_author::printable;
use serde_json::json;
use std::fs::File;
use std::io::Write;
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;

/// A new file that only its owner reads. One that is there is left as it is.
pub fn private(name: &str) -> Result<File, Fail> {
    let new = File::options()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(name);
    new.map_err(|e| Fail::usage(format!("{name} cannot be made: {e}")))
}

/// Fills a file from [`private`], and takes it away when what goes in could not be had.
pub fn fill(mut file: File, name: &str, text: Result<String, Fail>) -> Result<(), Fail> {
    let done = text.and_then(|text| {
        let written = file
            .write_all(text.as_bytes())
            .and_then(|()| file.sync_all());
        written.map_err(|e| Fail::usage(format!("{name} cannot be written: {e}")))
    });
    if done.is_err() {
        let _ = std::fs::remove_file(name);
    }
    done
}

pub fn node_list(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    args.exactly::<0>("")?;
    let api = Api::open(args)?;
    let query = [("tenant", "root"), ("kind", "node")];
    let answer = api.get::<Vec<Object>>(args.command().route, &query)?;
    for n in &answer.value {
        out.line(printable(&format!("{}  {}", n.name, show::state(n.state))));
    }
    match answer.value.first() {
        None => out.line("no node\nnext: nextgen node add NAME"),
        Some(n) => out.line(printable(&format!(
            "next: nextgen explain node {} --tenant root",
            n.name
        ))),
    }
    out.whole(answer.json);
    Ok(0)
}

/// The join file holds a secret, so it goes into a file and not to the output.
pub fn node_add(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    let [name] = args.exactly("NAME")?;
    let to = args
        .get("--out")
        .map_or_else(|| format!("{name}.join"), str::to_owned);
    let api = Api::open(args)?;
    let file = private(&to)?;
    let added: Result<Answer<NodeAdded>, Fail> = api.change(args, |request_id| NodeAdd {
        name: name.to_owned(),
        request_id,
    });
    let mut added = match added {
        Ok(added) => added,
        Err(fail) => return fill(file, &to, Err(fail)).map(|()| 0),
    };
    fill(file, &to, Ok(std::mem::take(&mut added.value.join)))?;
    out.line(printable(&format!(
        "node {name} may join until {}, with the file {to}. Whoever has the file can be that node",
        show::time(added.value.until)
    )));
    let name = Path::new(&to).file_name().unwrap_or_default();
    out.line(printable(&format!(
        "next: copy it to the machine, into the folder of the unpacked bundle, and there: sudo ./nextgen join {}",
        name.display()
    )));
    let mut json = added.json;
    if let Json::Object(json) = &mut json {
        json.remove("join");
        json.insert("file".to_owned(), json!(to));
    }
    out.whole(json);
    Ok(0)
}

pub fn node_remove(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    let [name] = args.exactly("NAME")?;
    let api = Api::open(args)?;
    let plan = args.has("--plan");
    let removed: Answer<NodeRemoved> = api.change(args, |request_id| NodeRemove {
        name: name.to_owned(),
        request_id,
        plan,
    })?;
    for (what, all) in [
        ("stops", &removed.value.stops),
        ("its data stays on the machine", &removed.value.volumes),
    ] {
        for o in all {
            out.line(printable(&format!("  {} in {}: {what}", o.name, o.tenant)));
        }
    }
    out.line(if plan {
        "nothing was written\nnext: the same command without --plan".to_owned()
    } else {
        printable(&format!(
            "node {name} is removed at index {}",
            removed.value.index
        ))
    });
    out.whole(removed.json);
    Ok(0)
}

/// Whoever shows the code is signed in as the person who types it here, so it asks first.
pub fn sign_in_admit(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    let [code] = args.exactly("CODE, which the browser shows")?;
    let api = Api::open(args)?;
    let ask = |request_id, plan| SignInAdmit {
        code: code.to_owned(),
        request_id,
        plan,
    };
    let id = args.request()?.map_or_else(new_id, Ok)?;
    let planned: Answer<SignInAdmitted> = api.ask(args.command().route, &ask(id, true))?;
    let p = &planned.value;
    let who = printable(&format!(
        "signs in the browser that shows this code, as {}, until {}",
        p.person,
        show::time(p.ends)
    ));
    if args.has("--plan") {
        out.line(format!(
            "{who}\nnothing was written\nnext: the same command without --plan"
        ));
        out.whole(planned.json);
        return Ok(0);
    }
    if !args.has("--yes") && !terminal::agreed(&format!("This {who}. Is it yours?"))? {
        return Err(Fail::usage("not signed in: the answer was not yes"));
    }
    let admitted: Answer<SignInAdmitted> = api.change(args, |id| ask(id, false))?;
    let a = &admitted.value;
    out.line(printable(&format!(
        "{} is signed in there until {}, and has {}",
        a.person,
        show::time(a.ends),
        show::count(a.live as usize, "sign-in")
    )));
    if let Some(id) = a.id {
        out.line(format!("to end it: nextgen sign-in end {id}"));
    }
    out.whole(admitted.json);
    Ok(0)
}

pub fn sign_in_list(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    args.exactly::<0>("")?;
    let answer = Api::open(args)?.get::<SignIns>(args.command().route, &[])?;
    for s in &answer.value.sign_ins {
        out.line(printable(&format!(
            "{}  {}  from {} to {}",
            s.id,
            s.person,
            show::time(s.made),
            show::time(s.ends)
        )));
    }
    if answer.value.sign_ins.is_empty() {
        out.line("no browser is signed in");
    }
    out.whole(answer.json);
    Ok(0)
}

pub fn sign_in_end(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    let [id] = args.exactly("ID, as nextgen sign-in list has it")?;
    let id = id.parse().map_err(|_| {
        Fail::usage("sign-in end takes an identity, as nextgen sign-in list has it")
    })?;
    let api = Api::open(args)?;
    let ended: Answer<Applied> = api.change(args, |request_id| SignInEnd { id, request_id })?;
    out.line(format!("ended at index {}", ended.value.index));
    out.whole(ended.json);
    Ok(0)
}

fn said(root: &Root) -> String {
    printable(&format!(
        "the root of {}, until {}, {}",
        root.names.join(", "),
        show::time(root.not_after),
        root.sha256
    ))
}

pub fn authority(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    args.exactly::<0>("")?;
    let answer = Api::open(args)?.get::<Authority>(args.command().route, &[])?;
    out.line(printable(&format!(
        "the API and the nodes: {}",
        answer.value.pin
    )));
    match &answer.value.root {
        Some(root) => out.line(format!("{}\nnext: nextgen authority root", said(root))),
        None => out.line("no domain here has its certificates from the cluster"),
    }
    out.whole(answer.json);
    Ok(0)
}

/// Readers of PEM pass over the line before the certificate, so the output is a file to trust.
pub fn authority_root(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    args.exactly::<0>("")?;
    let answer = Api::open(args)?.get::<Authority>(args.command().route, &[])?;
    let Some(root) = &answer.value.root else {
        return Err(Fail::usage(
            "no domain here has its certificates from the cluster, so there is no root to trust",
        ));
    };
    out.line(said(root));
    root.pem.lines().for_each(|l| out.line(printable(l)));
    out.whole(answer.json);
    Ok(0)
}

/// Tries what a domain or an identity provider declares.
pub fn check(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    let [name] = args.exactly("NAME")?;
    let ask = CheckRequest {
        name: name.to_owned(),
    };
    let answer: Answer<Checked> = Api::open(args)?.ask(args.command().route, &ask)?;
    for s in &answer.value.steps {
        let code = s.code.as_ref().map(|c| format!(" {c}")).unwrap_or_default();
        let held = if s.held { "holds" } else { "does not hold" };
        out.line(printable(&format!("{}: {held}{code}: {}", s.what, s.words)));
        if let Some(next) = &s.next {
            out.line(printable(&format!("  next: {next}")));
        }
    }
    let held = answer.value.steps.iter().all(|s| s.held);
    out.whole(answer.json);
    Ok(if held { 0 } else { NOT_CONVERGED })
}
