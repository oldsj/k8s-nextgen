//! The gateway: TLS by name, routes, and sign-in in front of them.
//!
//! - [`feed`] takes from the agent what to serve and the sockets to serve it on; [`state`] holds
//!   it as one table that is replaced whole.
//! - [`door`] and [`head`] let in only requests with one reading; [`limits`] bounds how many.
//! - Here a request finds its route, and whether its sender may enter: `Who::lets_in` says.
//!   [`signin`] says who the sender is, by a code or by an identity [`provider`]. [`names`] takes out
//!   what the sender must not say.
//! - [`onward`] asks an instance; the answer comes back through [`reply`], a part at a time, as
//!   fast as the client takes it, and ends when what let the request in no longer does.
//!
//! HTTP/2 is for clients alone, and carries no WebSocket. Instances are asked over HTTP/1.1.
//!
//! Known limits:
//!
//! - That a code was taken is kept in memory. Within the code's five minutes, a gateway that
//!   started again, or the same gateway on another node, gives the sign-in once more, to the same
//!   browser only: one that holds the cookie the code was made from.
//! - That a browser came back from the provider is kept in memory too. A gateway that started again
//!   takes the same address once more from the same browser, and the provider then refuses its code,
//!   which is good once.
//! - Four addresses can fill a public route: each may have 250 of its 1,000 requests at once.
//! - Handshakes a second are not bounded, only how many connections there are and how long each
//!   may take to shake hands.

mod door;
mod feed;
mod head;
mod limits;
mod names;
mod onward;
mod provider;
mod reply;
mod signin;
mod state;

use door::{Door, REFUSED, REFUSED_AS, TAKES_WITHIN};
use http_body_util::BodyExt;
use hyper::body::{Body, Incoming};
use hyper::header::{self, HeaderMap, HeaderValue};
use hyper::http::request::Parts;
use hyper::service::service_fn;
use hyper::upgrade::OnUpgrade;
use hyper::{Method, Request, Response, StatusCode, Uri, Version};
use hyper_util::rt::{TokioExecutor, TokioIo, TokioTimer};
use limits::{Place, Places, Rates, Running};
use ng_crypto::{PublicTls, RouteCertificate, websocket_accept};
use ng_model::{CALLBACK, Id};
use ng_nodeproto::v1::{Exchange, Exchanged};
use onward::{Answered, Kept};
use reply::{Down, Out, Part, Reply, say, say_later};
use state::{Live, Now, Page, Served, SignInHost, Site, Table};
use std::convert::Infallible;
use std::future::{Future, pending};
use std::net::IpAddr;
use std::path::Path;
use std::pin::pin;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncWrite, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::signal::unix::{SignalKind, signal};
use tokio::sync::{Notify, OwnedSemaphorePermit, mpsc, oneshot, watch};
use tokio::time::{MissedTickBehavior, interval, sleep, timeout};

/// The most a client may take to shake hands.
const HANDSHAKE_WITHIN: Duration = Duration::from_secs(10);
/// A connection with no request on it is closed after this long.
const QUIET: Duration = Duration::from_secs(75);
/// What runs when the gateway stops, or when its route goes, may go on for this long.
const DRAIN: Duration = Duration::from_secs(5);
/// Streams a client may have open on one HTTP/2 connection.
const STREAMS: u32 = 100;
/// Header lines of an HTTP/2 request are bounded as those of HTTP/1.1 are.
const HEAD: u32 = head::MAX_HEAD as u32;
/// Where port 80 gives the root of the cluster's own authority, which vouches for the cluster's domain
/// and nothing else. A device asks for it by the gateway's address, before it trusts any name here.
const ROOT: &str = "/.nextgen/root.pem";
/// How long the control plane has to exchange what a browser brought back from the identity provider,
/// and how long the sign-in may take to come once it is made.
const EXCHANGE_WITHIN: Duration = Duration::from_secs(30);
const COMES_WITHIN: Duration = Duration::from_secs(10);
/// How many exchanges wait to be asked for.
const EXCHANGES: usize = 64;

/// An exchange to ask for, and who waits for the answer.
type Asking = (Exchange, oneshot::Sender<Exchanged>);

/// What the HTTP library may hold of one connection beyond the head that must fit there.
const BUFFER: usize = head::MAX_HEAD + (16 << 10);

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

/// What every connection shares.
pub struct Shared {
    now: Now,
    places: Arc<Places>,
    rates: Rates,
    kept: Kept,
    /// There is something new to say to the agent.
    news: Notify,
    /// Exchanges at the identity provider, for the feed to ask for.
    asks: mpsc::Sender<Asking>,
    used: provider::Used,
    stop: watch::Sender<bool>,
}

/// One client's connection.
struct Client {
    gateway: Id,
    /// The name its TLS asked for. None: it came without TLS.
    name: String,
    peer: IpAddr,
    place: Place,
    asked: AtomicU64,
    /// It has taken nothing of an answer for too long.
    stuck: Notify,
}

/// What a request holds until its client has the answer, or is gone.
pub struct Held {
    client: Arc<Client>,
    _running: Running,
}

/// Serves until SIGTERM.
pub fn run(socket: &Path) -> Result<(), String> {
    crate::confine::confine(limits::FILES, crate::confine::Asks::Instances)?;
    eprintln!("ng-edge: gateway, confined");
    let runtime = tokio::runtime::Builder::new_multi_thread().enable_all().build().map_err(|e| format!("its threads: {e}"))?;
    runtime.block_on(async {
        let mut term = signal(SignalKind::terminate()).map_err(|e| format!("its signals: {e}"))?;
        let (asks, asked) = mpsc::channel(EXCHANGES);
        let shared = Arc::new(Shared {
            now: Now::default(),
            places: Places::new(),
            rates: Rates::new(),
            kept: Kept::default(),
            news: Notify::new(),
            asks,
            used: provider::Used::default(),
            stop: watch::Sender::new(false),
        });
        let sweep = async {
            loop {
                sleep(Duration::from_secs(10)).await;
                shared.kept.sweep();
            }
        };
        tokio::select! {
            () = feed::feed(shared.clone(), asked, socket) => {}
            () = sweep => {}
            _ = term.recv() => {}
        }
        // The feed is gone, and its sockets with it: a new connection waits in the agent's copy
        // for the next gateway.
        shared.stop.send_replace(true);
        let left = shared.places.all_left();
        eprintln!(
            "ng-edge: stopping: {}",
            if timeout(DRAIN, left).await.is_ok() { "all requests were answered" } else { "5 s are over" }
        );
        Ok(())
    })
}

/// Ends when the gateway stops.
async fn stopped(shared: &Shared) {
    // The sender lives in `shared`, so there is no other end.
    let _ = shared.stop.subscribe().wait_for(|s| *s).await;
}

impl Shared {
    fn tls(self: &Arc<Shared>, gateway: Id) -> Result<PublicTls, String> {
        let shared = self.clone();
        let certificate =
            move |name: &str| -> Option<RouteCertificate> { shared.now.table().gateways.get(&gateway)?.certificate(name) };
        PublicTls::new(certificate, &[b"h2", b"http/1.1"]).map_err(|e| e.to_string())
    }

    async fn serve_https(self: Arc<Shared>, listener: TcpListener, gateway: Id, tls: PublicTls) {
        accept(&self.places, &listener, |socket, peer, place| {
            tokio::spawn(self.clone().https(socket, peer, place, gateway, tls.clone()));
        })
        .await;
    }

    async fn serve_http(self: Arc<Shared>, listener: TcpListener, gateway: Id) {
        accept(&self.places, &listener, |socket, peer, place| {
            tokio::spawn(self.clone().http(socket, peer, place, gateway));
        })
        .await;
    }

    async fn https(self: Arc<Shared>, socket: TcpStream, peer: IpAddr, place: Place, gateway: Id, tls: PublicTls) {
        let Ok(Ok(stream)) = timeout(HANDSHAKE_WITHIN, tls.accept(socket)).await else {
            return;
        };
        let (name, h2) = {
            let tls = &stream.get_ref().1;
            (tls.server_name().unwrap_or_default().to_owned(), tls.alpn_protocol() == Some(b"h2"))
        };
        let client = Arc::new(Client { gateway, name, peer, place, asked: AtomicU64::new(0), stuck: Notify::new() });
        let io = TokioIo::new(Door::new(stream, !h2));
        if h2 { self.http2(io, client).await } else { self.http1(io, client).await }
    }

    async fn http1<IO: AsyncRead + AsyncWrite + Unpin + Send + 'static>(
        self: Arc<Shared>,
        io: TokioIo<Door<IO>>,
        client: Arc<Client>,
    ) {
        let service = service_fn(|req| {
            let (shared, client) = (self.clone(), client.clone());
            async move { Ok::<Reply, Infallible>(shared.answer(client, req).await) }
        });
        let mut http = hyper::server::conn::http1::Builder::new();
        // One line is the gateway's own, in a request that stands for a refused one.
        http.timer(TokioTimer::new()).header_read_timeout(QUIET).max_headers(head::MAX_LINES + 2).max_buf_size(BUFFER);
        let mut connection = pin!(http.serve_connection(io, service).with_upgrades());
        tokio::select! {
            _ = connection.as_mut() => return,
            () = stopped(&self) => connection.as_mut().graceful_shutdown(),
        }
        let _ = connection.await;
    }

    async fn http2<IO: AsyncRead + AsyncWrite + Unpin + Send + 'static>(
        self: Arc<Shared>,
        io: TokioIo<Door<IO>>,
        client: Arc<Client>,
    ) {
        let service = service_fn(|req| {
            let (shared, client) = (self.clone(), client.clone());
            async move { Ok::<Reply, Infallible>(shared.answer(client, req).await) }
        });
        let mut http = hyper::server::conn::http2::Builder::new(TokioExecutor::new());
        http.timer(TokioTimer::new())
            .max_concurrent_streams(STREAMS)
            .max_header_list_size(HEAD)
            .initial_stream_window_size(128 << 10)
            .initial_connection_window_size(512 << 10)
            .max_send_buf_size(64 << 10)
            .keep_alive_interval(Duration::from_secs(30))
            .keep_alive_timeout(Duration::from_secs(20));
        let mut connection = pin!(http.serve_connection(io, service));
        let mut look = interval(QUIET / 3);
        look.set_missed_tick_behavior(MissedTickBehavior::Delay);
        let (mut asked, mut quiet) = (0, 0);
        loop {
            tokio::select! {
                _ = connection.as_mut() => return,
                () = stopped(&self) => break,
                () = client.stuck.notified() => {
                    // The library does not end one stream that waits for its client. New requests
                    // go to a new connection, and those that run here have time to finish.
                    connection.as_mut().graceful_shutdown();
                    let _ = timeout(TAKES_WITHIN, connection).await;
                    return;
                }
                _ = look.tick() => {
                    // A request holds its client while it runs.
                    let now = client.asked.load(Ordering::Relaxed);
                    let still = now == asked && Arc::strong_count(&client) <= 1;
                    (asked, quiet) = (now, if still { quiet + 1 } else { 0 });
                    if quiet == 3 {
                        break;
                    }
                }
            }
        }
        connection.as_mut().graceful_shutdown();
        let _ = connection.await;
    }

    /// Port 80: sends whoever asks for a name that is served to 443, gives the root, and answers nothing
    /// else.
    async fn http(self: Arc<Shared>, socket: TcpStream, peer: IpAddr, place: Place, gateway: Id) {
        let (asked, stuck) = (AtomicU64::new(0), Notify::new());
        let client = Arc::new(Client { gateway, name: String::new(), peer, place, asked, stuck });
        self.http1(TokioIo::new(Door::new(socket, true)), client).await;
    }

    async fn answer(self: Arc<Shared>, client: Arc<Client>, req: Request<Incoming>) -> Reply {
        client.asked.fetch_add(1, Ordering::Relaxed);
        // After either of these the bytes of a connection were not judged, so it ends.
        let last = req.version() == Version::HTTP_11
            && (req.headers().contains_key(header::TRANSFER_ENCODING) || req.headers().contains_key(header::UPGRADE));
        let mut reply = match client.place.run() {
            None => say_later(StatusCode::TOO_MANY_REQUESTS, 1, "too many requests at once"),
            Some(running) => {
                let held = Arc::new(Held { client, _running: running });
                let mut reply = self.reply(&held, req).await;
                reply.body_mut().hold(held);
                reply
            }
        };
        if last && reply.status() != StatusCode::SWITCHING_PROTOCOLS {
            reply.headers_mut().insert(header::CONNECTION, HeaderValue::from_static("close"));
        }
        reply
    }

    async fn reply(self: Arc<Shared>, held: &Arc<Held>, req: Request<Incoming>) -> Reply {
        let client = &held.client;
        if let Err(refused) = plain(&req) {
            return refused;
        }
        let table = self.now.table();
        if client.name.is_empty() && req.uri().path() == ROOT {
            return match table.gateways.get(&client.gateway).and_then(|site| site.root.as_deref()) {
                Some(_) if !matches!(*req.method(), Method::GET | Method::HEAD) => say(StatusCode::METHOD_NOT_ALLOWED, "method not allowed"),
                // The type by which a phone or a browser offers to install it.
                Some(root) => {
                    let mut reply = say(StatusCode::OK, root.trim_end());
                    reply.headers_mut().insert(header::CONTENT_TYPE, HeaderValue::from_static("application/x-x509-ca-cert"));
                    reply
                }
                None => not_found(),
            };
        }
        let Some((host, asked_for)) = host(&req) else {
            return say(StatusCode::BAD_REQUEST, "a request names one host");
        };
        let served = table.gateways.get(&client.gateway).and_then(|site| Some((site, site.at(&host)?)));
        if client.name.is_empty() {
            let path = req.uri().path_and_query().map_or("/", |p| p.as_str());
            return match served {
                Some(_) => reply::with(
                    say(StatusCode::PERMANENT_REDIRECT, "use https"),
                    header::LOCATION,
                    &format!("https://{host}{path}"),
                ),
                None => not_found(),
            };
        }
        // A connection is for the name its certificate was chosen by. A browser that uses one for
        // two names asks again on a new one.
        if host != client.name {
            return say(StatusCode::MISDIRECTED_REQUEST, "this connection is for another host");
        }
        match served {
            None => not_found(),
            Some((_, Served::SignIn(by))) if req.uri().path() == CALLBACK => {
                let by = by.clone();
                drop(table);
                self.came_back(client.peer, &by, (req.method(), req.uri(), req.headers())).await
            }
            Some((site, Served::SignIn(by))) => {
                signin::at_sign_in_host((&table, site, by), &self.rates, client.peer, (req.method(), req.uri(), req.headers()))
            }
            Some((site, Served::Route(page))) => {
                let page = page.clone();
                let person = match self.enter(&table, site, &page, &asked_for, &req) {
                    Ok(person) => person,
                    Err(reply) => return reply,
                };
                drop(table);
                self.carry(held, page, person, asked_for, req).await
            }
        }
    }

    /// Answers a browser that comes back from the identity provider.
    async fn came_back(&self, peer: IpAddr, by: &SignInHost, req: (&Method, &Uri, &HeaderMap)) -> Reply {
        if !self.rates.page(peer) {
            return signin::too_many();
        }
        let back = match provider::back(by, &self.used, req) {
            Ok(back) => back,
            Err(refused) => return refused,
        };
        let (to, said) = oneshot::channel();
        // From before it is asked for, so that no table is missed.
        let mut acted = self.now.acted();
        let said = match self.asks.try_send((back.ask.clone(), to)) {
            Ok(()) => timeout(EXCHANGE_WITHIN, said).await.ok().and_then(Result::ok),
            Err(_) => None,
        };
        let id = match &said {
            Some(Exchanged::In(id)) => *id,
            Some(Exchanged::No(fault)) => return provider::refused(Some(fault)),
            None => return provider::refused(None),
        };
        let comes = async {
            loop {
                if let Some(reply) = provider::on(&self.now.table(), by.gateway, &back, id) {
                    return reply;
                }
                // The sender lives as long as `self`.
                let _ = acted.changed().await;
            }
        };
        timeout(COMES_WITHIN, comes).await.unwrap_or_else(|_| provider::refused(None))
    }

    /// Whether a request may go on to its route, and as whom.
    fn enter(
        &self,
        table: &Table,
        site: &Site,
        page: &Page,
        asked_for: &HeaderValue,
        req: &Request<Incoming>,
    ) -> Result<Option<(Arc<Live>, String)>, Reply> {
        let Some(who) = page.life.who.borrow().clone() else {
            return Err(not_found());
        };
        if who.lets_in(None) {
            return Ok(None);
        }
        let Some(by) = &site.sign_in else {
            return Err(say_later(StatusCode::SERVICE_UNAVAILABLE, 5, "sign-in is not ready"));
        };
        let elsewhere = signin::from_elsewhere(asked_for, req.headers());
        if req.uri().path().starts_with(signin::OWN) {
            return Err(signin::at_route((table, by, page), (req.method(), req.uri(), req.headers()), elsewhere, |live| {
                eprintln!("ng-edge: sign-in {} signed out at {}", hex(&live.item.id.0), page.host);
                live.fate.over.send_replace(true);
                self.news.notify_one();
            }));
        }
        let Some(live) = signin::signed_in(table, by, page, req.headers()) else {
            return Err(signin::begin(by, page, req.method(), req.uri(), req.headers()));
        };
        // The browser puts the cookie on it whoever's page asked. A page of another host may link
        // here, and may not act here in the person's name.
        let reads = matches!(*req.method(), Method::GET | Method::HEAD | Method::OPTIONS);
        if elsewhere && (!reads || req.headers().contains_key(header::UPGRADE)) {
            let words =
                format!("a page of another origin sent this request, and {} takes such a one only from its own pages", page.host);
            return Err(say(StatusCode::FORBIDDEN, &words));
        }
        if !who.lets_in(Some(&live.item)) {
            return Err(signin::not_let_in(&who, page));
        }
        Ok(Some((live, format!("https://{}", by.host))))
    }

    /// Takes a request to one of its route's instances, and the answer back.
    async fn carry(
        self: Arc<Shared>,
        held: &Arc<Held>,
        page: Arc<Page>,
        person: Option<(Arc<Live>, String)>,
        asked_for: HeaderValue,
        mut req: Request<Incoming>,
    ) -> Reply {
        let Ok(room) = page.life.room.clone().try_acquire_owned() else {
            return say_later(StatusCode::SERVICE_UNAVAILABLE, 1, "this page has too many requests at once");
        };
        let room = Arc::new(room);
        let socket = if req.headers().contains_key(header::UPGRADE) {
            match websocket(&req) {
                Some(accept) => Some((accept, hyper::upgrade::on(&mut req))),
                None => {
                    return say(StatusCode::BAD_REQUEST, "the one upgrade carried is a WebSocket over HTTP/1.1");
                }
            }
        } else {
            None
        };
        let (mut head, body) = req.into_parts();
        for_instance(&mut head, &asked_for, held.client.peer, person.as_ref(), socket.is_some());

        let grace = if socket.is_some() { Duration::ZERO } else { DRAIN };
        let mut cut = Box::pin(cut(page.clone(), person.map(|p| p.0), grace));
        let answering = self.now.ready();
        let answered = tokio::select! {
            biased;
            () = &mut cut => return not_found(),
            a = self.kept.ask(&page, &answering, head, body) => a,
        };
        let Answered { answer, to, sender } = match answered {
            Ok(a) => a,
            Err(StatusCode::SERVICE_UNAVAILABLE) => {
                return say_later(StatusCode::SERVICE_UNAVAILABLE, 5, "nothing answers for this page now");
            }
            Err(StatusCode::BAD_GATEWAY) => {
                return say(StatusCode::BAD_GATEWAY, "what serves this page broke off its answer");
            }
            Err(StatusCode::GATEWAY_TIMEOUT) => {
                return say(StatusCode::GATEWAY_TIMEOUT, "what serves this page did not answer in time");
            }
            Err(status) => return say(status, "the request's body was not taken"),
        };
        if answer.status() == StatusCode::SWITCHING_PROTOCOLS {
            return match socket {
                Some((accept, client)) => self.switch(accept, client, answer, cut, (held.clone(), room)),
                None => say(StatusCode::BAD_GATEWAY, "what serves this page left HTTP unasked"),
            };
        }
        let (mut head, body) = answer.into_parts();
        names::take_out_one_hop(&mut head.headers);
        names::take_out_set_cookies(&mut head.headers);
        head.version = Version::HTTP_11;
        head.extensions.clear();
        if body.is_end_stream() {
            tokio::spawn(async move { self.kept.keep(to, sender).await });
            return Response::from_parts(head, Out::nothing());
        }
        let (parts, down) = Down::new(body.size_hint().exact(), room);
        let client = held.client.clone();
        tokio::spawn(async move {
            match pass(body, &parts, cut).await {
                Passed::Whole => {
                    self.kept.keep(to, sender).await;
                    // A client that was told the length needs no end.
                    if timeout(TAKES_WITHIN, parts.send(Part::End)).await.is_err() {
                        client.stuck.notify_one();
                    }
                }
                Passed::CutShort => {}
                Passed::NotTaken => client.stuck.notify_one(),
            }
        });
        Response::from_parts(head, Out::app(down))
    }

    /// Answers a WebSocket's handshake with the instance's own answer, if it is one.
    fn switch(
        self: Arc<Shared>,
        accept: String,
        client: OnUpgrade,
        mut answer: Response<Incoming>,
        cut: impl Future<Output = ()> + Send + 'static,
        held: (Arc<Held>, Arc<OwnedSemaphorePermit>),
    ) -> Reply {
        let same = |name, value: &str| answer.headers().get_all(name).iter().map(HeaderValue::as_bytes).eq([value.as_bytes()]);
        let named = answer.headers().get(header::UPGRADE).is_some_and(|u| u.as_bytes().eq_ignore_ascii_case(b"websocket"));
        if !named || !same(header::SEC_WEBSOCKET_ACCEPT, &accept) {
            return say(StatusCode::BAD_GATEWAY, "what serves this page did not answer as a WebSocket does");
        }
        let app = hyper::upgrade::on(&mut answer);
        tokio::spawn(async move {
            let _held = held;
            let both = async {
                if let (Ok(client), Ok(app)) = tokio::join!(client, app) {
                    join(TokioIo::new(client), TokioIo::new(app)).await;
                }
            };
            tokio::select! {
                () = both => {}
                () = cut => {}
                () = stopped(&self) => {}
            }
        });
        let (mut head, _) = answer.into_parts();
        names::take_out_one_hop(&mut head.headers);
        names::take_out_set_cookies(&mut head.headers);
        head.headers.insert(header::CONNECTION, HeaderValue::from_static("upgrade"));
        head.headers.insert(header::UPGRADE, HeaderValue::from_static("websocket"));
        head.extensions.clear();
        Response::from_parts(head, Out::nothing())
    }
}

/// Hands on each connection there is a place for, and closes the others at once.
async fn accept(places: &Arc<Places>, listener: &TcpListener, mut serve: impl FnMut(TcpStream, IpAddr, Place)) {
    loop {
        match listener.accept().await {
            Ok((socket, peer)) => {
                if let Some(place) = places.enter(peer.ip())
                    && onward::tune(&socket).is_ok()
                {
                    serve(socket, peer.ip().to_canonical(), place);
                }
            }
            // One that ended before it was taken, or no room for another: neither ends the rest.
            Err(_) => sleep(Duration::from_millis(20)).await,
        }
    }
}

fn not_found() -> Reply {
    say(StatusCode::NOT_FOUND, "not found")
}

/// Refuses what stands for a refused request, and what HTTP/2 can say that HTTP/1.1 could not.
fn plain(req: &Request<Incoming>) -> Result<(), Reply> {
    let refuse = |status, words| Err(say(status, words));
    if req.version() == Version::HTTP_11 && req.uri().path() == REFUSED {
        let status = req.headers().get(REFUSED_AS).and_then(|s| StatusCode::from_bytes(s.as_bytes()).ok());
        return refuse(status.unwrap_or(StatusCode::BAD_REQUEST), "this request is not one the gateway takes");
    }
    if matches!(*req.method(), Method::CONNECT | Method::TRACE) {
        return refuse(StatusCode::METHOD_NOT_ALLOWED, "method not allowed");
    }
    if let Err(why) = head::path(req.uri().path_and_query().map_or("", |p| p.as_str()).as_bytes()) {
        return refuse(
            StatusCode::from_u16(why as u16).unwrap_or(StatusCode::BAD_REQUEST),
            "this is not a path the gateway takes",
        );
    }
    if req.headers().len() > head::MAX_LINES {
        return refuse(StatusCode::REQUEST_HEADER_FIELDS_TOO_LARGE, "too many headers");
    }
    if req.headers().keys().any(|n| names::looks_like_framing(n.as_str())) {
        return refuse(StatusCode::BAD_REQUEST, "a header has a name that others would read as another");
    }
    if req.body().size_hint().lower() > head::MAX_BODY {
        return refuse(StatusCode::PAYLOAD_TOO_LARGE, "the body is too large");
    }
    Ok(())
}

/// The host a request is for, in lowercase and without its port, and as it was written. Two that
/// differ are none.
fn host(req: &Request<Incoming>) -> Option<(String, HeaderValue)> {
    let mut lines = req.headers().get_all(header::HOST).iter();
    let line = lines.next();
    if lines.next().is_some() {
        return None;
    }
    let written = match (req.uri().authority(), line) {
        (None, Some(line)) => line.clone(),
        (Some(a), None) => HeaderValue::from_str(a.as_str()).ok()?,
        (Some(a), Some(line)) if a.as_str().as_bytes().eq_ignore_ascii_case(line.as_bytes()) => line.clone(),
        (Some(_), Some(_)) | (None, None) => return None,
    };
    let host = written.to_str().ok()?.to_ascii_lowercase();
    let host = match host.rsplit_once(':') {
        Some((name, port)) if !port.is_empty() && port.bytes().all(|b| b.is_ascii_digit()) => name.to_owned(),
        Some(_) => return None,
        None => host,
    };
    Some((host, written))
}

/// The answer a WebSocket's handshake must get, if this is one (RFC 6455, 4.2.1).
fn websocket(req: &Request<Incoming>) -> Option<String> {
    let one = |name| {
        let mut all = req.headers().get_all(name).iter();
        all.next().filter(|_| all.next().is_none())?.to_str().ok()
    };
    let mut hops = req.headers().get_all(header::CONNECTION).iter().flat_map(|v| v.as_bytes().split(|b| *b == b','));
    let key = one(header::SEC_WEBSOCKET_KEY)?;
    let is = req.version() == Version::HTTP_11
        && *req.method() == Method::GET
        && one(header::UPGRADE)?.eq_ignore_ascii_case("websocket")
        && hops.any(|h| h.trim_ascii().eq_ignore_ascii_case(b"upgrade"))
        && one(header::SEC_WEBSOCKET_VERSION)? == "13"
        && key.len() == 24
        && key.ends_with("==")
        && key[..22].bytes().all(|b| b.is_ascii_alphanumeric() || b == b'+' || b == b'/');
    is.then(|| websocket_accept(key))
}

/// Makes of a client's request the one its instance is asked: what the client may not say taken
/// out, then what the gateway says put in.
fn for_instance(head: &mut Parts, asked_for: &HeaderValue, peer: IpAddr, person: Option<&(Arc<Live>, String)>, socket: bool) {
    let headers = &mut head.headers;
    names::take_out_one_hop(headers);
    names::take_out_trusted(headers);
    names::take_out_our_cookies(headers);
    headers.insert(header::HOST, asked_for.clone());
    headers.insert("x-forwarded-host", asked_for.clone());
    headers.insert("x-forwarded-proto", HeaderValue::from_static("https"));
    if let Ok(from) = HeaderValue::from_str(&peer.to_string()) {
        headers.insert("x-forwarded-for", from);
    }
    if let Some((live, here)) = person {
        headers.insert(names::USER, live.name.clone());
        headers.insert(names::SUBJECT, live.subject.clone());
        if let Some(issuer) = live.issuer.clone().or_else(|| HeaderValue::from_str(here).ok()) {
            headers.insert(names::ISSUER, issuer);
        }
    }
    if socket {
        headers.insert(header::CONNECTION, HeaderValue::from_static("upgrade"));
        headers.insert(header::UPGRADE, HeaderValue::from_static("websocket"));
    }
    head.version = Version::HTTP_11;
    head.uri = head.uri.path_and_query().map_or_else(Uri::default, |p| p.clone().into());
    head.extensions.clear();
}

/// Ends when what let a request in no longer does: its route lets in fewer, its sign-in ended,
/// or, after `grace`, its route is gone.
async fn cut(page: Arc<Page>, person: Option<Arc<Live>>, grace: Duration) {
    let mut who = page.life.who.subscribe();
    let route = async {
        loop {
            let now = who.borrow_and_update().clone();
            match now {
                None => return sleep(grace).await,
                Some(w) if !w.lets_in(person.as_ref().map(|l| &l.item)) => return,
                // The page holds the other end.
                Some(_) => drop(who.changed().await),
            }
        }
    };
    let signed_in = async {
        match &person {
            None => pending().await,
            Some(l) => {
                let mut over = l.fate.over.subscribe();
                tokio::select! {
                    _ = over.wait_for(|o| *o) => {}
                    () = sleep(l.left()) => {}
                }
            }
        }
    };
    tokio::select! {
        () = route => {}
        () = signed_in => {}
    }
}

enum Passed {
    /// All of it but the end.
    Whole,
    CutShort,
    /// The client left a part standing for too long.
    NotTaken,
}

/// Passes an instance's body on as it comes.
async fn pass(mut body: Incoming, to: &mpsc::Sender<Part>, mut cut: impl Future<Output = ()> + Unpin) -> Passed {
    while !body.is_end_stream() {
        let frame = tokio::select! {
            biased;
            () = &mut cut => return Passed::CutShort,
            () = to.closed() => return Passed::CutShort,
            frame = body.frame() => frame,
        };
        let data = match frame {
            None => break,
            Some(Err(_)) => return Passed::CutShort,
            Some(Ok(frame)) => match frame.into_data() {
                Ok(data) => data,
                Err(_) => continue,
            },
        };
        tokio::select! {
            biased;
            () = &mut cut => return Passed::CutShort,
            sent = timeout(TAKES_WITHIN, to.send(Part::Data(data))) => match sent {
                Ok(Ok(())) => {}
                Ok(Err(_)) => return Passed::CutShort,
                Err(_) => return Passed::NotTaken,
            },
        }
    }
    Passed::Whole
}

/// Passes bytes both ways, each as fast as the other side takes them. When one side has no more
/// to say, the other has a moment to finish.
async fn join(client: impl AsyncRead + AsyncWrite, app: impl AsyncRead + AsyncWrite) {
    let ((mut from_client, mut to_client), (mut from_app, mut to_app)) = (tokio::io::split(client), tokio::io::split(app));
    let mut up = pin!(async {
        let _ = tokio::io::copy(&mut from_client, &mut to_app).await;
        let _ = to_app.shutdown().await;
    });
    let mut down = pin!(async {
        let _ = tokio::io::copy(&mut from_app, &mut to_client).await;
        let _ = to_client.shutdown().await;
    });
    tokio::select! {
        () = &mut up => drop(timeout(DRAIN, down).await),
        () = &mut down => drop(timeout(DRAIN, up).await),
    }
}
