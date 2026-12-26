//! An identity provider (OpenID Connect): what it says of itself, as the runtime asks for it, and
//! the exchange of what a browser brought back from it for a sign-in of its person (ADR 0025).
//!
//! What it says is a stranger's. Every address that it names has to be at the origin of the issuer
//! that the root declared, so nothing else is ever asked and no browser is sent elsewhere. It must
//! offer all that sign-in needs, and nothing is done with less.
//!
//! What a browser and a gateway are told of a failure is in words of ours. ngd's log has more, and
//! neither has a code, a token, a secret or a part of an answer.

mod token;

use crate::https::{Client, Failed};
use hyper::body::Bytes;
use hyper::header::{ACCEPT, AUTHORIZATION, CONTENT_TYPE, HeaderValue};
use hyper::{Request, StatusCode, Uri};
use ng_crypto::{base64, sha256};
use ng_control::{Admission, Begun, Control, Seen, System, id_text};
use ng_model::{CALLBACK, Id, Vouch};
use ng_nodeproto::bounded::{Detail, Url};
use ng_nodeproto::v1::{Exchange, Exchanged, Fault, Reason};
use ng_secrets::Secrets;
use serde_json::{Value as Json, json};
use std::collections::HashMap;
use std::pin::Pin;
use std::sync::{Arc, PoisonError};
use std::time::{Duration, Instant};
use token::{No, Person, Wanted};
use tokio::sync::Mutex;

pub(crate) const SYSTEM: &str = "provider";
/// How often the keys are read again for a token whose key is not known, at most.
const KEYS_AGAIN: Duration = Duration::from_secs(60);
/// How long those keys are used: as long as the description takes to have them too.
const KEYS_KEPT: Duration = Duration::from_secs(600);
/// The most bytes of the keys, as the store has them.
const MOST_KEYS: usize = 64 << 10;
/// A stranger can cause a failure as often as they like, so the log has a line for each reason this
/// often at most, and for so many reasons.
const LINE_EACH: Duration = Duration::from_secs(60);
const LINES: usize = 32;
/// The errors that a provider may answer an exchange with (RFC 6749, 5.2). Any other text it sends
/// is not repeated.
const ERRORS: [&str; 6] = ["invalid_request", "invalid_client", "invalid_grant", "unauthorized_client", "unsupported_grant_type", "invalid_scope"];

/// What a provider says of itself: its addresses, its keys, and what it offers.
pub(crate) struct Description;

impl System for Description {
    fn name(&self) -> &'static str {
        SYSTEM
    }

    /// `read`: the fields of its `provider_metadata`. Or `code` and `facts`: the diagnosis of why not.
    fn take(&self, _: Id, step: Json) -> Pin<Box<dyn Future<Output = Json> + Send + '_>> {
        Box::pin(async move {
            let text = |name: &str| step[name].as_str().unwrap_or_default().to_owned();
            described(&text("issuer"), text("ca")).await.map_or_else(|(code, facts)| json!({"code": code, "facts": facts}), |read| json!({"read": read}))
        })
    }
}

/// A diagnosis and its facts, but for the provider's name.
type Lacking = (&'static str, Json);

async fn described(issuer: &str, ca: String) -> Result<Json, Lacking> {
    let at = format!("{}/.well-known/openid-configuration", issuer.strip_suffix('/').unwrap_or(issuer));
    let unread = |why: String| ("R0601", json!({"url": at, "error": shown(&why)}));
    let client = client(ca).await.map_err(unread)?;
    let mut read = offered(issuer, &get(&client, &at).await.map_err(unread)?)?;
    let at = read["jwks_uri"].as_str().unwrap_or_default().to_owned();
    let keys = keys(&client, &at).await.map_err(|why| ("R0604", json!({"url": at, "error": shown(&why)})))?;
    read["jwks_sha256"] = json!(digest(&keys));
    read["jwks"] = json!(keys);
    Ok(read)
}

/// The SHA-256 of a text, in hex.
fn digest(text: &str) -> String {
    sha256(text.as_bytes()).iter().map(|b| format!("{b:02x}")).collect()
}

async fn client(ca: String) -> Result<Client, String> {
    Client::new((!ca.is_empty()).then_some(ca)).await
}

async fn get(client: &Client, at: &str) -> Result<Json, String> {
    let ask = Request::get(at).header(ACCEPT, "application/json").body(Bytes::new()).map_err(|_| "it is no address that can be asked")?;
    let answer = client.send(ask).await.map_err(|e| e.to_string())?;
    if answer.status() != StatusCode::OK {
        return Err(format!("it answered {}", answer.status().as_u16()));
    }
    serde_json::from_slice(answer.body()).map_err(|_| "its answer is not JSON".into())
}

/// The keys at an address, as they are kept.
async fn keys(client: &Client, at: &str) -> Result<String, String> {
    let keys = token::kept(&token::keys(&get(client, at).await?)?).to_string();
    if keys.len() > MOST_KEYS { Err(format!("its keys are longer than {MOST_KEYS} bytes")) } else { Ok(keys) }
}

/// A stranger's text for a diagnosis: no longer than a line or two, and nothing that does not show.
fn shown(text: &str) -> String {
    text.chars().filter(|c| !c.is_control()).take(300).collect()
}

/// Scheme, host and port. None: it is no address over TLS, or has a user or a fragment.
fn origin(url: &str) -> Option<(String, u16)> {
    let url: Uri = url.parse::<Url>().ok()?.as_str().parse().ok()?;
    Some((url.host()?.to_ascii_lowercase(), url.port_u16().unwrap_or(443)))
}

/// What of a provider's description is kept, once it is the declared one's and offers all that is
/// needed.
fn offered(issuer: &str, said: &Json) -> Result<Json, Lacking> {
    let lacks = |missing: String| Err(("R0603", json!({"missing": shown(&missing)})));
    // Byte for byte, as the tokens are compared too (OpenID Connect Discovery 1.0, 4.3).
    if said["issuer"] != issuer {
        return Err(("R0602", json!({"found": shown(said["issuer"].as_str().unwrap_or("nothing")), "declared": issuer})));
    }
    let own = origin(issuer);
    let address = |name: &str| said[name].as_str().filter(|url| own.is_some() && origin(url) == own);
    let has = |name: &str, one: &str| said[name].as_array().is_some_and(|all| all.iter().any(|x| x == one));
    for name in ["authorization_endpoint", "token_endpoint", "jwks_uri"] {
        if address(name).is_none() {
            return lacks(format!("a {name} at the issuer's own scheme, host and port"));
        }
    }
    if !has("response_types_supported", "code") {
        return lacks("the authorization code flow (response type code)".into());
    }
    // One that does not say is sent the challenge all the same, and ignores what it does not know.
    let says = said.get("code_challenge_methods_supported").is_some_and(|m| !m.is_null());
    if says && !has("code_challenge_methods_supported", "S256") {
        return lacks("the S256 code challenge method".into());
    }
    let algs = token::taken(&said["id_token_signing_alg_values_supported"]);
    if algs.is_empty() {
        return lacks(format!("an algorithm for its ID tokens among {}", token::names()));
    }
    let auth = "token_endpoint_auth_methods_supported";
    let token_auth = match (said.get(auth).is_none_or(Json::is_null) || has(auth, "client_secret_basic"), has(auth, "client_secret_post")) {
        (true, _) => "basic",
        (false, true) => "post",
        (false, false) => return lacks("client_secret_basic or client_secret_post at its token endpoint".into()),
    };
    let scopes: Vec<&str> = ["openid", "profile", "email"].into_iter().chain(Some("groups").filter(|g| has("scopes_supported", g))).collect();
    Ok(json!({
        "issuer": issuer,
        "authorization_endpoint": address("authorization_endpoint"),
        "token_endpoint": address("token_endpoint"),
        "jwks_uri": address("jwks_uri"),
        // Without it a person signs out at the gateways alone.
        "end_session_endpoint": address("end_session_endpoint").unwrap_or_default(),
        "token_auth": token_auth,
        "algs": algs,
        "scopes": scopes,
        "pkce": if says { "s256" } else { "unadvertised" },
    }))
}

/// Keys that were read for a token whose key the description does not have.
struct Again {
    from: String,
    at: Instant,
    /// None: they could not be read.
    keys: Option<Json>,
}

/// Exchanges that came to nothing, by what was told of them: when each was last in the log, and how
/// many there were since.
#[derive(Default)]
struct Failures(HashMap<String, (Instant, u64)>);

impl Failures {
    /// Counts one. Some: it goes into the log, and stands for so many before it that did not.
    fn count(&mut self, told: &str, now: Instant) -> Option<u64> {
        let over = |at: Instant| now.saturating_duration_since(at) >= LINE_EACH;
        if let Some((at, more)) = self.0.get_mut(told) {
            if !over(*at) {
                *more += 1;
                return None;
            }
            *at = now;
            return Some(std::mem::take(more));
        }
        if self.0.len() >= LINES {
            self.0.retain(|_, (at, _)| !over(*at));
        }
        (self.0.len() < LINES).then(|| {
            self.0.insert(told.to_owned(), (now, 0));
            0
        })
    }
}

/// Exchanges what a browser brought back from an identity provider for a sign-in of its person.
#[derive(Clone)]
pub struct Providers {
    control: Control,
    admission: Admission,
    secrets: Secrets,
    /// Who began to sign in, which admission counts.
    begun: Arc<std::sync::Mutex<Begun>>,
    failures: Arc<std::sync::Mutex<Failures>>,
    again: Arc<Mutex<Option<Again>>>,
}

/// The provider, what it said of itself, and where its browsers come back to.
struct Known {
    of: Seen,
    says: Seen,
    client_secret: (Id, u64),
    callback: String,
}

/// Why there is no sign-in: what the gateway is told, and what more the log has.
struct Refused {
    reason: Reason,
    told: String,
    logged: String,
}

fn refused(told: impl Into<String>) -> Refused {
    Refused { reason: Reason::ProviderRefused, told: told.into(), logged: String::new() }
}

impl Providers {
    pub fn new(control: Control, admission: Admission, secrets: Secrets) -> Providers {
        Providers { control, admission, secrets, begun: Arc::default(), failures: Arc::default(), again: Arc::default() }
    }

    /// Whoever calls it has judged that the node may ask for this gateway.
    pub async fn exchange(&self, ask: Exchange) -> Exchanged {
        match self.signed_in(&ask).await {
            Ok(id) => Exchanged::In(id),
            Err(Refused { reason, told, logged }) => {
                let before = self.failures.lock().unwrap_or_else(PoisonError::into_inner).count(&told, Instant::now());
                if let Some(before) = before {
                    let more = if logged.is_empty() { String::new() } else { format!(": {logged}") };
                    let before = if before == 0 { String::new() } else { format!(", as did {before} before it since the last such line") };
                    eprintln!("ngd: a sign-in by identity provider {} did not come about{before}: {told}{more}", id_text(ask.provider));
                }
                Exchanged::No(Fault { reason, detail: Some(Detail::new(&told)) })
            }
        }
    }

    async fn signed_in(&self, ask: &Exchange) -> Result<Id, Refused> {
        let unknown = |logged: String| Refused { logged, ..refused("the cluster has no such provider, or has not read its description yet") };
        let known = self.known(ask).await.map_err(&unknown)?.ok_or_else(|| unknown(String::new()))?;
        let client = client(known.of.text("ca").to_owned()).await.map_err(unknown)?;
        let token = self.token(&client, &known, ask).await?;
        let Person { subject, name, groups } = self.person(&client, &known, ask, &token).await?;
        let vouch = Vouch { provider: ask.provider, issuer: known.of.text("issuer").to_owned(), subject, name, groups };
        self.admission.sign_in_by(vouch, &self.begun).await.map_err(|no| match no.code {
            "P0205" | "Q0105" => Refused { logged: no.code.to_owned(), ..refused(no.message) },
            // The store's own words are for the log.
            code => Refused { reason: Reason::Internal, told: "the cluster could not keep the sign-in".into(), logged: format!("{code}: {}", no.message) },
        })
    }

    async fn known(&self, ask: &Exchange) -> Result<Option<Known>, String> {
        let read = |look: &ng_control::Look<'_>| {
            let live = |id| Ok::<_, String>(look.object(id)?.filter(Seen::live));
            let (Some(gateway), Some(of)) = (live(ask.gateway)?.filter(|g| g.kind == "gateway"), live(ask.provider)?.filter(|p| p.kind == "identity_provider")) else {
                return Ok(None);
            };
            let says = look.referring(of.id, "provider_metadata", "provider")?.into_iter().find(|m| m.text("issuer") == of.text("issuer"));
            let secret = look.refs(&of, "client_secret")?.to.into_iter().next();
            let version = secret.and_then(|(name, id)| Some((id, of.value("secret_versions")[&name].as_u64()?)));
            let host = gateway.text("sign_in_host");
            Ok(says.zip(version).filter(|_| !host.is_empty()).map(|(says, client_secret)| Known { of, says, client_secret, callback: format!("https://{host}{CALLBACK}") }))
        };
        self.control.read(read).await
    }

    /// The ID token that the provider gives for the code.
    async fn token(&self, client: &Client, known: &Known, ask: &Exchange) -> Result<String, Refused> {
        let ((secret, version), field) = (known.client_secret, known.of.text("client_secret_field").to_owned());
        let secrets = self.secrets.clone();
        let value = tokio::task::spawn_blocking(move || secrets.delivered(secret, version).ok()?.into_iter().find(|f| f.name == field).map(|f| f.value)).await;
        let value = value.ok().flatten().ok_or_else(|| refused("the cluster does not have the value of its client secret"))?;

        let (id, secret) = (form(known.of.text("client_id").as_bytes()), form(value.expose()));
        let mut body = format!(
            "grant_type=authorization_code&code={}&redirect_uri={}&code_verifier={}",
            form(ask.code.expose()),
            form(known.callback.as_bytes()),
            form(ask.verifier.expose())
        );
        let mut post = Request::post(known.says.text("token_endpoint")).header(ACCEPT, "application/json").header(CONTENT_TYPE, "application/x-www-form-urlencoded");
        if known.says.text("token_auth") == "post" {
            body.push_str(&format!("&client_id={id}&client_secret={secret}"));
        } else {
            let login = HeaderValue::from_str(&format!("Basic {}", base64(format!("{id}:{secret}").as_bytes())));
            post = post.header(AUTHORIZATION, login.map_err(|_| refused("its client secret cannot be sent"))?);
        }
        let post = post.body(Bytes::from(body)).map_err(|_| refused("its token endpoint is no address that can be asked"))?;
        let answer = client.send(post).await.map_err(|e| match e {
            Failed::Unreached(logged) => Refused { reason: Reason::ProviderUnreachable, told: "it could not be reached".into(), logged },
            Failed::Answered(logged) => Refused { logged, ..refused("its answer is not one that is taken") },
        })?;
        let mut said: Json = serde_json::from_slice(answer.body()).unwrap_or_default();
        if answer.status() != StatusCode::OK {
            let error = ERRORS.into_iter().find(|e| said["error"] == *e).map_or(String::new(), |e| format!(", {e}"));
            return Err(refused(format!("it refused the exchange: it answered {}{error}", answer.status().as_u16())));
        }
        if let Json::String(token) = said["id_token"].take() { Ok(token) } else { Err(refused("it gave no ID token")) }
    }

    /// Who the token is of. One whose key is not known has the keys read again.
    async fn person(&self, client: &Client, known: &Known, ask: &Exchange, id_token: &str) -> Result<Person, Refused> {
        let (of, says) = (&known.of, &known.says);
        let wanted = Wanted { issuer: of.text("issuer"), client: of.text("client_id"), nonce: ask.nonce.expose(), algs: says.value("algs"), name: of.text("name_claim") };
        let check = |set: &Json| token::check(id_token, &token::keys(set).unwrap_or_default(), &wanted);
        let refuse = |no| match no {
            No::Token(why) => refused(why),
            No::Key => refused("its token is signed with a key that it does not publish"),
        };
        match check(&serde_json::from_str(says.text("jwks")).unwrap_or_default()) {
            Err(No::Key) => {}
            known => return known.map_err(refuse),
        }
        // Whoever else has such a token waits for this one's keys.
        let mut again = self.again.lock().await;
        let from = says.text("jwks_uri");
        let mine = again.as_ref().filter(|a| a.from == from && a.at.elapsed() < KEYS_KEPT);
        match mine.and_then(|a| a.keys.as_ref()).map_or(Err(No::Key), check) {
            Err(No::Key) if mine.is_none_or(|a| a.at.elapsed() >= KEYS_AGAIN) => {}
            known => return known.map_err(refuse),
        }
        // Counted before it is asked, since the browser's time may be over before the answer comes.
        *again = Some(Again { from: from.to_owned(), at: Instant::now(), keys: None });
        let read = keys(client, from).await;
        let set = read.map_err(|logged| Refused { logged, ..refused("its keys could not be read again, for a token with a new one") })?;
        let set: Json = serde_json::from_str(&set).unwrap_or_default();
        let person = check(&set).map_err(refuse);
        if let Some(a) = again.as_mut() {
            a.keys = Some(set);
        }
        person
    }
}

/// As a form has it. All but what stays the same in every reading of one is written in hex.
fn form(value: &[u8]) -> String {
    let one = |b: &u8| if b.is_ascii_alphanumeric() || b"-._".contains(b) { char::from(*b).to_string() } else { format!("%{b:02X}") };
    value.iter().map(one).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    const ISSUER: &str = "https://id.test/realm";

    fn says() -> Json {
        json!({
            "issuer": ISSUER,
            "authorization_endpoint": "https://ID.test:443/realm/auth?a=b",
            "token_endpoint": "https://id.test/realm/token",
            "jwks_uri": "https://id.test/realm/keys",
            "end_session_endpoint": "https://id.test/realm/out",
            "response_types_supported": ["code", "id_token"],
            "id_token_signing_alg_values_supported": ["none", "HS256", "ES384", "RS256"],
            "code_challenge_methods_supported": ["plain", "S256"],
        })
    }

    fn but(changes: Json) -> Result<Json, Lacking> {
        let mut all = says();
        all.as_object_mut().unwrap().extend(changes.as_object().unwrap().clone());
        offered(ISSUER, &all)
    }

    #[test]
    fn a_provider_is_the_declared_one_and_offers_all_that_is_needed() {
        let read = but(json!({})).unwrap();
        assert_eq!((&read["algs"], &read["scopes"], &read["token_auth"]), (&json!(["RS256", "ES384"]), &json!(["openid", "profile", "email"]), &json!("basic")));
        let code = |changes: Json| but(changes).unwrap_err().0;
        for other in [json!("https://id.test/realm/"), json!("https://ID.test/realm"), json!([ISSUER]), Json::Null] {
            assert_eq!(code(json!({"issuer": other})), "R0602", "{other}");
        }
        for wrong in ["https://elsewhere.test/x", "https://id.test:8443/x", "http://id.test/x", "https://id.test@elsewhere.test/x", "https://id.test.elsewhere.test/x", "/x", ""] {
            for name in ["authorization_endpoint", "token_endpoint", "jwks_uri"] {
                assert_eq!(code(json!({name: wrong})), "R0603", "{name}: {wrong}");
            }
            assert_eq!(but(json!({"end_session_endpoint": wrong})).unwrap()["end_session_endpoint"], "");
        }
        for lacking in [
            json!({"response_types_supported": ["id_token"]}),
            json!({"code_challenge_methods_supported": ["plain"]}),
            json!({"code_challenge_methods_supported": []}),
            json!({"id_token_signing_alg_values_supported": ["none", "HS256", "ES512"]}),
            json!({"id_token_signing_alg_values_supported": null}),
            json!({"token_endpoint_auth_methods_supported": ["private_key_jwt"]}),
            json!({"token_endpoint_auth_methods_supported": []}),
        ] {
            assert_eq!(code(lacking.clone()), "R0603", "{lacking}");
        }
        assert_eq!(but(json!({"token_endpoint_auth_methods_supported": ["client_secret_post"]})).unwrap()["token_auth"], "post");
        assert_eq!(but(json!({"scopes_supported": ["openid", "groups"]})).unwrap()["scopes"], json!(["openid", "profile", "email", "groups"]));
        assert_eq!(but(json!({"code_challenge_methods_supported": null})).unwrap()["pkce"], "unadvertised");
    }

    #[test]
    fn a_value_in_a_form_stays_one_value() {
        assert_eq!(form("a&b=c +%é~".as_bytes()), "a%26b%3Dc%20%2B%25%C3%A9%7E");
    }
}
