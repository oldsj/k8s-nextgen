//! An open session: the node's reports and ends in, its set and what is stored of its ends out.

use crate::set::{self, Set};
use crate::{ANSWERS_WITHIN, EXPIRES, PING, Seat, Session, Wire, message, next, send};
use ng_crypto::sha256;
use ng_model::{Hash, Index};
use ng_nodeproto::frame::{Decoder, MAX_FRAME};
use ng_nodeproto::v1::{Item, ItemId, ToControl, ToNode, set_transcript};
use std::collections::{BTreeMap, BTreeSet};
use std::time::Instant;
use tokio::io::AsyncWrite;
use tokio::time::MissedTickBehavior;

const OTHER: &str = "the same agent opened another";

/// The set the node was sent last.
struct Sent {
    /// The index it was read at.
    version: Index,
    hashes: BTreeMap<ItemId, Hash>,
    /// It is still the node's set at this index.
    checked: Index,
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
        let Seat { sessions, node, number } = &self.seat;
        if let Some(o) = sessions.open_ones().get_mut(node).filter(|o| o.session == *number) {
            o.heard = Instant::now();
        }
    }

    async fn talk(&mut self) -> Result<(), String> {
        let control = self.seat.sessions.0.control.clone();
        let (node, number, over) = (self.seat.node, self.seat.number, self.over.clone());
        let (mut applied, mut stored) = (control.applied(), control.stored());
        let mut decoder = Decoder::new(MAX_FRAME);
        let mut left_out = BTreeSet::new();

        // Nothing is decided for the node, and nothing sent to it, before it says what it runs.
        let first = tokio::select! {
            first = next(&mut self.stream, &mut decoder) => first?,
            () = tokio::time::sleep(ANSWERS_WITHIN) => return Err("it did not report in time".to_owned()),
            () = over.notified() => return Err(OTHER.to_owned()),
        };
        let Some(first) = first else { return Ok(()) };
        let ToControl::Report(first) = message(&first)? else { return Err("its first message is no report".to_owned()) };
        if first.session != number {
            return Err("it reports for another session".to_owned());
        }
        // What the node had before is not known to be this store's: its first set is whole.
        let mut reported: Option<u64> = None;
        control.heard(node, self.name.as_str(), first);
        self.just_heard();
        applied.borrow_and_update();
        let mut sent = {
            let set = control.read(|look| set::read(look, node)).await?;
            say_left_out(&mut left_out, &set);
            send_set(&mut self.stream, None, set).await?
        };

        let mut ping = tokio::time::interval_at(tokio::time::Instant::now() + PING, PING);
        ping.set_missed_tick_behavior(MissedTickBehavior::Delay);
        let mut pings = 0;
        let mut heard = tokio::time::Instant::now();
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
                            control.heard(node, self.name.as_str(), r);
                        }
                        ToControl::Ends(ends) => control.ended(node, ends.as_slice()),
                        ToControl::Pong(_) => {}
                    }
                }
                Ok(()) = applied.changed() => {
                    applied.borrow_and_update();
                    let read = control.read(|look| {
                        let set = if set::changed(look, sent.checked)? { Some(set::read(look, node)?) } else { None };
                        Ok((look.point, set))
                    });
                    let (at, set) = read.await?;
                    if let Some(set) = &set {
                        say_left_out(&mut left_out, set);
                    }
                    match set.filter(|s| s.hashes != sent.hashes) {
                        Some(set) => sent = send_set(&mut self.stream, Some(&sent), set).await?,
                        None => sent.checked = at,
                    }
                }
                Ok(()) = stored.changed() => {
                    let ids = control.take_stored(node);
                    if !ids.is_empty() {
                        send(&mut self.stream, &ToNode::EndsStored(ids)).await?;
                    }
                }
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

/// Says what a node is not sent, once.
fn say_left_out(said: &mut BTreeSet<String>, set: &Set) {
    for why in set.left_out.difference(said) {
        eprintln!("ngd: left out of a node's set: {why}");
    }
    said.clone_from(&set.left_out);
}

/// Sends a set as the change from the last one, or whole.
async fn send_set<S: AsyncWrite + Unpin>(stream: &mut S, before: Option<&Sent>, set: Set) -> Result<Sent, String> {
    let version = set.at.0;
    send(stream, &ToNode::SetBegin { version, from: before.map(|b| b.version.0) }).await?;
    let old = before.map(|b| &b.hashes);
    for id in old.into_iter().flat_map(BTreeMap::keys).filter(|id| !set.hashes.contains_key(id)) {
        send(stream, &ToNode::Drop(*id)).await?;
    }
    let same = |i: &Item| old.is_some_and(|o| o.get(&i.id()) == set.hashes.get(&i.id()));
    for item in set.items.into_values() {
        if !same(&item) {
            send(stream, &ToNode::Put(item)).await?;
        }
    }
    let digest = Hash(sha256(&set_transcript(&set.hashes).map_err(|e| e.to_string())?));
    send(stream, &ToNode::SetEnd { version, digest }).await?;
    Ok(Sent { version: set.at, hashes: set.hashes, checked: set.at })
}
