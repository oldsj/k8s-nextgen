//! The control plane's API, as the commands use it.

use crate::Out;
use crate::args::Args;
use crate::credential::{self, Trusted};
use crate::fail::Fail;
use crate::http::{Broken, ask};
use crate::show::Units;
use ng_apitypes::{Json, Kinds, Refused, path};
use ng_crypto::ClientTls;
use serde::Serialize;
use serde::de::DeserializeOwned;
use std::fmt::Write;
use std::time::Duration;

/// The longest the control plane may say nothing.
const PATIENCE: Duration = Duration::from_secs(60);

pub struct Api {
    trusted: Trusted,
    tls: ClientTls,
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
    pub fn open() -> Result<Api, Fail> {
        let trusted = credential::load()?;
        let tls = ClientTls::new(trusted.pins.clone(), b"http/1.1").map_err(Fail::usage)?;
        Ok(Api { trusted, tls })
    }

    /// The tenant a command is about.
    pub fn tenant(&self, args: &Args) -> Result<String, Fail> {
        args.tenant(self.trusted.tenant.as_deref())
    }

    fn request<T: DeserializeOwned>(
        &self,
        method: &str,
        path: &str,
        body: &[u8],
    ) -> Result<Answer<T>, Unanswered> {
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
            let read = serde_json::from_slice::<Json>(&body).and_then(|json| {
                Ok(Answer {
                    value: serde_json::from_value(json.clone())?,
                    json,
                })
            });
            // The server's answer was cut or is of another release: a write was done all the same.
            return read.map_err(|e| Unanswered::Lost(format!("the answer cannot be read: {e}")));
        }
        let mut refused = serde_json::from_slice::<Refused>(&body).unwrap_or_else(|_| Refused {
            error: format!("the control plane answered with status {status}"),
            code: None,
            rejections: Vec::new(),
            retry_ms: None,
        });
        if status == 401 {
            let _ = write!(
                refused.error,
                "\nnext: ask whoever runs the cluster for a new credential, and save it as {}",
                self.trusted.file.display()
            );
        }
        Err(Unanswered::Failed(Fail::Server { status, refused }))
    }

    pub fn get<T: DeserializeOwned>(
        &self,
        path: &str,
        query: &[(&str, &str)],
    ) -> Result<Answer<T>, Fail> {
        let query: Vec<String> = query
            .iter()
            .map(|(name, value)| format!("{name}={}", escaped(value)))
            .collect();
        self.request("GET", &format!("{path}?{}", query.join("&")), b"")
            .map_err(told)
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

fn told(e: Unanswered) -> Fail {
    match e {
        Unanswered::Lost(e) => Fail::Connection(format!(
            "nextgen: the connection was lost before the answer: {e}"
        )),
        Unanswered::Failed(fail) => fail,
    }
}
