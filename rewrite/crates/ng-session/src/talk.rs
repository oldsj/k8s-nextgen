//! An open session: the node's reports and ends in, its set and what is stored of its ends out.

use crate::set::Set;
use crate::{ANSWERS_WITHIN, EXPIRES, PING, Seat, Session, Wire, message, next, send};
use ng_crypto::sha256;
use ng_model::{Hash, Id, Index};
use ng_nodeproto::frame::{Decoder, MAX_FRAME};
use ng_nodeproto::v1::{Exchanged, Fault, Item, ItemId, Reason, Refusal, ToControl, ToNode, set_transcript};
use std::collections::BTreeMap;
use std::sync::{Arc, PoisonError};
use std::time::{Duration, Instant};
use tokio::io::AsyncWrite;
use tokio::task::JoinSet;
use tokio::time::MissedTickBehavior;

const OTHER: &str = "the same agent opened another";
const REMOVED: &str = "the node was removed";
/// What a node says of itself is written this often at most, after what its hello said.
const FACTS_EVERY: Duration = Duration::from_secs(60);

/// How many exchanges with an identity provider run for a node at once, and how long one may take.
const EXCHANGES: usize = 64;
const EXCHANGE_WITHIN: Duration = Duration::from_secs(30);
/// How many a node has made at first, and how many a second after that. Each is a request to the
/// provider under the cluster's own client, whatever the browser brought back.
const EXCHANGES_FIRST: f64 = 100.0;
const EXCHANGES_A_SECOND: f64 = 10.0;

/// The set the node was sent last.
struct Sent {
    /// The index it was read at.
    version: Index,
    hashes: BTreeMap<ItemId, Hash>,
    /// It is still the node's set at this index.
    checked: Index,
}

/// Takes one of the exchanges that a node has left, if it has one.
fn takes((left, at): &mut (f64, Instant), now: Instant) -> bool {
    *left = (*left + now.saturating_duration_since(*at).as_secs_f64() * EXCHANGES_A_SECOND).min(EXCHANGES_FIRST);
    *at = now;
    let some = *left >= 1.0;
    if some {
        *left -= 1.0;
    }
    some
}

/// Why a node may not have an exchange made for a gateway, if it may not: it serves another's, or has
/// too many at work.
fn refuses(sent: &BTreeMap<ItemId, Hash>, gateway: Id, running: usize) -> Option<Fault> {
    if !sent.contains_key(&ItemId::SignIn(gateway)) {
        return Some(Fault::internal("this node signs nobody in for that gateway"));
    }
    (running >= EXCHANGES).then(|| Fault::internal("too many sign-ins are under way here; try again in a moment"))
}

impl<S: Wire> Session<S> {
    /// Runs until the connection or the session is over.
    pub async fn run(mut self) {
        eprintln!("ngd: node {} has session {}", self.name, self.seat.number);
        let why = match self.talk().await {
            Ok(()) => "the node closed the connection".to_owned(),
            Err(why) => why,
        };
        eprintln!("ngd: session {} of node {} is over: {why}", self.seat.number, self.name);
    }

    fn just_heard(&self) {
        let Seat { sessions, node, number, .. } = &self.seat;
        if let Some(o) = sessions.open_ones().get_mut(node).filter(|o| o.session == *number) {
            o.heard = Instant::now();
        }
    }

    /// Counts an exchange that the node asks for. Some: it has asked for too many of late.
    fn too_often(&self) -> Option<Fault> {
        let (mut asks, now) = (self.seat.sessions.0.asks.lock().unwrap_or_else(PoisonError::into_inner), Instant::now());
        let left = asks.entry(self.seat.node).or_insert((EXCHANGES_FIRST, now));
        (!takes(left, now)).then(|| Fault::internal("too many sign-ins came here just now; try again in a moment"))
    }

    /// Tells a node that was removed so, which is the last it is sent.
    async fn removed(&mut self) -> Result<(), String> {
        send(&mut self.stream, &ToNode::Refused(Refusal::Removed)).await?;
        Err(REMOVED.to_owned())
    }

    async fn talk(&mut self) -> Result<(), String> {
        let control = self.seat.sessions.0.control.clone();
        let (node, number, over) = (self.seat.node, self.seat.number, self.over.clone());
        let (mut applied, mut stored) = (control.applied(), control.stored());
        let mut decoder = Decoder::new(MAX_FRAME);

        // Nothing is decided for the node, and nothing sent to it, before it says what it runs.
        let first = tokio::select! {
            first = next(&mut self.stream, &mut decoder) => first?,
            () = tokio::time::sleep(ANSWERS_WITHIN) => return Err("it did not report in time".to_owned()),
            () = over.notified() => return Err(OTHER.to_owned()),
        };
        let Some(first) = first else { return Ok(()) };
        let ToControl::Report(mut first) = message(&first)? else { return Err("its first message is no report".to_owned()) };
        if first.session != number {
            return Err("it reports for another session".to_owned());
        }
        // What the node had before is not known to be this store's: its first set is whole.
        let mut reported: Option<u64> = None;
        // What it last said of itself that is not in the store yet, and when it may be written.
        let (mut facts, mut may_write) = (first.facts.clone(), tokio::time::Instant::now() + FACTS_EVERY);
        // Whether a volume group has little free is judged by what the node itself said in this
        // session: the store has it up to a minute later.
        first.facts.get_or_insert_with(|| self.facts.clone());
        control.heard(node, first);
        self.just_heard();
        applied.borrow_and_update();
        let areas = Arc::clone(&self.seat.sessions.0.areas);
        let mut set = control.read(|look| Set::read(areas, look, node, control.wall())).await?;
        if set.gone {
            return self.removed().await;
        }
        control.left_out(node, number, set.left_out());
        let mut sent = send_set(&mut self.stream, None, &mut set).await?;

        let mut ping = tokio::time::interval_at(tokio::time::Instant::now() + PING, PING);
        ping.set_missed_tick_behavior(MissedTickBehavior::Delay);
        let mut pings = 0;
        let mut heard = tokio::time::Instant::now();
        // Beside the loop, since a provider may be slow. They end with the session.
        let mut exchanges = JoinSet::new();
        loop {
            tokio::select! {
                frame = next(&mut self.stream, &mut decoder) => {
                    let Some(frame) = frame? else { return Ok(()) };
                    heard = tokio::time::Instant::now();
                    self.just_heard();
                    match message(&frame)? {
                        ToControl::Report(r) if r.session != number => return Err("it reports for another session".to_owned()),
                        ToControl::Report(r) => {
                            reported = r.applied;
                            facts = r.facts.clone().or(facts);
                            control.heard(node, r);
                        }
                        ToControl::Ends(ends) => control.ended(node, ends.as_slice()),
                        ToControl::Pong(_) => {}
                        ToControl::Exchange(asked) => {
                            let ask = asked.ask;
                            let why = refuses(&sent.hashes, asked.gateway, exchanges.len()).or_else(|| self.too_often());
                            if let Some(why) = why {
                                send(&mut self.stream, &ToNode::Exchanged { ask, said: Exchanged::No(why) }).await?;
                                continue;
                            }
                            let exchange = (self.seat.sessions.0.exchange)(asked);
                            exchanges.spawn(async move {
                                let late = |_| Exchanged::No(Fault { reason: Reason::ProviderUnreachable, detail: None });
                                (ask, tokio::time::timeout(EXCHANGE_WITHIN, exchange).await.unwrap_or_else(late))
                            });
                        }
                    }
                }
                // One that came to a fault in its code is not answered, and the gateway waits no longer
                // than it would for any.
                Some(done) = exchanges.join_next() => {
                    if let Ok((ask, said)) = done {
                        send(&mut self.stream, &ToNode::Exchanged { ask, said }).await?;
                    }
                }
                Ok(()) = applied.changed() => {
                    applied.borrow_and_update();
                    let read_again = control.read(|look| set.follow(look, control.wall())).await?;
                    if set.gone {
                        return self.removed().await;
                    }
                    if read_again {
                        control.left_out(node, number, set.left_out());
                    }
                    if read_again && set.hashes() != sent.hashes {
                        sent = send_set(&mut self.stream, Some(&sent), &mut set).await?;
                    } else {
                        sent.checked = set.at;
                    }
                }
                Ok(()) = stored.changed() => {
                    let ids = control.take_stored(node, number);
                    if !ids.is_empty() {
                        send(&mut self.stream, &ToNode::EndsStored(ids)).await?;
                    }
                }
                () = tokio::time::sleep_until(may_write), if facts.is_some() => {
                    may_write = tokio::time::Instant::now() + FACTS_EVERY;
                    if let Some(now) = facts.take()
                        && let Err(e) = self.seat.sessions.changed(node, &now).await
                    {
                        eprintln!("ngd: node {}: its facts are written later: {e}", self.name);
                        facts = Some(now);
                    }
                }
                Some(ask) = self.asked.recv() => send(&mut self.stream, &ask).await?,
                _ = ping.tick() => {
                    pings += 1;
                    send(&mut self.stream, &ToNode::Ping(pings)).await?;
                }
                () = tokio::time::sleep_until(heard + EXPIRES) => return Err("the node has said nothing".to_owned()),
                () = over.notified() => return Err(OTHER.to_owned()),
            }
            if reported == Some(sent.version.0) {
                control.matches(node, number, sent.checked);
            }
        }
    }
}

/// Sends a set as the change from the last one, or whole.
async fn send_set<S: AsyncWrite + Unpin>(stream: &mut S, before: Option<&Sent>, set: &mut Set) -> Result<Sent, String> {
    let (version, hashes) = (set.at.0, set.hashes());
    send(stream, &ToNode::SetBegin { version, from: before.map(|b| b.version.0) }).await?;
    let old = before.map(|b| &b.hashes);
    for id in old.into_iter().flat_map(BTreeMap::keys).filter(|id| !hashes.contains_key(id)) {
        send(stream, &ToNode::Drop(*id)).await?;
    }
    let same = |i: &Item| old.is_some_and(|o| o.get(&i.id()) == hashes.get(&i.id()));
    for item in set.take_items() {
        if !same(&item) {
            send(stream, &ToNode::Put(item)).await?;
        }
    }
    let digest = Hash(sha256(&set_transcript(&hashes).map_err(|e| e.to_string())?));
    send(stream, &ToNode::SetEnd { version, digest }).await?;
    Ok(Sent { version: set.at, hashes, checked: set.at })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_node_has_exchanges_made_for_its_own_gateways_and_not_too_many() {
        let (mine, other) = (Id([1; 16]), Id([2; 16]));
        // It has the other's routes and no sign-in, as a node would that serves what is public.
        let sent = BTreeMap::from([(ItemId::SignIn(mine), Hash([0; 32])), (ItemId::Gateway(mine), Hash([0; 32])), (ItemId::Gateway(other), Hash([0; 32]))]);
        assert!(refuses(&sent, mine, EXCHANGES - 1).is_none());
        assert!(refuses(&sent, mine, EXCHANGES).is_some());
        assert!(refuses(&sent, other, 0).is_some());
        assert!(refuses(&BTreeMap::new(), mine, 0).is_some());
    }
}
