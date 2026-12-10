//! rust-proxy: the prototype gateway's L7 proxy, rebuilt in Rust for a comparison.
//!
//! It does what `experiments/first-build/internal/agent/gateway/proxy.go` does for public
//! routes, and takes the same snapshot (one JSON line, the whole state each time) from the
//! same Unix socket or from a file:
//!
//! - TLS on the HTTPS port with the certificate chosen by server name: an exact name first,
//!   then the wildcard one label up. No name, or no certificate for it, fails the handshake.
//! - HTTP/1.1 and HTTP/2. The Host must equal the server name, or 421.
//! - The HTTP port answers 308 to HTTPS for a routed host and 404 otherwise.
//! - Unknown host: 404. Route with no ready instance: 503, or a hold (below).
//! - Round robin over the ready backends, over plain HTTP/1.1. X-Forwarded-* set, the client's
//!   dropped. Identity headers stripped in every spelling. Only a WebSocket upgrade is carried.
//! - A snapshot replaces the table in one atomic store. Listeners and open connections are
//!   not touched. A route that a snapshot drops has its upgraded connections ended.
//! - SIGTERM: stop accepting, let requests in flight finish, exit after at most 5 s.
//!
//! One thing the Go gateway does not do: with `--hold-ms N`, a request to a route whose
//! backends are listed but not ready is held until a snapshot marks one ready or one accepts
//! a TCP connection, for at most N ms (the proxy's half of the wake hold in ADR 0023).
//!
//! Not built: sign-in at the gateway. `signed_in_routes` and `sign_ins` are ignored, so such a
//! route answers 404 and its app is never served.

use std::collections::HashMap;
use std::convert::Infallible;
use std::fmt;
use std::net::{IpAddr, SocketAddr};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;
use std::time::Duration;

use arc_swap::ArcSwap;
use base64::Engine;
use bytes::Bytes;
use http_body_util::combinators::BoxBody;
use http_body_util::{BodyExt, Empty, Full};
use hyper::body::Incoming;
use hyper::header::{self, HeaderMap, HeaderName, HeaderValue};
use hyper::service::service_fn;
use hyper::{Method, Request, Response, StatusCode, Uri, Version};
use hyper_util::client::legacy::connect::HttpConnector;
use hyper_util::client::legacy::Client;
use hyper_util::rt::{TokioExecutor, TokioIo, TokioTimer};
use hyper_util::server::conn::auto;
use hyper_util::server::graceful::GracefulShutdown;
use rustls::crypto::CryptoProvider;
use rustls::pki_types::pem::PemObject;
use rustls::pki_types::{CertificateDer, PrivateKeyDer};
use rustls::server::{ClientHello, ResolvesServerCert};
use rustls::sign::CertifiedKey;
use rustls::ServerConfig;
use serde::{Deserialize, Deserializer};
use sha1::{Digest, Sha1};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, BufReader};
use tokio::net::{TcpListener, TcpStream, UnixStream};
use tokio::sync::watch;
use tokio::time::{sleep, timeout, Instant};
use tokio_rustls::TlsAcceptor;
use tokio_util::sync::CancellationToken;

// The Go gateway's limits (proxy.go), kept the same.
const HEADER_BYTES: usize = 64 << 10;
const HEADER_TIMEOUT: Duration = Duration::from_secs(10);
const DIAL_TIMEOUT: Duration = Duration::from_secs(3);
const RESP_TIMEOUT: Duration = Duration::from_secs(60);
const REDIAL: Duration = Duration::from_secs(1);
const STOP_DEADLINE: Duration = Duration::from_secs(5);
const MAX_LINE: u64 = 8 << 20;

type Body = BoxBody<Bytes, hyper::Error>;

/// GracefulShutdown::shutdown takes the value, and the accept loops, which start whenever a
/// snapshot names a new address, need it to make a watcher for each connection. So it sits in
/// an Option under a lock: the stop takes it out, and an accept after that finds None.
type Gs = Arc<std::sync::Mutex<Option<GracefulShutdown>>>;

// ---- The snapshot, in the shape of internal/agent/gateway/snapshot.go ----

/// Go writes a nil slice as JSON `null`. serde refuses `null` for a Vec, so every list here
/// reads `null` as empty.
fn nullable<'de, D, T>(d: D) -> Result<T, D::Error>
where
    D: Deserializer<'de>,
    T: Default + Deserialize<'de>,
{
    Ok(Option::<T>::deserialize(d)?.unwrap_or_default())
}

#[derive(Deserialize)]
struct Snapshot {
    #[serde(default, deserialize_with = "nullable")]
    gateways: Vec<GatewayIn>,
    #[serde(default, deserialize_with = "nullable")]
    certs: Vec<CertIn>,
}

#[derive(Deserialize)]
struct GatewayIn {
    name: String,
    address: String,
    #[serde(default, deserialize_with = "nullable")]
    routes: Vec<RouteIn>,
}

#[derive(Deserialize)]
struct RouteIn {
    name: String,
    host: String,
    #[serde(default, deserialize_with = "nullable")]
    backends: Vec<BackendIn>,
    #[serde(default)]
    who: String,
}

#[derive(Deserialize)]
struct BackendIn {
    addr: String,
    #[serde(default)]
    ready: bool,
}

/// No Debug on purpose: the key must not reach a log line.
#[derive(Deserialize)]
struct CertIn {
    #[serde(default, deserialize_with = "nullable")]
    names: Vec<String>,
    cert_pem: String,
    key_pem: String,
}

// ---- The table the proxy serves from ----

struct Route {
    name: String,
    ready: Vec<String>,
    listed: Vec<String>,
    rr: AtomicUsize,
    /// Cancelled when a snapshot loads without this route. A route kept from one snapshot to
    /// the next keeps its token.
    done: CancellationToken,
}

impl Route {
    fn pick(&self) -> Option<&str> {
        if self.ready.is_empty() {
            return None;
        }
        Some(&self.ready[self.rr.fetch_add(1, Ordering::Relaxed) % self.ready.len()])
    }
}

#[derive(Default)]
struct Table {
    by_addr: HashMap<IpAddr, HashMap<String, Arc<Route>>>,
    certs: HashMap<String, Arc<CertifiedKey>>,
}

impl Table {
    fn route(&self, addr: &IpAddr, host: &str) -> Option<Arc<Route>> {
        self.by_addr.get(addr)?.get(host).cloned()
    }
}

/// build makes the next table. It parses every certificate, as the Go gateway does on each
/// snapshot, so it runs on the blocking pool and not on a runtime worker.
fn build(line: &[u8], old: &Table, provider: &CryptoProvider) -> Result<(Table, String), String> {
    let s: Snapshot = serde_json::from_slice(line).map_err(|e| e.to_string())?;
    let mut t = Table::default();
    let mut skipped: Vec<String> = Vec::new();
    let mut ncerts = 0;
    for c in s.certs {
        let pair = (|| -> Result<(CertifiedKey, Vec<String>), String> {
            let chain = CertificateDer::pem_slice_iter(c.cert_pem.as_bytes())
                .collect::<Result<Vec<_>, _>>()
                .map_err(|e| format!("certificate: {e}"))?;
            let leaf = chain.first().ok_or("no certificate in the PEM")?;
            let mut names = c.names.clone();
            if names.is_empty() {
                // rustls does not expose a certificate's fields; its webpki crate does.
                let ee = webpki::EndEntityCert::try_from(leaf).map_err(|e| format!("leaf: {e}"))?;
                names = ee.valid_dns_names().map(str::to_owned).collect();
            }
            // The error names no key material.
            let key = PrivateKeyDer::from_pem_slice(c.key_pem.as_bytes()).map_err(|_| "key: not a PEM private key")?;
            let ck = CertifiedKey::from_der(chain, key, provider).map_err(|e| format!("pair: {e}"))?;
            Ok((ck, names))
        })();
        match pair {
            Ok((ck, names)) => {
                let ck = Arc::new(ck);
                for n in names {
                    t.certs.insert(n.to_ascii_lowercase(), ck.clone());
                }
                ncerts += 1;
            }
            Err(e) => {
                // One bad pair costs only itself.
                eprintln!("rust-proxy: certificate {:?}: {e}; skipped", c.names);
                skipped.extend(c.names);
            }
        }
    }
    // A name whose new pair did not load keeps the certificate it was served with before.
    for n in skipped {
        let n = n.to_ascii_lowercase();
        if t.certs.contains_key(&n) {
            continue;
        }
        match old.certs.get(&n) {
            Some(was) => {
                t.certs.insert(n, was.clone());
            }
            None => eprintln!("rust-proxy: certificate {n}: none is held from before; the name is not served"),
        }
    }
    let mut nroutes = 0;
    for g in s.gateways {
        let addr: IpAddr = match g.address.parse() {
            Ok(a) => a,
            Err(e) => {
                eprintln!("rust-proxy: gateway {}: address {:?}: {e}", g.name, g.address);
                continue;
            }
        };
        let hosts = t.by_addr.entry(addr).or_default();
        for r in g.routes {
            if !r.who.is_empty() && r.who != "public" {
                // Never serve to anyone what asked for less.
                eprintln!("rust-proxy: gateway {}: route {} says who {:?}; not served", g.name, r.name, r.who);
                continue;
            }
            let host = r.host.to_ascii_lowercase();
            let done = match old.route(&addr, &host) {
                Some(was) if was.name == r.name => was.done.clone(),
                _ => CancellationToken::new(),
            };
            let rt = Route {
                name: r.name,
                ready: r.backends.iter().filter(|b| b.ready).map(|b| b.addr.clone()).collect(),
                listed: r.backends.into_iter().map(|b| b.addr).collect(),
                rr: AtomicUsize::new(0),
                done,
            };
            hosts.insert(host, Arc::new(rt));
            nroutes += 1;
        }
    }
    let note = format!("{} addresses, {nroutes} routes, {ncerts} certificates", t.by_addr.len());
    Ok((t, note))
}

// ---- Certificates by server name ----

struct Resolver(Arc<ArcSwap<Table>>);

impl fmt::Debug for Resolver {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("Resolver")
    }
}

impl ResolvesServerCert for Resolver {
    fn resolve(&self, hello: ClientHello<'_>) -> Option<Arc<CertifiedKey>> {
        let name = hello.server_name()?.trim_end_matches('.').to_ascii_lowercase();
        let t = self.0.load();
        if let Some(c) = t.certs.get(&name) {
            return Some(c.clone());
        }
        let i = name.find('.')?;
        if i == 0 {
            return None;
        }
        t.certs.get(&format!("*{}", &name[i..])).cloned()
    }
}

// ---- State ----

struct State {
    table: Arc<ArcSwap<Table>>,
    /// Bumped after every table store. A held request waits on it.
    changed: watch::Sender<u64>,
    client: Client<HttpConnector, Incoming>,
    acceptor: TlsAcceptor,
    builder: auto::Builder<TokioExecutor>,
    provider: Arc<CryptoProvider>,
    hold: Duration,
    holding: AtomicUsize,
    ports: (u16, u16),
    stop: CancellationToken,
    quiet: bool,
}

/// Counts one held request. The count goes down in Drop, because a held request does not
/// always reach the line after its await: when the client goes away, hyper drops the future.
struct Holding<'a>(&'a AtomicUsize);

impl<'a> Holding<'a> {
    fn new(n: &'a AtomicUsize) -> Self {
        n.fetch_add(1, Ordering::Relaxed);
        Holding(n)
    }
}

impl Drop for Holding<'_> {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::Relaxed);
    }
}

struct ConnCtx {
    st: Arc<State>,
    addr: IpAddr,
    sni: String,
    peer: SocketAddr,
}

// ---- Requests ----

fn full(s: &'static str) -> Body {
    Full::new(Bytes::from_static(s.as_bytes())).map_err(|never| match never {}).boxed()
}

fn empty() -> Body {
    Empty::<Bytes>::new().map_err(|never| match never {}).boxed()
}

fn refuse(code: StatusCode, msg: &'static str) -> Response<Body> {
    let mut r = Response::new(full(msg));
    *r.status_mut() = code;
    r.headers_mut().insert(header::CONTENT_TYPE, HeaderValue::from_static("text/plain; charset=utf-8"));
    r.headers_mut().insert("x-content-type-options", HeaderValue::from_static("nosniff"));
    r
}

/// The request's host, without a port, lower case, without a trailing dot. HTTP/2 carries it
/// in the URI (:authority); HTTP/1.1 in the Host header.
fn host_of<B>(req: &Request<B>) -> String {
    let h = match req.uri().host() {
        Some(h) => h,
        None => {
            let v = req.headers().get(header::HOST).and_then(|v| v.to_str().ok()).unwrap_or("");
            match v.rfind(':') {
                Some(i) if !v.ends_with(']') => &v[..i],
                _ => v,
            }
        }
    };
    h.trim_end_matches('.').to_ascii_lowercase()
}

const IDENTITY_HEADERS: &[&str] = &[
    "x-forwarded-user", "x-forwarded-email", "x-forwarded-preferred-username", "x-forwarded-groups",
    "x-forwarded-access-token", "remote-user", "remote-email", "remote-groups", "remote-name",
];
const IDENTITY_PREFIXES: &[&str] = &["x-nextgen-", "x-auth-request-", "x-remote-", "x-webauth-"];
const FORWARDED: &[&str] = &["forwarded", "x-forwarded-for", "x-forwarded-host", "x-forwarded-proto"];
const HOP: &[&str] = &[
    "connection", "keep-alive", "proxy-connection", "proxy-authenticate", "proxy-authorization", "te", "trailer",
    "transfer-encoding", "upgrade",
];

/// reserved says whether a header's name, as the most forgiving backend would read it, is one
/// the gateway removes. hyper has already lower-cased the name; "_" is read as "-".
fn reserved(name: &str) -> bool {
    let n = name.replace('_', "-");
    IDENTITY_HEADERS.contains(&n.as_str()) || IDENTITY_PREFIXES.iter().any(|p| n.starts_with(p))
}

/// Go's httputil.ReverseProxy removes hop-by-hop headers itself. Here it is ours to do.
fn strip_hop(h: &mut HeaderMap) {
    let named: Vec<HeaderName> = h
        .get_all(header::CONNECTION)
        .iter()
        .filter_map(|v| v.to_str().ok())
        .flat_map(|v| v.split(','))
        .filter_map(|t| HeaderName::from_bytes(t.trim().as_bytes()).ok())
        .collect();
    for n in named {
        h.remove(n);
    }
    for n in HOP {
        h.remove(*n);
    }
}

fn ws_accept(key: &[u8]) -> String {
    let mut s = Sha1::new();
    s.update(key);
    s.update(b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
    base64::engine::general_purpose::STANDARD.encode(s.finalize())
}

/// not_carried says why a request that asks to leave HTTP is refused. Only a WebSocket
/// handshake over HTTP/1.1 is carried (proxy.go, notCarried).
fn not_carried<B>(req: &Request<B>) -> Option<&'static str> {
    if req.method() == Method::CONNECT {
        return Some("CONNECT is not carried\n");
    }
    let h = req.headers();
    if h.keys().any(|k| k.as_str().replace('_', "-") == "http2-settings") {
        return Some("an upgrade to HTTP/2 is not carried\n");
    }
    let up: Vec<&HeaderValue> = h.get_all(header::UPGRADE).iter().collect();
    if up.is_empty() {
        return None;
    }
    if up.len() != 1 || !up[0].as_bytes().trim_ascii().eq_ignore_ascii_case(b"websocket") {
        return Some("only a WebSocket upgrade is carried\n");
    }
    let keys: Vec<&HeaderValue> = h.get_all("sec-websocket-key").iter().collect();
    let key_ok = keys.len() == 1
        && base64::engine::general_purpose::STANDARD.decode(keys[0].as_bytes()).map(|k| k.len() == 16).unwrap_or(false);
    let conn_up = h
        .get_all(header::CONNECTION)
        .iter()
        .filter_map(|v| v.to_str().ok())
        .flat_map(|v| v.split(','))
        .any(|t| t.trim().eq_ignore_ascii_case("upgrade"));
    let v13 = h.get("sec-websocket-version").map(|v| v.as_bytes() == b"13").unwrap_or(false);
    if req.method() != Method::GET || req.version() != Version::HTTP_11 || !conn_up || !key_ok || !v13 {
        return Some("not a WebSocket handshake\n");
    }
    None
}

async fn secure(req: Request<Incoming>, c: Arc<ConnCtx>) -> Result<Response<Body>, Infallible> {
    let host = host_of(&req);
    if host != c.sni {
        return Ok(refuse(StatusCode::MISDIRECTED_REQUEST, "misdirected request\n"));
    }
    // One table for the whole lookup. load() returns a guard that must not be held across an
    // await, so the route is cloned out of it here.
    let rt = c.st.table.load().route(&c.addr, &host);
    let Some(rt) = rt else {
        return Ok(refuse(StatusCode::NOT_FOUND, "not found\n"));
    };
    if let Some(why) = not_carried(&req) {
        return Ok(refuse(StatusCode::BAD_REQUEST, why));
    }
    Ok(forward(req, rt, &c, host).await)
}

enum Target {
    /// A ready backend: the pooled client dials or reuses a connection.
    Pooled(String),
    /// A backend that was not ready and has just accepted this connection: the held request
    /// rides it, so nothing can go wrong between the probe and the request.
    Stream(TcpStream),
}

/// hold waits for a backend of a route that has none ready: until a snapshot marks one ready,
/// or one that is listed accepts a TCP connection, for at most the hold limit.
async fn hold(c: &ConnCtx, host: &str) -> Option<(Arc<Route>, Target)> {
    if c.st.hold.is_zero() {
        return None;
    }
    let _count = Holding::new(&c.st.holding);
    let deadline = Instant::now() + c.st.hold;
    let mut changed = c.st.changed.subscribe();
    loop {
        // The route as the newest table has it. A removed route ends the hold.
        let rt = c.st.table.load().route(&c.addr, host)?;
        if let Some(b) = rt.pick() {
            let b = b.to_owned();
            return Some((rt, Target::Pooled(b)));
        }
        for b in &rt.listed {
            if let Ok(Ok(s)) = timeout(Duration::from_millis(200), TcpStream::connect(b.as_str())).await {
                let _ = s.set_nodelay(true);
                return Some((rt, Target::Stream(s)));
            }
        }
        if Instant::now() >= deadline {
            return None;
        }
        // Every branch here is safe to drop: two timers and a watch.
        tokio::select! {
            _ = tokio::time::sleep_until(deadline) => return None,
            _ = sleep(Duration::from_millis(20)) => {}
            _ = changed.changed() => {}
        }
    }
}

async fn forward(mut req: Request<Incoming>, rt: Arc<Route>, c: &ConnCtx, host: String) -> Response<Body> {
    let ws_key = req.headers().get("sec-websocket-key").filter(|_| req.headers().contains_key(header::UPGRADE)).cloned();
    // The client's half of an upgrade must be taken before the request is given away.
    let client_up = ws_key.as_ref().map(|_| hyper::upgrade::on(&mut req));

    let (rt, target) = match rt.pick() {
        Some(b) => {
            let b = b.to_owned();
            (rt, Target::Pooled(b))
        }
        None => match hold(c, &host).await {
            Some(x) => x,
            None => {
                let mut r = refuse(StatusCode::SERVICE_UNAVAILABLE, "no instance is ready\n");
                r.headers_mut().insert(header::RETRY_AFTER, HeaderValue::from_static("1"));
                return r;
            }
        },
    };

    let pq = req.uri().path_and_query().map(|p| p.as_str()).unwrap_or("/").to_owned();
    let h = req.headers_mut();
    strip_hop(h);
    let drop: Vec<HeaderName> =
        h.keys().filter(|k| reserved(k.as_str()) || FORWARDED.contains(&k.as_str())).cloned().collect();
    for k in drop {
        h.remove(k);
    }
    if let Ok(v) = HeaderValue::from_str(&c.peer.ip().to_string()) {
        h.insert("x-forwarded-for", v);
    }
    if let Ok(v) = HeaderValue::from_str(&host) {
        h.insert("x-forwarded-host", v.clone());
        h.insert(header::HOST, v);
    }
    h.insert("x-forwarded-proto", HeaderValue::from_static("https"));
    if ws_key.is_some() {
        h.insert(header::CONNECTION, HeaderValue::from_static("upgrade"));
        h.insert(header::UPGRADE, HeaderValue::from_static("websocket"));
    }
    *req.version_mut() = Version::HTTP_11;

    let sent = async {
        match target {
            Target::Pooled(b) => {
                *req.uri_mut() = format!("http://{b}{pq}").parse::<Uri>().map_err(|e| e.to_string())?;
                c.st.client.request(req).await.map_err(|e| e.to_string())
            }
            Target::Stream(s) => {
                *req.uri_mut() = pq.parse::<Uri>().map_err(|e| e.to_string())?;
                let (mut tx, conn) =
                    hyper::client::conn::http1::handshake(TokioIo::new(s)).await.map_err(|e| e.to_string())?;
                tokio::spawn(conn.with_upgrades());
                tx.send_request(req).await.map_err(|e| e.to_string())
            }
        }
    };
    // Dropping `sent` cancels the request to the backend. The request's body is gone with it
    // either way: it was moved into the client, so a failed request cannot be sent again.
    let resp = tokio::select! {
        r = timeout(RESP_TIMEOUT, sent) => r,
        _ = rt.done.cancelled() => return refuse(StatusCode::BAD_GATEWAY, "bad gateway\n"),
    };
    let mut resp = match resp {
        Ok(Ok(r)) => r,
        Ok(Err(e)) => {
            if !c.st.quiet {
                eprintln!("rust-proxy: {host}: {e}");
            }
            return refuse(StatusCode::BAD_GATEWAY, "bad gateway\n");
        }
        Err(_) => return refuse(StatusCode::BAD_GATEWAY, "bad gateway\n"),
    };

    if resp.status() == StatusCode::SWITCHING_PROTOCOLS {
        // A 101 is carried only when it is the app's answer to this handshake's own key.
        let want = ws_key.as_ref().map(|k| ws_accept(k.as_bytes()));
        let got = resp.headers().get("sec-websocket-accept").and_then(|v| v.to_str().ok()).map(str::to_owned);
        let (Some(client_up), true) = (client_up, want.is_some() && want == got) else {
            return refuse(StatusCode::BAD_GATEWAY, "bad gateway\n");
        };
        let backend_up = hyper::upgrade::on(&mut resp);
        let done = rt.done.clone();
        // The client's half resolves only after this function has returned the 101, so the
        // pipe is its own task. Awaiting it here would wait for ever.
        tokio::spawn(async move {
            let (Ok(a), Ok(b)) = tokio::join!(client_up, backend_up) else { return };
            let (mut a, mut b) = (TokioIo::new(a), TokioIo::new(b));
            tokio::select! {
                _ = tokio::io::copy_bidirectional(&mut a, &mut b) => {}
                _ = done.cancelled() => {} // the route was removed: both ends close
            }
        });
        let (parts, _) = resp.into_parts();
        return Response::from_parts(parts, empty());
    }
    strip_hop(resp.headers_mut());
    resp.map(|b| b.boxed())
}

async fn plain(req: Request<Incoming>, st: Arc<State>, addr: IpAddr) -> Result<Response<Body>, Infallible> {
    let host = host_of(&req);
    if st.table.load().route(&addr, &host).is_none() {
        return Ok(refuse(StatusCode::NOT_FOUND, "not found\n"));
    }
    let pq = req.uri().path_and_query().map(|p| p.as_str()).unwrap_or("/");
    let mut r = Response::new(empty());
    *r.status_mut() = StatusCode::PERMANENT_REDIRECT;
    if let Ok(v) = HeaderValue::from_str(&format!("https://{host}{pq}")) {
        r.headers_mut().insert(header::LOCATION, v);
    }
    Ok(r)
}

// ---- Listeners ----

async fn accept_loop(l: TcpListener, addr: IpAddr, tls: bool, st: Arc<State>, off: CancellationToken, gs: Gs) {
    loop {
        // accept() is safe to drop inside select!: no connection is lost when the other
        // branch wins (tokio documents it as cancel safe).
        let (tcp, peer) = tokio::select! {
            r = l.accept() => match r {
                Ok(x) => x,
                Err(e) => {
                    // Out of file descriptors, most likely. Go's server backs off by itself.
                    eprintln!("rust-proxy: accept on {addr}: {e}");
                    sleep(Duration::from_millis(50)).await;
                    continue;
                }
            },
            _ = off.cancelled() => break,
            _ = st.stop.cancelled() => break,
        };
        // Go sets TCP_NODELAY on every TCP connection. Tokio does not.
        let _ = tcp.set_nodelay(true);
        // The watcher is made here, before the task starts, so a stop cannot fall between.
        let Some(w) = gs.lock().unwrap().as_ref().map(|g| g.watcher()) else { break };
        let st = st.clone();
        tokio::spawn(async move {
            if tls {
                // Dropping the handshake at the timeout closes the socket. Nothing else holds it.
                let Ok(Ok(s)) = timeout(HEADER_TIMEOUT, st.acceptor.accept(tcp)).await else { return };
                let sni = s.get_ref().1.server_name().unwrap_or("").trim_end_matches('.').to_ascii_lowercase();
                let c = Arc::new(ConnCtx { st: st.clone(), addr, sni, peer });
                let svc = service_fn(move |req| secure(req, c.clone()));
                let conn = st.builder.serve_connection_with_upgrades(TokioIo::new(s), svc).into_owned();
                let _ = w.watch(conn).await;
            } else {
                let st2 = st.clone();
                let svc = service_fn(move |req| plain(req, st2.clone(), addr));
                let conn = st.builder.serve_connection_with_upgrades(TokioIo::new(tcp), svc).into_owned();
                let _ = w.watch(conn).await;
            }
        });
    }
}

/// apply stores a snapshot's table and makes the listeners match it. Open connections are not
/// touched: they read the new table on their next request and their next handshake.
async fn apply(st: &Arc<State>, line: Vec<u8>, listeners: &mut HashMap<IpAddr, CancellationToken>, gs: &Gs) {
    let old = st.table.load_full();
    let provider = st.provider.clone();
    let old2 = old.clone();
    let built = tokio::task::spawn_blocking(move || build(&line, &old2, &provider)).await;
    let (t, note) = match built {
        Ok(Ok(x)) => x,
        Ok(Err(e)) => {
            eprintln!("rust-proxy: snapshot does not parse ({e}); serving the last one");
            return;
        }
        Err(e) => {
            eprintln!("rust-proxy: snapshot: {e}; serving the last one");
            return;
        }
    };
    let t = Arc::new(t);
    st.table.store(t.clone());
    st.changed.send_modify(|n| *n += 1);
    // End the upgraded connections of every route this snapshot dropped.
    let mut ended = 0;
    for (addr, hosts) in &old.by_addr {
        for (host, was) in hosts {
            let kept = t.route(addr, host).map(|r| r.name == was.name).unwrap_or(false);
            if !kept && !was.done.is_cancelled() {
                was.done.cancel();
                ended += 1;
            }
        }
    }
    listeners.retain(|addr, off| {
        let keep = t.by_addr.contains_key(addr);
        if !keep {
            off.cancel();
            eprintln!("rust-proxy: closed {addr}");
        }
        keep
    });
    for addr in t.by_addr.keys() {
        if listeners.contains_key(addr) || st.stop.is_cancelled() {
            continue;
        }
        let a = TcpListener::bind(SocketAddr::new(*addr, st.ports.0)).await;
        let b = TcpListener::bind(SocketAddr::new(*addr, st.ports.1)).await;
        match (a, b) {
            (Ok(a), Ok(b)) => {
                let off = CancellationToken::new();
                tokio::spawn(accept_loop(a, *addr, true, st.clone(), off.clone(), gs.clone()));
                tokio::spawn(accept_loop(b, *addr, false, st.clone(), off.clone(), gs.clone()));
                listeners.insert(*addr, off);
                eprintln!("rust-proxy: listening on {addr} {} and {}", st.ports.0, st.ports.1);
            }
            (Err(e), _) | (_, Err(e)) => eprintln!("rust-proxy: listen on {addr}: {e}; retried at the next snapshot"),
        }
    }
    if !st.quiet {
        eprintln!("rust-proxy: loaded: {note}; {ended} routes removed");
    }
}

/// follow_socket reads snapshot lines from the agent's socket for the life of the process.
/// It is one task with no select!: reading a line is not safe to drop half way (a dropped
/// read_until loses the bytes it had taken), so nothing here races it against a timer or a
/// stop signal. At exit the runtime drops the task between lines or inside a read, and by
/// then nothing needs the bytes.
async fn follow_socket(st: Arc<State>, path: String, gs: Gs) {
    let mut listeners = HashMap::new();
    let mut quiet = false;
    loop {
        let s = match UnixStream::connect(&path).await {
            Ok(s) => s,
            Err(e) => {
                if !quiet {
                    eprintln!("rust-proxy: agent socket {path}: {e}; serving the last snapshot, redialling every 1s");
                    quiet = true;
                }
                sleep(REDIAL).await;
                continue;
            }
        };
        quiet = false;
        eprintln!("rust-proxy: connected to the agent");
        let mut r = BufReader::with_capacity(64 << 10, s);
        loop {
            let mut line = Vec::new();
            match (&mut r).take(MAX_LINE + 1).read_until(b'\n', &mut line).await {
                Ok(0) => break,
                Ok(_) if line.len() as u64 > MAX_LINE => {
                    eprintln!("rust-proxy: a snapshot line is over {MAX_LINE} bytes; reconnecting");
                    break;
                }
                Ok(_) => apply(&st, line, &mut listeners, &gs).await,
                Err(e) => {
                    eprintln!("rust-proxy: agent connection lost ({e}); serving the last snapshot");
                    break;
                }
            }
        }
        sleep(REDIAL).await;
    }
}

/// follow_file loads the snapshot in a file, and again whenever the file changes.
async fn follow_file(st: Arc<State>, path: String, gs: Gs) {
    let mut listeners = HashMap::new();
    let mut last: Vec<u8> = Vec::new();
    loop {
        if let Ok(b) = tokio::fs::read(&path).await {
            if b != last {
                last = b.clone();
                apply(&st, b, &mut listeners, &gs).await;
            }
        }
        sleep(Duration::from_millis(200)).await;
    }
}

fn arg(args: &[String], name: &str) -> Option<String> {
    args.iter().position(|a| a == name).and_then(|i| args.get(i + 1)).cloned()
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let socket = arg(&args, "--socket");
    let file = arg(&args, "--snapshot");
    if socket.is_some() == file.is_some() {
        eprintln!("usage: rust-proxy (--socket PATH | --snapshot FILE) [--https PORT] [--http PORT] [--hold-ms N] [--header-timeout-s N] [--pool-idle N] [--quiet]");
        std::process::exit(2);
    }
    let ports = (
        arg(&args, "--https").and_then(|s| s.parse().ok()).unwrap_or(443),
        arg(&args, "--http").and_then(|s| s.parse().ok()).unwrap_or(80),
    );
    let hold = Duration::from_millis(arg(&args, "--hold-ms").and_then(|s| s.parse().ok()).unwrap_or(0));
    let header_timeout =
        arg(&args, "--header-timeout-s").and_then(|s| s.parse().ok()).map(Duration::from_secs).unwrap_or(HEADER_TIMEOUT);
    let quiet = args.iter().any(|a| a == "--quiet");
    // The Go gateway keeps at most 16 idle connections to one instance (MaxIdleConnsPerHost).
    let pool_idle: usize = arg(&args, "--pool-idle").and_then(|s| s.parse().ok()).unwrap_or(16);

    let rt = tokio::runtime::Builder::new_multi_thread().enable_all().build().expect("runtime");
    rt.block_on(async move {
        let provider = Arc::new(rustls::crypto::aws_lc_rs::default_provider());
        let table = Arc::new(ArcSwap::from_pointee(Table::default()));
        let mut tls = ServerConfig::builder_with_provider(provider.clone())
            .with_safe_default_protocol_versions()
            .expect("protocol versions")
            .with_no_client_auth()
            .with_cert_resolver(Arc::new(Resolver(table.clone())));
        tls.alpn_protocols = vec![b"h2".to_vec(), b"http/1.1".to_vec()];

        let mut conn = HttpConnector::new();
        conn.set_connect_timeout(Some(DIAL_TIMEOUT));
        conn.set_nodelay(true);
        conn.set_keepalive(Some(Duration::from_secs(30)));
        let client = Client::builder(TokioExecutor::new())
            .pool_timer(TokioTimer::new())
            .pool_idle_timeout(Duration::from_secs(90))
            .pool_max_idle_per_host(pool_idle)
            .build(conn);

        let mut builder = auto::Builder::new(TokioExecutor::new());
        builder.http1().timer(TokioTimer::new()).header_read_timeout(header_timeout).max_buf_size(HEADER_BYTES);
        builder.http2().timer(TokioTimer::new()).max_header_list_size(HEADER_BYTES as u32);

        let st = Arc::new(State {
            table,
            changed: watch::channel(0u64).0,
            client,
            acceptor: TlsAcceptor::from(Arc::new(tls)),
            builder,
            provider,
            hold,
            holding: AtomicUsize::new(0),
            ports,
            stop: CancellationToken::new(),
            quiet,
        });
        let gs: Gs = Arc::new(std::sync::Mutex::new(Some(GracefulShutdown::new())));
        match (socket, file) {
            (Some(p), _) => drop(tokio::spawn(follow_socket(st.clone(), p, gs.clone()))),
            (_, Some(p)) => drop(tokio::spawn(follow_file(st.clone(), p, gs.clone()))),
            _ => unreachable!(),
        }
        if !hold.is_zero() {
            let st = st.clone();
            tokio::spawn(async move {
                let mut was = 0;
                loop {
                    sleep(Duration::from_millis(100)).await;
                    let n = st.holding.load(Ordering::Relaxed);
                    if n != was {
                        eprintln!("rust-proxy: holding {n} requests");
                        was = n;
                    }
                }
            });
        }

        use tokio::signal::unix::{signal, SignalKind};
        let mut term = signal(SignalKind::terminate()).expect("signal");
        let mut int = signal(SignalKind::interrupt()).expect("signal");
        tokio::select! { _ = term.recv() => {}, _ = int.recv() => {} }
        eprintln!("rust-proxy: stopping");
        // Stop accepting: the accept loops end and drop their listeners.
        st.stop.cancel();
        let t0 = Instant::now();
        let gs = gs.lock().unwrap().take().expect("stopped once");
        let open = gs.count();
        match timeout(STOP_DEADLINE, gs.shutdown()).await {
            Ok(()) => eprintln!("rust-proxy: {open} connections finished in {} ms", t0.elapsed().as_millis()),
            Err(_) => eprintln!("rust-proxy: the {} s deadline passed with requests in flight; exiting", STOP_DEADLINE.as_secs()),
        }
    });
}
