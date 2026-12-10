//! rp-tool: what the comparison needs around the two proxies. One binary, so both proxies are
//! driven by the same code.
//!
//!   backend --listen ADDR             plain HTTP/1.1: "ok\n" for any request, after 1 s for
//!                                     /slow; a WebSocket handshake gets a 101 and then an
//!                                     echo of every byte
//!   feed --socket PATH --base FILE [--alt FILE]
//!                                     stands in for the node agent: the newest snapshot line
//!                                     on connect, then each change. Commands on stdin:
//!                                     "flip" (send the other snapshot), "burst RATE SECS"
//!   conns --target ADDR --sni NAME --ca FILE --n N [--secs S]
//!                                     open N TLS connections, one request on each, keep them
//!   ttfb --target ADDR --sni NAME --ca FILE --n N
//!                                     N new connections one after another: time from the
//!                                     TCP connect to the first byte of the response
//!   ws --target ADDR --sni NAME --ca FILE --secs S
//!                                     one WebSocket handshake, then an echo every 100 ms

use std::convert::Infallible;
use std::sync::Arc;
use std::time::{Duration, Instant};

use base64::Engine;
use bytes::Bytes;
use http_body_util::Full;
use hyper::body::Incoming;
use hyper::header::{self, HeaderValue};
use hyper::service::service_fn;
use hyper::{Request, Response, StatusCode};
use hyper_util::rt::TokioIo;
use rustls::pki_types::pem::PemObject;
use rustls::pki_types::{CertificateDer, ServerName};
use sha1::{Digest, Sha1};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream, UnixListener};
use tokio::sync::watch;
use tokio_rustls::client::TlsStream;
use tokio_rustls::TlsConnector;

fn arg(args: &[String], name: &str) -> Option<String> {
    args.iter().position(|a| a == name).and_then(|i| args.get(i + 1)).cloned()
}

fn need(args: &[String], name: &str) -> String {
    arg(args, name).unwrap_or_else(|| {
        eprintln!("rp-tool: {name} is required");
        std::process::exit(2)
    })
}

fn ws_accept(key: &[u8]) -> String {
    let mut s = Sha1::new();
    s.update(key);
    s.update(b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
    base64::engine::general_purpose::STANDARD.encode(s.finalize())
}

// ---- backend ----

async fn serve(mut req: Request<Incoming>) -> Result<Response<Full<Bytes>>, Infallible> {
    if req.headers().contains_key(header::UPGRADE) {
        let key = req.headers().get("sec-websocket-key").map(|k| ws_accept(k.as_bytes())).unwrap_or_default();
        tokio::spawn(async move {
            let Ok(up) = hyper::upgrade::on(&mut req).await else { return };
            let mut io = TokioIo::new(up);
            let mut buf = [0u8; 4096];
            while let Ok(n) = io.read(&mut buf).await {
                if n == 0 || io.write_all(&buf[..n]).await.is_err() {
                    break;
                }
            }
        });
        let mut r = Response::new(Full::new(Bytes::new()));
        *r.status_mut() = StatusCode::SWITCHING_PROTOCOLS;
        r.headers_mut().insert(header::CONNECTION, HeaderValue::from_static("upgrade"));
        r.headers_mut().insert(header::UPGRADE, HeaderValue::from_static("websocket"));
        r.headers_mut().insert("sec-websocket-accept", HeaderValue::from_str(&key).unwrap());
        return Ok(r);
    }
    if req.uri().path() == "/slow" {
        tokio::time::sleep(Duration::from_secs(1)).await;
    }
    let mut r = Response::new(Full::new(Bytes::from_static(b"ok\n")));
    r.headers_mut().insert(header::CONTENT_TYPE, HeaderValue::from_static("text/plain"));
    // What the proxy sent, so a script can check the forwarded headers.
    if let Some(v) = req.headers().get("x-forwarded-for") {
        r.headers_mut().insert("x-saw-forwarded-for", v.clone());
    }
    if req.headers().keys().any(|k| k.as_str().starts_with("x-nextgen-")) {
        r.headers_mut().insert("x-saw-identity", HeaderValue::from_static("yes"));
    }
    Ok(r)
}

async fn backend(args: &[String]) {
    let l = TcpListener::bind(need(args, "--listen")).await.expect("listen");
    loop {
        let Ok((s, _)) = l.accept().await else { continue };
        let _ = s.set_nodelay(true);
        tokio::spawn(async move {
            let _ = hyper::server::conn::http1::Builder::new()
                .serve_connection(TokioIo::new(s), service_fn(serve))
                .with_upgrades()
                .await;
        });
    }
}

// ---- feed ----

async fn feed(args: &[String]) {
    let path = need(args, "--socket");
    let one = |p: String| {
        let mut b = std::fs::read(&p).expect("snapshot file");
        b.retain(|c| *c != b'\n');
        b.push(b'\n');
        Arc::new(b)
    };
    let base = one(need(args, "--base"));
    let alt = arg(args, "--alt").map(one);
    let _ = std::fs::remove_file(&path);
    let l = UnixListener::bind(&path).expect("socket");
    let (tx, rx) = watch::channel(base.clone());
    tokio::spawn(async move {
        loop {
            let Ok((mut s, _)) = l.accept().await else { continue };
            let mut rx = rx.clone();
            // As the agent's feed does: the newest line on connect, then each change. A
            // reader that is slow gets the newest and skips those between.
            tokio::spawn(async move {
                loop {
                    let line = rx.borrow_and_update().clone();
                    if s.write_all(&line).await.is_err() || rx.changed().await.is_err() {
                        return;
                    }
                }
            });
        }
    });
    // Commands on stdin: "flip" sends the other snapshot once; "burst RATE SECS" sends the
    // two in turn, RATE a second for SECS seconds, and ends on the base.
    if let Some(alt) = alt {
        std::thread::spawn(move || {
            let mut on_alt = false;
            for line in std::io::stdin().lines() {
                let Ok(line) = line else { break };
                let w: Vec<&str> = line.split_whitespace().collect();
                match w.as_slice() {
                    ["flip"] => {
                        on_alt = !on_alt;
                        let _ = tx.send(if on_alt { alt.clone() } else { base.clone() });
                    }
                    ["burst", rate, secs] => {
                        let (rate, secs): (u64, u64) = (rate.parse().unwrap_or(1), secs.parse().unwrap_or(1));
                        let t0 = Instant::now();
                        for i in 0..rate * secs {
                            let due = t0 + Duration::from_micros(i * 1_000_000 / rate);
                            std::thread::sleep(due.saturating_duration_since(Instant::now()));
                            on_alt = !on_alt;
                            let _ = tx.send(if on_alt { alt.clone() } else { base.clone() });
                        }
                        on_alt = false;
                        let _ = tx.send(base.clone());
                        eprintln!("feed: sent {} changes in {} ms", rate * secs, t0.elapsed().as_millis());
                    }
                    _ => eprintln!("feed: commands are: flip | burst RATE SECS"),
                }
            }
        });
    }
    // Stay until killed, as the agent would.
    std::future::pending::<()>().await;
}

// ---- TLS client pieces ----

fn connector(ca: &str, alpn: &[u8]) -> TlsConnector {
    let mut roots = rustls::RootCertStore::empty();
    for c in CertificateDer::pem_file_iter(ca).expect("ca file") {
        roots.add(c.expect("ca certificate")).expect("ca certificate");
    }
    let mut cfg = rustls::ClientConfig::builder().with_root_certificates(roots).with_no_client_auth();
    cfg.alpn_protocols = vec![alpn.to_vec()];
    // Every connection is a full handshake against both proxies. Go's server gives out
    // session tickets by default and rustls's does not, so resumption would favour one.
    cfg.resumption = rustls::client::Resumption::disabled();
    TlsConnector::from(Arc::new(cfg))
}

async fn dial(c: &TlsConnector, target: &str, sni: &str) -> std::io::Result<TlsStream<TcpStream>> {
    let tcp = TcpStream::connect(target).await?;
    tcp.set_nodelay(true)?;
    let name = ServerName::try_from(sni.to_owned()).map_err(std::io::Error::other)?;
    c.connect(name, tcp).await
}

/// One GET on an open connection; returns once the "ok\n" body has arrived.
async fn get(s: &mut TlsStream<TcpStream>, sni: &str) -> std::io::Result<()> {
    s.write_all(format!("GET / HTTP/1.1\r\nHost: {sni}\r\n\r\n").as_bytes()).await?;
    let mut buf = Vec::with_capacity(512);
    let mut chunk = [0u8; 512];
    while !buf.ends_with(b"ok\n") {
        let n = s.read(&mut chunk).await?;
        if n == 0 {
            return Err(std::io::Error::other("closed before the response ended"));
        }
        buf.extend_from_slice(&chunk[..n]);
    }
    if !buf.starts_with(b"HTTP/1.1 200") {
        return Err(std::io::Error::other(String::from_utf8_lossy(&buf[..buf.len().min(40)]).into_owned()));
    }
    Ok(())
}

async fn conns(args: &[String]) {
    let (target, sni) = (need(args, "--target"), need(args, "--sni"));
    let n: usize = need(args, "--n").parse().expect("--n");
    let secs: u64 = arg(args, "--secs").and_then(|s| s.parse().ok()).unwrap_or(3600);
    let c = connector(&need(args, "--ca"), b"http/1.1");
    let sem = Arc::new(tokio::sync::Semaphore::new(100));
    let mut tasks = Vec::new();
    let t0 = Instant::now();
    for _ in 0..n {
        let (c, target, sni, sem) = (c.clone(), target.clone(), sni.clone(), sem.clone());
        tasks.push(tokio::spawn(async move {
            let _p = sem.acquire().await.unwrap();
            let mut s = dial(&c, &target, &sni).await?;
            get(&mut s, &sni).await?;
            Ok::<_, std::io::Error>(s)
        }));
    }
    let mut open = Vec::new();
    let mut failed = 0;
    for t in tasks {
        match t.await {
            Ok(Ok(s)) => open.push(s),
            Ok(Err(e)) => {
                if failed == 0 {
                    eprintln!("conns: first failure: {e}");
                }
                failed += 1;
            }
            Err(_) => failed += 1,
        }
    }
    println!("conns: open {} failed {} in {} ms", open.len(), failed, t0.elapsed().as_millis());
    tokio::time::sleep(Duration::from_secs(secs)).await;
    // Before leaving, say how many the server closed while they sat idle.
    let mut closed = 0;
    for s in &mut open {
        let mut b = [0u8; 1];
        if let Ok(Ok(0)) | Ok(Err(_)) = tokio::time::timeout(Duration::from_millis(1), s.read(&mut b)).await {
            closed += 1;
        }
    }
    println!("conns: after {secs} s, {closed} of {} were closed by the server", open.len());
}

async fn ttfb(args: &[String]) {
    let (target, sni) = (need(args, "--target"), need(args, "--sni"));
    let n: usize = need(args, "--n").parse().expect("--n");
    let c = connector(&need(args, "--ca"), b"http/1.1");
    let mut us: Vec<u128> = Vec::with_capacity(n);
    for _ in 0..n {
        let t0 = Instant::now();
        let mut s = dial(&c, &target, &sni).await.expect("dial");
        s.write_all(format!("GET / HTTP/1.1\r\nHost: {sni}\r\n\r\n").as_bytes()).await.expect("write");
        let mut b = [0u8; 1];
        s.read_exact(&mut b).await.expect("read");
        us.push(t0.elapsed().as_micros());
    }
    us.sort();
    let p = |q: f64| us[((us.len() as f64 * q) as usize).min(us.len() - 1)];
    println!("ttfb_us n={} min={} p50={} p90={} p99={} max={}", n, us[0], p(0.5), p(0.9), p(0.99), us[us.len() - 1]);
}

async fn ws(args: &[String]) {
    let (target, sni) = (need(args, "--target"), need(args, "--sni"));
    let secs: u64 = need(args, "--secs").parse().expect("--secs");
    let c = connector(&need(args, "--ca"), b"http/1.1");
    let mut s = dial(&c, &target, &sni).await.expect("dial");
    let key = base64::engine::general_purpose::STANDARD.encode(b"0123456789abcdef");
    let req = format!(
        "GET /ws HTTP/1.1\r\nHost: {sni}\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: {key}\r\n\r\n"
    );
    s.write_all(req.as_bytes()).await.expect("write");
    let mut head = Vec::new();
    let mut b = [0u8; 1];
    while !head.ends_with(b"\r\n\r\n") {
        s.read_exact(&mut b).await.expect("read the handshake's answer");
        head.push(b[0]);
    }
    let head = String::from_utf8_lossy(&head).to_ascii_lowercase();
    if !head.starts_with("http/1.1 101") || !head.contains(&ws_accept(key.as_bytes()).to_ascii_lowercase()) {
        println!("ws: no 101 with this key's answer: {}", head.lines().next().unwrap_or(""));
        std::process::exit(1);
    }
    let (mut ok, mut bad) = (0, 0);
    let end = Instant::now() + Duration::from_secs(secs);
    let mut i = 0u64;
    while Instant::now() < end {
        let msg = format!("echo-{i:08}\n");
        i += 1;
        let r = tokio::time::timeout(Duration::from_secs(2), async {
            s.write_all(msg.as_bytes()).await?;
            let mut back = vec![0u8; msg.len()];
            s.read_exact(&mut back).await?;
            Ok::<_, std::io::Error>(back == msg.as_bytes())
        })
        .await;
        match r {
            Ok(Ok(true)) => ok += 1,
            _ => {
                bad += 1;
                break;
            }
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    println!("ws: {ok} echoes, {bad} failed");
    std::process::exit(if bad == 0 { 0 } else { 1 });
}

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().collect();
    match args.get(1).map(String::as_str) {
        Some("backend") => backend(&args).await,
        Some("feed") => feed(&args).await,
        Some("conns") => conns(&args).await,
        Some("ttfb") => ttfb(&args).await,
        Some("ws") => ws(&args).await,
        _ => {
            eprintln!("usage: rp-tool backend|feed|conns|ttfb|ws ... (see the top of src/bin/rp-tool.rs)");
            std::process::exit(2);
        }
    }
}
