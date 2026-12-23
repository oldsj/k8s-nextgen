//! A client's connection as the HTTP library sees it.
//!
//! On HTTP/1.1 it hands over one judged head at a time ([`head`]) and no byte past what that head
//! says is its own. In place of a head that is refused it hands over [`REFUSED`], a request that
//! no client can send, so that the answer goes out in its order and the connection then closes.
//!
//! It bounds the time of a head and of a write that does not move. How long a connection may be
//! quiet, and a body stand still, is for those who know whether a request is running.

use super::head::{self, After, End, MAX_HEAD, Refused};
use std::future::Future;
use std::io;
use std::pin::Pin;
use std::task::{Context, Poll, ready};
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};
use tokio::time::{Sleep, sleep};

/// From a head's first byte to its last.
pub const HEAD_WITHIN: Duration = Duration::from_secs(10);
/// The longest a client may take no byte of what is being sent to it.
pub const TAKES_WITHIN: Duration = Duration::from_secs(60);
/// After a refusal, how long and how much of what the client is still sending is thrown away.
/// Closed at once, the connection would be reset and the answer lost with it.
const LINGER: Duration = Duration::from_secs(1);
const LINGER_BYTES: usize = 1 << 20;

/// The target of the request that stands for a refused one. A client's own must begin with `/`.
pub const REFUSED: &str = "*";
/// The header of it that has the status.
pub const REFUSED_AS: &str = "refused-as";

enum Phase {
    /// The next bytes are a head's. Up to `seen` of them hold no end.
    Head { seen: usize },
    /// So many are a body's.
    Body(u64),
    /// Nothing more is judged: HTTP/2, a body in chunks, or an upgraded connection.
    All,
    /// A request was refused and nothing after it is read.
    Over,
}

type Clock = Option<Pin<Box<Sleep>>>;

/// Whether this much time has gone since the clock was first asked. It takes room only once asked.
fn rung(clock: &mut Clock, after: Duration, cx: &mut Context<'_>) -> bool {
    clock.get_or_insert_with(|| Box::pin(sleep(after))).as_mut().poll(cx).is_ready()
}

pub struct Door<IO> {
    io: IO,
    phase: Phase,
    /// What was read and not handed over: from `at` on. Empty between requests, so that a quiet
    /// connection takes no room here.
    held: Vec<u8>,
    at: usize,
    /// How many of those are judged and may go.
    go: usize,
    head: Clock,
    write: Clock,
    linger: Clock,
    shut: bool,
}

impl<IO> Door<IO> {
    /// `judged`: the client speaks HTTP/1.1.
    pub fn new(io: IO, judged: bool) -> Door<IO> {
        let phase = if judged { Phase::Head { seen: 0 } } else { Phase::All };
        Door { io, phase, held: Vec::new(), at: 0, go: 0, head: None, write: None, linger: None, shut: false }
    }

    fn refuse(&mut self, why: Refused) {
        let stands_for = format!("GET {REFUSED} HTTP/1.1\r\n{REFUSED_AS}: {}\r\nconnection: close\r\n\r\n", why as u16);
        (self.held, self.at, self.go) = (stands_for.into_bytes(), 0, 0);
        self.go = self.held.len();
        (self.phase, self.head) = (Phase::Over, None);
    }
}

impl<IO: AsyncRead + AsyncWrite + Unpin> AsyncRead for Door<IO> {
    fn poll_read(self: Pin<&mut Self>, cx: &mut Context<'_>, out: &mut ReadBuf<'_>) -> Poll<io::Result<()>> {
        let me = self.get_mut();
        loop {
            if me.go > 0 {
                let n = me.go.min(out.remaining());
                out.put_slice(&me.held[me.at..me.at + n]);
                (me.at, me.go) = (me.at + n, me.go - n);
                if me.at == me.held.len() {
                    (me.held, me.at) = (Vec::new(), 0);
                }
                return Poll::Ready(Ok(()));
            }
            let waiting = me.held.len() - me.at;
            match me.phase {
                Phase::Over => return Poll::Pending,
                Phase::Body(0) => me.phase = Phase::Head { seen: 0 },
                Phase::Body(left) if waiting > 0 => {
                    me.go = usize::try_from(left).unwrap_or(usize::MAX).min(waiting);
                    me.phase = Phase::Body(left - me.go as u64);
                }
                Phase::Body(left) => {
                    let most = usize::try_from(left).unwrap_or(usize::MAX).min(out.remaining());
                    let mut part = ReadBuf::new(out.initialize_unfilled_to(most));
                    ready!(Pin::new(&mut me.io).poll_read(cx, &mut part))?;
                    let n = part.filled().len();
                    out.advance(n);
                    me.phase = Phase::Body(left - n as u64);
                    return Poll::Ready(Ok(()));
                }
                Phase::All if waiting > 0 => me.go = waiting,
                Phase::All => return Pin::new(&mut me.io).poll_read(cx, out),
                Phase::Head { seen } => match head::end(&me.held[me.at..], seen) {
                    End::At(n) => match head::judge(&me.held[me.at..me.at + n]) {
                        Ok(after) => {
                            (me.go, me.head) = (n, None);
                            me.phase = match after {
                                After::Next => Phase::Head { seen: 0 },
                                After::Body(n) => Phase::Body(n),
                                After::All => Phase::All,
                            };
                        }
                        Err(why) => me.refuse(why),
                    },
                    End::Never => me.refuse(Refused::Form),
                    End::NotYet if waiting >= MAX_HEAD => me.refuse(Refused::Head),
                    End::NotYet => {
                        // Not one byte past the bound, so that a head of the bound's size passes
                        // and one longer does not, however the bytes arrive.
                        let mut room = [0; 4096];
                        let most = room.len().min(MAX_HEAD - waiting);
                        let mut part = ReadBuf::new(&mut room[..most]);
                        match Pin::new(&mut me.io).poll_read(cx, &mut part) {
                            Poll::Ready(Ok(())) if part.filled().is_empty() => {
                                return Poll::Ready(Ok(()));
                            }
                            Poll::Ready(Ok(())) => {
                                me.held.drain(..me.at);
                                me.at = 0;
                                me.held.extend_from_slice(part.filled());
                                me.phase = Phase::Head { seen: waiting };
                            }
                            Poll::Ready(Err(e)) => return Poll::Ready(Err(e)),
                            Poll::Pending if waiting == 0 => return Poll::Pending,
                            Poll::Pending if rung(&mut me.head, HEAD_WITHIN, cx) => me.refuse(Refused::Slow),
                            Poll::Pending => return Poll::Pending,
                        }
                    }
                },
            }
        }
    }
}

/// A write's answer, or an error once the client has taken nothing for too long.
fn moving<T>(done: Poll<io::Result<T>>, clock: &mut Clock, cx: &mut Context<'_>) -> Poll<io::Result<T>> {
    if done.is_ready() {
        *clock = None;
    } else if rung(clock, TAKES_WITHIN, cx) {
        return Poll::Ready(Err(io::ErrorKind::TimedOut.into()));
    }
    done
}

impl<IO: AsyncRead + AsyncWrite + Unpin> AsyncWrite for Door<IO> {
    fn poll_write(self: Pin<&mut Self>, cx: &mut Context<'_>, bytes: &[u8]) -> Poll<io::Result<usize>> {
        let me = self.get_mut();
        moving(Pin::new(&mut me.io).poll_write(cx, bytes), &mut me.write, cx)
    }

    fn poll_write_vectored(self: Pin<&mut Self>, cx: &mut Context<'_>, parts: &[io::IoSlice<'_>]) -> Poll<io::Result<usize>> {
        let me = self.get_mut();
        moving(Pin::new(&mut me.io).poll_write_vectored(cx, parts), &mut me.write, cx)
    }

    fn is_write_vectored(&self) -> bool {
        self.io.is_write_vectored()
    }

    fn poll_flush(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        let me = self.get_mut();
        moving(Pin::new(&mut me.io).poll_flush(cx), &mut me.write, cx)
    }

    fn poll_shutdown(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        let me = self.get_mut();
        if !me.shut {
            ready!(moving(Pin::new(&mut me.io).poll_shutdown(cx), &mut me.write, cx))?;
            me.shut = true;
        }
        if !matches!(me.phase, Phase::Over | Phase::Body(1..)) {
            return Poll::Ready(Ok(()));
        }
        let (mut room, mut left) = ([0; 4096], LINGER_BYTES);
        loop {
            let mut part = ReadBuf::new(&mut room);
            match Pin::new(&mut me.io).poll_read(cx, &mut part) {
                Poll::Ready(Ok(())) if !part.filled().is_empty() && left > 0 => left = left.saturating_sub(part.filled().len()),
                Poll::Ready(_) => return Poll::Ready(Ok(())),
                Poll::Pending if rung(&mut me.linger, LINGER, cx) => return Poll::Ready(Ok(())),
                Poll::Pending => return Poll::Pending,
            }
        }
    }
}
