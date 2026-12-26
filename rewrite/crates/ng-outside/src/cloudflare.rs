//! A zone at Cloudflare, changed through its interface (API v4). It takes no condition with a
//! change, so a name is looked at just before it is written, and somebody who writes there in that
//! moment is not seen until the next look.

use crate::dns::{Data, Holds, Record};
use crate::https::Failed;
use hyper::body::Bytes;
use hyper::header::{AUTHORIZATION, CONTENT_TYPE, HeaderValue};
use hyper::{Method, Request, Response};
use ng_apitypes::SecretValue;
use serde_json::{Value as Json, json};
use std::collections::BTreeSet;
use std::net::IpAddr;
use std::pin::Pin;
use tokio::sync::OnceCell;

const API: &str = "https://api.cloudflare.com/client/v4";
/// Records asked for at once: so many are well below the longest answer that is taken.
const PAGE: usize = 500;
/// The most pages of a zone that are read. A zone may have 3,500 records on every plan but the largest,
/// and each page is a request of the 1,200 that a user of theirs has in five minutes.
const PAGES: usize = 10;
/// The shortest time to live that every plan of theirs takes, in seconds.
const TTL_LEAST: u32 = 60;

/// Sends a request. It is [`crate::Client`], or what stands for Cloudflare in a test.
pub(crate) type Send = Box<dyn Fn(Request<Bytes>) -> Pin<Box<dyn Future<Output = Result<Response<Bytes>, Failed>> + std::marker::Send>> + std::marker::Send + Sync>;

pub(crate) struct Cloudflare {
    send: Send,
    token: HeaderValue,
    zone: String,
    id: String,
    pub servers: Vec<String>,
    /// The whole zone, listed once: a domain's hosts are looked at together.
    all: OnceCell<Vec<Entry>>,
}

#[derive(Clone)]
pub(crate) struct Entry {
    id: String,
    name: String,
    kind: String,
    /// A TXT value without the quotes that it is given in.
    content: String,
}

impl Cloudflare {
    pub async fn open(send: Send, zone: &str, token: &SecretValue) -> Result<Cloudflare, String> {
        // It goes into a URL as it is.
        if zone.is_empty() || !zone.bytes().all(|b| b.is_ascii_alphanumeric() || b".-_".contains(&b)) {
            return Err(format!("the zone {zone:?} is not a DNS name"));
        }
        let mut header = HeaderValue::from_bytes(&[b"Bearer ", token.expose().trim_ascii()].concat()).map_err(|_| "the credential is not an API token of Cloudflare's: it is on more than one line")?;
        header.set_sensitive(true);
        let mut made = Cloudflare { send, token: header, zone: zone.to_owned(), id: String::new(), servers: Vec::new(), all: OnceCell::new() };
        let found = made.ask(Method::GET, &format!("/zones?name={zone}"), None, "reading the zone").await?;
        let found = found["result"].as_array().into_iter().flatten().find(|z| z["name"].as_str().is_some_and(|n| n.eq_ignore_ascii_case(zone)));
        let Some((id, found)) = found.and_then(|z| Some((plain(&z["id"])?, z))) else {
            return Err(format!("the token sees no zone named {zone}: where {zone} is held in a zone above it, write that in zone, and the token needs Zone:Read on it"));
        };
        made.servers = found["name_servers"].as_array().into_iter().flatten().filter_map(Json::as_str).map(str::to_owned).collect();
        made.id = id;
        Ok(made)
    }

    async fn ask(&self, method: Method, path: &str, body: Option<Json>, what: &str) -> Result<Json, String> {
        let request = Request::builder().method(method).uri(format!("{API}{path}")).header(AUTHORIZATION, self.token.clone()).header(CONTENT_TYPE, "application/json");
        let request = request.body(body.map(|b| Bytes::from(b.to_string())).unwrap_or_default()).map_err(|_| format!("{what} cannot be asked for"))?;
        let answer = (self.send)(request).await.map_err(|e| e.to_string())?;
        let said: Json = serde_json::from_slice(answer.body()).unwrap_or(Json::Null);
        if answer.status().is_success() && said["success"] == true {
            return Ok(said);
        }
        // Their codes and none of their words, which can repeat what was sent.
        let codes: Vec<String> = said["errors"].as_array().into_iter().flatten().filter_map(|e| e["code"].as_i64()).map(|c| c.to_string()).collect();
        let codes = if codes.is_empty() { String::new() } else { format!(" (code {})", codes.join(", ")) };
        let hint = match answer.status().as_u16() {
            400 | 401 | 403 => ": the credential is to be an API token with the rights DNS:Edit and Zone:Read on the zone",
            429 => ": too many requests with this token, which is asked again after a pause",
            _ => "",
        };
        Err(format!("Cloudflare answers {}{codes} to {what} of {}{hint}", answer.status().as_u16(), self.zone))
    }

    /// The records that a query finds, or all of the zone.
    async fn list(&self, query: &str) -> Result<Vec<Entry>, String> {
        let (mut out, mut page) = (Vec::new(), 1);
        loop {
            let said = self.ask(Method::GET, &format!("/zones/{}/dns_records?per_page={PAGE}&page={page}{query}", self.id), None, "reading the records").await?;
            for r in said["result"].as_array().into_iter().flatten() {
                let text = |field: &str| r[field].as_str().unwrap_or_default();
                let content = if text("type") == "TXT" { unquoted(text("content")) } else { text("content").to_owned() };
                out.push(Entry { id: plain(&r["id"]).ok_or("Cloudflare answers with a record that has no identity")?, name: text("name").to_owned(), kind: text("type").to_owned(), content });
            }
            if said["result_info"]["total_pages"].as_u64().is_none_or(|all| all <= page) {
                return Ok(out);
            }
            if page >= PAGES as u64 {
                return Err(format!("the zone has more than {} records, the most that are read at Cloudflare", PAGES * PAGE));
            }
            page += 1;
        }
    }

    async fn at(&self, name: &str) -> Result<Vec<Entry>, String> {
        self.list(&format!("&name.exact={name}")).await
    }

    async fn add(&self, r: &Record) -> Result<(), String> {
        let (kind, content) = match &r.data {
            Data::Address(ip) => (if ip.is_ipv4() { "A" } else { "AAAA" }, ip.to_string()),
            Data::Text(t) => ("TXT", format!("\"{t}\"")),
        };
        let body = json!({"type": kind, "name": r.name, "content": content, "ttl": r.ttl.max(TTL_LEAST), "proxied": false});
        self.ask(Method::POST, &format!("/zones/{}/dns_records", self.id), Some(body), &format!("writing a {kind} record at {}", r.name)).await.map(|_| ())
    }

    async fn remove(&self, r: &Entry) -> Result<(), String> {
        self.ask(Method::DELETE, &format!("/zones/{}/dns_records/{}", self.id, r.id), None, &format!("removing a {} record at {}", r.kind, r.name)).await.map(|_| ())
    }

    /// Adds these records and then removes those, each by its value. What is there already, or is not,
    /// stays so.
    pub async fn put(&self, on: &[Record], off: &[Record]) -> Result<(), String> {
        let names: BTreeSet<&str> = on.iter().chain(off).map(|r| r.name.as_str()).collect();
        let mut there = Vec::new();
        for name in names {
            there.extend(self.at(name).await?);
        }
        self.make(&there, on, off).await
    }

    async fn make(&self, there: &[Entry], on: &[Record], off: &[Record]) -> Result<(), String> {
        for r in on.iter().filter(|r| !there.iter().any(|e| e.is(r))) {
            self.add(r).await?;
        }
        for e in there.iter().filter(|e| off.iter().any(|r| e.is(r))) {
            self.remove(e).await?;
        }
        Ok(())
    }

    pub async fn listed(&self) -> Result<&[Entry], String> {
        self.all.get_or_try_init(|| self.list("")).await.map(Vec::as_slice)
    }

    /// What a host holds, and the TXT values at the name of its mark, as the zone was listed.
    pub async fn holds(&self, host: &str, companion: &str) -> Result<Holds, String> {
        Ok(self.of(self.listed().await?, host, companion))
    }

    fn of(&self, all: &[Entry], host: &str, companion: &str) -> Holds {
        let at = |name: &str| all.iter().filter(move |e| e.name.eq_ignore_ascii_case(name)).collect::<Vec<_>>();
        let mut held = Holds::default();
        for e in at(host) {
            match e.address() {
                Some(ip) => _ = held.addresses.insert(ip),
                // At the zone's own name others are at home, but for an alias, which takes its place.
                None if host != self.zone || e.kind == "CNAME" => _ = held.others.insert(e.kind.clone()),
                None => {}
            }
        }
        held.texts = at(companion).into_iter().filter(|e| e.kind == "TXT").map(|e| e.content.clone()).collect();
        held
    }

    /// Makes a change of a host's own records if its names hold what they held. False: they do not.
    pub async fn change(&self, host: &str, companion: &str, held: &Holds, on: &[Record], off: &[Record]) -> Result<bool, String> {
        let now = [self.at(host).await?, self.at(companion).await?].concat();
        if self.of(&now, host, companion) != *held {
            return Ok(false);
        }
        self.make(&now, on, off).await.map(|()| true)
    }
}

impl Entry {
    fn address(&self) -> Option<IpAddr> {
        self.content.parse().ok().filter(|_| self.kind == "A" || self.kind == "AAAA")
    }

    fn is(&self, r: &Record) -> bool {
        self.name.eq_ignore_ascii_case(&r.name)
            && match &r.data {
                Data::Address(ip) => self.address() == Some(*ip),
                Data::Text(t) => self.kind == "TXT" && self.content == *t,
            }
    }
}

/// An identity of theirs, which goes into a URL.
fn plain(id: &Json) -> Option<String> {
    id.as_str().filter(|id| !id.is_empty() && id.bytes().all(|b| b.is_ascii_alphanumeric())).map(str::to_owned)
}

fn unquoted(content: &str) -> String {
    content.strip_prefix('"').and_then(|c| c.strip_suffix('"')).map_or_else(|| content.to_owned(), |c| c.replace("\" \"", ""))
}
