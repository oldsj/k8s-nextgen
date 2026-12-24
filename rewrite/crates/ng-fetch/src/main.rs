//! The program `ng-fetch`: everything that reads a registry's or an image author's bytes. It holds
//! no privilege, has the system calls of its step alone (`confine`), and is started once for each step:
//!
//! - `ng-fetch pull` has the network. From a reference to the manifests, the config and the layers,
//!   each a file named by its SHA-256 in hex.
//! - `ng-fetch show` has the network, and asks for the one document an image is named by, or for a
//!   tag follows it to the manifest. It leaves that in the folder in the same way, and no layer.
//!   Whoever starts it hashes that file, which shows that this registry gives the image for this
//!   login. It alone says whether the registry was away.
//! - `ng-fetch build` needs no network and must be given none. From those files to one, `image.erofs`.
//!   Its order names the image by digest: the declared one, so that the whole chain from it is
//!   checked again here, or for a tag the one `pull` answered.
//!
//! After `pull` or `show` come the IPv6 networks that this machine stands in, each by its first address:
//! what is there is private, like the home's other addresses (`reach`).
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
mod confine;
mod fault;
mod layer;
mod limits;
mod manifest;
mod pull;
mod reach;
mod tar;
mod tree;
mod user;

use ng_confine::Calls;
use ng_model::Home;
use ng_nodeproto::frame::{Decoder, MAX_FRAME, decode, encode};
use ng_nodeproto::local::{FromFetch, ToFetch};
use ng_nodeproto::v1::Fault;
use std::io::{self, Read, Write};
use std::process::ExitCode;

fn main() -> ExitCode {
    let args: Vec<_> = std::env::args_os().skip(1).collect();
    let (word, more) = args.split_first().map_or((None, &args[..]), |(w, m)| (w.to_str(), m));
    let homes: Option<Vec<Home>> = more
        .iter()
        .map(|a| Some(Home::around(a.to_str()?.parse().ok()?)))
        .collect();
    type Step = fn(&ToFetch, &[Home]) -> Result<FromFetch, Fault>;
    let (calls, step, homes): (fn() -> Calls, Step, _) = match (word, homes) {
        (Some("pull"), Some(homes)) => (
            confine::network,
            |order, homes| pull::pull(order, homes).map(|manifest| FromFetch::Pulled { manifest }),
            homes,
        ),
        (Some("show"), Some(homes)) => (
            confine::network,
            pull::show,
            homes,
        ),
        (Some("build"), Some(homes)) if homes.is_empty() => (
            confine::build,
            |order, _| build::build(order).map(FromFetch::Built),
            homes,
        ),
        (Some(_) | None, Some(_) | None) => {
            eprintln!("usage: ng-fetch pull [NETWORK...] | show [NETWORK...] | build   (the order on standard input)");
            return ExitCode::from(2);
        }
    };
    // Other fetchers run as the same user. They cannot look into this one, which may hold a registry's
    // password, and nothing it starts can gain what it does not have.
    let answer = ng_confine::unprivileged()
        .and_then(|()| calls().keep())
        .map_err(|e| Fault::internal(&e))
        .and_then(|()| order())
        .and_then(|order| step(&order, &homes))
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

fn order() -> Result<ToFetch, Fault> {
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
