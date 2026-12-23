//! The fair queue (ADR 0022): who goes next where only so many may go at once. The write turn is
//! one, the tenants' reads another.
//!
//! Fairness follows the tenant tree. A tenant's children are its child tenants and its own actors,
//! and an actor holds its requests first in, first out. When a turn is free the next is chosen
//! from the root down: at each tenant, among the children with something waiting, the one served
//! least recently, then the same inside it, down to an actor. So a tenant with a thousand children
//! has among its siblings the share of a tenant with none. One never served counts as served
//! longest ago, and ties go by arrival. A tenant or an actor with nothing waiting is remembered
//! for `FORGET` turns, so leaving and coming back gains nothing.
//!
//! The bound, in turns of a queue that has one out at a time, the turn in service and the
//! request's own counted. Take a request on the path x1 (a child of the root), ..., xd (its
//! actor), with k of its actor's own ahead of it. While xi has something waiting, each sibling is
//! chosen at most once between two turns of xi, because once chosen it was served more recently.
//! With s_i siblings of xi given a turn meanwhile, xi has one of every 1 + s_i turns of its
//! parent, and the request waits at most 1 + (k + 1) × (1 + s_1) × ... × (1 + s_d) turns.
//!
//! It counts turns and not time: a large changeset is one long turn. And whoever may add children
//! at a level adds shares there, which is why a path that no turn has found is no place to wait
//! (`Queue::known`): a token could otherwise name tenants that are not there, each never served
//! and so first, for ever.
//!
//! No turn is lost. A turn is a value: it is sent to who waits for it, and wherever it is dropped,
//! by its holder's end, by a panic, or in the hands of a caller that has gone, the next is chosen.
//! The one lock is never held across an `await`, nor while a turn is sent or dropped.

use crate::proof::Actor;
use crate::{Reply, refusal};
use std::collections::{BTreeSet, HashMap, VecDeque};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};
use tokio::sync::oneshot;

/// How many turns a tenant or an actor is remembered after it was last served, at least. It is
/// dropped at the next sweep, one every `SWEEP` turns.
const FORGET: u64 = 1 << 16;
const SWEEP: u64 = 1 << 12;
/// How many ended turns the figures are of.
const RECENT: usize = 1000;
/// What a turn is taken to last before any has ended.
const FIRST: Duration = Duration::from_millis(10);

/// The root tenant's node.
const TOP: u64 = 0;

/// Who asks and where it waits: a tenant's path from the root ("root/a/b"), and an actor in it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Place {
    pub path: String,
    pub actor: String,
}

/// The refusal of one more than an actor may have waiting.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct OverShare {
    pub waiting: usize,
    /// What waits already times the mean of the recent turns.
    pub retry_ms: u64,
}

impl OverShare {
    /// The refusal's reply. It names the actor alone, and counts nobody else's.
    pub fn reply(&self, actor: &Actor, of: &str) -> Reply {
        let who = actor.shown();
        refusal(429, "Q0101", &format!("{who} has {} {of}, its share; try again in {} ms", self.waiting, self.retry_ms))
    }
}

/// What a queue has done, and what is in it now.
#[derive(Clone, Copy, Debug)]
pub struct Figures {
    pub given: u64,
    pub waiting: usize,
    pub refused: u64,
    /// Of the last 1,000 turns that ended.
    pub median: Duration,
    pub longest: Duration,
}

/// The queue. Cheap to clone: every clone is the same one.
#[derive(Clone)]
pub struct Queue(Arc<Shared>);

struct Shared {
    out: usize,
    each: usize,
    state: Mutex<State>,
}

#[derive(Default)]
struct State {
    /// Turns given; a node's `last` is one of these.
    given: u64,
    /// Requests that came; each one's number is its ticket.
    came: u64,
    out: usize,
    refused: u64,
    /// By identity, none of them used twice.
    nodes: HashMap<u64, Node>,
    made: u64,
    /// How many each actor has waiting, wherever.
    waiting: HashMap<String, usize>,
    recent: VecDeque<Duration>,
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
enum Name {
    Tenant(String),
    Actor(String),
}

/// A tenant or an actor.
struct Node {
    parent: u64,
    name: Name,
    /// The turn it was last served at; 0 is never.
    last: u64,
    /// The ticket that ended its having nothing waiting.
    since: u64,
    /// Requests waiting in it and below.
    waiting: usize,
    /// Turns out in it and below. Counted for the root's children alone.
    out: usize,
    kids: HashMap<Name, u64>,
    /// The children one of which goes next, by when they were last served and when they came.
    ready: BTreeSet<(u64, u64, u64)>,
    /// An actor's requests.
    line: VecDeque<(u64, oneshot::Sender<Turn>)>,
}

impl Node {
    fn new(parent: u64, name: Name, last: u64) -> Node {
        Node { parent, name, last, since: 0, waiting: 0, out: 0, kids: HashMap::new(), ready: BTreeSet::new(), line: VecDeque::new() }
    }
}

/// The names of a path below the root.
fn below(path: &str) -> impl Iterator<Item = &str> {
    path.split('/').skip(1)
}

impl State {
    /// A node's child of this name, made when it is not there.
    fn child(&mut self, of: u64, name: Name, last: u64) -> u64 {
        if let Some(id) = self.nodes.get(&of).and_then(|n| n.kids.get(&name)) {
            return *id;
        }
        self.made += 1;
        let id = self.made;
        self.nodes.insert(id, Node::new(of, name.clone(), last));
        if let Some(parent) = self.nodes.get_mut(&of) {
            parent.kids.insert(name, id);
        }
        id
    }

    /// Changes a node, and with it its place among those of its parent that may go next. Gives
    /// its parent.
    fn change(&mut self, id: u64, each: usize, f: impl FnOnce(&mut Node)) -> Option<u64> {
        let n = self.nodes.get_mut(&id)?;
        let was = (n.last, n.since, id);
        f(n);
        let now = (n.waiting > 0 && n.out < each).then_some((n.last, n.since, id));
        let parent = n.parent;
        if let Some(p) = self.nodes.get_mut(&parent) {
            p.ready.remove(&was);
            p.ready.extend(now);
        }
        (parent != TOP).then_some(parent)
    }

    fn count(&mut self, actor: &str, change: impl FnOnce(usize) -> usize) {
        let n = change(self.waiting.get(actor).copied().unwrap_or(0));
        if n == 0 {
            self.waiting.remove(actor);
        } else {
            self.waiting.insert(actor.to_owned(), n);
        }
    }

    fn mean(&self) -> Duration {
        let ended = u32::try_from(self.recent.len()).unwrap_or(u32::MAX);
        self.recent.iter().sum::<Duration>().checked_div(ended).unwrap_or(FIRST)
    }

    /// Counts one refused for what its actor has already, and says when to come again: once that
    /// many of the recent turns would have passed.
    fn refuse(&mut self, waiting: usize) -> OverShare {
        self.refused += 1;
        let retry = self.mean().saturating_mul(u32::try_from(waiting).unwrap_or(u32::MAX));
        OverShare { waiting, retry_ms: u64::try_from(retry.as_millis()).unwrap_or(u64::MAX).max(1) }
    }

    /// Drops what has had nothing waiting for long, the lowest first. It visits every node.
    fn forget(&mut self) {
        let mut ids: Vec<u64> = self.nodes.keys().copied().filter(|id| *id != TOP).collect();
        while let Some(id) = ids.pop() {
            let Some(n) = self.nodes.get(&id) else { continue };
            if n.waiting > 0 || n.out > 0 || !n.kids.is_empty() || self.given - n.last < FORGET {
                continue;
            }
            let Some(n) = self.nodes.remove(&id) else { continue };
            if let Some(p) = self.nodes.get_mut(&n.parent) {
                p.kids.remove(&n.name);
            }
            // It may have been all that its parent was kept for.
            ids.extend((n.parent != TOP).then_some(n.parent));
        }
    }
}

impl Queue {
    /// `out`: how many turns may be out at once. `each`: how many of them one child of the root
    /// may have, with all that is below it. Both are one at least.
    pub fn new(out: usize, each: usize) -> Queue {
        let mut state = State::default();
        state.nodes.insert(TOP, Node::new(TOP, Name::Tenant("root".into()), 0));
        Queue(Arc::new(Shared { out: out.max(1), each: each.max(1), state: Mutex::new(state) }))
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        self.0.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Waits for a turn. Dropping the future leaves the queue, and passes the turn on when it had
    /// just come. `most`: how many of this actor's may wait, in every tenant together; one more is
    /// refused at once. None is no limit.
    pub async fn turn(&self, place: &Place, most: Option<usize>) -> Result<Turn, OverShare> {
        loop {
            let mut waiting = self.join(place, most)?;
            // The sender goes with the turn, or when this very request leaves: it is always `Ok`.
            if let Ok(turn) = (&mut waiting.turn).await {
                return Ok(turn);
            }
        }
    }

    fn join(&self, place: &Place, most: Option<usize>) -> Result<Waiting, OverShare> {
        // The one break of A7: everyone in one line, so first come, first served.
        #[cfg(feature = "break-fair")]
        let node_of = |s: &mut State| s.child(TOP, Name::Actor("everyone".into()), 0);
        #[cfg(not(feature = "break-fair"))]
        let node_of = |s: &mut State| {
            let mut at = TOP;
            for name in below(&place.path) {
                at = s.child(at, Name::Tenant(name.to_owned()), 0);
            }
            s.child(at, Name::Actor(place.actor.clone()), 0)
        };
        let (to, turn) = oneshot::channel();
        let mut s = self.lock();
        let has = s.waiting.get(&place.actor).copied().unwrap_or(0);
        if most.is_some_and(|most| has >= most) {
            return Err(s.refuse(has));
        }
        s.count(&place.actor, |n| n + 1);
        s.came += 1;
        let ticket = s.came;
        let node = node_of(&mut s);
        if let Some(n) = s.nodes.get_mut(&node) {
            n.line.push_back((ticket, to));
        }
        let mut at = Some(node);
        while let Some(id) = at {
            at = s.change(id, self.0.each, |n| {
                n.waiting += 1;
                if n.waiting == 1 {
                    n.since = ticket;
                }
            });
        }
        drop(s);
        let waiting = Waiting { queue: self.clone(), actor: place.actor.clone(), node, ticket, turn };
        self.give();
        Ok(waiting)
    }

    /// Gives every turn there is to give.
    fn give(&self) {
        // Sent with the lock let go: a turn whose caller has gone comes back, and its end locks.
        while let Some((to, turn)) = self.next() {
            drop(to.send(turn));
        }
    }

    /// The next turn and who it is for, when one is free and someone may have it.
    fn next(&self) -> Option<(oneshot::Sender<Turn>, Turn)> {
        let mut s = self.lock();
        if s.out >= self.0.out {
            return None;
        }
        let mut path = Vec::new();
        let mut at = TOP;
        while let Some((_, _, id)) = s.nodes.get(&at).and_then(|n| n.ready.first()).copied() {
            path.push(id);
            at = id;
        }
        let top = *path.first()?;
        let (_, to) = s.nodes.get_mut(&at)?.line.pop_front()?;
        s.given += 1;
        s.out += 1;
        let given = s.given;
        for id in path {
            s.change(id, self.0.each, |n| {
                n.waiting -= 1;
                n.last = given;
                n.out += usize::from(id == top);
            });
        }
        if given.is_multiple_of(SWEEP) {
            s.forget();
        }
        Some((to, Turn { queue: self.clone(), top, given, began: Instant::now() }))
    }

    /// `path` as far down as this queue remembers that a turn found it, and `own` at least, a
    /// tenant at or above it. A request to a tenant nobody has found waits in the nearest above.
    pub fn known<'p>(&self, own: &str, path: &'p str) -> &'p str {
        let s = self.lock();
        let (mut at, mut end) = (TOP, "root".len());
        for name in below(path) {
            let Some(id) = s.nodes.get(&at).and_then(|n| n.kids.get(&Name::Tenant(name.to_owned()))) else { break };
            at = *id;
            end += 1 + name.len();
        }
        path.get(..end.max(own.len())).unwrap_or(path)
    }

    /// Refuses a request before it waits, for what its actor has in hand already.
    pub fn refuse(&self, in_hand: usize) -> OverShare {
        self.lock().refuse(in_hand)
    }

    pub fn figures(&self) -> Figures {
        let s = self.lock();
        let mut ended: Vec<Duration> = s.recent.iter().copied().collect();
        ended.sort_unstable();
        Figures {
            given: s.given,
            waiting: s.waiting.values().sum(),
            refused: s.refused,
            median: ended.get(ended.len() / 2).copied().unwrap_or_default(),
            longest: ended.last().copied().unwrap_or_default(),
        }
    }
}

/// A request in the queue, until it has its turn or leaves.
struct Waiting {
    queue: Queue,
    actor: String,
    node: u64,
    ticket: u64,
    /// Dropped after `drop` has let go of the lock, with the turn when it had come.
    turn: oneshot::Receiver<Turn>,
}

impl Drop for Waiting {
    fn drop(&mut self) {
        let mut s = self.queue.lock();
        // Each request is counted once, here, whether its turn came or it leaves.
        s.count(&self.actor, |n| n.saturating_sub(1));
        let Some(n) = s.nodes.get_mut(&self.node) else { return };
        let Some(at) = n.line.iter().position(|(ticket, _)| *ticket == self.ticket) else { return };
        n.line.remove(at);
        let mut at = Some(self.node);
        while let Some(id) = at {
            at = s.change(id, self.queue.0.each, |n| n.waiting -= 1);
        }
    }
}

/// A turn, until it is dropped: the next is chosen then, on every way out.
pub struct Turn {
    queue: Queue,
    top: u64,
    given: u64,
    began: Instant,
}

impl Turn {
    /// Says that the turn found the tenants on this path: from now on a request to one of them
    /// waits in it.
    pub fn found(&self, path: &str) {
        let mut s = self.queue.lock();
        let mut at = TOP;
        for name in below(path) {
            at = s.child(at, Name::Tenant(name.to_owned()), self.given);
        }
    }
}

impl Drop for Turn {
    fn drop(&mut self) {
        let took = self.began.elapsed();
        let mut s = self.queue.lock();
        s.out -= 1;
        s.change(self.top, self.queue.0.each, |n| n.out -= 1);
        if s.recent.len() == RECENT {
            s.recent.pop_front();
        }
        s.recent.push_back(took);
        drop(s);
        self.queue.give();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashSet;
    use std::sync::atomic::{AtomicUsize, Ordering};

    fn at(path: &str, actor: &str) -> Place {
        Place { path: path.into(), actor: actor.into() }
    }

    /// The nodes a place goes through below the root, its actor last.
    fn names(p: &Place) -> Vec<String> {
        below(&p.path).map(str::to_owned).chain([format!("@{}", p.actor)]).collect()
    }

    fn random(seed: &mut u64) -> usize {
        *seed ^= *seed << 13;
        *seed ^= *seed >> 7;
        *seed ^= *seed << 17;
        (*seed >> 11) as usize
    }

    /// A request of the test's, with what the bound is worked out from.
    struct Asked {
        place: Place,
        waiting: Waiting,
        joined: u64,
        ahead: usize,
        /// At each level of its path, the siblings given a turn while it waits.
        siblings: Vec<HashSet<String>>,
    }

    /// 20,000 turns, three levels deep, one actor sending most of it, and one step in five a
    /// request that leaves, some with their turn in hand: no request waits longer than the bound,
    /// and a turn is out whenever anyone waits.
    #[test]
    fn fair_keeps_its_bound_and_loses_no_turn() {
        let queue = Queue::new(1, 1);
        let mut places = vec![at("root", "controller"), at("root", "enroll")];
        for t in ["root/a", "root/b", "root/c"] {
            places.extend([at(t, "x"), at(t, "y")]);
            places.extend(["d", "e", "f"].iter().flat_map(|c| [at(&format!("{t}/{c}"), "x"), at(&format!("{t}/{c}"), "z")]));
        }
        let (mut seed, mut asked, mut held, mut counted) = (0x9e37_79b9_7f4a_7c15u64, Vec::<Asked>::new(), None, 0);
        let (mut longest, mut left_with_a_turn) = (0, 0);
        while counted < 20_000 {
            match random(&mut seed) % 5 {
                0 | 1 if asked.len() < 80 => {
                    let n = random(&mut seed);
                    let place = if n % 10 < 7 { at("root/a/d", "x") } else { places[n / 10 % places.len()].clone() };
                    let ahead = asked.iter().filter(|a| a.place == place && a.waiting.turn.is_empty()).count();
                    let joined = queue.lock().given;
                    let waiting = queue.join(&place, None).expect("no limit was given");
                    asked.push(Asked { siblings: vec![HashSet::new(); names(&place).len()], place, waiting, joined, ahead });
                }
                2 if !asked.is_empty() => {
                    let gone = asked.swap_remove(random(&mut seed) % asked.len());
                    left_with_a_turn += usize::from(!gone.waiting.turn.is_empty());
                }
                // The turn ends, or the one that came is taken.
                _ if held.take().is_none() => {
                    if let Some(i) = asked.iter().position(|a| !a.waiting.turn.is_empty()) {
                        held = asked.swap_remove(i).waiting.turn.try_recv().ok();
                    }
                }
                _ => {}
            }
            let given = queue.lock().given;
            assert!(given - counted <= 1, "one turn at a time");
            let has = asked.iter().position(|a| !a.waiting.turn.is_empty());
            assert!(held.is_some() || has.is_some() || asked.is_empty(), "{} wait and no turn is out", asked.len());
            if given == counted {
                continue;
            }
            counted = given;
            let i = has.expect("a turn was given to someone");
            let to = names(&asked[i].place);
            for (_, other) in asked.iter_mut().enumerate().filter(|(j, _)| *j != i) {
                let own = names(&other.place);
                let same = own.iter().zip(&to).take_while(|(a, b)| a == b).count();
                if same < own.len() {
                    other.siblings[same].insert(to[same].clone());
                }
            }
            let (a, turns) = (&asked[i], given - asked[i].joined + 1);
            let bound = 1 + (a.ahead + 1) * a.siblings.iter().map(|s| 1 + s.len()).product::<usize>();
            assert!(turns as usize <= bound, "{:?} waited {turns} turns, over {bound}", a.place);
            longest = longest.max(turns);
        }
        assert!(left_with_a_turn > 100 && longest > 10, "{left_with_a_turn} left with a turn, the longest wait was {longest}");
    }

    /// Requests of many threads, some given up while they wait, some that panic in their turn:
    /// never more turns out than there are, and none lost.
    #[tokio::test(flavor = "multi_thread")]
    async fn fair_gives_every_turn_back() {
        for (out, each) in [(1, 1), (4, 2)] {
            let (queue, now) = (Queue::new(out, each), Arc::new(AtomicUsize::new(0)));
            let ask = |n: usize| {
                let (queue, now) = (queue.clone(), now.clone());
                async move {
                    let place = at(["root", "root/a", "root/b", "root/b/c"][n % 4], &format!("{}", n % 7));
                    for i in 0..300 {
                        let patience = Duration::from_micros(if i % 3 == 0 { (n * i) as u64 % 400 } else { 60_000_000 });
                        let Ok(turn) = tokio::time::timeout(patience, queue.turn(&place, None)).await else { continue };
                        let _turn = turn.expect("no limit was given");
                        assert!(now.fetch_add(1, Ordering::SeqCst) < out);
                        tokio::task::yield_now().await;
                        now.fetch_sub(1, Ordering::SeqCst);
                        assert!(i != 200, "a panic in a turn");
                    }
                }
            };
            for t in (0..48).map(|n| tokio::spawn(ask(n))).collect::<Vec<_>>() {
                assert!(t.await.expect_err("each ends in its panic").is_panic());
            }
            let s = queue.lock();
            assert!(s.out == 0 && s.waiting.is_empty() && s.nodes.values().all(|n| n.waiting == 0 && n.out == 0 && n.line.is_empty()));
        }
    }

    /// One child of the root has no more than its share of the turns that are out, and one actor
    /// no more than its share of the waiting, whose refusal counts its own alone.
    #[tokio::test]
    async fn fair_shares_what_is_out() {
        let queue = Queue::new(4, 2);
        let ask = |path, actor| queue.join(&at(path, actor), Some(3)).map(|mut w| (w.turn.try_recv().ok(), w));
        let mut a: Vec<_> = (0..5).map(|n| ask("root/a/b", if n < 3 { "x" } else { "y" }).expect("a place")).collect();
        assert_eq!(a.iter().filter(|(turn, _)| turn.is_some()).count(), 2);
        let b = ask("root/b", "z").expect("a place");
        assert!(b.0.is_some(), "the third is another's");
        drop(a.remove(0));
        assert!(a[2].1.turn.try_recv().is_ok(), "one that ends goes to the actor of that tenant that had none");
        let full: Vec<_> = (0..4).map(|_| ask("root/a", "w")).collect();
        assert!(full[..3].iter().all(Result::is_ok));
        assert_eq!(full[3].as_ref().err().map(|o| o.waiting), Some(3));
        assert_eq!(queue.figures().refused, 1);
    }

    /// A tenant no turn has found is no place to wait, and what has long had nothing waiting is
    /// forgotten.
    #[tokio::test]
    async fn fair_remembers_what_was_found_for_a_while() {
        let queue = Queue::new(1, 1);
        assert_eq!(queue.known("root/a", "root/a/b/c"), "root/a");
        queue.turn(&at("root/a", "x"), None).await.expect("a turn").found("root/a/b");
        assert_eq!(queue.known("root/a", "root/a/b/c"), "root/a/b");
        assert_eq!(queue.known("root", "root/b"), "root");
        for n in 0..FORGET + 2 * SWEEP {
            drop(queue.turn(&at("root/c", &n.to_string()), None).await);
        }
        assert_eq!(queue.known("root", "root/a/b/c"), "root");
        assert!(queue.lock().nodes.len() as u64 <= FORGET + SWEEP + 2);
    }
}
