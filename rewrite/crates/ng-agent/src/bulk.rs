//! The connection for contents, beside the link: declared files come in on it, and output goes out.
//! One thread has it and does one thing after another. It is opened when it is first needed in a
//! session, and proves that session.

use crate::identity::sha256;
use crate::wake::Waker;
use ng_crypto::{ClientStream, ClientTls, Pins, hmac_sha384};
use ng_model::Hash;
use ng_nodeproto::BULK;
use ng_nodeproto::bounded::{Bytes, Detail, UpTo};
use ng_nodeproto::frame::{Decoder, MAX_FRAME, decode, encode};
use ng_nodeproto::v1::{BulkAnswer, BulkAsk, BulkKey, BulkOpen, Content, ExecId, Fault, FileAt, MAX_CONTENT, OutputFrom, Reason, SessionNo};
use ng_sandbox::{Dirs, Output};
use std::collections::BTreeSet;
use std::fs::{self, File};
use std::io::{self, Read, Write};
use std::net::{TcpStream, ToSocketAddrs};
use std::path::{Path, PathBuf};
use std::sync::mpsc::{Receiver, Sender, channel};
use std::time::Duration;

/// How long the control plane has for each step.
const WITHIN: Duration = Duration::from_secs(10);

type Answer = Result<PathBuf, Fault>;

/// A session as this connection proves it.
#[derive(Clone)]
pub struct Session {
    pub server: String,
    pub pins: Pins,
    pub no: SessionNo,
    pub key: BulkKey,
}

pub struct Wanted {
    pub ask: u64,
    pub exec: ExecId,
    pub from: OutputFrom,
    pub most: u32,
}

enum Job {
    /// The session from now on, or that there is none.
    Session(Option<Session>),
    File { at: FileAt, to: Sender<Answer>, waker: Waker },
    Output(Wanted),
}

/// The declared files of this node, each kept under its SHA-256 for as long as the set names it,
/// so that a node that is cut off has them; and the way to the control plane for those that are
/// not here.
pub struct Bulk {
    folder: PathBuf,
    jobs: Sender<Job>,
}

fn path(folder: &Path, sha256: Hash) -> PathBuf {
    folder.join(sha256.0.iter().map(|b| format!("{b:02x}")).collect::<String>())
}

impl Bulk {
    pub fn new(dirs: &Dirs) -> Result<Bulk, String> {
        let folder = dirs.state.join("files");
        fs::create_dir_all(&folder).map_err(|e| format!("the folder of declared files: {e}"))?;
        let (jobs, todo) = channel();
        let mut link = Link { dirs: dirs.clone(), folder: folder.clone(), session: None, open: None };
        let run = move || link.run(&todo);
        std::thread::Builder::new().name("contents".to_owned()).stack_size(256 << 10).spawn(run).map_err(|e| format!("a thread: {e}"))?;
        Ok(Bulk { folder, jobs })
    }

    fn tell(&self, job: Job) {
        // The thread ends only with the agent.
        let _ = self.jobs.send(job);
    }

    pub fn session(&self, session: Option<Session>) {
        self.tell(Job::Session(session));
    }

    /// Sends a part of an execution's output, as the control plane asked.
    pub fn output(&self, wanted: Wanted) {
        self.tell(Job::Output(wanted));
    }

    /// Asks for a declared file's content, as a file on this node. The waker is woken when there is
    /// an answer.
    pub fn file(&self, at: &FileAt, waker: &Waker) -> Receiver<Answer> {
        let (to, answer) = channel();
        self.tell(Job::File { at: at.clone(), to, waker: waker.clone() });
        answer
    }

    /// Removes every file but these.
    pub fn keep(&self, named: &BTreeSet<Hash>) -> io::Result<()> {
        let keep: BTreeSet<PathBuf> = named.iter().map(|h| path(&self.folder, *h)).collect();
        for entry in fs::read_dir(&self.folder)? {
            let path = entry?.path();
            if !keep.contains(&path) {
                fs::remove_file(&path)?;
            }
        }
        Ok(())
    }
}

struct Link {
    dirs: Dirs,
    folder: PathBuf,
    session: Option<Session>,
    open: Option<ClientStream>,
}

impl Link {
    fn run(&mut self, todo: &Receiver<Job>) {
        for job in todo {
            match job {
                Job::Session(s) => (self.session, self.open) = (s, None),
                Job::File { at, to, waker } => {
                    // One that waits no longer has gone.
                    let _ = to.send(self.file(&at));
                    waker.wake();
                }
                Job::Output(wanted) => {
                    if let Err(e) = self.output(&wanted) {
                        eprintln!("ng-agent: output that was asked for was not sent: {e}");
                    }
                }
            }
        }
    }

    /// Does this on the connection, or once more on a new one: the control plane may have closed one
    /// that was quiet.
    fn on<T>(&mut self, mut act: impl FnMut(&mut ClientStream) -> io::Result<T>) -> io::Result<T> {
        if let Some(open) = &mut self.open {
            if let Ok(done) = act(open) {
                return Ok(done);
            }
            self.open = None;
        }
        let mut new = self.connect()?;
        let done = act(&mut new)?;
        self.open = Some(new);
        Ok(done)
    }

    fn connect(&self) -> io::Result<ClientStream> {
        let s = self.session.as_ref().ok_or_else(|| io::Error::other("there is no session"))?;
        let address = s.server.to_socket_addrs()?.next().ok_or_else(|| io::Error::other("the control plane has no address"))?;
        let socket = TcpStream::connect_timeout(&address, WITHIN)?;
        socket.set_nodelay(true)?;
        socket.set_read_timeout(Some(WITHIN))?;
        socket.set_write_timeout(Some(WITHIN))?;
        let tls = ClientTls::new(s.pins.clone(), BULK).map_err(io::Error::other)?;
        let mut stream = ClientStream::connect(socket, &tls).map_err(io::Error::other)?;
        let exporter = stream.exporter().map_err(io::Error::other)?;
        let mac = Bytes::new(hmac_sha384(s.key.expose(), &exporter).to_vec()).ok_or_else(|| io::Error::other("a proof of another length"))?;
        stream.write_all(&encode(&BulkOpen { session: s.no, mac }).map_err(io::Error::other)?)?;
        stream.flush()?;
        Ok(stream)
    }

    fn file(&mut self, at: &FileAt) -> Answer {
        let here = path(&self.folder, at.sha256);
        if let Ok(bytes) = fs::read(&here)
            && sha256(&bytes) == at.sha256
        {
            return Ok(here);
        }
        let digest = |detail: &str| Fault { reason: Reason::FileDigest { path: at.path.clone() }, detail: Some(Detail::new(detail)) };
        let failed = |e: io::Error| Fault::internal(&format!("the declared file {}: {e}", at.path));
        let got = self.on(|c| get(c, at.sha256)).map_err(failed)?;
        let bytes = got.ok_or_else(|| Fault::internal(&format!("the control plane has no file for this node with the hash of {}", at.path)))?;
        if sha256(&bytes) != at.sha256 {
            return Err(digest("other bytes came"));
        }
        if bytes.len() as u64 != u64::from(at.bytes) {
            return Err(digest(&format!("{} bytes came, and {} are declared", bytes.len(), at.bytes)));
        }
        let new = here.with_extension("new");
        let write = || {
            let mut f = File::create(&new)?;
            f.write_all(&bytes)?;
            f.sync_all()?;
            fs::rename(&new, &here)
        };
        write().map_err(failed)?;
        Ok(here)
    }

    fn output(&mut self, w: &Wanted) -> io::Result<()> {
        // An execution that is not here wrote nothing more. The protocol has no other word for it.
        let part = ng_sandbox::output(w.exec, w.from, w.most.min(MAX_CONTENT), &self.dirs);
        let Output { from, bytes, ended } = part.unwrap_or(Output { from: 0, bytes: Vec::new(), ended: true });
        let length = u32::try_from(bytes.len()).ok().and_then(UpTo::new).ok_or_else(|| io::Error::other("too much at once"))?;
        let content = Content { bytes: length, sha256: sha256(&bytes) };
        let head = encode(&BulkAsk::Output { ask: w.ask, from, ended, content }).map_err(io::Error::other)?;
        self.on(|c| {
            c.write_all(&head)?;
            c.write_all(&bytes)?;
            c.flush()
        })
    }
}

/// Asks for a content by its hash. None: it is not for this node.
fn get(c: &mut ClientStream, sha256: Hash) -> io::Result<Option<Vec<u8>>> {
    c.write_all(&encode(&BulkAsk::File { sha256 }).map_err(io::Error::other)?)?;
    c.flush()?;
    let mut decoder = Decoder::new(MAX_FRAME);
    let answer = loop {
        let n = c.read(decoder.space())?;
        if n == 0 {
            return Err(io::ErrorKind::UnexpectedEof.into());
        }
        if let Some(payload) = decoder.filled(n).map_err(io::Error::other)? {
            break decode::<BulkAnswer>(&payload).map_err(io::Error::other)?;
        }
    };
    match answer {
        BulkAnswer::NotYours => Ok(None),
        BulkAnswer::Content(Content { bytes, .. }) => {
            let mut all = vec![0; bytes.get() as usize];
            c.read_exact(&mut all)?;
            Ok(Some(all))
        }
    }
}
