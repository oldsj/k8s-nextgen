//! What a control plane does while its machine is raised to another bundle (ADR 0020): `nextgen
//! raise` has made a copy of the store, and puts it back when the new control plane does not come up.
//! So the new one first shows that it can serve, with its door closed: it has opened the store,
//! brought it to its release and read every object once, and it answers each request with 503 and its
//! bundle's number. It runs no controller and takes no node and no write, since a copy that is put
//! back would undo them. Once the raise has seen it, or has said nothing for ten minutes, it writes
//! into the store that its door is open, and opens it. From then on nobody puts the copy back.

use axum::Router;
use axum::http::{StatusCode, header};
use ng_control::Control;
use ng_crypto::ServerTls;
use ng_model::raise::{BUNDLE, Bundle, Door, Raise, Step};
use serde_json::json;
use std::fs::File;
use std::io::{ErrorKind, Write};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::Duration;
use tokio::net::TcpListener;
use tokio::time::{Instant, sleep};

/// The raise's file, beside the store's folder.
const FILE: &str = "raise.json";
/// In the store's folder: the raise in which a control plane opened its door here last.
const MARK: &str = "raised";
/// How long it waits for a raise that may have been cut off.
const ALONE: Duration = Duration::from_secs(600);
const LOOK_EACH: Duration = Duration::from_millis(200);

/// The bundle that this program is of. None: it was built by hand, and lies beside no such file.
pub fn bundle() -> Result<Option<Bundle>, String> {
    let program = std::env::current_exe().map_err(|e| format!("where this program is: {e}"))?;
    json_at(&program.with_file_name(BUNDLE))
}

/// What a file holds, if it is there.
fn json_at<T: serde::de::DeserializeOwned>(path: &Path) -> Result<Option<T>, String> {
    let not = |e: &dyn std::fmt::Display| format!("{}: {e}", path.display());
    match std::fs::read(path) {
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(None),
        Err(e) => Err(not(&e)),
        Ok(text) => serde_json::from_slice(&text).map(Some).map_err(|e| not(&e)),
    }
}

/// Where a raise says how far it is, and where this control plane answers.
pub struct Raising {
    file: PathBuf,
    store: PathBuf,
    own: u32,
}

impl Raising {
    pub fn of(store: &Path) -> Result<Raising, String> {
        Ok(Raising { file: store.with_file_name(FILE), store: store.to_owned(), own: bundle()?.map_or(0, |b| b.bundle) })
    }

    /// An earlier control plane becomes the new one from the moment that the new one may have had the
    /// store. It is started then where a raise was cut off between its word in the file and the link that
    /// the unit goes by. It has not touched the store yet, and does not: when it cannot do this, `door`
    /// refuses it.
    pub fn hand_over(&self) -> Result<(), String> {
        let Some(raise) = json_at::<Raise>(&self.file)?.filter(|r| r.step == Step::Started && r.to != self.own) else { return Ok(()) };
        let own = std::env::current_exe().map_err(|e| format!("where this program is: {e}"))?;
        let new = own.ancestors().nth(2).unwrap_or(Path::new("/")).join(raise.to.to_string()).join("ngd");
        if new != own {
            println!("ngd: a raise to bundle {} was cut off as its control plane was to start: that one goes on from here", raise.to);
            eprintln!("ngd: {}: {}", new.display(), Command::new(&new).args(std::env::args_os().skip(1)).exec());
        }
        Ok(())
    }

    /// The raise that is open, if one is, with what it lets this control plane do. An error: the store
    /// is not to be touched.
    pub fn door(&self) -> Result<Option<(Raise, Door)>, String> {
        let Some(raise) = json_at::<Raise>(&self.file)? else { return Ok(None) };
        let marked = match std::fs::read_to_string(self.store.join(MARK)) {
            Ok(id) => id == raise.id,
            Err(e) if e.kind() == ErrorKind::NotFound => false,
            Err(e) => return Err(format!("{}: {e}", self.store.join(MARK).display())),
        };
        match raise.door(self.own, marked) {
            Door::Shut => Err(format!(
                "a raise from bundle {} to {} was cut off, and this is bundle {}: a write that it took now could be undone. `nextgen raise --go-on` ends the raise, and `nextgen raise --back` leads back",
                raise.from, raise.to, self.own
            )),
            door @ (Door::Open | Door::Closed) => Ok(Some((raise, door))),
        }
    }

    fn mark(&self, raise: &Raise) -> Result<(), String> {
        let (new, path) = (self.store.join("raised.new"), self.store.join(MARK));
        let put = || {
            let mut f = File::create(&new)?;
            f.write_all(raise.id.as_bytes())?;
            f.sync_all()?;
            std::fs::rename(&new, &path)?;
            File::open(&self.store)?.sync_all()
        };
        put().map_err(|e: std::io::Error| format!("{}: {e}", path.display()))
    }

    /// Returns when this control plane may serve. With no raise that waits for it, at once.
    pub async fn wait(&self, control: &Control, listener: &TcpListener, tls: Option<&ServerTls>) -> Result<(), String> {
        let Some((raise, Door::Closed)) = self.door()? else { return Ok(()) };
        let read = control.read(|look| Ok(look.every(ng_kinds::ANY_KIND)?.len())).await?;
        println!("ngd: bundle {} has opened the store and read its {read} objects, and waits for the raise with its door closed", self.own);
        let house = crate::House::new(closed(self.own), None);
        let until = Instant::now() + ALONE;
        let word = async {
            while Instant::now() < until {
                // One that was led back is stopped before the file says so, and gets no word here.
                match self.door()? {
                    Some((_, Door::Closed)) => sleep(LOOK_EACH).await,
                    Some(_) | None => return Ok(()),
                }
            }
            println!("ngd: the raise has said nothing for {} minutes, and this control plane can serve: it opens its door", ALONE.as_secs() / 60);
            Ok::<_, String>(())
        };
        tokio::select! {
            () = house.open(listener, tls.cloned()) => {}
            word = word => word?,
        }
        self.mark(&raise)
    }
}

/// What a closed door says to everyone.
fn closed(own: u32) -> Router {
    Router::new().fallback(move || async move {
        let says = json!({ "error": "the control plane is being raised to another release and takes nothing yet: try again", "closed": own });
        // Whoever asks again is to find the open door, and not this one.
        (StatusCode::SERVICE_UNAVAILABLE, [(header::CONNECTION, "close")], axum::Json(says))
    })
}
