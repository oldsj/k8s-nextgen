//! A zone's primary, changed by DNS updates (RFC 2136) that a shared key signs (TSIG, RFC 8945).
//! Everything goes over TCP: an answer of any length comes whole, and nobody beside the line sends
//! one in its place.
//!
//! A change carries the condition that it rests on, so nobody's record is written over between a look
//! and a write. The same way a name is asked about: a plain question is also answered by a wildcard
//! of the zone, and a condition is judged of the name alone.

use crate::dns::{Data, Holds, Record};
use crate::https::{addresses, connect};
use hickory_proto::dnssec::DnsSecError;
use hickory_proto::op::{Message, MessageType, OpCode, Query, ResponseCode};
use hickory_proto::rr::rdata::TXT;
use hickory_proto::rr::rdata::tsig::{TsigAlgorithm, TsigError};
use hickory_proto::rr::{DNSClass, Name, RData, Record as Rr, RecordType, TSigner};
use ng_apitypes::SecretValue;
use serde_json::Value as Json;
use std::collections::BTreeSet;
use std::net::IpAddr;
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio::time::timeout;

/// How far two clocks may be apart, in seconds, as RFC 8945 recommends.
const FUDGE: u16 = 300;
/// For one question and its answer.
const LONGEST: Duration = Duration::from_secs(5);
/// Each connection has one question on it at a time, so this tells none from another.
const ID: u16 = 1;
/// What a name is asked for, beside an address, when it holds something else. The rest is told as
/// "another type".
const COMMON: [RecordType; 8] = [RecordType::CNAME, RecordType::MX, RecordType::TXT, RecordType::NS, RecordType::SRV, RecordType::CAA, RecordType::HTTPS, RecordType::SVCB];

/// A connection to a name server.
struct Line {
    host: String,
    stream: TcpStream,
}

impl Line {
    async fn to(host: &str, port: u16) -> Result<Line, String> {
        let at = addresses(host, port).await.map_err(|e| e.to_string())?;
        Ok(Line { host: host.to_owned(), stream: connect(host, &at).await.map_err(|e| e.to_string())? })
    }

    async fn ask(&mut self, message: &Message) -> Result<Vec<u8>, String> {
        let (host, stream) = (&self.host, &mut self.stream);
        let bytes = message.to_vec().map_err(|e| format!("a message to {host} cannot be written: {e}"))?;
        let long = u16::try_from(bytes.len()).map_err(|_| format!("a message to {host} is too long"))?;
        let all = async {
            stream.write_all(&[&long.to_be_bytes()[..], &bytes].concat()).await?;
            let mut answer = vec![0; usize::from(stream.read_u16().await?)];
            stream.read_exact(&mut answer).await?;
            Ok::<_, std::io::Error>(answer)
        };
        match timeout(LONGEST, all).await {
            Ok(Ok(answer)) => Ok(answer),
            Ok(Err(e)) => Err(format!("name server {host} did not answer: {e}")),
            Err(_) => Err(format!("name server {host} did not answer within {} s", LONGEST.as_secs())),
        }
    }

    /// Asks for one type at a name.
    async fn look(&mut self, name: &Name, kind: RecordType) -> Result<Message, String> {
        let mut ask = Message::new(ID, MessageType::Query, OpCode::Query);
        ask.add_query(Query::query(name.clone(), kind));
        let bytes = self.ask(&ask).await?;
        let answer = read(&self.host, &bytes)?;
        if [ResponseCode::NoError, ResponseCode::NXDomain].contains(&answer.response_code) {
            return Ok(answer);
        }
        Err(format!("name server {} answers {} for {name}", self.host, answer.response_code.to_str()))
    }
}

fn read(host: &str, answer: &[u8]) -> Result<Message, String> {
    Message::from_vec(answer).ok().filter(|m| m.id == ID).ok_or_else(|| format!("what name server {host} answers is no answer"))
}

pub(crate) fn name(text: &str) -> Result<Name, String> {
    let mut name = Name::from_ascii(text).map_err(|_| format!("{text:?} is not a DNS name"))?;
    name.set_fqdn(true);
    Ok(name)
}

/// The TXT values at a name. Err also where the name is an alias: what is written beside it is not
/// what the world is given.
pub(crate) async fn texts(server: &str, at: &str) -> Result<Vec<String>, String> {
    let found = Line::to(server, 53).await?.look(&name(at)?, RecordType::TXT).await?;
    let alias = found.answers.iter().find_map(|r| if let RData::CNAME(to) = &r.data { Some(to.0.to_ascii()) } else { None });
    match alias {
        Some(to) => Err(format!("{at} is a CNAME to {to}, which this release does not follow: remove it, or write the TXT record's zone in zone")),
        None => Ok(found.answers.iter().filter_map(|r| text(&r.data)).collect()),
    }
}

fn text(data: &RData) -> Option<String> {
    if let RData::TXT(t) = data { Some(String::from_utf8_lossy(&t.txt_data.concat()).into_owned()) } else { None }
}

/// The primary of a zone, with the key that may change it.
pub(crate) struct Primary {
    host: String,
    port: u16,
    zone: Name,
    signer: TSigner,
}

impl Primary {
    /// `server`: HOST:PORT, or a host alone, whose port is 53. `secret`: the key's, in base64.
    pub fn new(server: &str, key: &str, secret: &SecretValue, zone: &str) -> Result<Primary, String> {
        let (host, port) = match server.rsplit_once(':') {
            // An IPv6 address has its own colons, and a port only after brackets.
            Some((host, port)) if !host.contains(':') || host.ends_with(']') => (host, port.parse().map_err(|_| format!("dns_server {server:?} has no port after its colon"))?),
            Some(_) | None => (server, 53),
        };
        let bad = "the credential is not the secret of a TSIG key, which is base64";
        let text = std::str::from_utf8(secret.expose()).map_err(|_| bad)?.trim();
        let key_of: SecretValue = serde_json::from_value(Json::String(text.to_owned())).map_err(|_| bad)?;
        let made = TSigner::new(key_of.expose().to_vec(), TsigAlgorithm::HmacSha256, name(key)?, FUDGE);
        let signer = made.map_err(|e: DnsSecError| format!("the key {key} cannot sign: {e}"))?;
        Ok(Primary { host: host.trim_matches(['[', ']']).to_owned(), port, zone: name(zone)?, signer })
    }

    async fn line(&self) -> Result<Line, String> {
        Line::to(&self.host, self.port).await
    }

    /// Sends these changes, to be made together if every one of the conditions holds. False: one did
    /// not, and nothing was changed.
    async fn update(&self, line: &mut Line, conditions: Vec<Rr>, changes: Vec<Rr>) -> Result<bool, String> {
        let mut ask = Message::new(ID, MessageType::Query, OpCode::Update);
        ask.add_query(Query::query(self.zone.clone(), RecordType::SOA));
        let about = conditions.iter().chain(&changes).next().map_or_else(|| self.zone.clone(), |r| r.name.clone());
        ask.add_answers(conditions).add_authorities(changes);
        let now = SystemTime::now().duration_since(UNIX_EPOCH).map_err(|_| "this machine's clock is before 1970")?.as_secs();
        let mut check = ask.finalize(&self.signer, now).map_err(|e| format!("an update cannot be signed: {e}"))?;
        let bytes = line.ask(&ask).await?;
        let answer = read(&self.host, &bytes)?;
        let made = answer.response_code == ResponseCode::NoError;
        if !made && ![ResponseCode::YXDomain, ResponseCode::YXRRSet, ResponseCode::NXRRSet, ResponseCode::NXDomain].contains(&answer.response_code) {
            return Err(self.refused(line, answer.response_code, &answer, &about).await);
        }
        // An answer that the key does not vouch for is not believed, whatever it says.
        if check.as_mut().is_none_or(|c| c.verify(&bytes).is_err()) {
            return Err(format!("the answer of {} is not signed with the key {}", self.host, self.signer.signer_name()));
        }
        Ok(made)
    }

    /// Why the server makes no change, in words for whoever declared it.
    async fn refused(&self, line: &mut Line, code: ResponseCode, answer: &Message, about: &Name) -> String {
        let (host, key) = (&self.host, self.signer.signer_name());
        match answer.signature().and_then(|t| t.data.error) {
            Some(TsigError::BadKey) => return format!("{host} knows no key named {key} for hmac-sha256"),
            Some(TsigError::BadSig) => return format!("the credential is not the secret that {host} has for the key {key}"),
            Some(TsigError::BadTime) => return format!("the clocks of {host} and of this machine are more than {FUDGE} s apart"),
            Some(TsigError::BadTrunc | TsigError::Unknown(_)) | None => {}
        }
        let zone = line.look(about, RecordType::SOA).await.ok().and_then(|m| {
            m.answers.iter().chain(&m.authorities).find(|r| r.record_type() == RecordType::SOA).map(|r| r.name.clone())
        });
        match zone {
            Some(zone) if zone != self.zone => format!("{host} answers {} for the zone {}, and holds {about} in the zone {zone}: write that in zone", code.to_str(), self.zone),
            Some(_) | None => format!("{host} answers {} to a change at {about} in the zone {}: the key {key} may not make it, or the server does not hold the zone", code.to_str(), self.zone),
        }
    }

    /// Whether the key and the zone are what the server has: an update that changes nothing.
    pub async fn check(&self) -> Result<(), String> {
        self.update(&mut self.line().await?, Vec::new(), Vec::new()).await.map(|_| ())
    }

    pub async fn servers(&self) -> Result<Vec<String>, String> {
        let found = self.line().await?.look(&self.zone, RecordType::NS).await?;
        let names = found.answers.iter().filter_map(|r| if let RData::NS(to) = &r.data { Some(to.0.to_ascii().trim_end_matches('.').to_owned()) } else { None });
        Ok(names.collect())
    }

    /// Changes records that are the cluster's by their value alone. What is there already, or is not,
    /// stays so.
    pub async fn put(&self, on: &[Record], off: &[Record]) -> Result<(), String> {
        let changes = changes(on, off)?;
        self.update(&mut self.line().await?, Vec::new(), changes).await.map(|_| ())
    }

    /// What a host holds, and the TXT values at the name of its mark. `mine` tells the address that a
    /// value marks as the cluster's.
    pub async fn holds(&self, host: &str, companion: &str, mine: impl Fn(&str) -> Option<IpAddr>) -> Result<Holds, String> {
        let (at, beside, mut line) = (name(host)?, name(companion)?, self.line().await?);
        let mut texts: BTreeSet<String> = line.look(&beside, RecordType::TXT).await?.answers.iter().filter_map(|r| text(&r.data)).collect();
        let (mut addresses, mut others) = (BTreeSet::new(), BTreeSet::new());
        for kind in [RecordType::A, RecordType::AAAA] {
            for r in line.look(&at, kind).await?.answers {
                match r.data.ip_addr() {
                    Some(ip) => addresses.insert(ip),
                    None => others.insert(r.record_type().to_string()),
                };
            }
        }
        let marked: BTreeSet<IpAddr> = texts.iter().filter_map(|t| mine(t)).collect();
        // No wildcard of the zone holds a mark that is for this host.
        if !texts.is_empty() && marked.is_empty() && !self.in_use(&mut line, &beside).await? {
            texts.clear();
        }
        if addresses.is_empty() || !others.is_empty() || !addresses.is_subset(&marked) {
            if !self.in_use(&mut line, &at).await? {
                addresses.clear();
                others.clear();
            } else if at != self.zone {
                for kind in COMMON {
                    if line.look(&at, kind).await?.answers.iter().any(|r| r.record_type() == kind) {
                        others.insert(kind.to_string());
                    }
                }
                if others.is_empty() && addresses.is_empty() {
                    others.insert("another type".into());
                }
            }
        }
        Ok(Holds { addresses, texts, others })
    }

    /// Whether anything is at the name itself, which a wildcard is not.
    async fn in_use(&self, line: &mut Line, at: &Name) -> Result<bool, String> {
        self.update(line, vec![absent(at, RecordType::ANY)], Vec::new()).await.map(|free| !free)
    }

    /// Makes a change of a host's own records if its names hold what they held, and nothing beside.
    /// False: they do not.
    pub async fn change(&self, host: &str, companion: &str, held: &Holds, on: &[Record], off: &[Record]) -> Result<bool, String> {
        let (at, beside) = (name(host)?, name(companion)?);
        let mut conditions = Vec::new();
        if held.texts.is_empty() {
            conditions.push(absent(&beside, RecordType::ANY));
        }
        conditions.extend(held.texts.iter().map(|t| rr(&beside, 0, &Data::Text(t.clone()))).collect::<Result<Vec<_>, _>>()?);
        // The zone's own name always holds something.
        if held.addresses.is_empty() && at != self.zone {
            conditions.push(absent(&at, RecordType::ANY));
        } else {
            conditions.extend(held.addresses.iter().map(|a| rr(&at, 0, &Data::Address(*a))).collect::<Result<Vec<_>, _>>()?);
            let none = |v6: bool| !held.addresses.iter().any(|a| a.is_ipv6() == v6);
            conditions.extend([(RecordType::A, none(false)), (RecordType::AAAA, none(true))].into_iter().filter(|(_, none)| *none).map(|(kind, _)| absent(&at, kind)));
            // At the zone's own name others are at home, and nothing of ours is in their place.
            conditions.extend(COMMON.into_iter().filter(|_| at != self.zone).map(|kind| absent(&at, kind)));
        }
        self.update(&mut self.line().await?, conditions, changes(on, off)?).await
    }
}

/// The condition that no record of a type is at a name, or with `ANY` none at all.
fn absent(at: &Name, kind: RecordType) -> Rr {
    let mut r = Rr::update0(at.clone(), 0, kind);
    r.dns_class = DNSClass::NONE;
    r
}

fn rr(at: &Name, ttl: u32, data: &Data) -> Result<Rr, String> {
    let data = match data {
        Data::Address(ip) => RData::from(*ip),
        Data::Text(t) => RData::TXT(TXT::try_new([t.as_bytes()].into_iter()).map_err(|e| format!("a TXT value cannot be written: {e}"))?),
    };
    Ok(Rr::from_rdata(at.clone(), ttl, data))
}

fn changes(on: &[Record], off: &[Record]) -> Result<Vec<Rr>, String> {
    let mut out = Vec::new();
    for r in off {
        let mut gone = rr(&name(&r.name)?, 0, &r.data)?;
        gone.dns_class = DNSClass::NONE;
        out.push(gone);
    }
    for r in on {
        out.push(rr(&name(&r.name)?, r.ttl, &r.data)?);
    }
    Ok(out)
}
