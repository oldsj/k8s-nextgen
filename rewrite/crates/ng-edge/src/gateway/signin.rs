//! Signing a browser in by a code (ADR 0025), and what it shares with the other way in, an identity
//! provider ([`super::provider`]). R is a route's host, S the gateway's sign-in host.
//!
//! 1. A page load at R with no sign-in gets the start cookie on R, which holds the way back, and
//!    goes to the code page on S with a state. Anything but a page load gets 401.
//! 2. S gives the browser a cookie with a random value and shows the code made from it under the
//!    gateway's key. The code is in the page and nowhere else, and another browser at the same
//!    address is shown another. The page loads itself again every few seconds.
//!    A page for groups needs a provider's word, so S sends the browser on to the provider instead.
//!    One for anyone who is signed in has the provider beside the code, so one that is away keeps
//!    nobody out.
//! 3. Someone with a token admits the code, and the agent sends a live sign-in with it. The first
//!    browser whose value makes that code takes it, once: S's cookie then names the sign-in, so
//!    the next route needs no code, and the browser goes back to R with a ticket for a minute.
//! 4. R takes the ticket only from the browser that holds the start cookie it began with, so that
//!    no one can put their own sign-in in another's browser, and sets the sign-in cookie. That
//!    one names the sign-in and opens nothing once the sign-in has ended.
//!
//! The cookie comes with every request the browser sends to R, whichever page asked for it, and
//! `SameSite` holds back only those of another site: two hosts under one domain are one site. So
//! [`from_elsewhere`] looks at what the browser says of the page.
//!
//! No address comes from a request but the way back, which is a path and is only ever put after
//! `https://R`. Every value the browser carries is signed under the gateway's key for one use at
//! one host, with its end. None is secret from the browser that holds it.

use super::hex;
use super::limits::Rates;
use super::names::cookies;
use super::reply::{Reply, say, say_later, with};
use super::state::{Live, Page, Served, SignInHost, Site, Table, now_ms};
use hyper::header::{self, HeaderMap, HeaderValue};
use hyper::{Method, StatusCode, Uri};
use ng_crypto::{hmac_sha384, hmac_sha384_holds, random, sha256};
use ng_model::{CODE_LEN, CODE_LETTERS, Id};
use ng_nodeproto::v1::Who;
use std::net::IpAddr;
use std::sync::Arc;
use std::sync::atomic::Ordering;

/// Every path of the gateway's own begins so. An application behind a sign-in never sees them.
pub const OWN: &str = "/.nextgen/";
const CODE: &str = "/.nextgen/sign-in/code";
const PROVIDER: &str = "/.nextgen/sign-in/provider";
const DONE: &str = "/.nextgen/sign-in/done";
const OUT: &str = "/.nextgen/sign-out";

const START_COOKIE: &str = "__Host-nextgen-start";
const SIGN_IN_COOKIE: &str = "__Host-nextgen-sign-in";
pub(super) const BROWSER_COOKIE: &str = "__Host-nextgen-browser";

/// In seconds: a sign-in from its start; a browser's value, and so its code; a ticket.
pub(super) const START_FOR: i64 = 600;
const CODE_FOR: i64 = 300;
const TICKET_FOR: i64 = 60;
/// Seconds between the code page's own loads.
pub(super) const AGAIN: u32 = 5;
/// The most bytes of the way back, so that its cookie fits in what browsers keep, 4096.
const WAY_BACK: usize = 1500;

pub(super) const OVER_AGAIN: &str = "open the page you wanted again to start over";

/// What a signed value is good for. One made for another use, gateway, host or route opens
/// nothing here.
pub(super) struct For<'a> {
    pub by: &'a SignInHost,
    pub used: &'static str,
    /// The host it is given to.
    pub at: &'a str,
    pub route: Option<Id>,
}

impl For<'_> {
    /// Each part with its length, so that no two lists of parts are the same bytes.
    fn message(&self, text: &str) -> Vec<u8> {
        let (gateway, route) = (self.by.gateway.0, self.route.map_or([0; 16], |r| r.0));
        let mut m = Vec::new();
        for part in [b"nextgen sign-in v1", self.used.as_bytes(), &gateway, self.at.as_bytes(), &route, text.as_bytes()] {
            m.extend_from_slice(&(part.len() as u64).to_be_bytes());
            m.extend_from_slice(part);
        }
        m
    }

    /// `VERSION.END.VALUES.MAC`, under the newest key. None: there is no key.
    pub(super) fn sign(&self, ends: i64, values: &[&str]) -> Option<String> {
        let key = self.by.keys.first()?;
        let text = format!("{}.{ends}.{}", key.version, hex(values.join("\n").as_bytes()));
        let mac = hmac_sha384(key.key.expose(), &self.message(&text));
        Some(format!("{text}.{}", hex(&mac)))
    }

    /// The values, if it was made for this under a key held and has not ended.
    pub(super) fn open<const N: usize>(&self, signed: &str) -> Option<[String; N]> {
        let (text, mac) = signed.rsplit_once('.')?;
        let mut parts = text.split('.');
        let (version, ends, values) = (parts.next()?, parts.next()?, parts.next()?);
        let key = self.by.keys.iter().find(|k| k.version.to_string() == version)?;
        if !hmac_sha384_holds(key.key.expose(), &self.message(text), &unhex(mac)?) {
            return None;
        }
        let values = String::from_utf8(unhex(values)?).ok()?;
        let values: Vec<String> = values.split('\n').map(str::to_owned).collect();
        if ends.parse::<i64>().ok()? <= now_ms() / 1000 { None } else { values.try_into().ok() }
    }

    /// The first of the request's cookies of this name that opens to something wanted.
    pub(super) fn cookie<const N: usize, T>(&self, headers: &HeaderMap, name: &str, wanted: impl Fn([String; N]) -> Option<T>) -> Option<T> {
        cookies(headers, name).find_map(|c| wanted(self.open(c)?))
    }
}

fn unhex(text: &str) -> Option<Vec<u8>> {
    let (pairs, rest) = text.as_bytes().as_chunks::<2>();
    let digit = |b: u8| char::from(b).to_digit(16).and_then(|d| u8::try_from(d).ok());
    if !rest.is_empty() {
        return None;
    }
    pairs.iter().map(|[hi, lo]| Some(digit(*hi)? << 4 | digit(*lo)?)).collect()
}

/// Compares in a time that says nothing of where two texts differ.
fn same(key: &[u8], a: &[u8], b: &[u8]) -> bool {
    hmac_sha384_holds(key, a, &hmac_sha384(key, b))
}

/// The code of a browser's value under a key. Six bytes make a letter, so none is likelier than
/// another by one in 2^43.
fn code(key: &[u8], host: &str, value: &str) -> [u8; CODE_LEN] {
    let mac = hmac_sha384(key, format!("nextgen sign-in v1 code\n{host}\n{value}").as_bytes());
    let (sixes, _) = mac.as_chunks::<6>();
    let mut code = [0; CODE_LEN];
    for (letter, [a, b, c, d, e, f]) in code.iter_mut().zip(sixes) {
        let n = u64::from_be_bytes([0, 0, *a, *b, *c, *d, *e, *f]);
        *letter = CODE_LETTERS[(n % CODE_LETTERS.len() as u64) as usize];
    }
    code
}

pub(super) fn set(reply: Reply, name: &str, value: &str, seconds: i64) -> Reply {
    with(reply, header::SET_COOKIE, &format!("{name}={value}; Path=/; Secure; HttpOnly; SameSite=Lax; Max-Age={seconds}"))
}

pub(super) fn go_to(status: StatusCode, address: &str) -> Reply {
    with(say(status, "go on"), header::LOCATION, address)
}

pub(super) fn not_ready() -> Reply {
    say_later(StatusCode::SERVICE_UNAVAILABLE, AGAIN, "sign-in is not ready")
}

pub(super) fn only(allow: &str) -> Reply {
    with(say(StatusCode::METHOD_NOT_ALLOWED, "method not allowed"), header::ALLOW, allow)
}

fn text<'a>(headers: &'a HeaderMap, name: &str) -> Option<&'a str> {
    headers.get(name).map(|v| v.to_str().unwrap_or_default())
}

/// The one value of a name in the query.
pub(super) fn asked<'a>(uri: &'a Uri, name: &str) -> Option<&'a str> {
    let mut all = uri.query()?.split('&').filter_map(|q| q.strip_prefix(name)?.strip_prefix('='));
    all.next().filter(|_| all.next().is_none())
}

fn sign_in_cookie<'a>(by: &'a SignInHost, page: &'a Page) -> For<'a> {
    For { by, used: "sign-in", at: &page.host, route: Some(page.id) }
}

fn start_cookie<'a>(by: &'a SignInHost, page: &'a Page) -> For<'a> {
    For { by, used: "start", at: &page.host, route: Some(page.id) }
}

fn ticket<'a>(by: &'a SignInHost, page: &'a Page) -> For<'a> {
    For { by, used: "ticket", at: &page.host, route: Some(page.id) }
}

fn state(by: &SignInHost) -> For<'_> {
    For { by, used: "state", at: &by.host, route: None }
}

pub(super) fn browser(by: &SignInHost) -> For<'_> {
    For { by, used: "browser", at: &by.host, route: None }
}

/// The sign-in of this identity, while it lets its browser in.
fn live(table: &Table, id: &str) -> Option<Arc<Live>> {
    let id = Id(unhex(id)?.try_into().ok()?);
    table.live.get(&id).filter(|l| l.holds()).cloned()
}

/// Who a request to this route is from, by its sign-in cookie.
pub fn signed_in(table: &Table, by: &SignInHost, page: &Page, headers: &HeaderMap) -> Option<Arc<Live>> {
    sign_in_cookie(by, page).cookie(headers, SIGN_IN_COOKIE, |[id]| live(table, &id))
}

/// Whether the browser says that a page of another origin sent this request. An origin is scheme,
/// host and port; `null` is another. `asked_for` is the host as the request has it, so with the
/// port the browser dialed. With neither header it is no browser, or an old one.
pub fn from_elsewhere(asked_for: &HeaderValue, headers: &HeaderMap) -> bool {
    let bare = |host: &str| host.strip_suffix(":443").unwrap_or(host).to_ascii_lowercase();
    let mut origins = headers.get_all(header::ORIGIN).iter();
    let Some(origin) = origins.next() else {
        return headers.get_all("sec-fetch-site").iter().any(|s| s != "same-origin" && s != "none");
    };
    let from = origin.to_str().ok().and_then(|o| o.strip_prefix("https://")).map(bare);
    origins.next().is_some() || from.is_none() || from != asked_for.to_str().ok().map(bare)
}

/// A page and not a part of one: only a page is sent elsewhere to sign in.
fn page_load(method: &Method, headers: &HeaderMap) -> bool {
    *method == Method::GET
        && match text(headers, "sec-fetch-mode") {
            Some(mode) => mode == "navigate",
            None => text(headers, "accept").is_some_and(|a| a.contains("text/html")),
        }
}

/// The path to come back to. It begins with `/` and follows the route's own host, so it cannot
/// name another; a browser reads `\` as `/`, and none is let by.
fn way_back(uri: &Uri) -> &str {
    let path = uri.path_and_query().map_or("/", |p| p.as_str());
    let fits = path.starts_with('/') && !path.starts_with(OWN) && path.len() <= WAY_BACK;
    if fits && !path.contains('\\') { path } else { "/" }
}

/// Answers someone who is not signed in.
pub fn begin(by: &SignInHost, page: &Page, method: &Method, uri: &Uri, headers: &HeaderMap) -> Reply {
    if !page_load(method, headers) {
        return say(StatusCode::UNAUTHORIZED, &format!("sign in first: open https://{}/ in a browser", page.host));
    }
    let Ok(started) = random::<16>() else {
        return not_ready();
    };
    let (started, ends) = (hex(&started), now_ms() / 1000 + START_FOR);
    let known_by = hex(&sha256(started.as_bytes()));
    let cookie = start_cookie(by, page).sign(ends, &[&started, way_back(uri)]);
    let state = state(by).sign(ends, &[&hex(&page.id.0), &page.host, &known_by]);
    let (Some(cookie), Some(state)) = (cookie, state) else {
        return not_ready();
    };
    set(go_to(StatusCode::FOUND, &format!("https://{}{CODE}?state={state}", by.host)), START_COOKIE, &cookie, START_FOR)
}

pub(super) fn gone() -> Reply {
    say(StatusCode::BAD_REQUEST, "the page this sign-in began at is gone")
}

/// The page that a sign-in began at, by what its state says.
pub(super) fn page_of<'a>(site: &'a Site, route: &str, host: &str) -> Option<&'a Page> {
    match site.at(host) {
        Some(Served::Route(p)) if hex(&p.id.0) == route => Some(p),
        Some(Served::Route(_) | Served::SignIn(_)) | None => None,
    }
}

/// Whether a sign-in that a browser holds is taken to a page whether that lets it in or not. Else the
/// other way of signing in may: a provider's person is no member here, and a code's is in no group.
/// Someone who is in none of a page's groups is asked for again, since they may be in one by now.
fn serves(who: &Who, l: &Live) -> bool {
    match who {
        Who::Public | Who::SignedIn => true,
        Who::Members(_) => l.item.person.is_some(),
        Who::Groups(_) => who.lets_in(Some(&l.item)),
    }
}

/// Answers a request to the sign-in host: the code page, and the way to the provider.
pub fn at_sign_in_host(
    (table, site, by): (&Table, &Site, &SignInHost),
    rates: &Rates,
    peer: IpAddr,
    (method, uri, headers): (&Method, &Uri, &HeaderMap),
) -> Reply {
    if uri.path() != CODE && uri.path() != PROVIDER {
        return say(StatusCode::NOT_FOUND, "not found");
    }
    if *method != Method::GET {
        return only("GET");
    }
    let Some(newest) = by.keys.first() else {
        return not_ready();
    };
    if !rates.page(peer) {
        return too_many();
    }
    let opened = asked(uri, "state").and_then(|s| Some((s, state(by).open(s)?)));
    let Some((signed, [route, host, known_by])) = opened else {
        let words = format!("this address is not one the gateway gave, or it is more than 10 minutes old: {OVER_AGAIN}");
        return say(StatusCode::BAD_REQUEST, &words);
    };
    let Some(page) = page_of(site, &route, &host) else {
        return gone();
    };
    let Some(who) = page.life.who.borrow().clone() else {
        return gone();
    };
    // The provider is no way in to a page for members, and it is not asked for one.
    if uri.path() == PROVIDER && !matches!(*who, Who::Members(_)) {
        return super::provider::go(by, (page.id, &page.host), &known_by);
    }
    // A value whose sign-in has ended is as good as none: its code was used.
    let held = browser(by).cookie(headers, BROWSER_COOKIE, |[value, id]| {
        if id.is_empty() { Some((value, None)) } else { live(table, &id).filter(|l| serves(&who, l)).map(|l| (value, Some(l))) }
    });
    if let (Who::Groups(_), None | Some((_, None))) = (&*who, &held) {
        return super::provider::go(by, (page.id, &page.host), &known_by);
    }
    let now = now_ms();
    let (value, is_new) = match held {
        Some((_, Some(l))) => return hand_over(by, page, &known_by, &l),
        Some((value, None)) => match take(table, by, &value) {
            Some(l) => {
                let Some(cookie) = browser(by).sign(l.item.ends_ms / 1000, &[&value, &hex(&l.item.id.0)]) else {
                    return not_ready();
                };
                eprintln!("ng-edge: sign-in {} taken by the browser that showed its code, at {}", hex(&l.item.id.0), by.host);
                return set(hand_over(by, page, &known_by, &l), BROWSER_COOKIE, &cookie, (l.item.ends_ms - now) / 1000);
            }
            None => (value, false),
        },
        None if !rates.code() => {
            return say_later(StatusCode::SERVICE_UNAVAILABLE, AGAIN, "sign-in is busy; load this page again in a few seconds");
        }
        None => match random::<16>() {
            Ok(v) => (hex(&v), true),
            Err(_) => return not_ready(),
        },
    };
    let shown = String::from_utf8_lossy(&code(newest.key.expose(), &by.host, &value)).into_owned();
    let provider = (by.provider.is_some() && matches!(*who, Who::SignedIn)).then_some(signed);
    let mut reply = with(
        say(StatusCode::OK, &code_page(&page.host, &shown, provider)),
        header::CONTENT_SECURITY_POLICY,
        "default-src 'none'; frame-ancestors 'none'",
    );
    reply.headers_mut().insert(header::CONTENT_TYPE, HeaderValue::from_static("text/html; charset=utf-8"));
    if is_new {
        let Some(cookie) = browser(by).sign(now / 1000 + CODE_FOR, &[&value, ""]) else {
            return not_ready();
        };
        reply = set(reply, BROWSER_COOKIE, &cookie, CODE_FOR);
    }
    reply
}

/// The sign-in admitted by this browser's code, now used. Every code that could be is compared.
fn take(table: &Table, by: &SignInHost, value: &str) -> Option<Arc<Live>> {
    let now = now_ms();
    let mut found = None;
    for key in &by.keys {
        let mine = code(key.key.expose(), &by.host, value);
        for l in table.live.values().filter(|l| l.holds()) {
            if let Some(admitted) = l.item.code.as_ref().filter(|c| now < c.ends_ms)
                && same(key.key.expose(), admitted.code.expose(), &mine)
                && !l.fate.taken.load(Ordering::Relaxed)
            {
                found = Some(l.clone());
            }
        }
    }
    found.filter(|l| !l.fate.taken.swap(true, Ordering::Relaxed))
}

/// Sends the browser back to its route with a ticket.
pub(super) fn hand_over(by: &SignInHost, page: &Page, known_by: &str, l: &Live) -> Reply {
    match ticket(by, page).sign(now_ms() / 1000 + TICKET_FOR, &[known_by, &hex(&l.item.id.0)]) {
        Some(t) => go_to(StatusCode::SEE_OTHER, &format!("https://{}{DONE}?ticket={t}", page.host)),
        None => not_ready(),
    }
}

pub(super) fn too_many() -> Reply {
    let words = "too many sign-in pages from your address; load this one again in a few seconds";
    say_later(StatusCode::TOO_MANY_REQUESTS, AGAIN, words)
}

/// The host is a checked name, the code is of our letters, and the state is of digits and dots: none
/// needs escaping. `provider`: the state to go to the identity provider with, if that is a way in.
fn code_page(host: &str, code: &str, provider: Option<&str>) -> String {
    let other = provider.map_or_else(String::new, |state| {
        format!("<p><a id=\"provider\" href=\"{PROVIDER}?state={state}\">Sign in with the identity provider</a>, or by a code:</p>\n")
    });
    format!(
        "<!doctype html>\n<html lang=\"en\"><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width\">\
<meta http-equiv=\"refresh\" content=\"{AGAIN}\"><title>Sign in to {host}</title></head>\n<body>\n\
<h1>Sign in to {host}</h1>\n{other}<p>This browser's code is</p>\n<p><strong id=\"code\">{code}</strong></p>\n\
<p>Someone who holds a token for this cluster admits it with:</p>\n<pre>nextgen sign-in admit {code}</pre>\n\
<p>Admit only a code you see in your own browser: whoever's browser shows it is let in as you.</p>\n\
<p>This page loads itself again every {AGAIN} seconds, and goes on to {host} once the code is admitted. \
The code lasts five minutes; after that this page shows a new one.</p>\n</body></html>"
    )
}

/// Answers someone who is signed in and is not one that the route lets in. Which groups it lets in is
/// not told. What the provider says of someone may have changed since, so on a route for groups the
/// next page load signs them in again.
pub fn not_let_in(who: &Who, page: &Page) -> Reply {
    let no = format!("you are signed in, and {} does not let you in", page.host);
    match who {
        Who::Groups(_) => set(say(StatusCode::FORBIDDEN, &format!("{no}. Loading it again signs you in again")), SIGN_IN_COOKIE, "", 0),
        Who::Public | Who::SignedIn | Who::Members(_) => {
            say(StatusCode::FORBIDDEN, &format!("{no}: to come as someone else, open https://{}{OUT} first", page.host))
        }
    }
}

/// Answers a request to one of the gateway's own paths on a route's host.
pub fn at_route(
    (table, by, page): (&Table, &SignInHost, &Page),
    (method, uri, headers): (&Method, &Uri, &HeaderMap),
    elsewhere: bool,
    ended: impl Fn(&Live),
) -> Reply {
    match uri.path() {
        DONE => done(table, by, page, method, uri, headers),
        OUT if elsewhere => say(StatusCode::FORBIDDEN, "sign-out is asked for from this host itself"),
        OUT => sign_out(table, by, page, method, headers, ended),
        _ => say(StatusCode::NOT_FOUND, "not found"),
    }
}

/// The ticket becomes the sign-in cookie.
fn done(table: &Table, by: &SignInHost, page: &Page, method: &Method, uri: &Uri, headers: &HeaderMap) -> Reply {
    if *method != Method::GET {
        return only("GET");
    }
    let Some([known_by, id]) = asked(uri, "ticket").and_then(|t| ticket(by, page).open(t)) else {
        let words = format!("this address is not for this host, or it is more than a minute old: {OVER_AGAIN}");
        return say(StatusCode::BAD_REQUEST, &words);
    };
    let back = start_cookie(by, page)
        .cookie(headers, START_COOKIE, |[started, back]| (hex(&sha256(started.as_bytes())) == known_by).then_some(back));
    let Some(back) = back else {
        // The second of two tabs finds the first one's sign-in there.
        if signed_in(table, by, page, headers).is_some() {
            return go_to(StatusCode::SEE_OTHER, &format!("https://{}/", page.host));
        }
        return say(StatusCode::BAD_REQUEST, &format!("this sign-in was not begun in this browser: {OVER_AGAIN}"));
    };
    let Some(l) = live(table, &id) else {
        return set(say(StatusCode::BAD_REQUEST, &format!("this sign-in has ended: {OVER_AGAIN}")), START_COOKIE, "", 0);
    };
    let Some(cookie) = sign_in_cookie(by, page).sign(l.item.ends_ms / 1000, &[&id]) else {
        return not_ready();
    };
    let reply = go_to(StatusCode::SEE_OTHER, &format!("https://{}{back}", page.host));
    let reply = set(reply, SIGN_IN_COOKIE, &cookie, (l.item.ends_ms - now_ms()) / 1000);
    set(reply, START_COOKIE, "", 0)
}

/// Ends the sign-in, here at once and by the control plane everywhere.
fn sign_out(table: &Table, by: &SignInHost, page: &Page, method: &Method, headers: &HeaderMap, ended: impl Fn(&Live)) -> Reply {
    if *method != Method::GET && *method != Method::POST {
        return only("GET, POST");
    }
    let mut words = "signed out, here and at every other page this sign-in opened".to_owned();
    if let Some(l) = signed_in(table, by, page, headers) {
        ended(&l);
        if l.item.vouched.is_some() {
            words.push_str(".\nYou may still be signed in at the identity provider, which then lets you in again without asking");
            if let Some(out) = by.provider.as_ref().and_then(|p| p.end_session.as_ref()) {
                words.push_str(&format!(". To sign out there: {out}"));
            }
        }
    }
    set(say(StatusCode::OK, &words), SIGN_IN_COOKIE, "", 0)
}

#[cfg(test)]
mod tests {
    use super::*;
    use ng_nodeproto::v1::SignInKey;

    fn host(versions: &[u64]) -> SignInHost {
        let key =
            |v: &u64| SignInKey { version: *v, key: ng_nodeproto::bounded::Secret::new(vec![*v as u8; 32]).expect("32 bytes") };
        SignInHost::for_test("in.test", versions.iter().map(key).collect())
    }

    #[test]
    fn a_signed_value_opens_only_what_it_was_made_for() {
        let (old, new, other) = (host(&[1]), host(&[2, 1]), host(&[3]));
        let ends = now_ms() / 1000 + 60;
        let made = |by, used, at, route| For { by, used, at, route };
        let signed = made(&old, "ticket", "a.test", Some(Id([1; 16]))).sign(ends, &["x", "y;,\" z"]).expect("a key");
        let opened = |f: For<'_>, s: &str| f.open::<2>(s);
        let right = Some(["x".to_owned(), "y;,\" z".to_owned()]);
        assert_eq!(opened(made(&old, "ticket", "a.test", Some(Id([1; 16]))), &signed), right);
        assert_eq!(opened(made(&new, "ticket", "a.test", Some(Id([1; 16]))), &signed), right, "a key that is not the newest");
        for wrong in [
            made(&other, "ticket", "a.test", Some(Id([1; 16]))),
            made(&old, "sign-in", "a.test", Some(Id([1; 16]))),
            made(&old, "ticket", "b.test", Some(Id([1; 16]))),
            made(&old, "ticket", "a.test", Some(Id([2; 16]))),
            made(&old, "ticket", "a.test", None),
        ] {
            assert_eq!(opened(wrong, &signed), None);
        }
        let past = made(&old, "ticket", "a.test", None).sign(now_ms() / 1000, &["x", "y"]).expect("a key");
        assert_eq!(opened(made(&old, "ticket", "a.test", None), &past), None);
        let later = signed.replacen(&ends.to_string(), &(ends + 60).to_string(), 1);
        for wrong in [later.as_str(), &signed[..signed.len() - 1], &signed[..signed.len() - 2], "", "...", "1.2.3", "1.2.3.4"] {
            assert_eq!(opened(made(&old, "ticket", "a.test", Some(Id([1; 16]))), wrong), None, "{wrong}");
        }
    }

    #[test]
    fn a_code_is_of_its_browser_key_and_host() {
        let c = code(&[1; 32], "in.test", "v");
        assert!(c.iter().all(|l| CODE_LETTERS.contains(l)), "{c:?}");
        for other in [code(&[1; 32], "in.test", "w"), code(&[2; 32], "in.test", "v"), code(&[1; 32], "on.test", "v")] {
            assert_ne!(c, other);
        }
    }

    #[test]
    fn the_way_back_stays_on_its_host() {
        let back = |s: &str| way_back(&s.parse::<Uri>().expect("a target")).to_owned();
        assert_eq!(back("/a/b?c=//d"), "/a/b?c=//d");
        assert_eq!(back("//evil.test/"), "//evil.test/", "after https://R it is a path");
        for own in ["/\\evil.test", "/.nextgen/sign-out"] {
            assert_eq!(back(own), "/");
        }
        assert_eq!(back(&format!("/{}", "a".repeat(WAY_BACK))), "/");
    }
}
