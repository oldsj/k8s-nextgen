//! The program `ng-fetch`: everything that reads a registry's or an image author's bytes. It holds
//! no privilege, and is started once for each step:
//!
//! - `ng-fetch pull` has the network. From a reference to the manifests, the config and the layers,
//!   each a file named by its SHA-256 in hex.
//! - `ng-fetch show` has the network, and asks for the one document an image is named by, which it
//!   leaves in the folder in the same way. It is for an image that is here already: whoever starts
//!   it hashes that file, which shows that this registry gives the image for this login.
//! - `ng-fetch build` needs no network and must be given none. From those files to one, `image.erofs`.
//!   Its order names the image by digest: the declared one, so that the whole chain from it is
//!   checked again here, or for a tag the one `pull` answered.
//!
//! The folder is the one it is started in, and holds one image. It writes nowhere else. Its order is
//! one `local::ToFetch` on standard input; its answer, one `local::FromFetch` on standard output.
//! It exits with 0 when it has answered, whatever the answer. All that it was started with ends when
//! it does, but whoever starts it should end its cgroup.
//!
//! What it leaves to whoever starts it:
//!
//! - A folder of mode 0700 for each image, below one that others cannot enter: fetchers that share a
//!   user can reach each other's folders.
//! - `PATH`, with the bundle's `mkfs.erofs` before any other (an older one is refused), and `env` and
//!   `setpriv` on it.
//! - A limit on its time. It has one of its own on processor time, which ends it with no answer: no
//!   answer is a failure.
//!
//! What it does not do:
//!
//! - **Ask a token server on another host with a login.** The login goes to the registry's own host
//!   and nowhere else, so a private registry whose token server has another name, as GitLab's has,
//!   answers `ImageAuth`. A person would have to name that server beside the login.
//! - Keep extended attributes: gVisor's EROFS has none, so file capabilities in an image are lost.
//! - Take an image past [`limits`]. The nearest to real ones: 500,000 entries, of which Home
//!   Assistant's image has 182,789, and a file of 2 GiB.
#![forbid(unsafe_code)]

mod build;
mod fault;
mod layer;
mod limits;
mod manifest;
mod pull;
mod reach;
mod tar;
mod tree;
mod user;

use ng_nodeproto::frame::{Decoder, MAX_FRAME, decode, encode};
use ng_nodeproto::local::{FromFetch, ToFetch};
use ng_nodeproto::v1::Fault;
use rustix::process::{DumpableBehavior, geteuid, set_dumpable_behavior};
use rustix::thread::set_no_new_privs;
use std::io::{self, Read, Write};
use std::process::ExitCode;

fn main() -> ExitCode {
    let args: Vec<_> = std::env::args_os().skip(1).collect();
    let step: fn(&ToFetch) -> Result<FromFetch, Fault> = match args.first().and_then(|a| a.to_str())
    {
        Some("pull") if args.len() == 1 => {
            |order| pull::pull(order).map(|manifest| FromFetch::Pulled { manifest })
        }
        Some("show") if args.len() == 1 => |order| pull::show(order).map(|()| FromFetch::Shown),
        Some("build") if args.len() == 1 => |order| build::build(order).map(FromFetch::Built),
        Some(_) | None => {
            eprintln!("usage: ng-fetch pull | show | build   (the order on standard input)");
            return ExitCode::from(2);
        }
    };
    let answer = prepare()
        .and_then(|order| step(&order))
        .unwrap_or_else(FromFetch::Failed);
    // An answer fits a frame: its one part of any size is held to limits::SETTINGS.
    match encode(&answer)
        .map_err(io::Error::other)
        .and_then(|frame| io::stdout().write_all(&frame))
    {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("ng-fetch: answering: {e}");
            ExitCode::FAILURE
        }
    }
}

fn prepare() -> Result<ToFetch, Fault> {
    if geteuid().is_root() {
        return Err(Fault::internal("ng-fetch does not run as root"));
    }
    // Other fetchers run as the same user. With this they cannot look into this one, which may hold
    // a registry's password, and it leaves no core file.
    set_dumpable_behavior(DumpableBehavior::NotDumpable)
        .map_err(|e| fault::local("closing this process to others", &e.into()))?;
    // Nothing it starts can gain what it does not have.
    set_no_new_privs(true).map_err(|e| fault::local("giving up new privileges", &e.into()))?;
    let mut decoder = Decoder::new(MAX_FRAME);
    let mut input = io::stdin().lock();
    loop {
        let n = input
            .read(decoder.space())
            .map_err(|e| fault::local("reading the order", &e))?;
        if n == 0 {
            return Err(Fault::internal("no order"));
        }
        match decoder
            .filled(n)
            .and_then(|payload| payload.map(|p| decode(&p)).transpose())
        {
            Ok(None) => {}
            Ok(Some(order)) => return Ok(order),
            Err(e) => return Err(Fault::internal(&format!("the order: {e}"))),
        }
    }
}
