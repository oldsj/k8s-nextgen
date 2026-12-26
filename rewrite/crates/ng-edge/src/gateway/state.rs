//! What the gateway serves now: one table, made whole at each `Act` and put in place at once.
//!
//! A request reads the table it finds when it arrives. What must reach requests already running
//! (a route that is gone or lets in fewer, a sign-in that ended) lives beside the table, under
//! the item's identity, and is watched by each of them.

use super::limits::REQUESTS_ROUTE;
use hyper::header::HeaderValue;
use ng_crypto::{RouteCertificate, pem};
use ng_model::Id;
use ng_nodeproto::local::EdgeItem;
use ng_nodeproto::v1::{Backend, Certificate, Gateway, ItemId, LiveSignIn, Provider, Route, SignIn, SignInKey, Who};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, PoisonError, RwLock};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tokio::sync::{Semaphore, watch};

pub fn now_ms() -> i64 {
    let since = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
    i64::try_from(since.as_millis()).unwrap_or(i64::MAX)
}

/// The names and what each is, at every gateway.
#[derive(Default)]
pub struct Table {
    pub gateways: HashMap<Id, Site>,
    pub live: HashMap<Id, Arc<Live>>,
    /// Kept to stand in for a new one that does not load, or is not sent.
    certificates: HashMap<Id, RouteCertificate>,
}

/// One gateway.
#[derive(Default)]
pub struct Site {
    hosts: HashMap<String, Served>,
    pub sign_in: Option<Arc<SignInHost>>,
    /// The root of the cluster's own authority, as text. None: it has issued nothing.
    pub root: Option<String>,
}

/// What a name is.
#[derive(Clone)]
pub enum Served {
    Route(Arc<Page>),
    SignIn(Arc<SignInHost>),
}

/// A route as it is served.
pub struct Page {
    pub id: Id,
    pub host: String,
    pub port: u16,
    certificate: Option<RouteCertificate>,
    backends: Vec<Backend>,
    pub life: Arc<Life>,
}

/// What of a route stays the same while its table changes.
pub struct Life {
    /// Whom it lets in. None: it is gone.
    pub who: watch::Sender<Option<Arc<Who>>>,
    pub room: Arc<Semaphore>,
    turn: AtomicUsize,
}

/// Where a gateway signs people in.
pub struct SignInHost {
    pub gateway: Id,
    pub host: String,
    pub keys: Vec<SignInKey>,
    /// The other way in, beside the code.
    pub provider: Option<Provider>,
    certificate: Option<RouteCertificate>,
}

#[cfg(test)]
impl SignInHost {
    pub fn for_test(host: &str, keys: Vec<SignInKey>) -> SignInHost {
        SignInHost { gateway: Id([9; 16]), host: host.to_owned(), keys, provider: None, certificate: None }
    }
}

/// A sign-in that was admitted, or made by a provider's word.
pub struct Live {
    pub item: LiveSignIn,
    pub name: HeaderValue,
    /// Who it is, for an application: the person's identity, or a provider's name for them.
    pub subject: HeaderValue,
    /// Whose name that is. None: the cluster's own, by the gateway's sign-in host.
    pub issuer: Option<HeaderValue>,
    pub fate: Arc<Fate>,
}

/// What of a sign-in stays the same while its table changes.
pub struct Fate {
    /// It has ended: signed out here, or no longer sent.
    pub over: watch::Sender<bool>,
    /// A browser has used its code.
    pub taken: AtomicBool,
}

impl Live {
    /// Whether it lets its browser in now.
    pub fn holds(&self) -> bool {
        !*self.fate.over.borrow() && now_ms() < self.item.ends_ms
    }

    pub fn left(&self) -> Duration {
        Duration::from_millis(u64::try_from(self.item.ends_ms - now_ms()).unwrap_or(0))
    }
}

impl Site {
    pub fn at(&self, host: &str) -> Option<&Served> {
        self.hosts.get(host)
    }

    /// The certificate for a name now. None: nothing is served for it.
    pub fn certificate(&self, host: &str) -> Option<RouteCertificate> {
        match self.hosts.get(host)? {
            Served::Route(p) => p.certificate.clone(),
            Served::SignIn(s) => s.certificate.clone(),
        }
    }
}

impl Page {
    /// Its instances that answer, each once, from the next in turn on.
    pub fn answering<'a>(&'a self, ready: &'a HashSet<Id>) -> impl Iterator<Item = &'a Backend> {
        let turn = self.life.turn.fetch_add(1, Ordering::Relaxed);
        let n = self.backends.len();
        (0..n).map(move |i| &self.backends[turn.wrapping_add(i) % n]).filter(|b| ready.contains(&b.instance))
    }
}

/// The table and the instances that answer, for every reader.
#[derive(Default)]
pub struct Now {
    table: RwLock<Arc<Table>>,
    acted: watch::Sender<()>,
    ready: RwLock<Arc<HashSet<Id>>>,
}

fn read<T>(l: &RwLock<Arc<T>>) -> Arc<T> {
    l.read().unwrap_or_else(PoisonError::into_inner).clone()
}

fn put<T>(l: &RwLock<Arc<T>>, new: Arc<T>) {
    *l.write().unwrap_or_else(PoisonError::into_inner) = new;
}

impl Now {
    pub fn table(&self) -> Arc<Table> {
        read(&self.table)
    }

    /// Changes whenever another table is in place.
    pub fn acted(&self) -> watch::Receiver<()> {
        self.acted.subscribe()
    }

    pub fn ready(&self) -> Arc<HashSet<Id>> {
        read(&self.ready)
    }

    pub fn answers(&self, ids: Vec<Id>) {
        put(&self.ready, Arc::new(ids.into_iter().collect()));
    }

    /// Puts what `wanted` holds in place of what is served, then tells what is running.
    pub fn act(&self, wanted: &Wanted) {
        let old = self.table();
        let new = Arc::new(wanted.table(&old));
        put(&self.table, new.clone());
        self.acted.send_replace(());
        let lives = |t: &Table| -> Vec<Arc<Life>> {
            let served = t.gateways.values().flat_map(|s| s.hosts.values());
            served.filter_map(|s| if let Served::Route(p) = s { Some(p.life.clone()) } else { None }).collect()
        };
        let kept: HashSet<*const Life> = lives(&new).iter().map(Arc::as_ptr).collect();
        for life in lives(&old).iter().filter(|l| !kept.contains(&Arc::as_ptr(l))) {
            life.who.send_replace(None);
        }
        for (id, live) in &old.live {
            if !new.live.contains_key(id) {
                live.fate.over.send_replace(true);
            }
        }
    }
}

/// What the agent has said, before and after the last `Act`.
#[derive(Default)]
pub struct Wanted {
    gateways: BTreeMap<Id, Gateway>,
    routes: BTreeMap<Id, Route>,
    /// None: it did not load.
    certificates: BTreeMap<Id, Option<RouteCertificate>>,
    sign_in: BTreeMap<Id, SignIn>,
    live: BTreeMap<Id, LiveSignIn>,
}

fn load(c: &Certificate) -> Option<RouteCertificate> {
    let chain: Vec<&[u8]> = c.chain.iter().map(|c| c.as_slice()).collect();
    RouteCertificate::new(&chain, c.key.expose())
        .map_err(|e| eprintln!("ng-edge: certificate {}: {e}; what was served under it before stays", super::hex(&c.id.0)))
        .ok()
}

impl Wanted {
    pub fn gateways(&self) -> impl Iterator<Item = &Gateway> {
        self.gateways.values()
    }

    pub fn put(&mut self, item: EdgeItem) {
        match item {
            EdgeItem::Gateway(g) => drop(self.gateways.insert(g.id, g)),
            EdgeItem::Route(r) => drop(self.routes.insert(r.id, r)),
            EdgeItem::Certificate(c) => drop(self.certificates.insert(c.id, load(&c))),
            EdgeItem::SignIn(s) => drop(self.sign_in.insert(s.gateway, s)),
            EdgeItem::LiveSignIn(l) => drop(self.live.insert(l.id, l)),
        }
    }

    pub fn drop(&mut self, id: ItemId) {
        match id {
            ItemId::Gateway(id) => drop(self.gateways.remove(&id)),
            ItemId::Route(id) => drop(self.routes.remove(&id)),
            ItemId::Certificate(id) => drop(self.certificates.remove(&id)),
            ItemId::SignIn(id) => drop(self.sign_in.remove(&id)),
            ItemId::LiveSignIn(id) => drop(self.live.remove(&id)),
            // Never sent here.
            ItemId::Instance(_) | ItemId::Call { .. } | ItemId::Volume(_) | ItemId::SecretVersion { .. } | ItemId::Backup(_) => {}
        }
    }

    fn table(&self, old: &Table) -> Table {
        // A name can be under a certificate that is not sent: its key is lost, and until there is
        // another, the one that was served stays.
        let named = self.routes.values().map(|r| r.certificate).chain(self.sign_in.values().map(|s| s.certificate)).flatten();
        let mut certificates = HashMap::new();
        for id in self.certificates.keys().copied().chain(named) {
            if let Some(c) = self.certificates.get(&id).and_then(Option::as_ref).or_else(|| old.certificates.get(&id)) {
                certificates.insert(id, c.clone());
            }
        }
        let held = |id: Option<Id>| id.and_then(|id| certificates.get(&id).cloned());

        let mut gateways: HashMap<Id, Site> =
            self.gateways.iter().map(|(id, g)| (*id, Site { root: g.root.as_ref().map(|der| pem(der.as_slice())), ..Site::default() })).collect();
        let mut twice = Vec::new();
        for r in self.routes.values() {
            let Some(site) = gateways.get_mut(&r.gateway) else {
                continue;
            };
            let host = r.host.to_string();
            let page = Page {
                id: r.id,
                port: r.port.get(),
                certificate: held(r.certificate),
                backends: r.backends.clone(),
                life: life_of(r, old),
                host: host.clone(),
            };
            if site.hosts.insert(host.clone(), Served::Route(Arc::new(page))).is_some() {
                twice.push((r.gateway, host));
            }
        }
        for (gateway, host) in twice {
            // The control plane lets no two routes have one name. If it did, serving either could
            // let in someone the other keeps out.
            eprintln!("ng-edge: two routes are at {host}; neither is served");
            gateways.get_mut(&gateway).map(|s| s.hosts.remove(&host));
        }
        for s in self.sign_in.values() {
            let Some(site) = gateways.get_mut(&s.gateway) else {
                continue;
            };
            let host = Arc::new(SignInHost {
                gateway: s.gateway,
                host: s.host.to_string(),
                keys: s.keys.clone(),
                provider: s.provider.clone(),
                certificate: held(s.certificate),
            });
            // Its name is its own, whatever route may claim it.
            site.hosts.insert(host.host.clone(), Served::SignIn(host.clone()));
            site.sign_in = Some(host);
        }

        let mut live = HashMap::new();
        for l in self.live.values() {
            let Some((name, subject, issuer)) = headers(l) else {
                eprintln!("ng-edge: sign-in {}: who it is of cannot be told in a header; it opens nothing", super::hex(&l.id.0));
                continue;
            };
            let same = old.live.get(&l.id).filter(|was| (was.item.person, &was.item.vouched) == (l.person, &l.vouched));
            let fate = same.map_or_else(
                || Arc::new(Fate { over: watch::Sender::new(false), taken: AtomicBool::new(false) }),
                |was| was.fate.clone(),
            );
            live.insert(l.id, Arc::new(Live { item: l.clone(), name, subject, issuer, fate }));
        }
        Table { gateways, live, certificates }
    }
}

/// What an application is told of someone: a name, who it is, and whose name that is.
fn headers(l: &LiveSignIn) -> Option<(HeaderValue, HeaderValue, Option<HeaderValue>)> {
    let value = |text: &str| HeaderValue::from_bytes(text.as_bytes()).ok();
    let (subject, issuer) = match (&l.vouched, l.person) {
        (Some(v), _) => (value(&v.subject)?, Some(value(&v.issuer)?)),
        (None, Some(person)) => (value(&super::hex(&person.0))?, None),
        (None, None) => return None,
    };
    Some((value(&l.name)?, subject, issuer))
}

/// The life of the route of this identity while it stays at its name, told whom it now lets in.
fn life_of(r: &Route, old: &Table) -> Arc<Life> {
    let was = old.gateways.get(&r.gateway).and_then(|s| s.hosts.get(r.host.as_str()));
    if let Some(Served::Route(was)) = was
        && was.id == r.id
    {
        was.life.who.send_if_modified(|who| {
            let other = who.as_deref() != Some(&r.who);
            if other {
                *who = Some(Arc::new(r.who.clone()));
            }
            other
        });
        return was.life.clone();
    }
    Arc::new(Life {
        who: watch::Sender::new(Some(Arc::new(r.who.clone()))),
        room: Arc::new(Semaphore::new(REQUESTS_ROUTE)),
        turn: AtomicUsize::new(0),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use ng_crypto::{RootKey, RouteAuthority, RouteKey, public_half, signing_key};
    use ng_nodeproto::bounded::{Bytes, Secret};
    use ng_nodeproto::v1::Vouched;
    use std::net::{IpAddr, Ipv4Addr};
    use std::num::NonZeroU16;

    /// A control plane that has lost a certificate's key sends the route that is under it, and not the
    /// certificate. The gateway starts each connection to its agent from nothing.
    #[test]
    fn a_certificate_stays_for_as_long_as_a_name_is_under_it() {
        let (gateway, route, id) = (Id([1; 16]), Id([2; 16]), Id([3; 16]));
        let key = signing_key().expect("a key");
        let root = RouteKey::new(&RootKey::parse(&"5a".repeat(32)).expect("a root key")).expect("a key");
        let authority = RouteAuthority::new(&root, "a.test", None).expect("an authority");
        let chain = authority.issue(&["a.test"], &public_half(&key).expect("its public half"), 0, i64::from(u32::MAX) * 1000).expect("issued").chain;
        let chain = chain.into_iter().map(|der| Bytes::new(der).expect("its length")).collect();
        let certificate = EdgeItem::Certificate(Certificate { id, chain, key: Secret::new(key).expect("its length") });

        let now = Now::default();
        let act = |under: Option<Id>, more: Option<EdgeItem>| {
            let mut wanted = Wanted::default();
            wanted.put(EdgeItem::Gateway(Gateway { id: gateway, address: IpAddr::V4(Ipv4Addr::LOCALHOST), root: None }));
            let host = "a.test".parse().expect("a host");
            wanted.put(EdgeItem::Route(Route { id: route, gateway, host, who: Who::Public, certificate: under, port: NonZeroU16::MIN, backends: Vec::new() }));
            more.into_iter().for_each(|item| wanted.put(item));
            now.act(&wanted);
            now.table().gateways[&gateway].certificate("a.test").is_some()
        };
        assert!(!act(Some(id), None), "it never had one");
        assert!(act(Some(id), Some(certificate)));
        assert!(act(Some(id), None) && act(Some(id), None), "its key is lost");
        assert!(!act(None, None));
        assert!(!act(Some(id), None), "nothing was under it, so it was let go of");
    }

    /// One name can be two people's at two providers, so an application is told whose name it is.
    #[test]
    fn an_application_is_told_who_vouched_or_nothing() {
        let live = |person, vouched: Option<(&str, &str)>| LiveSignIn {
            id: Id([1; 16]),
            person,
            name: "Zoë".into(),
            vouched: vouched.map(|(issuer, subject)| Vouched { issuer: issuer.into(), subject: subject.into() }),
            groups: Vec::new(),
            ends_ms: 0,
            code: None,
        };
        let told = |l: &LiveSignIn| headers(l).map(|(_, subject, issuer)| (subject, issuer));
        let value = HeaderValue::from_static;
        assert_eq!(told(&live(Some(Id([0xab; 16])), None)), Some((HeaderValue::from_str(&"ab".repeat(16)).expect("hex"), None)));
        assert_eq!(told(&live(None, Some(("https://id.test", "7")))), Some((value("7"), Some(value("https://id.test")))));
        for untold in [live(None, None), live(None, Some(("https://id.test", "7\nx-admin: 1"))), live(None, Some(("\n", "7")))] {
            assert_eq!(told(&untold), None, "{:?}", untold.vouched);
        }
    }
}
