//! `ng-fetch pull`: from a registry to blobs in this folder, each under its SHA-256 in hex and
//! there only once it has that hash. What the folder holds from an earlier pull is hashed again
//! and used, so a pull that broke off goes on with the blobs it lacks.
//!
//! `oci-client` speaks the registry's protocol; every request it makes goes out through [`send`],
//! which holds [`crate::reach`]'s rules and the limits on what comes back.
//!
//! A login goes to the registry itself and nowhere else, but for Docker Hub's, whose tokens come
//! from `auth.docker.io`. A registry that hands out tokens at another server, as `lscr.io` does at
//! `ghcr.io`, can be used with no login: that server is then asked and told nothing.

use crate::fault::{compare, fault, form, hex, local, room};
use crate::limits;
use crate::manifest::{self, Blob};
use crate::reach::{self, Reach};
use ng_crypto::Sha256;
use ng_model::{Hash, Home};
use ng_nodeproto::local::{Login, ToFetch};
use ng_nodeproto::v1::{At, Fault, Image, ImageForm, Reason};
use oci_client::client::{ClientConfig, ClientProtocol};
use oci_client::errors::{DigestError, OciDistributionError};
use oci_client::manifest::OciDescriptor;
use oci_client::secrets::RegistryAuth;
use oci_client::transport::{Body, BoxError, EffectiveUrl, NoRedirect, Request, Response};
use oci_client::{Client, Reference};
use reqwest::Url;
use reqwest::header::{AUTHORIZATION, LOCATION, WWW_AUTHENTICATE};
use std::fs::{self, File};
use std::io::{self, Write};
use std::path::Path;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;
use tokio::runtime::Runtime;
use tokio::task::JoinSet;

fn runtime() -> Result<Runtime, Fault> {
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| local("the runtime", &e))
}

/// A manifest or an index, in this folder under its hash.
fn keep(document: &[u8]) -> Result<(), Fault> {
    let name = hex(Hash(ng_crypto::sha256(document)));
    fs::write(&name, document).map_err(|e| local("writing a manifest", &e))
}

/// `ng-fetch show`: one request, for the document that the image is named by. What it is refused
/// with is what `pull` is, word for word, since that begins with the same request.
pub fn show(order: &ToFetch, homes: &[Home]) -> Result<(), Fault> {
    let Image::Oci {
        at: At::Digest(hash),
        ..
    } = &order.image
    else {
        return Err(Fault::internal("an image is shown by its digest"));
    };
    let runtime = runtime()?;
    let registry = runtime.block_on(Registry::new(order, homes))?;
    keep(&runtime.block_on(registry.document(Some(*hash)))?)
}

pub fn pull(order: &ToFetch, homes: &[Home]) -> Result<Hash, Fault> {
    let runtime = runtime()?;
    let registry = Arc::new(runtime.block_on(Registry::new(order, homes))?);
    let top = match &order.image {
        Image::Oci {
            at: At::Digest(hash),
            ..
        } => Some(*hash),
        Image::Oci { at: At::Tag(_), .. } => None,
    };
    let (manifest, documents) = manifest::chain(top, order.arch, |want| {
        runtime.block_on(registry.document(want))
    })?;
    for document in documents {
        keep(&document)?;
    }

    let mut blobs = Vec::new();
    for blob in [manifest.config].iter().chain(&manifest.layers) {
        // An image may name one layer many times.
        if !blobs.contains(blob) && !is_here(*blob)? {
            blobs.push(*blob);
        }
    }
    // Of each, no byte past its declared size is kept, so the sum holds for what comes too.
    room(blobs.iter().map(|b| b.size).sum(), order.most)?;
    runtime.block_on(async {
        let mut left = blobs.into_iter();
        let mut running = JoinSet::new();
        loop {
            while running.len() < limits::AT_ONCE
                && let Some(blob) = left.next()
            {
                let registry = registry.clone();
                running.spawn(async move { registry.blob(blob).await });
            }
            match running.join_next().await {
                None => return Ok(manifest.hash),
                // The first to fail ends the pull: the rest are dropped with this set.
                Some(done) => done.map_err(|e| Fault::internal(&format!("a download: {e}")))??,
            }
        }
    })
}

/// Whether this folder has the blob, whole. What has its name and not its hash is removed.
fn is_here(blob: Blob) -> Result<bool, Fault> {
    let name = hex(blob.hash);
    let mut hash = Sha256::default();
    match File::open(&name) {
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(false),
        Err(e) => return Err(local("a blob of an earlier pull", &e)),
        Ok(file) => io::copy(
            &mut io::BufReader::with_capacity(1 << 20, file),
            &mut Hashing(&mut hash),
        )
        .map_err(|e| local("a blob of an earlier pull", &e))?,
    };
    let whole = Hash(hash.finish()) == blob.hash;
    if !whole {
        fs::remove_file(&name).map_err(|e| local("a blob of an earlier pull", &e))?;
    }
    Ok(whole)
}

struct Hashing<'a>(&'a mut Sha256);

impl Write for Hashing<'_> {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        self.0.update(bytes);
        Ok(bytes.len())
    }
    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

/// The file of a blob on its way. It goes with whatever ends the download: a failure of its own, or
/// of another blob, which drops this one where it stands.
struct Part(String);

impl Drop for Part {
    fn drop(&mut self) {
        // After a download that went well it has another name. If this fails, the agent removes the
        // folder in the end.
        let _ = fs::remove_file(&self.0);
    }
}

struct Registry {
    client: Client,
    auth: RegistryAuth,
    image: Reference,
    host: String,
    refused: Refused,
}

/// Why [`send`] itself refused something. `oci-client` hands an error on as words, and this
/// keeps the reason.
type Refused = Arc<Mutex<Option<Fault>>>;

impl Registry {
    async fn new(order: &ToFetch, homes: &[Home]) -> Result<Registry, Fault> {
        let Image::Oci { repository, at } = &order.image;
        let named = match at {
            At::Tag(tag) => format!("{repository}:{tag}"),
            At::Digest(hash) => format!("{repository}@sha256:{}", hex(*hash)),
        };
        let image: Reference = named.parse().map_err(|_| {
            fault(
                Reason::ImageNotFound,
                "the reference is not one an image can have",
            )
        })?;
        // `a/b` with the tag `c@sha256:...` would be read as another reference than was written.
        let same = match at {
            At::Tag(tag) => image.tag() == Some(tag) && image.digest().is_none(),
            At::Digest(_) => image.tag().is_none(),
        };
        if !same {
            return Err(fault(
                Reason::ImageNotFound,
                "the reference is not one an image can have",
            ));
        }
        let auth = match &order.login {
            None => RegistryAuth::Anonymous,
            Some(Login { user, password }) => {
                let password = std::str::from_utf8(password.expose())
                    .map_err(|_| fault(Reason::ImageAuth, "the password is not text"))?;
                RegistryAuth::Basic(user.clone(), password.to_owned())
            }
        };
        let reach = Reach::new(order.private, homes);
        let http = reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .dns_resolver(Arc::new(reach.clone()))
            .https_only(true)
            .no_proxy()
            .connect_timeout(Duration::from_secs(limits::CONNECT))
            .read_timeout(Duration::from_secs(limits::SILENCE))
            .build()
            .map_err(|_| {
                Fault::internal(
                    "the HTTPS client: are there certificate authorities on this machine?",
                )
            })?;
        let refused = Refused::default();
        let host = image.resolve_registry().to_owned();
        let elsewhere = match auth {
            RegistryAuth::Anonymous => token_server(&http, &reach, &host).await,
            RegistryAuth::Basic(..) | RegistryAuth::Bearer(_) => None,
        };
        let config = ClientConfig {
            protocol: ClientProtocol::Https,
            trusted_token_origins: elsewhere
                .map(|url| (host.clone(), vec![url]))
                .into_iter()
                .collect(),
            user_agent: concat!("ng-fetch/", env!("CARGO_PKG_VERSION")),
            ..ClientConfig::default()
        };
        let slot = refused.clone();
        let transport = tower::service_fn(move |request| {
            let (http, reach, slot) = (http.clone(), reach.clone(), slot.clone());
            async move {
                send(&http, &reach, request).await.map_err(|f| {
                    slot.lock()
                        .unwrap_or_else(PoisonError::into_inner)
                        .get_or_insert(f);
                    BoxError::from("refused")
                })
            }
        });
        let client = Client::new_with_transport(config, transport);
        Ok(Registry {
            client,
            auth,
            host,
            image,
            refused,
        })
    }

    /// The bytes of a manifest or an index: by the reference itself, or by digest.
    async fn document(&self, want: Option<Hash>) -> Result<Vec<u8>, Fault> {
        let image = match want {
            None => self.image.clone(),
            Some(hash) => self
                .image
                .clone_with_digest(format!("sha256:{}", hex(hash))),
        };
        let got = self
            .client
            .pull_manifest_raw(&image, &self.auth, &manifest::ACCEPT)
            .await;
        got.map(|(bytes, _)| bytes.to_vec())
            .map_err(|e| self.failed("the manifest", &e))
    }

    /// Streams one blob into the folder, and gives it its name when every byte is there and right.
    async fn blob(&self, blob: Blob) -> Result<(), Fault> {
        let name = hex(blob.hash);
        let what = format!("sha256:{name}");
        let part = Part(format!("{name}.part"));
        let time = Duration::from_secs(60 + blob.size / limits::SLOWEST);
        tokio::time::timeout(time, self.stream(blob, &what, Path::new(&part.0)))
            .await
            .unwrap_or_else(|_| {
                Err(fault(
                    Reason::ImageUnreachable,
                    &format!("{what}: slower than {} bytes a second", limits::SLOWEST),
                ))
            })?;
        fs::rename(&part.0, &name).map_err(|e| local("naming a blob", &e))
    }

    async fn stream(&self, blob: Blob, what: &str, part: &Path) -> Result<(), Fault> {
        let descriptor = OciDescriptor {
            digest: what.to_owned(),
            ..OciDescriptor::default()
        };
        let mut body = self
            .client
            .pull_blob_stream(&self.image, &descriptor)
            .await
            .map_err(|e| self.failed(what, &e))?
            .stream;
        let mut file = File::create(part).map_err(|e| local("a blob's file", &e))?;
        let mut hash = Sha256::default();
        let mut left = blob.size;
        while let Some(bytes) = std::future::poll_fn(|cx| body.as_mut().poll_next(cx)).await {
            // `oci-client` compares the hash as well, and says so in the same way as a lost connection.
            // Ours is compared below, so its word at the stream's end is not waited for.
            let Ok(bytes) = bytes else { break };
            left = left.checked_sub(bytes.len() as u64).ok_or_else(|| {
                form(
                    ImageForm::Size,
                    &format!(
                        "{what}: more than the {} bytes the manifest declares",
                        blob.size
                    ),
                )
            })?;
            hash.update(&bytes);
            file.write_all(&bytes).map_err(|e| {
                room(left + bytes.len() as u64, u64::MAX)
                    .err()
                    .unwrap_or_else(|| local(what, &e))
            })?;
        }
        if left > 0 {
            let detail = format!("{what}: it stopped {left} bytes short of {}", blob.size);
            return Err(fault(Reason::ImageUnreachable, &detail));
        }
        compare(what, blob.hash, Hash(hash.finish()))
    }

    /// What a failed request means. Nothing the server wrote is repeated.
    fn failed(&self, what: &str, e: &OciDistributionError) -> Fault {
        if let Some(refused) = self
            .refused
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take()
        {
            return refused;
        }
        let host = &self.host;
        // It holds a manifest to the digest asked for, or to the one the registry gave with it.
        if let OciDistributionError::DigestError(DigestError::VerificationError {
            expected,
            actual,
        }) = e
            && let (Some(want), Some(got)) = (manifest::digest(expected), manifest::digest(actual))
        {
            return fault(Reason::ImageDigest { want, got }, what);
        }
        #[expect(
            clippy::wildcard_enum_match_arm,
            reason = "a foreign enum of thirty; the rest is one case"
        )]
        let status = match e {
            OciDistributionError::UnauthorizedError { .. } => 401,
            OciDistributionError::AuthenticationFailure { status, .. } => *status,
            OciDistributionError::RegistryError { code, .. }
            | OciDistributionError::ServerError { code, .. } => *code,
            OciDistributionError::UntrustedTokenRealm { .. } => {
                let detail =
                    format!("{host} wants the login sent to another server, which is not done");
                return fault(Reason::ImageAuth, &detail);
            }
            _ => {
                return fault(
                    Reason::ImageUnreachable,
                    &format!("{what}: {host} gave no answer that can be read"),
                );
            }
        };
        let (reason, meaning) = match status {
            401 | 403 => (
                Reason::ImageAuth,
                "it is private, or not there, or the login is wrong",
            ),
            404 => (Reason::ImageNotFound, "it is not there"),
            429 => (Reason::ImageUnreachable, "too many requests for now"),
            _ => (Reason::ImageUnreachable, "the registry failed"),
        };
        fault(
            reason,
            &format!("{what}: {host} answers {status}: {meaning}"),
        )
    }
}

/// The server a registry names for its tokens. Whatever goes wrong here goes wrong again, with its
/// reason, at the first real request.
async fn token_server(http: &reqwest::Client, reach: &Reach, host: &str) -> Option<Url> {
    let mut request = Request::new(Body::from_bytes(Vec::new()));
    *request.uri_mut() = format!("https://{host}/v2/").parse().ok()?;
    let answer = send(http, reach, request).await.ok()?;
    let ask = answer.headers().get(WWW_AUTHENTICATE)?.to_str().ok()?;
    let realm = ask.split_once("realm=\"")?.1.split_once('"')?.0;
    Url::parse(realm).ok()?.join("/").ok()
}

/// Sends one request of `oci-client`'s, and gives up on it in time.
async fn send(http: &reqwest::Client, reach: &Reach, request: Request) -> Result<Response, Fault> {
    let time = Duration::from_secs(limits::ANSWER);
    let host = request.uri().host().unwrap_or_default().to_owned();
    tokio::time::timeout(time, exchange(http, reach, request))
        .await
        .unwrap_or_else(|_| {
            let detail = format!("{host}: no whole answer in {} seconds", limits::ANSWER);
            Err(fault(Reason::ImageUnreachable, &detail))
        })
}

/// Follows a request's redirects, by the rules of [`crate::reach`]. Every answer but a blob's is
/// read here, up to the limit on a document.
async fn exchange(
    http: &reqwest::Client,
    reach: &Reach,
    request: Request,
) -> Result<Response, Fault> {
    let unreachable = |url: &Url, e: &reqwest::Error| {
        // The error's own words hold the URL, which may hold a key. Its causes do not.
        let mut cause = std::error::Error::source(e);
        let mut last = String::from("no answer");
        while let Some(e) = cause {
            last = e.to_string();
            cause = e.source();
        }
        fault(
            Reason::ImageUnreachable,
            &format!("{}: {last}", url.host_str().unwrap_or_default()),
        )
    };
    let (parts, _) = request.into_parts();
    let first: Url = parts
        .uri
        .to_string()
        .parse()
        .map_err(|_| Fault::internal("a request's address"))?;
    if !reach.allows(&first) {
        let host = first.host_str().unwrap_or_default();
        return Err(fault(
            Reason::ImageUnreachable,
            &format!("{host}: {}", reach.why()),
        ));
    }
    let mut headers = parts.headers;
    let mut url = first.clone();
    for step in 1.. {
        let sent = http
            .request(parts.method.clone(), url.clone())
            .headers(headers.clone())
            .send()
            .await;
        let mut answer = sent.map_err(|e| unreachable(&url, &e))?;
        // A request for a token is answered where it was sent, or not at all.
        if answer.status().is_redirection() && parts.extensions.get::<NoRedirect>().is_none() {
            let to = answer
                .headers()
                .get(LOCATION)
                .and_then(|to| to.to_str().ok());
            url = reach::next(reach, &url, to, step)
                .map_err(|why| fault(Reason::ImageUnreachable, &why))?;
            if !reach::same_place(&first, &url) {
                headers.remove(AUTHORIZATION);
            }
            continue;
        }
        let blob = first.path().contains("/blobs/") && answer.status().is_success();
        let from = EffectiveUrl(
            url.as_str()
                .parse()
                .map_err(|_| Fault::internal("an answer's address"))?,
        );
        let (status, headers) = (answer.status(), answer.headers().clone());
        let body = if blob {
            Body::wrap(reqwest::Body::from(answer))
        } else {
            let mut body = Vec::new();
            while let Some(bytes) = answer.chunk().await.map_err(|e| unreachable(&url, &e))? {
                if (body.len() + bytes.len()) as u64 > limits::DOCUMENT {
                    let host = url.host_str().unwrap_or_default();
                    let detail =
                        format!("{host}: an answer of more than {} bytes", limits::DOCUMENT);
                    return Err(form(ImageForm::Size, &detail));
                }
                body.extend_from_slice(&bytes);
            }
            Body::from_bytes(body)
        };
        let mut response = Response::new(body);
        (*response.status_mut(), *response.headers_mut()) = (status, headers);
        response.extensions_mut().insert(from);
        return Ok(response);
    }
    Err(Fault::internal("a request with no answer"))
}

#[cfg(test)]
mod tests {
    use super::Reference;
    use ng_kinds::image::covers;

    /// The control plane decides which images a login is given for, and this program which host is asked.
    #[test]
    fn a_login_goes_to_the_host_it_was_declared_for() {
        let hosts = ["docker.io", "a.example", "a.example:5000", "b.example", "b.example:1", "localhost", "team:5000", "team.x", "a_b.example"];
        let named = [
            "page", "team/page", "a.example", "team.x", "docker.io/page", "docker.io/team/page", "index.docker.io/team/page", "a.example/page", "a.example:5000/page",
            "a.example:5000/x/y", "b.example/a.example/page", "localhost/page", "team:5000/page", "team.x/page", "team/a.example/page", "a_b.example/page",
        ];
        for repository in named {
            let image: Reference = format!("{repository}:1").parse().expect(repository);
            assert!(covers(&format!("{}/{}", image.registry(), image.repository()), repository), "{repository}: {image}");
            for host in hosts {
                assert_eq!(covers(host, repository), host == image.registry(), "{repository} at {host}: {image}");
            }
        }
    }
}
