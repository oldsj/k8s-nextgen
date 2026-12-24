//! The one client for everything outside: an authority that issues certificates, a DNS provider's
//! interface, an identity provider. What answers it is a stranger's, and where it goes comes from a
//! declaration of the root, from DNS, and from what those servers say. So for every request:
//!
//! - Only `https`. Trusted are the roots that the declaration names and no others, or, where it
//!   names none, this machine's own.
//! - The name is looked up once, each address is judged ([`zone`]), and the connection goes to an
//!   address that was judged. A private one may be asked, since a home's own provider has one. This
//!   machine, its link and a cloud's address for its machines may not.
//! - No redirect is followed.
//! - A request ends after [`LONGEST`], and an answer that is longer than [`MOST`] is not taken.
//! - A failure is told without anything of the answer's body, and names a host and no path.

use http_body_util::{BodyExt, Full, LengthLimitError, Limited};
use hyper::body::Bytes;
use hyper::header::{HOST, HeaderValue};
use hyper::http::uri::{Scheme, Uri};
use hyper::{Request, Response, client::conn::http1};
use hyper_util::rt::TokioIo;
use ng_crypto::OutwardTls;
use ng_model::zone;
use std::fmt;
use std::net::SocketAddr;
use std::pin::pin;
use std::time::Duration;
use tokio::net::TcpStream;
use tokio::time::timeout;

/// All of a request, from the look at its name to the last byte of the answer.
const LONGEST: Duration = Duration::from_secs(20);
/// To one address, so that a name's next one has its turn.
const CONNECT: Duration = Duration::from_secs(5);
/// Bytes of an answer's body.
const MOST: usize = 1 << 20;

/// Why there is no answer to go on with, in words for whoever declared the server.
#[derive(Debug)]
pub enum Failed {
    /// Nothing that may be asked answered as the server that the name and the roots promise.
    Unreached(String),
    /// It answered, and the answer is one that is not taken.
    Answered(String),
}

impl fmt::Display for Failed {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Failed::Unreached(why) | Failed::Answered(why) => f.write_str(why),
        }
    }
}

impl std::error::Error for Failed {}

fn unreached(host: &str, why: impl fmt::Display) -> Failed {
    Failed::Unreached(format!("{host} cannot be reached: {why}"))
}

/// Asks servers outside. Each request has a connection of its own.
#[derive(Clone)]
pub struct Client(OutwardTls);

impl Client {
    /// `roots`: certificates as text, which are trusted and no others. None: this machine's own, as
    /// they are on its disk now, so a client is made for a step and not kept.
    pub async fn new(roots: Option<String>) -> Result<Client, String> {
        let made = tokio::task::spawn_blocking(move || OutwardTls::new(roots.as_deref()));
        made.await.map_err(|e| e.to_string())?.map(Client).map_err(|e| e.to_string())
    }

    /// The answer, whatever its status but for a redirect.
    pub async fn send(&self, ask: Request<Bytes>) -> Result<Response<Bytes>, Failed> {
        let (host, port) = place(ask.uri())?;
        let all = async {
            let socket = connect(&host, &addresses(&host, port).await?).await?;
            self.exchange(&host, socket, ask).await
        };
        timeout(LONGEST, all).await.unwrap_or_else(|_| Err(unreached(&host, format_args!("it did not answer within {} s", LONGEST.as_secs()))))
    }

    async fn exchange(&self, host: &str, socket: TcpStream, ask: Request<Bytes>) -> Result<Response<Bytes>, Failed> {
        let stream = self.0.connect(host, socket).await.map_err(|e| unreached(host, e))?;
        let (mut to, connection) = http1::handshake(TokioIo::new(stream)).await.map_err(|e| unreached(host, e))?;
        let answer = async {
            let answer = to.send_request(as_sent(ask)).await.map_err(|e| unreached(host, e))?;
            let status = answer.status();
            if status.is_redirection() {
                return Err(Failed::Answered(format!("{host} answered {}, a redirect, and none is followed", status.as_u16())));
            }
            let (head, body) = answer.into_parts();
            let body = Limited::new(body, MOST).collect().await.map_err(|e| {
                if e.is::<LengthLimitError>() { Failed::Answered(format!("the answer of {host} is longer than {MOST} bytes")) } else { unreached(host, e) }
            })?;
            Ok(Response::from_parts(head, body.to_bytes()))
        };
        // The connection moves only while it is polled, and ends with this function.
        let (mut answer, mut connection, mut open) = (pin!(answer), pin!(connection), true);
        loop {
            tokio::select! {
                answer = &mut answer => return answer,
                _ = &mut connection, if open => open = false,
            }
        }
    }
}

/// With its path alone in the first line and its place in `Host`, as HTTP/1.1 has it.
fn as_sent(ask: Request<Bytes>) -> Request<Full<Bytes>> {
    let (mut head, body) = ask.into_parts();
    if let Some(place) = head.uri.authority().and_then(|a| HeaderValue::from_str(a.as_str()).ok()) {
        head.headers.insert(HOST, place);
    }
    head.uri = head.uri.path_and_query().map_or_else(|| Uri::from_static("/"), |path| Uri::from(path.clone()));
    Request::from_parts(head, Full::new(body))
}

/// The host and the port that a URL names.
fn place(url: &Uri) -> Result<(String, u16), Failed> {
    let Some(host) = url.host().map(|h| h.trim_matches(['[', ']'])).filter(|h| !h.is_empty()) else {
        return Err(Failed::Unreached("the URL names no host".into()));
    };
    if url.scheme() != Some(&Scheme::HTTPS) {
        return Err(unreached(host, "only https is asked, and its URL is of another kind"));
    }
    if url.authority().is_some_and(|a| a.as_str().contains('@')) {
        return Err(unreached(host, "its URL has a login in it, which goes in a secret"));
    }
    Ok((host.to_owned(), url.port_u16().unwrap_or(443)))
}

/// The addresses of a host, or of an address in place of one, that may be connected to.
pub(crate) async fn addresses(host: &str, port: u16) -> Result<Vec<SocketAddr>, Failed> {
    let found = tokio::net::lookup_host((host, port)).await.map_err(|e| unreached(host, format_args!("its name was not found: {e}")))?;
    let judged: Vec<SocketAddr> = found.filter(|at| zone(at.ip()).is_some()).collect();
    if judged.is_empty() {
        return Err(unreached(host, "its name leads to this machine, to its own link or to what nobody has, and none of these is asked"));
    }
    Ok(judged)
}

/// To the first of these addresses that takes a connection.
pub(crate) async fn connect(host: &str, to: &[SocketAddr]) -> Result<TcpStream, Failed> {
    let mut why = String::new();
    for at in to {
        match timeout(CONNECT, TcpStream::connect(at)).await {
            Ok(Ok(socket)) => return Ok(socket),
            Ok(Err(e)) => why = format!("{}: {e}", at.ip()),
            Err(_) => why = format!("{} did not answer within {} s", at.ip(), CONNECT.as_secs()),
        }
    }
    Err(unreached(host, why))
}

#[cfg(test)]
mod tests {
    use super::*;
    use ng_crypto::{PublicTls, RootKey, RouteAuthority, RouteCertificate, RouteKey, pem, public_half, signing_key};
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;

    const NAME: &str = "provider.home.internal";

    /// Answers one connection with `answer` under a certificate for [`NAME`], and gives the socket
    /// to ask it on and the root that vouches for it.
    async fn server(answer: Vec<u8>) -> (TcpStream, String) {
        let root = RootKey::parse(&"07".repeat(32)).unwrap();
        let authority = RouteAuthority::new(&RouteKey::new(&root).unwrap(), "home.internal", None).unwrap();
        let (key, now) = (signing_key().unwrap(), 1000 * i64::try_from(std::time::UNIX_EPOCH.elapsed().unwrap().as_secs()).unwrap());
        let chain = authority.issue(&[NAME], &public_half(&key).unwrap(), now - 60_000, now + 60_000).unwrap().chain;
        let own = RouteCertificate::new(&chain.iter().map(Vec::as_slice).collect::<Vec<_>>(), &key).unwrap();
        let tls = PublicTls::new(move |_| Some(own.clone()), &[]).unwrap();
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let socket = TcpStream::connect(listener.local_addr().unwrap()).await.unwrap();
        tokio::spawn(async move {
            // A client that refuses the certificate goes away in the handshake.
            let Ok(mut stream) = tls.accept(listener.accept().await.unwrap().0).await else { return };
            let _ = stream.read(&mut [0; 4096]).await;
            let _ = stream.write_all(&answer).await;
            let _ = stream.shutdown().await;
        });
        (socket, pem(authority.root()))
    }

    async fn ask(name: &str, roots: impl FnOnce(String) -> Option<String>, answer: &[u8]) -> Result<Response<Bytes>, Failed> {
        let (socket, root) = server(answer.to_vec()).await;
        let ask = Request::get(format!("https://{name}/a?secret=b")).body(Bytes::new()).unwrap();
        Client::new(roots(root)).await.unwrap().exchange(name, socket, ask).await
    }

    fn long(body: usize) -> Vec<u8> {
        [b"HTTP/1.1 200 OK\r\nconnection: close\r\n\r\n".to_vec(), vec![b'x'; body]].concat()
    }

    #[tokio::test]
    async fn an_answer_no_longer_than_the_most_is_taken() {
        assert_eq!(ask(NAME, Some, &long(MOST)).await.unwrap().body().len(), MOST);
        let refused = ask(NAME, Some, &long(MOST + 1)).await.unwrap_err();
        assert!(matches!(&refused, Failed::Answered(why) if !why.contains("xx")), "{refused}");
    }

    #[tokio::test]
    async fn a_redirect_is_not_followed() {
        let to = b"HTTP/1.1 302 Found\r\nlocation: https://provider.home.internal/b\r\ncontent-length: 0\r\n\r\n";
        let refused = ask(NAME, Some, to).await.unwrap_err();
        assert!(matches!(&refused, Failed::Answered(why) if why.contains("302") && !why.contains("secret")), "{refused}");
    }

    #[tokio::test]
    async fn the_certificate_is_for_the_name_and_under_the_roots_that_are_named() {
        let other = RouteAuthority::new(&RouteKey::new(&RootKey::parse(&"08".repeat(32)).unwrap()).unwrap(), "home.internal", None).unwrap();
        for refused in [ask("other.home.internal", Some, &long(1)).await, ask(NAME, |_| Some(pem(other.root())), &long(1)).await] {
            assert!(matches!(refused, Err(Failed::Unreached(_))), "{refused:?}");
        }
        assert!(Client::new(Some(String::new())).await.is_err(), "a declaration that names no root trusts nobody");
    }

    /// What the name is looked up to is judged, and not how it is written: no connection is made.
    #[tokio::test]
    async fn this_machine_is_not_asked_by_any_name() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let other = RouteAuthority::new(&RouteKey::new(&RootKey::parse(&"08".repeat(32)).unwrap()).unwrap(), "home.internal", None).unwrap();
        let client = Client::new(Some(pem(other.root()))).await.unwrap();
        for host in ["localhost", "127.0.0.1", "[::ffff:127.0.0.1]"] {
            let refused = client.send(Request::get(format!("https://{host}:{port}/")).body(Bytes::new()).unwrap()).await;
            assert!(matches!(refused, Err(Failed::Unreached(_))), "{host}: {refused:?}");
            let came = timeout(Duration::from_millis(50), listener.accept()).await;
            assert!(came.is_err(), "{host}: a connection was made");
        }
        assert!(addresses("10.0.0.1", 443).await.is_ok(), "a private address may be asked");
        for url in ["http://provider.example/", "https://a:b@provider.example/"] {
            assert!(place(&url.parse().unwrap()).is_err(), "{url}");
        }
    }
}
