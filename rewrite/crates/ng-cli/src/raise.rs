//! `nextgen raise`: this machine taken to a newer bundle (ADR 0020).

use crate::Out;
use crate::args::Args;
use crate::credential;
use crate::fail::Fail;
use crate::http::{Broken, ask};
use crate::machine::say;
use ng_apitypes::{Json, path};
use ng_crypto::{ClientTls, Pin, Pins};
use ng_install::{Answer, Door, Raise, Raised};
use serde_json::json;
use std::os::unix::process::CommandExt;
use std::path::PathBuf;
use std::process::Command;
use std::time::Duration;

/// Whether this release has it.
pub const HERE: bool = true;

/// The control plane of this machine.
struct Own;

impl Own {
    /// An answer of any kind is one, so what goes along to say who asks is said only where it matters.
    fn get(path: &str, who: &str) -> Result<(u16, Json), String> {
        let pin: Pin = ng_install::pin()?.parse().map_err(|e| format!("{e}"))?;
        let pins = Pins::new(vec![pin]).ok_or("no authority")?;
        let tls = ClientTls::new(pins, b"http/1.1").map_err(|e| e.to_string())?;
        let server = ng_install::listens().ok_or("nothing here says where it listens")?;
        let head = format!("GET {path} HTTP/1.1\r\n{who}");
        let asked = ask(&server, &tls, &head, b"", Duration::from_secs(10));
        let (status, body) = asked.map_err(|e| match e {
            Broken::Before(e) | Broken::After(e) => e,
        })?;
        Ok((status, serde_json::from_slice(&body).unwrap_or_default()))
    }
}

impl Door for Own {
    fn ask(&self) -> Answer {
        match Own::get("/v1/status", "") {
            Err(why) => Answer::None(why),
            Ok((503, said)) => match said["closed"].as_u64().map(u32::try_from) {
                Some(Ok(bundle)) => Answer::Closed(bundle),
                Some(Err(_)) | None => Answer::Open,
            },
            Ok(_) => Answer::Open,
        }
    }

    fn names(&self, of: Vec<String>) -> Vec<String> {
        // The one that the install left here is an admin's of the root. On a node of a cluster that is
        // elsewhere there is none.
        let all = credential::read(ng_install::CREDENTIAL.into())
            .ok()
            .and_then(|c| {
                let path = format!("{}?tenant=root&kind=instance", path::OBJECTS);
                Own::get(&path, &format!("Authorization: Bearer {}\r\n", c.token)).ok()
            })
            .map(|(_, all)| all);
        let name = |id: String| {
            // The API writes an identity with dashes, and the node without.
            let is = |o: &&Json| o["id"].as_str().is_some_and(|i| i.replace('-', "") == id);
            let of = all.as_ref()?.as_array()?.iter().find(is)?;
            Some(format!("{}/{}", of["tenant"].as_str()?, of["name"].as_str()?))
        };
        of.into_iter()
            .map(|id| name(id.clone()).unwrap_or(id))
            .collect()
    }
}

pub fn raise(args: &Args, out: &mut Out) -> Result<u8, Fail> {
    let (on, back) = (args.has("--go-on"), args.has("--back"));
    let folder = if on || back {
        args.exactly::<0>("")?;
        None
    } else {
        let [folder] = args.exactly("FOLDER, that of an unpacked bundle")?;
        Some(PathBuf::from(folder))
    };
    if on && back {
        return Err(Fail::usage(
            "raise takes --go-on or --back, and was given both",
        ));
    }
    let ask = Raise {
        folder,
        back,
        plan: args.has("--plan"),
        mend: args.has("--mend"),
        unsigned: args.has("--unsigned"),
        stay: args.has("--no-restart"),
    };
    let raised = ng_install::raise(&ask, &Own, &mut |s| say(out, s)).map_err(Fail::Stopped)?;
    match raised {
        Raised::Done(what) => {
            out.line(&what);
            out.whole(json!({ "done": what }));
            Ok(0)
        }
        Raised::By(program) => {
            let mut next = Command::new(&program);
            next.args(["raise", if back { "--back" } else { "--go-on" }]);
            next.args(
                ["--plan", "--mend", "--no-restart"]
                    .into_iter()
                    .filter(|flag| args.has(flag)),
            );
            next.args(out.json.then_some("--json"));
            Err(Fail::usage(format!(
                "{} does not run: {}",
                program.display(),
                next.exec()
            )))
        }
    }
}
