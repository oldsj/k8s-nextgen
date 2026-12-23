//! Places for whoever has proved nothing yet. A room holds so many in all and so many from one
//! address, and it never shuts out a newcomer for one that says nothing: with no place left, the
//! one that has been silent longest is sent away.

use std::collections::BTreeMap;
use std::net::{IpAddr, Ipv6Addr, SocketAddr};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Instant;
use tokio::sync::Notify;

struct Guest {
    address: IpAddr,
    heard: Instant,
    /// It is being served, and is not sent away.
    busy: bool,
    leave: Arc<Notify>,
}

#[derive(Default)]
struct Guests {
    next: u64,
    all: BTreeMap<u64, Guest>,
}

pub struct Room {
    all: usize,
    each: usize,
    guests: Mutex<Guests>,
}

/// Who a peer counts as: an IPv4 address, also one that reached an IPv6 socket, or the /64 of an
/// IPv6 address, since one machine has every address of its /64.
fn counted_as(peer: IpAddr) -> IpAddr {
    match peer.to_canonical() {
        IpAddr::V6(a) => IpAddr::V6(Ipv6Addr::from_bits(a.to_bits() & !u128::from(u64::MAX))),
        four => four,
    }
}

impl Room {
    pub fn new(all: usize, each: usize) -> Arc<Room> {
        Arc::new(Room { all, each, guests: Mutex::default() })
    }

    fn guests(&self) -> MutexGuard<'_, Guests> {
        self.guests.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// A place in the room. None: everyone who could make room is being served.
    pub fn enter(self: &Arc<Room>, peer: SocketAddr) -> Option<Place> {
        let address = counted_as(peer.ip());
        let mut g = self.guests();
        let its = g.all.values().filter(|x| x.address == address).count();
        if its >= self.each || g.all.len() >= self.all {
            let may_go = g.all.iter().filter(|(_, x)| !x.busy && (its < self.each || x.address == address));
            let id = *may_go.min_by_key(|(_, x)| x.heard)?.0;
            if let Some(x) = g.all.remove(&id) {
                x.leave.notify_one();
            }
        }
        let (id, leave) = (g.next, Arc::new(Notify::new()));
        g.next += 1;
        g.all.insert(id, Guest { address, heard: Instant::now(), busy: false, leave: Arc::clone(&leave) });
        Some(Place { room: Arc::clone(self), id, leave })
    }
}

/// One guest's place, until it is dropped.
pub struct Place {
    room: Arc<Room>,
    id: u64,
    leave: Arc<Notify>,
}

impl Place {
    /// Ends when the place was given to another.
    pub async fn sent_away(&self) {
        self.leave.notified().await;
    }

    /// It said something, or it is served from now on, or no longer.
    pub fn heard(&self, busy: Option<bool>) {
        if let Some(x) = self.room.guests().all.get_mut(&self.id) {
            x.heard = Instant::now();
            x.busy = busy.unwrap_or(x.busy);
        }
    }
}

impl Drop for Place {
    fn drop(&mut self) {
        self.room.guests().all.remove(&self.id);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_peer_counts_as_its_network() {
        let c = |s: &str| counted_as(s.parse().expect("an address"));
        assert_eq!(c("2001:db8:1:2::1"), c("2001:db8:1:2:ffff:ffff:ffff:ffff"));
        assert_ne!(c("2001:db8:1:2::1"), c("2001:db8:1:3::1"));
        assert_eq!(c("::ffff:192.0.2.1"), c("192.0.2.1"));
        assert_ne!(c("192.0.2.1"), c("192.0.2.2"));
    }

    #[tokio::test]
    async fn a_newcomer_takes_the_place_of_the_longest_silent() {
        let room = Room::new(3, 2);
        let enter = |s: &str| room.enter(s.parse().expect("an address"));
        let gone = |p: &Place| !room.guests().all.contains_key(&p.id);
        let tick = || tokio::time::sleep(std::time::Duration::from_millis(5));
        let a = enter("192.0.2.1:1").expect("a place");
        tick().await;
        let b = enter("192.0.2.1:2").expect("a place");
        tick().await;
        a.heard(None);
        // The address has its two places, so one of its own goes, though the room has a third.
        let c = enter("192.0.2.1:3").expect("a place");
        assert!(gone(&b) && !gone(&a));
        b.sent_away().await;
        // Whoever is being served stays.
        a.heard(Some(true));
        c.heard(Some(true));
        assert!(enter("192.0.2.1:4").is_none());
        let d = enter("192.0.2.2:1").expect("a place");
        let e = enter("192.0.2.3:1").expect("another's place");
        assert!(gone(&d) && !gone(&a) && !gone(&c) && !gone(&e));
        drop(e);
        assert_eq!(room.guests().all.len(), 2);
    }
}
