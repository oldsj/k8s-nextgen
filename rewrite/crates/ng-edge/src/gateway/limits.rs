//! How much of the gateway there is, and how much of it one sender, one route or one flood of
//! sign-ins may have.

use std::collections::HashMap;
use std::net::{IpAddr, Ipv6Addr};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Instant;
use tokio::sync::{OwnedSemaphorePermit, Semaphore};

/// Clients' connections, on 443 and 80 together.
pub const CONNECTIONS: usize = 12_000;
/// Those from one address.
pub const CONNECTIONS_EACH: usize = 250;
/// Requests being answered, WebSockets among them.
pub const REQUESTS: usize = 8_000;
/// Those from one address, so that no one address fills a route.
pub const REQUESTS_EACH: usize = 250;
/// Those for one route, so that a slow application holds an eighth of the gateway at most.
pub const REQUESTS_ROUTE: usize = 1_000;
/// Connections to applications kept for the next request, in all and to one instance.
pub const KEPT: usize = 1_000;
pub const KEPT_EACH: usize = 64;
/// Files the process must be allowed to hold open: all of the above, and some.
pub const FILES: u64 = 28_000;

/// Connections through the relay, two files each.
pub const RELAYED: usize = 2_000;
/// Those of one caller.
pub const RELAYED_FROM: usize = 250;
/// Those of the node itself, among them all that the gateways' routes ask for.
pub const RELAYED_FROM_NODE: usize = 1_000;
/// Those to one instance.
pub const RELAYED_TO: usize = 500;

/// New codes, from everyone: so many at once, then so many a second. There are 31^8, so in the
/// five minutes one of them opens a sign-in, all of these together hit it once in 50 million.
const CODES: Rate = Rate { burst: 100.0, a_second: 50.0 };
/// Loads of the code page from one address, which loads itself every 5 seconds.
const PAGES_EACH: Rate = Rate { burst: 30.0, a_second: 2.0 };
/// The most addresses whose loads are counted one by one. The rest share one count.
const COUNTED: usize = 8_192;

/// Who a sender is, for a limit: an IPv4 address, or the /64 of an IPv6 one, which is what one
/// customer or one machine is given.
pub fn sender(peer: IpAddr) -> IpAddr {
    match peer.to_canonical() {
        IpAddr::V6(a) => IpAddr::V6(Ipv6Addr::from_bits(a.to_bits() & !u128::from(u64::MAX))),
        v4 => v4,
    }
}

/// A lock's content. A panic in a holder leaves a count or a list that is still one.
pub fn locked<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(PoisonError::into_inner)
}

struct Sender {
    connections: usize,
    requests: Arc<Semaphore>,
}

/// The places for connections and requests.
pub struct Places {
    connections: Arc<Semaphore>,
    requests: Arc<Semaphore>,
    by: Mutex<HashMap<IpAddr, Sender>>,
}

/// One connection's place, given back when it is dropped.
pub struct Place {
    from: IpAddr,
    here: Arc<Semaphore>,
    places: Arc<Places>,
    _one: OwnedSemaphorePermit,
}

/// One request's place.
pub struct Running {
    _all: OwnedSemaphorePermit,
    _sender: OwnedSemaphorePermit,
}

impl Places {
    pub fn new() -> Arc<Places> {
        let sem = |n| Arc::new(Semaphore::new(n));
        Arc::new(Places { connections: sem(CONNECTIONS), requests: sem(REQUESTS), by: Mutex::default() })
    }

    /// Ends when no connection is left.
    pub async fn all_left(&self) {
        const ALL: u32 = CONNECTIONS as u32;
        // It is never closed, so there is no error.
        let _ = self.connections.acquire_many(ALL).await;
    }

    /// A place for a connection from there, if there is one.
    pub fn enter(self: &Arc<Places>, peer: IpAddr) -> Option<Place> {
        let one = self.connections.clone().try_acquire_owned().ok()?;
        let from = sender(peer);
        let mut by = locked(&self.by);
        let s = by.entry(from).or_insert_with(|| Sender { connections: 0, requests: Arc::new(Semaphore::new(REQUESTS_EACH)) });
        if s.connections >= CONNECTIONS_EACH {
            return None;
        }
        s.connections += 1;
        Some(Place { from, here: s.requests.clone(), places: self.clone(), _one: one })
    }
}

impl Place {
    /// A place for one of its requests.
    pub fn run(&self) -> Option<Running> {
        let sender = self.here.clone().try_acquire_owned().ok()?;
        Some(Running { _sender: sender, _all: self.places.requests.clone().try_acquire_owned().ok()? })
    }
}

impl Drop for Place {
    fn drop(&mut self) {
        let mut by = locked(&self.places.by);
        if let Some(s) = by.get_mut(&self.from) {
            s.connections -= 1;
            if s.connections == 0 {
                by.remove(&self.from);
            }
        }
    }
}

struct Rate {
    burst: f64,
    a_second: f64,
}

/// What is left of a rate.
struct Left {
    n: f64,
    at: Instant,
}

impl Rate {
    fn full(&self, now: Instant) -> Left {
        Left { n: self.burst, at: now }
    }

    fn take(&self, left: &mut Left, now: Instant) -> bool {
        left.n = (left.n + now.saturating_duration_since(left.at).as_secs_f64() * self.a_second).min(self.burst);
        left.at = now;
        let some = left.n >= 1.0;
        if some {
            left.n -= 1.0;
        }
        some
    }
}

/// The rates of the sign-in host.
pub struct Rates(Mutex<Lefts>);

struct Lefts {
    codes: Left,
    pages: HashMap<IpAddr, Left>,
    others: Left,
}

impl Rates {
    pub fn new() -> Rates {
        let now = Instant::now();
        Rates(Mutex::new(Lefts { codes: CODES.full(now), pages: HashMap::new(), others: PAGES_EACH.full(now) }))
    }

    /// Whether one more load of the code page from there is served.
    pub fn page(&self, peer: IpAddr) -> bool {
        let (now, from, mut lefts) = (Instant::now(), sender(peer), locked(&self.0));
        let Lefts { pages, others, .. } = &mut *lefts;
        if pages.len() >= COUNTED && !pages.contains_key(&from) {
            // One whose rate is whole again is as good as one never seen.
            pages.retain(|_, l| l.n + now.saturating_duration_since(l.at).as_secs_f64() * PAGES_EACH.a_second < PAGES_EACH.burst);
            if pages.len() >= COUNTED {
                return PAGES_EACH.take(others, now);
            }
        }
        PAGES_EACH.take(pages.entry(from).or_insert_with(|| PAGES_EACH.full(now)), now)
    }

    /// Whether one more new code is given out.
    pub fn code(&self) -> bool {
        CODES.take(&mut locked(&self.0).codes, Instant::now())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn one_sender_is_a_v4_address_or_a_v6_64() {
        let ip = |s: &str| s.parse::<IpAddr>().expect("an address");
        assert_eq!(sender(ip("::ffff:192.0.2.1")), ip("192.0.2.1"));
        assert_eq!(sender(ip("2001:db8:1:2:3:4:5:6")), ip("2001:db8:1:2::"));
        assert_ne!(sender(ip("2001:db8:1:2::1")), sender(ip("2001:db8:1:3::1")));
    }

    #[test]
    fn one_sender_has_its_share_and_gives_it_back() {
        let places = Places::new();
        let from = |n: u16| IpAddr::V6(Ipv6Addr::new(0x2001, 0xdb8, 0, 0, 0, 0, 0, n));
        let mut held: Vec<_> = (0..).map_while(|n| places.enter(from(n))).collect();
        assert_eq!(held.len(), CONNECTIONS_EACH);
        assert!(places.enter("192.0.2.1".parse().expect("an address")).is_some());
        let running: Vec<_> = held.iter().map_while(|p| p.run()).collect();
        assert_eq!(running.len(), CONNECTIONS_EACH.min(REQUESTS_EACH));
        assert!(held[0].run().is_none());
        held.pop();
        assert!(places.enter(from(9)).is_some());
        drop((held, running));
        assert!(locked(&places.by).is_empty());
        assert_eq!(places.connections.available_permits(), CONNECTIONS);
    }

    #[test]
    fn a_flood_of_code_pages_is_cut() {
        let rates = Rates::new();
        let from = "192.0.2.1".parse().expect("an address");
        let n = (0..1000).filter(|_| rates.page(from)).count();
        assert!((30..40).contains(&n), "{n}");
        assert!(rates.page("192.0.2.2".parse().expect("an address")));
        for n in 0..20_000_u32 {
            rates.page(IpAddr::V4(n.into()));
        }
        assert!(locked(&rates.0).pages.len() <= COUNTED);
        let n = (0..1000).filter(|_| rates.code()).count();
        assert!((100..150).contains(&n), "{n}");
    }
}
