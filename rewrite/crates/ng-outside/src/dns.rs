//! The servers that hold a domain's records: the two methods to change them, what a name holds that
//! the cluster did not write, and the system `dns` as the runtime asks it.
//!
//! Beside each address the cluster writes a TXT record with a mark over the host and the address,
//! made with a key of the root key's. What has no such mark is somebody else's, whatever the store
//! says, and is neither changed nor removed.

use crate::cloudflare::Cloudflare;
use crate::https::Client;
use crate::own::{clipped, hex, value};
use crate::rfc2136::{Primary, texts};
use ng_control::{Seen, System, View, id_text, parse_id};
use ng_crypto::RecordKey;
use ng_model::Id;
use ng_secrets::Secrets;
use serde_json::{Map, Value as Json, json};
use std::collections::{BTreeMap, BTreeSet};
use std::net::IpAddr;
use std::pin::Pin;
use std::sync::{Mutex, PoisonError};
use std::time::Duration;
use tokio::time::{Instant, sleep};

pub(crate) const SYSTEM: &str = "dns";
/// Of a route's address, in seconds: how long one that moved can still be led to its old place.
pub(crate) const TTL: u32 = 300;
/// Of what an authority or a trial looks for once.
const TTL_ONCE: u32 = 60;
/// The field of the credential's secret.
const FIELD: &str = "value";

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum Data {
    Address(IpAddr),
    Text(String),
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Record {
    pub name: String,
    pub ttl: u32,
    pub data: Data,
}

/// A TXT value where an authority looks for its challenge.
pub(crate) fn challenge(at: &str, value: &str) -> Record {
    Record { name: at.to_owned(), ttl: TTL_ONCE, data: Data::Text(value.to_owned()) }
}

/// What is at a host's name, and at that of its mark.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct Holds {
    pub addresses: BTreeSet<IpAddr>,
    /// Of the TXT records where its mark goes.
    pub texts: BTreeSet<String>,
    /// The other types at the host.
    pub others: BTreeSet<String>,
}

/// The zone that a domain's names are held in.
pub(crate) fn zone_of(d: &Seen) -> &str {
    if d.text("zone").is_empty() { d.text("domain") } else { d.text("zone") }
}

/// How a half of a domain, `certificates` or `records`, changes its zone, as a step names it. Err:
/// what is missing.
pub(crate) fn setup(v: &View<'_>, d: &Seen, half: &str) -> Result<Json, String> {
    let (its_method, its_credential) = (format!("{half}_dns"), format!("{half}_credential"));
    let method = if d.text(&its_method).is_empty() { d.text("dns") } else { d.text(&its_method) };
    let field = if d.text(&its_credential).is_empty() { "credential" } else { &its_credential };
    let name = d.text(field);
    if method.is_empty() || name.is_empty() {
        return Err(format!("it has no {}", if method.is_empty() { "DNS method" } else { "credential" }));
    }
    let secret = v.refers(d, field).get(name).map(|id| id_text(*id));
    let Some((secret, version)) = secret.zip(d.value("secret_versions")[name].as_u64()) else { return Err(format!("its credential, the secret {name}, is not there")) };
    let mut setup = json!({"method": method, "zone": zone_of(d), "secret": secret, "version": version});
    if method == "rfc2136" {
        setup["server"] = json!(d.text("dns_server"));
        setup["key"] = json!(d.text("dns_key_name"));
    }
    Ok(setup)
}

/// A zone, with the means to change it.
pub(crate) enum Zone {
    Primary(Primary),
    Cloudflare(Cloudflare),
}

impl Zone {
    pub async fn open(secrets: &Secrets, setup: &Json) -> Result<Zone, String> {
        let text = |field: &str| setup[field].as_str().unwrap_or_default();
        let credential = value(secrets, &setup["secret"], &setup["version"], FIELD).await?.ok_or_else(|| format!("its credential cannot be read, or has no field {FIELD}"))?;
        match text("method") {
            "rfc2136" => Primary::new(text("server"), text("key"), &credential, text("zone")).map(Zone::Primary),
            "cloudflare" => {
                let client = Client::new(None).await?;
                let send = move |ask| -> Pin<Box<dyn Future<Output = _> + Send>> {
                    let client = client.clone();
                    Box::pin(async move { client.send(ask).await })
                };
                Cloudflare::open(Box::new(send), text("zone"), &credential).await.map(Zone::Cloudflare)
            }
            other => Err(format!("this release knows no DNS method {other:?}")),
        }
    }

    /// Whether the credential and the zone are as declared. One at Cloudflare was looked up to be opened,
    /// and is listed here: where that fails, it is asked once and not again for each host.
    async fn check(&self) -> Result<(), String> {
        match self {
            Zone::Primary(z) => z.check().await,
            Zone::Cloudflare(z) => z.listed().await.map(|_| ()),
        }
    }

    pub async fn put(&self, on: &[Record], off: &[Record]) -> Result<(), String> {
        match self {
            Zone::Primary(z) => z.put(on, off).await,
            Zone::Cloudflare(z) => z.put(on, off).await,
        }
    }

    async fn holds(&self, host: &str, companion: &str, mine: impl Fn(&str) -> Option<IpAddr>) -> Result<Holds, String> {
        match self {
            Zone::Primary(z) => z.holds(host, companion, mine).await,
            Zone::Cloudflare(z) => z.holds(host, companion).await,
        }
    }

    async fn change(&self, host: &str, companion: &str, held: &Holds, on: &[Record], off: &[Record]) -> Result<bool, String> {
        match self {
            Zone::Primary(z) => z.change(host, companion, held, on, off).await,
            Zone::Cloudflare(z) => z.change(host, companion, held, on, off).await,
        }
    }

    /// Waits until every name server of the zone gives these values, since an authority may ask any.
    pub async fn seen(&self, at: &str, values: &[String], until: Instant) -> Result<(), String> {
        let servers = match self {
            Zone::Primary(z) => z.servers().await?,
            Zone::Cloudflare(z) => z.servers.clone(),
        };
        if servers.is_empty() {
            return Err("the zone names no name server that could be asked".into());
        }
        loop {
            let mut why = None;
            for server in &servers {
                why = match texts(server, at).await {
                    Ok(found) if values.iter().all(|v| found.contains(v)) => continue,
                    Ok(_) => Some(format!("name server {server} does not give the TXT record at {at} yet")),
                    Err(e) => Some(e),
                };
                break;
            }
            match why {
                None => return Ok(()),
                Some(why) if Instant::now() >= until => return Err(why),
                Some(_) => sleep(Duration::from_secs(1)).await,
            }
        }
    }

    /// Does once what an order needs of the zone: a value is written, seen and taken away again.
    pub async fn trial(&self, at: &str, value: &str, until: Instant) -> Result<(), String> {
        let record = [challenge(at, value)];
        self.put(&record, &[]).await?;
        let seen = self.seen(at, &[value.to_owned()], until).await;
        let gone = self.put(&[], &record).await;
        seen.and(gone)
    }
}

/// How long a step may take of the time that it names.
pub(crate) fn until(step: &Json) -> Instant {
    Instant::now() + Duration::from_millis(step["within_ms"].as_u64().unwrap_or(0))
}

/// What the last looks at a domain's hosts found: for which address, and what somebody else wrote.
type Looked = BTreeMap<String, (String, Option<String>)>;

/// What is kept of the passes through a domain's hosts.
#[derive(Default)]
struct Passed {
    looked: Looked,
    /// The host that the last one had no time left for, of those to clear and of the others.
    next: [Option<String>; 2],
}

/// Hosts in their order, from this one on and then those before it.
fn turns<T>(mut hosts: BTreeMap<String, T>, from: Option<&String>) -> impl Iterator<Item = (String, T)> {
    from.map(|host| hosts.split_off(host)).unwrap_or_default().into_iter().chain(hosts)
}

pub(crate) struct Dns {
    /// Tells the records that this cluster wrote from everybody else's.
    key: RecordKey,
    /// With the credential of the domain's DNS.
    secrets: Secrets,
    /// By domain. A route or a gateway asks here what became of its host, and the zone is asked once.
    passed: Mutex<BTreeMap<Id, Passed>>,
}

impl System for Dns {
    fn name(&self) -> &'static str {
        SYSTEM
    }

    /// Of a domain: looks at the names in `look`, has those in `keep` hold their address, and takes
    /// the cluster's records from those in `clear`. Of a route or a gateway: tells what the last of
    /// these found at its host.
    fn take(&self, object: Id, step: Json) -> Pin<Box<dyn Future<Output = Json> + Send + '_>> {
        Box::pin(async move { if step["domain"].is_string() { self.told(&step) } else { self.domain(object, &step).await } })
    }
}

impl Dns {
    pub fn new(key: RecordKey, secrets: Secrets) -> Dns {
        Dns { key, secrets, passed: Mutex::default() }
    }

    fn told(&self, step: &Json) -> Json {
        let (host, want) = (step["host"].as_str().unwrap_or_default(), step["want"].as_str().unwrap_or_default());
        let passed = self.passed.lock().unwrap_or_else(PoisonError::into_inner);
        let found = step["domain"].as_str().and_then(parse_id).and_then(|d| passed.get(&d)?.looked.get(host)).filter(|(of, _)| of == want);
        found.map_or(json!({"unknown": true}), |(_, holds)| json!({ "foreign": holds }))
    }

    async fn domain(&self, domain: Id, step: &Json) -> Json {
        let until = until(step);
        let open = async {
            let zone = Zone::open(&self.secrets, &step["setup"]).await?;
            zone.check().await.map(|()| zone)
        };
        match open.await {
            Ok(zone) => self.pass(domain, &zone, step, until).await,
            Err(why) => json!({"failed": clipped(&why)}),
        }
    }

    /// Goes through a step's hosts: those to clear first, for half of the time at most, and then the
    /// others. Each of the two begins with the host that the last pass did not come to. So each host
    /// has its turn, however many there are and whosever they are.
    async fn pass(&self, domain: Id, zone: &Zone, step: &Json, until: Instant) -> Json {
        let cluster = step["cluster"].as_str().unwrap_or_default();
        let hosts = |of: &'static str| step[of].as_object().into_iter().flatten().map(move |(host, v)| (host.clone(), (of, v.as_str().unwrap_or_default().to_owned())));
        let mut next = self.passed.lock().unwrap_or_else(PoisonError::into_inner).get(&domain).map(|p| p.next.clone()).unwrap_or_default();
        let (clear, others) = (hosts("clear").collect::<BTreeMap<_, _>>(), hosts("look").chain(hosts("keep")).collect::<BTreeMap<_, _>>());
        let half = if others.is_empty() { until } else { until - until.saturating_duration_since(Instant::now()) / 2 };
        let (mut free, mut gone, mut failed, mut looked) = (Vec::new(), Vec::new(), None, Looked::new());
        for (next, hosts, until) in next.iter_mut().zip([(clear, half), (others, until)]).map(|(next, (hosts, until))| (next, hosts, until)) {
            for (host, (what, want)) in turns(hosts, next.take().as_ref()) {
                if Instant::now() >= until {
                    failed.get_or_insert("its zone answers too slowly for the hosts that it has: not all were looked at, and the next check begins with the others".to_owned());
                    *next = Some(host);
                    break;
                }
                let done = if what == "clear" { self.cleared(zone, &step["setup"], &host, &want).await.map(|()| None) } else { self.kept(zone, cluster, &host, &want, what == "keep").await };
                match done {
                    Err(why) => _ = failed.get_or_insert(why),
                    Ok(_) if what == "clear" => gone.push(host),
                    Ok(foreign) => {
                        if foreign.is_none() {
                            free.push(host.clone());
                        }
                        looked.insert(host, (want, foreign));
                    }
                }
            }
        }
        let mut all = self.passed.lock().unwrap_or_else(PoisonError::into_inner);
        // What was not looked at this time is as it was.
        let before = all.remove(&domain).unwrap_or_default().looked;
        let still = |host: &String| ["keep", "look"].iter().any(|of| step[of].get(host).is_some());
        looked.extend(before.into_iter().filter(|(host, _)| still(host) && !looked.contains_key(host)).collect::<Vec<_>>());
        all.insert(domain, Passed { looked, next });
        let mut said = Map::from_iter([("free".to_owned(), json!(free)), ("gone".to_owned(), json!(gone))]);
        said.extend(failed.map(|why| ("failed".to_owned(), json!(clipped(&why)))));
        Json::Object(said)
    }

    /// Has a host hold its address and no other of the cluster's, or only looks whether it may. Gives
    /// what somebody else wrote there, and then nothing is written.
    async fn kept(&self, zone: &Zone, cluster: &str, host: &str, want: &str, write: bool) -> Result<Option<String>, String> {
        let address: IpAddr = want.parse().map_err(|_| format!("the gateway of {host} has no address"))?;
        let companion = companion(host);
        // Somebody may write there between a look and a change. Then the look counts again.
        for _ in 0..3 {
            let held = zone.holds(host, &companion, |text| marked(&self.key, host, text)).await?;
            let (on, off) = match judged(&self.key, cluster, host, address, &held) {
                Err(foreign) => return Ok(Some(foreign)),
                Ok(change) => change,
            };
            if !write || (on.is_empty() && off.is_empty()) || zone.change(host, &companion, &held, &on, &off).await? {
                return Ok(None);
            }
        }
        Err(format!("what {host} holds is changed by somebody else at the same time"))
    }

    /// Takes from a host what the cluster wrote there, and leaves whatever else it holds.
    async fn cleared(&self, now: &Zone, setup: &Json, host: &str, its_zone: &str) -> Result<(), String> {
        // It was written while the domain had another zone.
        let before;
        let zone = if setup["zone"] == *its_zone {
            now
        } else {
            let mut setup = setup.clone();
            setup["zone"] = json!(its_zone);
            before = Zone::open(&self.secrets, &setup).await?;
            &before
        };
        let companion = companion(host);
        let held = zone.holds(host, &companion, |text| marked(&self.key, host, text)).await?;
        let marks: Vec<(&String, IpAddr)> = held.texts.iter().filter_map(|t| Some((t, marked(&self.key, host, t)?))).collect();
        let addresses = held.addresses.iter().filter(|a| marks.iter().any(|(_, of)| of == *a)).map(|a| Record { name: host.to_owned(), ttl: TTL, data: Data::Address(*a) });
        let off: Vec<Record> = addresses.chain(marks.iter().map(|(t, _)| Record { name: companion.clone(), ttl: TTL, data: Data::Text((*t).clone()) })).collect();
        if off.is_empty() { Ok(()) } else { zone.put(&[], &off).await }
    }
}

/// Where the mark of a host's record is. No host begins with an underscore.
fn companion(host: &str) -> String {
    format!("_nextgen.{host}")
}

/// What says that a cluster wrote an address at a host.
fn mark(key: &RecordKey, cluster: &str, host: &str, address: IpAddr) -> String {
    let over = key.mark(format!("{cluster}\n{host}\n{address}").as_bytes());
    format!("nextgen cluster={cluster} address={address} v={}", hex(&over[..16]))
}

/// The address that a text marks as the cluster's at this host. One of an earlier store under the
/// same root key names another cluster, and counts too.
fn marked(key: &RecordKey, host: &str, text: &str) -> Option<IpAddr> {
    let (cluster, rest) = text.strip_prefix("nextgen cluster=")?.split_once(" address=")?;
    let address = rest.split_once(' ')?.0.parse().ok()?;
    (mark(key, cluster, host, address) == text).then_some(address)
}

/// What to add and what to remove so that a host holds this address. Err: it holds something that
/// the cluster did not write, and stays as it is.
fn judged(key: &RecordKey, cluster: &str, host: &str, address: IpAddr, held: &Holds) -> Result<(Vec<Record>, Vec<Record>), String> {
    let marks: BTreeSet<Option<IpAddr>> = held.texts.iter().map(|t| marked(key, host, t)).collect();
    let mut foreign: Vec<String> = held.addresses.iter().filter(|a| !marks.contains(&Some(**a))).map(|a| format!("{} {a}", if a.is_ipv4() { "A" } else { "AAAA" })).collect();
    foreign.extend(held.others.iter().cloned());
    if marks.contains(&None) {
        foreign.push(format!("a TXT record at {} that this cluster did not write", companion(host)));
    }
    if !foreign.is_empty() {
        return Err(clipped(&foreign.join(", ")));
    }
    let own = mark(key, cluster, host, address);
    let text = |t: &str| Record { name: companion(host), ttl: TTL, data: Data::Text(t.to_owned()) };
    let at = |a: IpAddr| Record { name: host.to_owned(), ttl: TTL, data: Data::Address(a) };
    let on = [(!held.texts.contains(&own)).then(|| text(&own)), (!held.addresses.contains(&address)).then(|| at(address))];
    let off = held.addresses.iter().filter(|a| **a != address).map(|a| at(*a)).chain(held.texts.iter().filter(|t| **t != own).map(|t| text(t)));
    Ok((on.into_iter().flatten().collect(), off.collect()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use hyper::body::Bytes;
    use hyper::{Method, Request, Response};
    use ng_apitypes::SecretValue;
    use ng_crypto::RootKey;
    use std::sync::Arc;

    const HOST: &str = "a.home.test";
    const TOKEN: &str = "a-token-of-theirs";

    fn key(byte: &str) -> RecordKey {
        RecordKey::new(&RootKey::parse(&byte.repeat(32)).unwrap()).unwrap()
    }

    fn ip(s: &str) -> IpAddr {
        s.parse().unwrap()
    }

    /// What stands for Cloudflare: a zone in memory, with as much of the interface as is asked. It has
    /// two records to a page, whatever is asked for, and takes so long for each answer.
    #[derive(Clone, Default)]
    struct Theirs(Arc<Mutex<Vec<Json>>>, Duration);

    fn dns() -> Dns {
        let root = RootKey::parse(&"07".repeat(32)).unwrap();
        Dns::new(key("07"), Secrets::open(None, ng_crypto::SealKey::new(&root).unwrap()).unwrap())
    }

    impl Theirs {
        fn add(&self, kind: &str, name: &str, content: &str) {
            let mut all = self.0.lock().unwrap();
            let id = format!("id{}", all.iter().filter_map(|r| r["id"].as_str()?[2..].parse::<u32>().ok()).max().unwrap_or(0) + 1);
            all.push(json!({"id": id, "type": kind, "name": name, "content": content}));
        }

        fn has(&self) -> Vec<String> {
            let mut all: Vec<String> = self.0.lock().unwrap().iter().map(|r| format!("{} {} {}", r["type"].as_str().unwrap(), r["name"].as_str().unwrap(), r["content"].as_str().unwrap())).collect();
            all.sort();
            all
        }

        fn answer(&self, ask: &Request<Bytes>) -> (u16, Json) {
            if ask.headers()["authorization"] != format!("Bearer {TOKEN}").as_str() {
                return (403, json!({"success": false, "errors": [{"code": 9109, "message": format!("bad {TOKEN}")}]}));
            }
            let path = ask.uri().path().trim_start_matches("/client/v4");
            let query: BTreeMap<&str, &str> = ask.uri().query().unwrap_or_default().split('&').filter_map(|p| p.split_once('=')).collect();
            if path == "/zones" {
                return (200, json!({"success": true, "result": [{"id": "z1", "name": "home.test", "name_servers": ["ns.example"]}]}));
            }
            if *ask.method() == Method::POST {
                let r: Json = serde_json::from_slice(ask.body()).unwrap();
                self.add(r["type"].as_str().unwrap(), r["name"].as_str().unwrap(), r["content"].as_str().unwrap());
            } else if *ask.method() == Method::DELETE {
                self.0.lock().unwrap().retain(|r| !path.ends_with(&format!("/{}", r["id"].as_str().unwrap())));
            }
            let found: Vec<Json> = self.0.lock().unwrap().iter().filter(|r| query.get("name.exact").is_none_or(|n| r["name"] == *n)).cloned().collect();
            let page: usize = query.get("page").map_or(1, |p| p.parse().unwrap());
            let these: Vec<&Json> = found.iter().skip((page - 1) * 2).take(2).collect();
            (200, json!({"success": true, "result": these, "result_info": {"total_pages": found.len().div_ceil(2)}}))
        }

        async fn open(&self, token: &str) -> Result<Zone, String> {
            let me = self.clone();
            let send = move |ask: Request<Bytes>| -> Pin<Box<dyn Future<Output = _> + Send>> {
                let ((status, said), slow) = (me.answer(&ask), me.1);
                Box::pin(async move {
                    sleep(slow).await;
                    Ok(Response::builder().status(status).body(Bytes::from(said.to_string())).unwrap())
                })
            };
            Cloudflare::open(Box::new(send), "home.test", &SecretValue::new(token.into())).await.map(Zone::Cloudflare)
        }
    }

    #[test]
    fn only_a_mark_of_this_key_for_this_host_and_address_makes_a_record_ours() {
        let (ours, theirs) = (key("07"), key("08"));
        let held = |addresses: &[&str], texts: &[String], others: &[&str]| Holds { addresses: addresses.iter().map(|a| ip(a)).collect(), texts: texts.iter().cloned().collect(), others: others.iter().map(|o| (*o).to_owned()).collect() };
        let judge = |held: &Holds| judged(&ours, "c1", HOST, ip("192.0.2.1"), held);
        let mark = |key: &RecordKey, cluster: &str, host: &str, at: &str| mark(key, cluster, host, ip(at));
        let own = mark(&ours, "c1", HOST, "192.0.2.1");
        for (held, why) in [
            (held(&["192.0.2.1"], &[], &[]), "an address with no mark, also the one that is wanted"),
            (held(&["192.0.2.9"], std::slice::from_ref(&own), &[]), "an address that the mark is not for"),
            (held(&["192.0.2.1", "192.0.2.9"], std::slice::from_ref(&own), &[]), "another address beside ours"),
            (held(&["192.0.2.1"], &[mark(&theirs, "c1", HOST, "192.0.2.1")], &[]), "a mark by another key"),
            (held(&["192.0.2.1"], &[mark(&ours, "c1", "b.home.test", "192.0.2.1")], &[]), "a mark for another host"),
            (held(&[], &["hello".into()], &[]), "a text of somebody else's where the mark goes"),
            (held(&[], &[], &["MX"]), "another type"),
        ] {
            assert!(judge(&held).is_err(), "{why}");
        }
        assert_eq!(judge(&held(&["192.0.2.1"], std::slice::from_ref(&own), &[])).unwrap(), (vec![], vec![]));
        // It moved, and an earlier store under the same root key wrote it.
        let (on, off) = judge(&held(&["192.0.2.9"], &[mark(&ours, "c0", HOST, "192.0.2.9")], &[])).unwrap();
        assert_eq!((on.len(), off.len()), (2, 2));
        let (on, off) = judge(&held(&[], &[], &[])).unwrap();
        assert_eq!((on.len(), off.len()), (2, 0));
    }

    /// One tenant can have any number of hosts here, and another waits for its record or to be rid of one.
    #[tokio::test(start_paused = true)]
    async fn each_host_has_its_turn_however_many_there_are() {
        let (theirs, dns) = (Theirs(Arc::default(), Duration::from_secs(1)), dns());
        for host in ["x.home.test", "y.home.test", "z.home.test"] {
            theirs.add("A", host, "192.0.2.1");
            theirs.add("TXT", &companion(host), &format!("\"{}\"", mark(&dns.key, "c1", host, ip("192.0.2.1"))));
        }
        // To write a host or to clear one takes four answers, so 16 s are enough for four hosts.
        let pass = async |clear: Json| {
            let keep = json!({"a.home.test": "192.0.2.1", "b.home.test": "192.0.2.1", "c.home.test": "192.0.2.1", "d.home.test": "192.0.2.1"});
            let zone = theirs.open(TOKEN).await.unwrap();
            zone.check().await.unwrap();
            let step = json!({"setup": {"zone": "home.test"}, "cluster": "c1", "keep": keep, "look": {}, "clear": clear});
            dns.pass(Id([1; 16]), &zone, &step, Instant::now() + Duration::from_secs(16)).await
        };
        let all = json!({"x.home.test": "home.test", "y.home.test": "home.test", "z.home.test": "home.test"});
        let first = pass(all).await;
        assert_eq!((&first["gone"], &first["free"]), (&json!(["x.home.test", "y.home.test"]), &json!(["a.home.test", "b.home.test"])));
        assert!(first["failed"].is_string());
        // Somebody takes the first two away, so they are as much work again, and are not first again.
        theirs.0.lock().unwrap().retain(|r| r["name"].as_str().unwrap().contains("z.home.test"));
        let second = pass(json!({"z.home.test": "home.test"})).await;
        assert_eq!((&second["gone"], &second["free"]), (&json!(["z.home.test"]), &json!(["c.home.test", "d.home.test", "a.home.test"])));
    }

    #[tokio::test]
    async fn at_cloudflare_only_our_own_records_change() {
        let theirs = Theirs::default();
        for (kind, name, content) in [("MX", "home.test", "mail.example"), ("TXT", HOST, "\"note\""), ("A", "b.home.test", "198.51.100.7"), ("TXT", "home.test", "\"spf\"")] {
            theirs.add(kind, name, content);
        }
        let before = theirs.has();
        let dns = dns();
        let keep = async |host: &str, want: &str, write| dns.kept(&theirs.open(TOKEN).await.unwrap(), "c1", host, want, write).await;
        assert_eq!(keep(HOST, "192.0.2.1", true).await, Ok(Some("TXT".into())));
        assert_eq!(keep("b.home.test", "192.0.2.1", true).await, Ok(Some("A 198.51.100.7".into())));
        assert_eq!(keep("c.home.test", "192.0.2.1", false).await, Ok(None));
        assert_eq!(theirs.has(), before, "a look, and a name that somebody else has, change nothing");

        assert_eq!(keep("c.home.test", "192.0.2.1", true).await, Ok(None));
        assert_eq!(keep("c.home.test", "192.0.2.2", true).await, Ok(None));
        let now = theirs.has();
        assert_eq!(now.len(), before.len() + 2, "{now:?}");
        assert!(now.contains(&"A c.home.test 192.0.2.2".into()), "{now:?}");

        // The zone was listed, and then somebody wrote at the name.
        let zone = theirs.open(TOKEN).await.unwrap();
        let held = zone.holds("d.home.test", "_nextgen.d.home.test", |_| None).await.unwrap();
        theirs.add("CNAME", "d.home.test", "elsewhere.example");
        let on = [Record { name: "d.home.test".into(), ttl: TTL, data: Data::Address(ip("192.0.2.1")) }];
        assert_eq!(zone.change("d.home.test", "_nextgen.d.home.test", &held, &on, &[]).await, Ok(false));

        // Ours goes, and what somebody put beside it stays.
        theirs.add("A", "c.home.test", "198.51.100.8");
        dns.cleared(&theirs.open(TOKEN).await.unwrap(), &json!({"zone": "home.test"}), "c.home.test", "home.test").await.unwrap();
        let left: Vec<String> = theirs.has().into_iter().filter(|r| r.contains("c.home.test")).collect();
        assert_eq!(left, ["A c.home.test 198.51.100.8"]);
    }

    #[tokio::test]
    async fn a_failure_tells_neither_the_token_nor_the_answer() {
        let why = Theirs::default().open("another-token").await.err().unwrap();
        assert!(why.contains("403") && why.contains("9109") && !why.contains("another-token") && !why.contains("bad"), "{why}");
    }
}
