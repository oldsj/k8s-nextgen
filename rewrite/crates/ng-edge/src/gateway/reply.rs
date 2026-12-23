//! What the gateway answers: its own few words, or an application's body as it arrives.

use super::Held;
use hyper::body::{Body, Bytes, Frame, SizeHint};
use hyper::header::{self, HeaderName, HeaderValue};
use hyper::{Response, StatusCode};
use std::fmt;
use std::pin::Pin;
use std::sync::Arc;
use std::task::{Context, Poll, ready};
use tokio::sync::{OwnedSemaphorePermit, mpsc};

pub type Reply = Response<Out>;

/// A reply's body, with the request's places. They are given back when the client has all of it
/// or is gone, and not before: a client that takes nothing still counts.
pub struct Out {
    what: What,
    held: Option<Arc<Held>>,
}

enum What {
    /// All of it. None once it is given.
    Words(Option<Bytes>),
    App(Down),
}

impl Out {
    pub fn nothing() -> Out {
        Out { what: What::Words(None), held: None }
    }

    pub fn app(down: Down) -> Out {
        Out { what: What::App(down), held: None }
    }

    pub fn hold(&mut self, held: Arc<Held>) {
        self.held = Some(held);
    }
}

/// A part of an application's body on its way to the client, or its end.
pub enum Part {
    Data(Bytes),
    End,
}

/// An application's body. One whose sender is gone before the end was cut short, and the client
/// is told so: its connection or its stream breaks off.
pub struct Down {
    from: mpsc::Receiver<Part>,
    /// Its place at its route.
    _room: Arc<OwnedSemaphorePermit>,
    /// The bytes still to come, if the application said how many.
    left: Option<u64>,
    over: bool,
}

impl Down {
    /// One part waits here at most: an application is read as fast as its client takes.
    pub fn new(bytes: Option<u64>, room: Arc<OwnedSemaphorePermit>) -> (mpsc::Sender<Part>, Down) {
        let (to, from) = mpsc::channel(1);
        (to, Down { from, _room: room, left: bytes, over: false })
    }
}

#[derive(Debug)]
pub struct CutShort;

impl fmt::Display for CutShort {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("the answer was cut short")
    }
}

impl std::error::Error for CutShort {}

impl Body for Out {
    type Data = Bytes;
    type Error = CutShort;

    fn poll_frame(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Option<Result<Frame<Bytes>, CutShort>>> {
        match &mut self.get_mut().what {
            What::Words(all) => Poll::Ready(all.take().map(|b| Ok(Frame::data(b)))),
            What::App(d) if d.over => Poll::Ready(None),
            What::App(d) => match ready!(d.from.poll_recv(cx)) {
                Some(Part::Data(b)) => {
                    d.left = d.left.map(|left| left.saturating_sub(b.len() as u64));
                    Poll::Ready(Some(Ok(Frame::data(b))))
                }
                Some(Part::End) => {
                    d.over = true;
                    Poll::Ready(None)
                }
                None => Poll::Ready(Some(Err(CutShort))),
            },
        }
    }

    fn is_end_stream(&self) -> bool {
        match &self.what {
            What::Words(all) => all.is_none(),
            What::App(d) => d.over,
        }
    }

    fn size_hint(&self) -> SizeHint {
        match &self.what {
            What::Words(all) => SizeHint::with_exact(all.as_ref().map_or(0, |b| b.len() as u64)),
            What::App(d) => d.left.map_or_else(SizeHint::default, SizeHint::with_exact),
        }
    }
}

/// An answer of the gateway's own. It is about this moment and this browser, so nothing keeps it.
pub fn say(status: StatusCode, words: &str) -> Reply {
    let mut all = words.to_owned();
    all.push('\n');
    let mut r = Response::new(Out { what: What::Words(Some(all.into())), held: None });
    *r.status_mut() = status;
    for (name, value) in [
        (header::CONTENT_TYPE, "text/plain; charset=utf-8"),
        (header::CACHE_CONTROL, "no-store"),
        (header::REFERRER_POLICY, "no-referrer"),
        (header::X_CONTENT_TYPE_OPTIONS, "nosniff"),
    ] {
        r.headers_mut().insert(name, HeaderValue::from_static(value));
    }
    r
}

/// One that asks the client to come again in so many seconds.
pub fn say_later(status: StatusCode, seconds: u32, words: &str) -> Reply {
    with(say(status, words), header::RETRY_AFTER, &seconds.to_string())
}

/// Adds a header. A value no header can hold is one of ours made wrong, and the answer with it.
pub fn with(mut r: Reply, name: HeaderName, value: &str) -> Reply {
    match HeaderValue::from_str(value) {
        Ok(v) => {
            r.headers_mut().append(name, v);
            r
        }
        Err(_) => say(StatusCode::INTERNAL_SERVER_ERROR, "the gateway could not write its answer"),
    }
}
