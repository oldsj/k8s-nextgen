//! An answer to a read, written out as it is read. What is held of one is a few rows of the store
//! and two pieces of its text, however long it is.
//!
//! An answer no longer than a piece goes out whole, with its length. A longer one goes out a piece
//! at a time, each made when the one before is taken, and its status has gone before its end is
//! known. So whatever stops it then ends the connection without the last chunk, and that is how a
//! reader tells an answer that was cut off from one that ended.
//!
//! The one who writes holds a turn and a connection of the store, so a client that reads slowly has
//! `TAKEN_WITHIN` in all to take what is offered.

use crate::reads::{Fail, fail_reply};
use crate::{Reply, refusal};
use serde::Serialize;
use serde_json::Value as Json;
use std::fmt;
use std::pin::Pin;
use std::task::{Context, Poll};
use std::time::{Duration, Instant};
use tokio::sync::mpsc;

/// A piece goes out once it is this long. It ends with a whole item, so it may be longer by one.
const PIECE: usize = 64 << 10;
/// How long one answer waits for its client, all its waits together. It is less than a read waits
/// for its turn, so the turns that slow clients hold come back in time for another's read.
const TAKEN_WITHIN: Duration = Duration::from_secs(2);

/// What goes from the one who writes to the connection.
enum Sent {
    Piece(Vec<u8>),
    Last(Vec<u8>),
    /// Only ever the first.
    Refused(Reply),
}

/// A read's answer, in JSON.
pub enum Answer {
    Whole(Vec<u8>),
    Long(Pieces),
}

/// An answer that is still being made.
pub struct Pieces {
    first: Option<Vec<u8>>,
    /// None once the last came.
    rest: Option<mpsc::Receiver<Sent>>,
}

/// An answer that ended before its end.
#[derive(Debug)]
pub struct Cut;

impl fmt::Display for Cut {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("the answer was cut off")
    }
}

impl std::error::Error for Cut {}

impl futures_core::Stream for Pieces {
    type Item = Result<Vec<u8>, Cut>;

    fn poll_next(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Option<Self::Item>> {
        if let Some(first) = self.first.take() {
            return Poll::Ready(Some(Ok(first)));
        }
        let Some(rest) = &mut self.rest else { return Poll::Ready(None) };
        let sent = std::task::ready!(rest.poll_recv(cx));
        Poll::Ready(Some(match sent {
            Some(Sent::Piece(piece)) => Ok(piece),
            Some(Sent::Last(piece)) => {
                self.rest = None;
                Ok(piece)
            }
            Some(Sent::Refused(_)) | None => {
                self.rest = None;
                Err(Cut)
            }
        }))
    }
}

/// Where a read writes its answer. Its calls block, so it is used where blocking is allowed.
pub(crate) struct Out {
    to: mpsc::Sender<Sent>,
    held: Vec<u8>,
    begun: bool,
    /// Whether the list that is open has an item.
    more: bool,
    patience: Duration,
    #[cfg(feature = "break-lists")]
    all: Vec<Json>,
}

/// A new answer: where it is written, and what comes of it.
pub(crate) fn begin() -> (Out, impl Future<Output = Result<Answer, Reply>>) {
    let (to, mut from) = mpsc::channel(1);
    let out = Out {
        to,
        held: Vec::new(),
        begun: false,
        more: false,
        patience: TAKEN_WITHIN,
        #[cfg(feature = "break-lists")]
        all: Vec::new(),
    };
    let answer = async move {
        match from.recv().await {
            Some(Sent::Piece(first)) => Ok(Answer::Long(Pieces { first: Some(first), rest: Some(from) })),
            Some(Sent::Last(whole)) => Ok(Answer::Whole(whole)),
            Some(Sent::Refused(reply)) => Err(reply),
            None => Err(refusal(500, "S0500", "the request ended with a fault")),
        }
    };
    (out, answer)
}

impl Out {
    fn send(&mut self, sent: Sent) -> Result<(), Fail> {
        let began = Instant::now();
        let sent = tokio::runtime::Handle::current().block_on(tokio::time::timeout(self.patience, self.to.send(sent)));
        self.patience = self.patience.saturating_sub(began.elapsed());
        self.begun = true;
        if matches!(sent, Ok(Ok(()))) { Ok(()) } else { Err(Fail::NotTaken) }
    }

    /// Text that is JSON where it stands.
    fn text(&mut self, text: &str) {
        self.held.extend_from_slice(text.as_bytes());
    }

    pub fn json(&mut self, json: &impl Serialize) -> Result<(), Fail> {
        serde_json::to_writer(&mut self.held, json).map_err(|e| Fail::Fault(e.to_string()))
    }

    /// Opens the answer's one list, after `before`. An object's members come in the order of their
    /// names, as in every answer.
    pub fn list(&mut self, before: &str) {
        self.text(before);
        self.text("[");
    }

    #[cfg(not(feature = "break-lists"))]
    pub fn item(&mut self, item: &Json) -> Result<(), Fail> {
        if self.more {
            self.text(",");
        }
        self.more = true;
        self.json(item)?;
        if self.held.len() < PIECE {
            return Ok(());
        }
        let piece = std::mem::take(&mut self.held);
        self.send(Sent::Piece(piece))
    }

    /// The one break of B7c: a list is collected whole before it is sent.
    #[cfg(feature = "break-lists")]
    pub fn item(&mut self, item: &Json) -> Result<(), Fail> {
        self.more = true;
        self.all.push(item.clone());
        Ok(())
    }

    /// Closes the list. `after` is the rest of the answer.
    pub fn close(&mut self, after: &str) -> Result<(), Fail> {
        #[cfg(feature = "break-lists")]
        if self.more {
            let all = serde_json::to_string(&self.all).map_err(|e| Fail::Fault(e.to_string()))?;
            self.text(&all[1..all.len() - 1]);
        }
        self.text("]");
        self.text(after);
        Ok(())
    }

    /// Ends the answer by what its read came to.
    pub fn end(mut self, read: Result<(), Fail>) {
        let last = match read {
            Ok(()) => Sent::Last(std::mem::take(&mut self.held)),
            Err(fail) if !self.begun => Sent::Refused(fail_reply(fail)),
            Err(fail) => {
                // The one who asked sees the cut alone, so a fault is told here.
                if let Fail::Fault(why) = fail {
                    eprintln!("ngd: an answer was cut off by a fault: {why}");
                }
                return;
            }
        };
        // Whoever does not take it is told by the cut.
        let _ = self.send(last);
    }

    pub fn refuse(self, reply: Reply) {
        // The first of its channel, so there is room for it unless nobody waits for it any more.
        let _ = self.to.try_send(Sent::Refused(reply));
    }
}

#[cfg(all(test, not(feature = "break-lists")))]
mod tests {
    use super::*;
    use futures_core::Stream;
    use serde_json::json;
    use std::future::poll_fn;
    use std::sync::Arc;
    use std::sync::atomic::{AtomicUsize, Ordering};

    async fn next(p: &mut Pieces) -> Option<Result<Vec<u8>, Cut>> {
        poll_fn(|cx| Pin::new(&mut *p).poll_next(cx)).await
    }

    /// An answer of `n` items of 1 KiB that ends as `end` says, and how many were made.
    fn made(n: usize, end: Result<(), Fail>) -> (impl Future<Output = Result<Answer, Reply>>, Arc<AtomicUsize>, tokio::task::JoinHandle<bool>) {
        let (mut out, answer) = begin();
        let count = Arc::new(AtomicUsize::new(0));
        let counted = count.clone();
        let task = tokio::task::spawn_blocking(move || {
            out.list("{\"items\":");
            for _ in 0..n {
                if out.item(&json!("x".repeat(1022))).is_err() {
                    out.end(Err(Fail::NotTaken));
                    return false;
                }
                counted.fetch_add(1, Ordering::SeqCst);
            }
            let done = out.close(",\"n\":1}").and(end);
            out.end(done);
            true
        });
        (answer, count, task)
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn an_answer_is_the_same_in_pieces() {
        for n in [0, 1, 2, 60, 64, 1000] {
            let mut got = Vec::new();
            match made(n, Ok(())).0.await.expect("an answer") {
                Answer::Whole(whole) => {
                    assert!(n < 64);
                    got = whole;
                }
                Answer::Long(mut pieces) => {
                    assert!(n >= 64);
                    while let Some(piece) = next(&mut pieces).await {
                        let piece = piece.expect("no cut");
                        assert!(piece.len() < PIECE + 2048);
                        got.extend(piece);
                    }
                }
            }
            let want = json!({"items": vec!["x".repeat(1022); n], "n": 1}).to_string();
            assert!(got == want.as_bytes(), "{n} items");
        }
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn a_failure_is_a_refusal_before_the_first_piece_and_a_cut_after_it() {
        assert_eq!(made(3, Err(Fail::Hidden)).0.await.err().map(|r| r.0), Some(404));
        let Ok(Answer::Long(mut pieces)) = made(100, Err(Fail::Ended)).0.await else { panic!("a long answer") };
        assert!(next(&mut pieces).await.is_some_and(|p| p.is_ok()));
        assert!(next(&mut pieces).await.is_some_and(|p| p.is_err()), "it ends as if it were whole");
        assert!(next(&mut pieces).await.is_none());
    }

    /// Nothing is made ahead of a client that does not read, and it is given up in time.
    #[tokio::test(flavor = "multi_thread")]
    async fn a_client_that_does_not_read_is_waited_for_in_time() {
        let began = Instant::now();
        let (answer, count, task) = made(100_000, Ok(()));
        let Ok(Answer::Long(mut pieces)) = answer.await else { panic!("a long answer") };
        assert!(!task.await.expect("it ends"), "it was made to its end");
        let took = began.elapsed();
        assert!(took >= TAKEN_WITHIN && took < TAKEN_WITHIN * 2, "{took:?}");
        assert!(count.load(Ordering::SeqCst) < 4 * 64, "{count:?} items were made");
        let mut last = None;
        while let Some(piece) = next(&mut pieces).await {
            last = Some(piece.is_ok());
        }
        assert_eq!(last, Some(false), "it ends as if it were whole");
        // One that has gone is not waited for.
        let (answer, _, task) = made(100_000, Ok(()));
        let began = Instant::now();
        drop(answer.await);
        assert!(!task.await.expect("it ends") && began.elapsed() < TAKEN_WITHIN);
    }
}
