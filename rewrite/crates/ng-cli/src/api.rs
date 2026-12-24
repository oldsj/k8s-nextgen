//! The control plane's API, as the commands use it.

use crate::Out;
use crate::args::Args;
use crate::credential::{self, Trusted};
use crate::fail::Fail;
use crate::http::{Broken, ask};
use crate::show::Units;
use crate::write::refused;
use ng_apitypes::{Id, Json, Kinds, LogsHead, Refused, path};
use ng_crypto::ClientTls;
use serde::Serialize;
use serde::de::DeserializeOwned;
use std::cell::OnceCell;
use std::fmt::Write;
use std::path::Path;
use std::time::Duration;

/// The longest the control plane may say nothing.
const PATIENCE: Duration = Duration::from_secs(60);

pub struct Api {
    trusted: Trusted,
    tls: ClientTls,
    command: &'static str,
    /// The tenant that the command is about, once that is known.
    about: OnceCell<String>,
}

/// An answer, and the same as it came, for `--json`: a field this release does not know is in it.
pub struct Answer<T> {
    pub value: T,
    pub json: Json,
}

/// A write that may have been done or not, or one that was not.
pub enum Unanswered {
    Lost(String),
    Failed(Fail),
}

/// `s` in a query.
fn escaped(s: &str) -> String {
    s.bytes().fold(String::new(), |mut out, b| {
        if b.is_ascii_alphanumeric() || b"-._~/".contains(&b) {
            out.push(char::from(b));
        } else {
            let _ = write!(out, "%{b:02X}");
        }
        out
    })
}

impl Api {
    pub fn open(args: &Args) -> Result<Api, Fail> {
        Api::by(args, credential::load()?)
    }

    /// By this credential, whichever the person has.
    pub fn by(args: &Args, trusted: Trusted) -> Result<Api, Fail> {
        let tls = ClientTls::new(trusted.pins.clone(), b"http/1.1").map_err(Fail::usage)?;
        Ok(Api {
            trusted,
            tls,
            command: args.command().name,
            about: OnceCell::new(),
        })
    }

    /// The tenant a command is about.
    pub fn tenant(&self, args: &Args) -> Result<String, Fail> {
        let tenant = args.tenant(self.trusted.tenant.as_deref())?;
        Ok(self.about.get_or_init(|| tenant).clone())
    }

    /// The body of the answer, when that is no refusal.
    fn body(&self, method: &str, path: &str, body: &[u8]) -> Result<Vec<u8>, Unanswered> {
        let head = format!(
            "{method} {path} HTTP/1.1\r\nAuthorization: Bearer {}\r\n",
            self.trusted.token
        );
        let (status, body) =
            ask(&self.trusted.server, &self.tls, &head, body, PATIENCE).map_err(|e| match e {
                Broken::Before(e) => Unanswered::Failed(Fail::Connection(format!("nextgen: {e}"))),
                Broken::After(e) => Unanswered::Lost(e),
            })?;
        if status == 200 {
            return Ok(body);
        }
        let mut refused = serde_json::from_slice::<Refused>(&body).unwrap_or_else(|_| Refused {
            error: format!("the control plane answered with status {status}"),
            code: None,
            rejections: Vec::new(),
            retry_ms: None,
        });
        if status == 401 {
            let file = self.trusted.file.display();
            let _ = if self.trusted.file == Path::new(ng_install::CREDENTIAL) {
                // The person of an install has nobody to ask.
                write!(
                    refused.error,
                    "\nnext: sudo mv {file} /root/, and then the command that installed this cluster once more. \
                     It makes a new one for the same --person"
                )
            } else {
                write!(
                    refused.error,
                    "\nnext: ask whoever runs the cluster for a new credential, and save it as {file}"
                )
            };
        }
        // The control plane says no more than that the token may not. What it may not is known here.
        if refused.code.as_deref() == Some("A0101") {
            let tenant = self.about.get().map(|t| format!(", in {t}"));
            let _ = write!(
                refused.error,
                "\nasked for: nextgen {}{}",
                self.command,
                tenant.unwrap_or_default()
            );
        }
        Err(Unanswered::Failed(Fail::Server { status, refused }))
    }

    fn request<T: DeserializeOwned>(
        &self,
        method: &str,
        path: &str,
        body: &[u8],
    ) -> Result<Answer<T>, Unanswered> {
        let body = self.body(method, path, body)?;
        let read = serde_json::from_slice::<Json>(&body).and_then(|json| {
            Ok(Answer {
                value: serde_json::from_value(json.clone())?,
                json,
            })
        });
        // The server's answer was cut or is of another release: a write was done all the same.
        read.map_err(|e| Unanswered::Lost(format!("the answer cannot be read: {e}")))
    }

    pub fn get<T: DeserializeOwned>(
        &self,
        path: &str,
        query: &[(&str, &str)],
    ) -> Result<Answer<T>, Fail> {
        self.request("GET", &asked(path, query), b"").map_err(told)
    }

    /// Output of a workload: a line of JSON that says what follows, and the bytes.
    pub fn output(&self, query: &[(&str, &str)]) -> Result<(Answer<LogsHead>, Vec<u8>), Fail> {
        let body = self
            .body("GET", &asked(path::LOGS, query), b"")
            .map_err(told)?;
        let end = body.iter().position(|b| *b == b'\n');
        let (head, bytes) = body.split_at(end.map_or(body.len(), |n| n + 1));
        let read = |e| Fail::Connection(format!("nextgen: the answer cannot be read: {e}"));
        let json: Json = serde_json::from_slice(head).map_err(read)?;
        let value = serde_json::from_value(json.clone()).map_err(read)?;
        Ok((Answer { value, json }, bytes.to_vec()))
    }

    /// Asks the command's route for a change, which `body` makes for the identity it is given:
    /// the person's, for one that was asked for before, or a new one.
    pub fn change<T: DeserializeOwned, B: Serialize>(
        &self,
        args: &Args,
        body: impl FnOnce(Id) -> B,
    ) -> Result<Answer<T>, Fail> {
        let id = args.request()?.map_or_else(new_id, Ok)?;
        self.write(args.command().route, &body(id)).map_err(|e| match e {
            Unanswered::Failed(fail) => refused(fail, None),
            Unanswered::Lost(why) => Fail::Connection(format!(
                "nextgen: the connection was lost after this was asked, so it may be done or not: {why}\n\
                 next: the same command with --request-id {id}, which does it once at most"
            )),
        })
    }

    /// The kinds of a tenant, to print values by; a program gets the values as they are.
    pub fn units(&self, tenant: &str, out: &Out) -> Result<Units, Fail> {
        let kinds = if out.json {
            Vec::new()
        } else {
            self.get::<Kinds>(path::KINDS, &[("tenant", tenant)])?
                .value
                .kinds
        };
        Ok(Units(kinds))
    }

    /// A request that writes nothing.
    pub fn ask<T: DeserializeOwned>(
        &self,
        path: &str,
        body: &impl Serialize,
    ) -> Result<Answer<T>, Fail> {
        self.write(path, body).map_err(told)
    }

    pub fn write<T: DeserializeOwned>(
        &self,
        path: &str,
        body: &impl Serialize,
    ) -> Result<Answer<T>, Unanswered> {
        let body = serde_json::to_vec(body).map_err(|e| Unanswered::Failed(Fail::usage(e)))?;
        self.request("POST", path, &body)
    }
}

fn asked(path: &str, query: &[(&str, &str)]) -> String {
    let one = |(name, value): &(&str, &str)| format!("{name}={}", escaped(value));
    let query: Vec<String> = query.iter().map(one).collect();
    format!("{path}?{}", query.join("&"))
}

/// A new identity, random but for the bits that say so.
pub fn new_id() -> Result<Id, Fail> {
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

fn told(e: Unanswered) -> Fail {
    match e {
        Unanswered::Lost(e) => Fail::Connection(format!(
            "nextgen: the connection was lost before the answer: {e}"
        )),
        Unanswered::Failed(fail) => fail,
    }
}
