//! An authority outside that issues certificates by ACME (RFC 8555), as the runtime asks it. It is
//! shown that a domain is ours by a TXT record (DNS-01), which alone gives a certificate for all
//! hosts below the domain.
//!
//! Only the step `order` makes an order, and the store knows of it before it is taken. The others go
//! on with one that is there, and are safe to repeat at any point. What an authority says of a
//! refusal is told, since it is what a person needs; an answer that is no such word is not.

use crate::cluster::FIELD;
use crate::dns::{Zone, challenge, until};
use crate::https::Client;
use crate::own::{clipped, hex, value};
use http_body_util::{BodyExt, Full};
use hyper::body::Bytes;
use hyper::{Request, Uri};
use instant_acme::{
    Account, AccountBuilder, AuthorizationStatus, BodyWrapper, BytesResponse, CertificateIdentifier, ChallengeStatus, ChallengeType, Error, HttpClient, Identifier, Key, NewOrder, Order, OrderStatus, Problem,
};
use ng_control::{System, time, unanswered};
use ng_crypto::{certificate_request, from_pem, pem, public_half};
use ng_model::Id;
use ng_secrets::Secrets;
use serde_json::{Value as Json, json};
use std::pin::Pin;
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tokio::time::{Instant, sleep};
use x509_parser::prelude::{FromDer, GeneralName, ParsedExtension, X509Certificate};

pub(crate) const SYSTEM: &str = "acme";
/// As long as a certificate's row can hold of each.
const CHAIN_MOST: usize = 32_768;
const URL_MOST: usize = 512;

pub(crate) struct Acme {
    /// With the account's key, the certificate's, and the credential of the domain's DNS.
    pub secrets: Secrets,
}

/// Why a step came to no end.
#[derive(Debug, PartialEq, Eq)]
enum Stop {
    /// The same again may do it.
    Later(String),
    /// Nothing more comes of this order.
    Over(String),
    /// The authority has not decided yet.
    Waits(String),
}

impl From<String> for Stop {
    fn from(why: String) -> Self {
        Stop::Later(why)
    }
}

impl System for Acme {
    fn name(&self) -> &'static str {
        SYSTEM
    }

    fn take(&self, _: Id, step: Json) -> Pin<Box<dyn Future<Output = Json> + Send + '_>> {
        Box::pin(async move {
            let said = match step["do"].as_str().unwrap_or_default() {
                "try" => self.tried(&step).await.map(|()| json!({"works": true})),
                "order" => return self.order(&step).await,
                "go on" => self.go_on(&step).await,
                "clear" => self.clear(&step).await.map(|()| json!({"cleared": true})),
                "advise" => self.advice(&step).await.map(|window| json!({ "window": window })),
                _ => return unanswered("this release knows no such step"),
            };
            said.unwrap_or_else(|stop| match stop {
                Stop::Later(why) => json!({"failed": clipped(&why)}),
                Stop::Over(why) => json!({"over": clipped(&why)}),
                Stop::Waits(why) => json!({"waits": clipped(&why)}),
            })
        })
    }
}

/// Where an authority looks for a domain's challenge.
fn place(step: &Json) -> String {
    format!("_acme-challenge.{}", text(step, "domain"))
}

fn text<'a>(step: &'a Json, field: &str) -> &'a str {
    step[field].as_str().unwrap_or_default()
}

fn values(step: &Json) -> Vec<String> {
    step["values"].as_array().into_iter().flatten().filter_map(Json::as_str).map(str::to_owned).collect()
}

impl Acme {
    async fn zone(&self, step: &Json) -> Result<Zone, String> {
        Zone::open(&self.secrets, &step["setup"]).await
    }

    async fn tried(&self, step: &Json) -> Result<(), Stop> {
        Ok(self.zone(step).await?.trial(&place(step), text(step, "value"), until(step)).await?)
    }

    /// Takes the values of an order out of the zone, and nothing else that is there.
    async fn clear(&self, step: &Json) -> Result<(), Stop> {
        let off: Vec<_> = values(step).iter().map(|v| challenge(&place(step), v)).collect();
        Ok(self.zone(step).await?.put(&[], &off).await?)
    }

    /// The authority, asked with our client, and the account's key. None: its value is lost.
    async fn account(&self, step: &Json) -> Result<Option<(AccountBuilder, Vec<u8>)>, String> {
        let directory = text(step, "directory");
        if directory.parse::<Uri>().is_err() {
            return Err(format!("directory {directory:?} is not a URL"));
        }
        let roots = Some(text(step, "root")).filter(|r| !r.is_empty()).map(str::to_owned);
        let client = Client::new(roots).await?;
        let key = value(&self.secrets, &step["account"]["secret"], &step["account"]["version"], FIELD).await?;
        Ok(key.map(|key| (Account::builder_with_http(Box::new(Through(client))), key.expose().to_vec())))
    }

    async fn known(&self, step: &Json) -> Result<Account, Stop> {
        let Some((builder, key)) = self.account(step).await? else { return Err(Stop::Over("the key of the account at the authority is lost, and another is made".into())) };
        builder.from_parts(text(step, "url").to_owned(), key.as_slice().into(), text(step, "directory").to_owned()).await.map_err(stop)
    }

    /// Makes an order, and the account if the authority has none for its key.
    async fn order(&self, step: &Json) -> Json {
        let failed = |why: &str| json!({"failed": clipped(why)});
        let (builder, key) = match self.account(step).await {
            Ok(Some(found)) => found,
            Ok(None) => return json!({"failed": "the key of the account at the authority is lost, and another is made", "lost": true}),
            Err(why) => return failed(&why),
        };
        let made = async {
            let both = (Key::from_pkcs8_der(key.as_slice().into())?, key.clone().try_into().map_err(|_| Error::KeyRejected)?);
            let (account, _) = builder.create_from_key(both, text(step, "directory").to_owned()).await?;
            let contact = format!("mailto:{}", text(step, "contact"));
            if contact != "mailto:" {
                account.update_contacts(&[&contact]).await?;
            }
            let names = names(text(step, "domain")).map(Identifier::Dns);
            let mut ask = NewOrder::new(&names);
            if let Some(before) = from_pem(text(step, "replaces")).ok().and_then(|chain| identifier(chain.first()?)) {
                ask = ask.replaces(before);
            }
            Ok((account.id().to_owned(), account.new_order(&ask).await?.url().to_owned()))
        };
        match made.await {
            Ok((account, url)) if account.len() > URL_MOST || url.len() > URL_MOST || url.contains(' ') => failed("the authority gives its order a name that cannot be kept"),
            Ok((account, url)) => json!({"account": account, "url": url}),
            Err(e) => failed(&told(&e)),
        }
    }

    /// Takes an order as far as it goes. The values that it needs in the zone are given first, and
    /// written there only once the step has them, since then the store has them.
    async fn go_on(&self, step: &Json) -> Result<Json, Stop> {
        let (until, known, at) = (until(step), values(step), place(step));
        let mut order = self.known(step).await?.order(text(step, "order").to_owned()).await.map_err(stop)?;
        let mut asked = false;
        loop {
            match order.state().status {
                OrderStatus::Pending if !asked => {
                    let needs = needs(&mut order).await?;
                    if needs.iter().any(|n| !known.contains(n)) {
                        let all: Vec<String> = known.iter().cloned().chain(needs.into_iter().filter(|n| !known.contains(n))).collect();
                        return Ok(json!({ "values": all }));
                    }
                    if !needs.is_empty() {
                        let zone = self.zone(step).await?;
                        zone.put(&needs.iter().map(|v| challenge(&at, v)).collect::<Vec<_>>(), &[]).await?;
                        zone.seen(&at, &needs, until).await?;
                        ready(&mut order).await?;
                    }
                    asked = true;
                }
                OrderStatus::Pending | OrderStatus::Processing => {}
                OrderStatus::Ready => {
                    let key = self.key(step).await?;
                    let names = names(text(step, "domain"));
                    let ask = certificate_request(&key, &names.each_ref().map(String::as_str)).map_err(|e| e.to_string())?;
                    order.finalize_csr(&ask).await.map_err(stop)?;
                    // It may have come at once.
                    if order.state().status == OrderStatus::Valid {
                        continue;
                    }
                }
                OrderStatus::Valid => {
                    let chain = order.certificate().await.map_err(stop)?.ok_or_else(|| "the authority gives no certificate for an order that it calls valid".to_owned())?;
                    let now = SystemTime::now().duration_since(UNIX_EPOCH).ok().and_then(|d| i64::try_from(d.as_secs()).ok()).ok_or_else(|| "this machine's clock is before 1970".to_owned())?;
                    return issued(&chain, text(step, "domain"), &self.key(step).await?, now).map(|made| json!({ "issued": made })).map_err(|why| Stop::Over(format!("what the authority issued is not taken: {why}")));
                }
                OrderStatus::Invalid => return Err(Stop::Over(refused(&mut order).await)),
            }
            if Instant::now() >= until {
                return Err(Stop::Waits("the authority has not decided yet".into()));
            }
            sleep(Duration::from_secs(1)).await;
            order.refresh().await.map_err(stop)?;
        }
    }

    /// The key of the certificate, in PKCS #8.
    async fn key(&self, step: &Json) -> Result<Vec<u8>, String> {
        let key = value(&self.secrets, &step["key"]["secret"], &step["key"]["version"], FIELD).await?;
        key.map(|k| k.expose().to_vec()).ok_or_else(|| "the key that the certificate is for is not here".into())
    }

    /// When the authority would have a certificate renewed: from when to when, in milliseconds. Null:
    /// it gives no such advice.
    async fn advice(&self, step: &Json) -> Result<Json, Stop> {
        let of = from_pem(text(step, "chain")).ok().and_then(|chain| identifier(chain.first()?));
        let of = of.ok_or_else(|| "the certificate names no authority to ask".to_owned())?;
        match self.known(step).await?.renewal_info(&of).await {
            Ok((info, _)) => Ok(json!([info.suggested_window.start.unix_timestamp() * 1_000, info.suggested_window.end.unix_timestamp() * 1_000])),
            Err(Error::Unsupported(_)) => Ok(Json::Null),
            Err(e) => Err(stop(e)),
        }
    }
}

/// A certificate is for the domain and all hosts right below it.
fn names(domain: &str) -> [String; 2] {
    [domain.to_owned(), format!("*.{domain}")]
}

/// The values that an order's open challenges are to find in the zone.
async fn needs(order: &mut Order) -> Result<Vec<String>, Stop> {
    let (mut out, mut all) = (Vec::new(), order.authorizations());
    while let Some(next) = all.next().await {
        let mut next = next.map_err(stop)?;
        if next.status != AuthorizationStatus::Pending {
            continue;
        }
        let c = next.challenge(ChallengeType::Dns01).ok_or_else(|| Stop::Over("the authority offers no challenge by DNS for it".into()))?;
        if c.status == ChallengeStatus::Pending {
            out.push(c.key_authorization().dns_value());
        }
    }
    Ok(out)
}

/// Has the authority look at every open challenge.
async fn ready(order: &mut Order) -> Result<(), Stop> {
    let mut all = order.authorizations();
    while let Some(next) = all.next().await {
        let mut next = next.map_err(stop)?;
        let pending = next.status == AuthorizationStatus::Pending;
        if let Some(mut c) = next.challenge(ChallengeType::Dns01).filter(|c| pending && c.status == ChallengeStatus::Pending) {
            c.set_ready().await.map_err(stop)?;
        }
    }
    Ok(())
}

/// Why an order that the authority calls invalid is so. A challenge says more than the order.
async fn refused(order: &mut Order) -> String {
    let mut why = order.state().error.as_ref().map(problem);
    let mut all = order.authorizations();
    while let Some(Ok(next)) = all.next().await {
        why = next.challenges.iter().find_map(|c| c.error.as_ref()).map(problem).or(why);
    }
    why.unwrap_or_else(|| "the authority calls the order invalid, and does not say why".into())
}

/// What an authority says is wrong.
fn problem(p: &Problem) -> String {
    let more: Vec<&str> = p.subproblems.iter().filter_map(|s| s.detail.as_deref()).collect();
    let detail = [p.detail.as_deref()].into_iter().flatten().chain(more).collect::<Vec<_>>().join("; ");
    let kind = p.r#type.as_deref().unwrap_or("no type").trim_start_matches("urn:ietf:params:acme:error:");
    if detail.is_empty() { format!("the authority says {kind}") } else { format!("{detail} ({kind})") }
}

fn told(e: &Error) -> String {
    if let Error::Api(p) = e {
        problem(p)
    } else if let Error::Json(_) = e {
        // Its own words can repeat what was answered.
        "the authority's answer is not one that ACME has".into()
    } else {
        e.to_string()
    }
}

/// A refusal of the order itself ends it. A stale nonce, a limit and a fault of the authority's pass.
fn stop(e: Error) -> Stop {
    let passes = |p: &Problem| p.status.is_none_or(|s| s == 429 || !(400..500).contains(&s)) || p.r#type.as_deref().is_some_and(|t| ["badNonce", "orderNotReady", "rateLimited", "serverInternal"].iter().any(|k| t.ends_with(k)));
    if matches!(&e, Error::Api(p) if !passes(p)) { Stop::Over(told(&e)) } else { Stop::Later(told(&e)) }
}

/// By what an authority knows a certificate of its own (RFC 9773).
fn identifier(der: &[u8]) -> Option<CertificateIdentifier<'static>> {
    let (_, leaf) = X509Certificate::from_der(der).ok()?;
    let by = leaf.extensions().iter().find_map(|e| if let ParsedExtension::AuthorityKeyIdentifier(a) = e.parsed_extension() { a.key_identifier.as_ref() } else { None })?;
    Some(CertificateIdentifier::new(by.0.into(), leaf.raw_serial().into()).into_owned())
}

/// The fields of the row that an issued chain fills, or why it would not be served: it is for our
/// key, for the domain and the hosts below it, and has not ended.
fn issued(chain: &str, domain: &str, key: &[u8], now: i64) -> Result<Json, String> {
    let all = from_pem(chain).map_err(|e| e.to_string())?;
    let (_, leaf) = all.first().and_then(|der| X509Certificate::from_der(der).ok()).ok_or("it is no certificate")?;
    if leaf.public_key().subject_public_key.data.as_ref() != public_half(key).map_err(|e| e.to_string())?.as_slice() {
        return Err("it is for another key".into());
    }
    let named: Vec<&str> = leaf.subject_alternative_name().ok().flatten().into_iter().flat_map(|s| &s.value.general_names).filter_map(|n| if let GeneralName::DNSName(n) = n { Some(*n) } else { None }).collect();
    let names = names(domain);
    if let Some(name) = names.iter().find(|n| !named.contains(&n.as_str())) {
        return Err(format!("it is not for {name}"));
    }
    let (from, to) = (leaf.validity().not_before.timestamp(), leaf.validity().not_after.timestamp());
    if to <= now {
        return Err("it has ended".into());
    }
    let chain: String = all.iter().map(|der| pem(der)).collect();
    let (issuer, serial) = (clipped_to(&shown(&leaf.issuer().to_string()), 512), hex(leaf.raw_serial()));
    if chain.len() > CHAIN_MOST || serial.len() > 128 {
        return Err(format!("it is longer than {CHAIN_MOST} bytes"));
    }
    Ok(json!({"names": names, "issuer": issuer, "serial": serial, "chain": chain, "not_before": time(from * 1_000), "not_after": time(to * 1_000)}))
}

/// Another's words with no control character in them.
fn shown(words: &str) -> String {
    words.chars().filter(|c| !c.is_control()).collect()
}

fn clipped_to(words: &str, most: usize) -> String {
    words[..words.floor_char_boundary(most)].to_owned()
}

/// Our client in the place of the library's.
struct Through(Client);

impl HttpClient for Through {
    fn request(&self, ask: Request<BodyWrapper<Bytes>>) -> Pin<Box<dyn Future<Output = Result<BytesResponse, Error>> + Send>> {
        let client = self.0.clone();
        Box::pin(async move {
            let (head, body) = ask.into_parts();
            let Ok(body) = body.collect().await;
            let answer = client.send(Request::from_parts(head, body.to_bytes())).await.map_err(|e| Error::Other(Box::new(e)))?;
            Ok(BytesResponse::from(answer.map(Full::new)))
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ng_crypto::{RootKey, RouteAuthority, RouteKey, signing_key};

    /// What an authority answers is served only if it is what was asked for.
    #[test]
    fn a_chain_is_for_our_key_and_the_names_and_not_over() {
        let authority = RouteAuthority::new(&RouteKey::new(&RootKey::parse(&"07".repeat(32)).unwrap()).unwrap(), "home.internal", None).unwrap();
        let (key, other) = (signing_key().unwrap(), signing_key().unwrap());
        let chain = |names: &[&str]| authority.issue(names, &public_half(&key).unwrap(), 0, 2_000_000_000_000).unwrap().chain.iter().map(|der| pem(der)).collect::<String>();
        let both = chain(&["home.internal", "*.home.internal"]);
        let taken = issued(&both, "home.internal", &key, 1_900_000_000).unwrap();
        assert_eq!(taken["not_after"], time(2_000_000_000_000));
        assert!(issued(&both, "home.internal", &other, 1_900_000_000).is_err(), "for another key");
        assert!(issued(&both, "home.internal", &key, 2_000_000_000).is_err(), "it has ended");
        assert!(issued(&chain(&["home.internal"]), "home.internal", &key, 1_900_000_000).is_err(), "not for the hosts below");
        assert!(issued("", "home.internal", &key, 0).is_err());
    }

    #[test]
    fn a_refusal_ends_an_order_and_a_limit_does_not() {
        let said = |kind: &str, status: u16| Error::Api(serde_json::from_value(json!({"type": format!("urn:ietf:params:acme:error:{kind}"), "detail": "a\nword", "status": status})).unwrap());
        assert_eq!(stop(said("unauthorized", 403)), Stop::Over("a\nword (unauthorized)".into()));
        for (kind, status) in [("rateLimited", 429), ("badNonce", 400), ("orderNotReady", 403), ("serverInternal", 500)] {
            assert!(matches!(stop(said(kind, status)), Stop::Later(_)), "{kind}");
        }
        let json = serde_json::from_str::<Json>("{\"secret\" 1").unwrap_err();
        assert!(!told(&Error::Json(json)).contains("line"));
    }
}
