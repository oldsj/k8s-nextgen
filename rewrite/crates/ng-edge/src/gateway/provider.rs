//! Signing a browser in by an identity provider (ADR 0025; OpenID Connect Core 1.0, 3.1), beside the
//! code of [`super::signin`]. S is the gateway's sign-in host.
//!
//! 1. S gives the browser a cookie with a new random value, and sends it to the provider with a state
//!    that holds the value's hash and the page it wants, signed under the gateway's key. The nonce and
//!    the verifier of the PKCE challenge are made from the value under that key, so neither is in an
//!    address or on the browser's disk.
//! 2. The provider sends the browser back to S with a code. S takes it with a state of its own, from
//!    the browser that holds the value, and once.
//! 3. The control plane exchanges the code, since a gateway has no client secret. It checks the token,
//!    makes the sign-in and says which it is; who that is of comes with the set, as every sign-in does.
//! 4. The browser goes on to its page as after a code, with a ticket for the browser that began there.
//!
//! The one address it sends a browser to outside is the control plane's, at the issuer's own origin.
//! Nothing that a browser brought back is repeated to it or written in a log.

use super::hex;
use super::reply::{Reply, say, say_later};
use super::signin::{
    AGAIN, For, OVER_AGAIN, START_FOR, asked, browser, gone, hand_over, not_ready, only, page_of, set,
};
use super::state::{SignInHost, Table, now_ms};
use hyper::header::HeaderMap;
use hyper::{Method, StatusCode, Uri};
use ng_crypto::{base64, hmac_sha384, random, sha256};
use ng_model::{CALLBACK, Id};
use ng_nodeproto::bounded::Secret;
use ng_nodeproto::v1::{Exchange, Fault, Reason, SignInKey};
use std::collections::{HashSet, VecDeque};
use std::sync::{Mutex, PoisonError};

const COOKIE: &str = "__Host-nextgen-provider";
/// How many states that came back are kept, the newest.
const USED: usize = 10_000;

/// The states that came back with a code, and the order they came in. One is good once. Anyone can bring
/// back as many as they like, so the oldest goes for a new one and nobody is refused for want of room. One
/// that is gone is good again for the browser that it was made for, and the provider refuses its code.
#[derive(Default)]
pub struct Used(Mutex<(HashSet<String>, VecDeque<String>)>);

impl Used {
    /// Whether this one came for the first time, as far as is known.
    fn once(&self, state: &str) -> bool {
        let mut used = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        let (all, order) = &mut *used;
        if !all.insert(state.to_owned()) {
            return false;
        }
        order.push_back(state.to_owned());
        if order.len() > USED
            && let Some(oldest) = order.pop_front()
        {
            all.remove(&oldest);
        }
        true
    }
}

/// What a browser came back with, and the page that it wants.
#[derive(Debug)]
pub struct Back {
    pub ask: Exchange,
    value: String,
    route: String,
    host: String,
    known_by: String,
}

/// What the browser holds.
fn held(by: &SignInHost) -> For<'_> {
    For { by, used: "provider", at: &by.host, route: None }
}

/// What the provider gives back.
fn state(by: &SignInHost) -> For<'_> {
    For { by, used: "provider-state", at: &by.host, route: None }
}

/// Made of a browser's value, by whoever has the key. 96 letters.
fn made(key: &SignInKey, what: &str, value: &str) -> String {
    hex(&hmac_sha384(key.key.expose(), format!("nextgen sign-in v1 {what}\n{value}").as_bytes()))
}

fn verifier(key: &SignInKey, value: &str) -> String {
    made(key, "verifier", value)
}

fn nonce(key: &SignInKey, value: &str) -> String {
    made(key, "nonce", value)[..64].to_owned()
}

/// A value in a query. All but what is the same in every reading of one is written in hex.
fn encoded(value: &str) -> String {
    let one =
        |b: u8| if b.is_ascii_alphanumeric() || b"-._".contains(&b) { char::from(b).to_string() } else { format!("%{b:02X}") };
    value.bytes().map(one).collect()
}

fn decoded(value: &str) -> Option<Vec<u8>> {
    let mut rest = value.as_bytes();
    let mut out = Vec::new();
    while let [first, after @ ..] = rest {
        let (byte, after) = match (first, after) {
            (b'%', [hi, lo, after @ ..]) => {
                let digit = |b: &u8| char::from(*b).to_digit(16);
                (u8::try_from(digit(hi)? << 4 | digit(lo)?).ok()?, after)
            }
            (b'%', _) => return None,
            (b'+', _) => (b' ', after),
            (_, _) => (*first, after),
        };
        out.push(byte);
        rest = after;
    }
    Some(out)
}

/// Sends a browser to the provider, for a page that it began at with `known_by`.
pub fn go(by: &SignInHost, (route, host): (Id, &str), known_by: &str) -> Reply {
    let Some(provider) = &by.provider else {
        return say_later(StatusCode::SERVICE_UNAVAILABLE, AGAIN, "sign-in by the identity provider is not ready");
    };
    let (Some(key), Ok(value)) = (by.keys.first(), random::<16>()) else {
        return not_ready();
    };
    let (value, ends) = (hex(&value), now_ms() / 1000 + START_FOR);
    let bound = hex(&sha256(value.as_bytes()));
    let state = state(by).sign(ends, &[&bound, &hex(&route.0), host, known_by]);
    let (Some(cookie), Some(state)) = (held(by).sign(ends, &[&value]), state) else {
        return not_ready();
    };
    // In base64 for addresses, with nothing at the end (RFC 7636, 4.2).
    let challenge = base64(&sha256(verifier(key, &value).as_bytes())).replace('+', "-").replace('/', "_").replace('=', "");
    let query = [
        ("response_type", "code"),
        ("client_id", &provider.client),
        ("redirect_uri", &format!("https://{}{CALLBACK}", by.host)),
        ("scope", &provider.scopes.join(" ")),
        ("state", &state),
        ("nonce", &nonce(key, &value)),
        ("code_challenge", &challenge),
        ("code_challenge_method", "S256"),
    ];
    let query = query.map(|(name, value)| format!("{name}={}", encoded(value))).join("&");
    let at = provider.authorize.as_str();
    let to = format!("{at}{}{query}", if at.contains('?') { '&' } else { '?' });
    set(super::signin::go_to(StatusCode::FOUND, &to), COOKIE, &cookie, START_FOR)
}

/// What a browser brought back, once it is known to be this browser's answer to what S asked for it,
/// and the first one.
pub fn back(by: &SignInHost, used: &Used, (method, uri, headers): (&Method, &Uri, &HeaderMap)) -> Result<Back, Reply> {
    if *method != Method::GET {
        return Err(only("GET"));
    }
    let no = |status, words: &str| Err(set(say(status, &format!("{words}: {OVER_AGAIN}")), COOKIE, "", 0));
    let opened = asked(uri, "state").and_then(|s| Some((s, state(by).open::<4>(s)?)));
    // Its cookie stays, since whoever made up this address may have done so for a browser that is on its way.
    let Some((signed, [bound, route, host, known_by])) = opened else {
        let words = format!("this address is not one the gateway asked for, or it is more than 10 minutes old: {OVER_AGAIN}");
        return Err(say(StatusCode::BAD_REQUEST, &words));
    };
    let value =
        held(by).cookie(headers, COOKIE, |[value]: [String; 1]| (hex(&sha256(value.as_bytes())) == bound).then_some(value));
    let Some(value) = value else {
        return Err(say(StatusCode::BAD_REQUEST, &format!("this sign-in was not begun in this browser: {OVER_AGAIN}")));
    };
    let code = asked(uri, "code").and_then(decoded).and_then(Secret::new).filter(|_| asked(uri, "error").is_none());
    let Some(code) = code else {
        return no(StatusCode::FORBIDDEN, "the identity provider did not sign you in");
    };
    if !used.once(&bound) {
        return no(StatusCode::BAD_REQUEST, "this sign-in came back once already");
    }
    // The key that it went away under, since there may be a newer one.
    let key = by.keys.iter().find(|k| signed.split('.').next() == Some(&k.version.to_string()));
    let (Some(provider), Some(key)) = (&by.provider, key) else {
        return no(StatusCode::SERVICE_UNAVAILABLE, "sign-in by the identity provider is not ready");
    };
    let made = |text: String| text.into_bytes();
    let (Some(verifier), Some(nonce)) = (Secret::new(made(verifier(key, &value))), Secret::new(made(nonce(key, &value)))) else {
        return no(StatusCode::INTERNAL_SERVER_ERROR, "the gateway could not go on");
    };
    // The feed numbers it.
    let ask = Exchange { ask: 0, gateway: by.gateway, provider: provider.id, code, verifier, nonce };
    Ok(Back { ask, value, route, host, known_by })
}

/// Sends the browser on to its page, once the sign-in that was made for it is here. None: it is not
/// yet.
pub fn on(table: &Table, gateway: Id, back: &Back, id: Id) -> Option<Reply> {
    let l = table.live.get(&id).filter(|l| l.holds() && l.item.vouched.is_some() && l.item.code.is_none())?;
    let site = table.gateways.get(&gateway)?;
    let by = site.sign_in.as_ref()?;
    let Some(page) = page_of(site, &back.route, &back.host) else {
        return Some(gone());
    };
    let Some(cookie) = browser(by).sign(l.item.ends_ms / 1000, &[&back.value, &hex(&id.0)]) else {
        return Some(not_ready());
    };
    eprintln!("ng-edge: sign-in {} by the identity provider, at {}", hex(&id.0), by.host);
    let reply = hand_over(by, page, &back.known_by, l);
    let reply = set(reply, super::signin::BROWSER_COOKIE, &cookie, (l.item.ends_ms - now_ms()) / 1000);
    Some(set(reply, COOKIE, "", 0))
}

/// Answers a browser whose code came to nothing.
pub fn refused(fault: Option<&Fault>) -> Reply {
    let why = fault.and_then(|f| f.detail.as_ref()).map(|d| format!(": {d}")).unwrap_or_default();
    let refused = fault.is_some_and(|f| f.reason == Reason::ProviderRefused);
    let reply = if refused {
        say(StatusCode::FORBIDDEN, &format!("you could not be signed in by the identity provider{why}.\n{OVER_AGAIN}"))
    } else {
        say_later(
            StatusCode::SERVICE_UNAVAILABLE,
            AGAIN,
            &format!("the identity provider could not be asked just now{why}.\n{OVER_AGAIN}"),
        )
    };
    set(reply, COOKIE, "", 0)
}

#[cfg(test)]
mod tests {
    use super::*;
    use hyper::header;
    use ng_nodeproto::v1::Provider;
    use std::collections::HashMap;

    fn sign_in(versions: &[u64]) -> SignInHost {
        let key = |v: &u64| SignInKey { version: *v, key: Secret::new(vec![*v as u8; 32]).expect("32 bytes") };
        let provider = Provider {
            id: Id([7; 16]),
            authorize: "https://id.test/auth?a=b".parse().expect("a URL"),
            client: "gate way".into(),
            scopes: vec!["openid".into(), "groups".into()],
            pkce: true,
            end_session: None,
        };
        let mut by = SignInHost::for_test("in.test", versions.iter().map(key).collect());
        by.provider = Some(provider);
        by
    }

    /// The query that a browser is sent off with, and the cookie it is given.
    fn sent(by: &SignInHost) -> (HashMap<String, String>, HeaderMap) {
        let reply = go(by, (Id([3; 16]), "page.test"), "kb");
        let to = reply.headers()[header::LOCATION].to_str().expect("text").to_owned();
        assert!(to.starts_with("https://id.test/auth?a=b&response_type=code&"), "{to}");
        let query = to.split_once('?').expect("a query").1.split('&').map(|q| {
            let (name, value) = q.split_once('=').expect("a value");
            (name.to_owned(), String::from_utf8(decoded(value).expect("a value")).expect("text"))
        });
        let cookie = reply.headers()[header::SET_COOKIE].to_str().expect("text").split(';').next().expect("a cookie").to_owned();
        (query.collect(), HeaderMap::from_iter([(header::COOKIE, cookie.parse().expect("a header"))]))
    }

    fn came(by: &SignInHost, used: &Used, query: &str, cookies: &HeaderMap) -> Result<Back, StatusCode> {
        let uri = format!("{CALLBACK}?{query}").parse().expect("a target");
        back(by, used, (&Method::GET, &uri, cookies)).map_err(|r| r.status())
    }

    #[test]
    fn what_comes_back_is_this_browsers_own_and_the_first() {
        let (by, used) = (sign_in(&[1]), Used::default());
        let (asked, cookies) = sent(&by);
        let query = format!("code=a%2Fb&state={}", asked["state"]);
        let (other, others) = sent(&by);
        assert_ne!((&asked["nonce"], &asked["code_challenge"]), (&other["nonce"], &other["code_challenge"]));

        assert_eq!(came(&by, &used, &query, &others).unwrap_err(), StatusCode::BAD_REQUEST, "the state of another browser");
        assert_eq!(came(&by, &used, &query, &HeaderMap::new()).unwrap_err(), StatusCode::BAD_REQUEST, "a browser with none");
        for wrong in ["code=a", "code=a&state=", "code=a&state=1.2.3.4", &format!("{query}&state={}", asked["state"])] {
            assert_eq!(came(&by, &used, wrong, &cookies).unwrap_err(), StatusCode::BAD_REQUEST, "{wrong}");
        }
        // A key that is another gateway's, or gone.
        assert_eq!(came(&sign_in(&[2]), &used, &query, &cookies).unwrap_err(), StatusCode::BAD_REQUEST);

        // None of these used it up. A key that is newer changes nothing for who is on the way.
        let b = came(&sign_in(&[2, 1]), &used, &query, &cookies).expect("the browser it was made for");
        assert_eq!((&b.route, b.host.as_str(), b.known_by.as_str()), (&hex(&[3; 16]), "page.test", "kb"));
        assert_eq!((b.ask.code.expose(), b.ask.nonce.expose()), (&b"a/b"[..], asked["nonce"].as_bytes()));
        let challenge = base64(&sha256(b.ask.verifier.expose())).replace('+', "-").replace('/', "_").replace('=', "");
        assert_eq!(asked["code_challenge"], challenge);
        assert!(!asked.values().any(|v| v.as_bytes() == b.ask.verifier.expose()), "the verifier is in the address");
        assert_eq!(came(&by, &used, &query, &cookies).unwrap_err(), StatusCode::BAD_REQUEST, "a second time");

        assert_eq!((asked["redirect_uri"].as_str(), asked["scope"].as_str()), ("https://in.test/.nextgen/sign-in/callback", "openid groups"));
        assert_eq!((asked["client_id"].as_str(), asked["code_challenge_method"].as_str()), ("gate way", "S256"));
    }

    #[test]
    fn no_number_of_others_keeps_a_browser_from_coming_back_once() {
        let (by, used) = (sign_in(&[1]), Used::default());
        let (asked, cookies) = sent(&by);
        let query = format!("code=a&state={}", asked["state"]);
        for n in 0..USED {
            assert!(used.once(&n.to_string()));
        }
        assert_eq!(came(&by, &used, &format!("error=x&state={}", asked["state"]), &cookies).unwrap_err(), StatusCode::FORBIDDEN);
        assert!(!used.once("0"), "what came with no code took a place");
        assert!(came(&by, &used, &query, &cookies).is_ok(), "all the places are taken");
        assert_eq!(came(&by, &used, &query, &cookies).unwrap_err(), StatusCode::BAD_REQUEST, "a second time");
        assert_eq!(used.0.lock().expect("the states").0.len(), USED);
        assert!(used.once("0") && !used.once("2"), "another than the oldest went");
    }

    #[test]
    fn a_provider_that_says_no_signs_nobody_in() {
        let by = sign_in(&[1]);
        for said in ["error=access_denied", "error=x&code=a", "code=", "code=%zz", "code=a&code=b", &format!("code={}", "a".repeat(4097))] {
            let (asked, cookies) = sent(&by);
            let query = format!("{said}&state={}", asked["state"]);
            assert_eq!(came(&by, &Used::default(), &query, &cookies).unwrap_err(), StatusCode::FORBIDDEN, "{said}");
        }
    }
}
