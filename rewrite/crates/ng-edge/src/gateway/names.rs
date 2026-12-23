//! Header names an application must not take from a stranger, and what else is taken out of a
//! request and an answer on their way through.
//!
//! No list of the headers applications trust can be whole. An application behind the gateway
//! should trust those under `X-Nextgen-` and no others: every one of these is the gateway's.

use hyper::HeaderMap;
use hyper::header::{self, HeaderName, HeaderValue};

/// Who is signed in, for the application: a name to show, the person's identity, and the host
/// that vouches for it.
pub const USER: HeaderName = HeaderName::from_static("x-nextgen-user");
pub const SUBJECT: HeaderName = HeaderName::from_static("x-nextgen-subject");
pub const ISSUER: HeaderName = HeaderName::from_static("x-nextgen-issuer");

/// The start of the name of every cookie of the gateway's own. Browsers hold such a cookie to
/// one host, `Secure` and the path `/` (RFC 6265bis, `__Host-`).
pub const COOKIES: &str = "__Host-nextgen-";

/// Taken out by the start of the name: our own, and the families that proxies and sign-in
/// services set for what stands behind them.
const TRUSTED_FAMILIES: [&str; 16] = [
    "x-nextgen-",
    "x-forwarded-",
    "x-auth-request-",
    "x-remote-",
    "x-webauth-",
    "x-authentik-",
    "x-authenticated-",
    "x-pomerium-",
    "x-vouch-",
    "x-goog-authenticated-user-",
    "x-ms-client-principal",
    "x-amzn-oidc-",
    "x-ssl-client-",
    "ssl-client-",
    "cf-access-",
    "tailscale-",
];

/// Taken out by the whole name: a person's, then the sender's address, then the address asked for.
const TRUSTED: [&str; 22] = [
    "remote-user",
    "remote-email",
    "remote-groups",
    "remote-name",
    "x-auth-user",
    "x-auth-username",
    "x-auth-email",
    "x-auth-name",
    "x-auth-groups",
    "x-auth-roles",
    "x-proxy-user",
    "x-client-cert",
    "x-client-verify",
    "x-client-dn",
    "forwarded",
    "x-real-ip",
    "x-client-ip",
    "x-cluster-client-ip",
    "true-client-ip",
    "cf-connecting-ip",
    "x-original-url",
    "x-rewrite-url",
];

/// About one connection and not the message (RFC 9110, 7.6.1). The library writes the framing
/// anew; `expect` is answered here.
const ONE_HOP: [&str; 10] = [
    "connection",
    "proxy-connection",
    "proxy-authenticate",
    "proxy-authorization",
    "keep-alive",
    "te",
    "trailer",
    "transfer-encoding",
    "upgrade",
    "expect",
];

/// Headers that say where a request ends, whom it is for or that it leaves HTTP.
const FRAMING: [&str; 6] = ["host", "content-length", "transfer-encoding", "connection", "upgrade", "http2-settings"];

/// A byte of a name as the most forgiving reader takes it. A server that hands headers on as
/// variables turns every other character than a letter or a digit into one, so `X_Nextgen_User`,
/// `X.Nextgen.User` and `X-Nextgen-User` are one name there.
fn folded(b: u8) -> u8 {
    if b.is_ascii_alphanumeric() { b.to_ascii_lowercase() } else { b'-' }
}

fn folds_to(name: &str, known: &str) -> bool {
    name.len() == known.len() && starts(name, known)
}

fn starts(name: &str, known: &str) -> bool {
    name.len() >= known.len() && name.bytes().zip(known.bytes()).all(|(a, b)| folded(a) == b)
}

/// Whether some application would take it for the gateway's word.
pub fn trusted(name: &str) -> bool {
    TRUSTED_FAMILIES.iter().any(|f| starts(name, f)) || TRUSTED.iter().any(|t| folds_to(name, t))
}

/// Whether a forgiving reader would take it for a header that frames the request, which the
/// gateway did not read as one.
pub fn looks_like_framing(name: &str) -> bool {
    FRAMING.iter().any(|f| folds_to(name, f) && !name.eq_ignore_ascii_case(f))
}

/// Takes out what is about this connection: the known names, and those the sender names in
/// `Connection`.
pub fn take_out_one_hop(headers: &mut HeaderMap) {
    let named: Vec<HeaderName> = headers
        .get_all(header::CONNECTION)
        .iter()
        .flat_map(|v| v.as_bytes().split(|b| *b == b','))
        .filter_map(|n| HeaderName::from_bytes(n.trim_ascii()).ok())
        .collect();
    for name in named {
        headers.remove(name);
    }
    for name in ONE_HOP {
        headers.remove(name);
    }
}

/// Takes out of a request all an application might trust for the gateway's word, in every
/// spelling, whoever sent it and wherever it goes.
pub fn take_out_trusted(headers: &mut HeaderMap) {
    if cfg!(feature = "break-trusted-headers") {
        return;
    }
    let names: Vec<HeaderName> = headers.keys().filter(|n| trusted(n.as_str())).cloned().collect();
    for name in names {
        headers.remove(name);
    }
}

fn ours(cookie: &[u8]) -> bool {
    cookie.trim_ascii_start().get(..COOKIES.len()).is_some_and(|start| start.eq_ignore_ascii_case(COOKIES.as_bytes()))
}

/// Leaves of a request's cookies those that are not the gateway's, in one line: HTTP/2 may send
/// them in several, and HTTP/1.1 may not.
pub fn take_out_our_cookies(headers: &mut HeaderMap) {
    let mut kept: Vec<u8> = Vec::new();
    for cookie in headers.get_all(header::COOKIE).iter().flat_map(|v| v.as_bytes().split(|b| *b == b';')) {
        let cookie = cookie.trim_ascii();
        if !cookie.is_empty() && !ours(cookie) {
            if !kept.is_empty() {
                kept.extend_from_slice(b"; ");
            }
            kept.extend_from_slice(cookie);
        }
    }
    headers.remove(header::COOKIE);
    if let Ok(line) = HeaderValue::from_bytes(&kept)
        && !kept.is_empty()
    {
        headers.insert(header::COOKIE, line);
    }
}

/// Takes out of an answer every cookie with a name of ours, so that no application can put a
/// sign-in in a browser or take one away.
pub fn take_out_set_cookies(headers: &mut HeaderMap) {
    if headers.get_all(header::SET_COOKIE).iter().any(|v| ours(v.as_bytes())) {
        let kept: Vec<HeaderValue> =
            headers.get_all(header::SET_COOKIE).iter().filter(|v| !ours(v.as_bytes())).cloned().collect();
        headers.remove(header::SET_COOKIE);
        for line in kept {
            headers.append(header::SET_COOKIE, line);
        }
    }
}

/// The values of a request's cookies of this name, at most four: a browser holds one.
pub fn cookies<'a>(headers: &'a HeaderMap, name: &'a str) -> impl Iterator<Item = &'a str> {
    headers
        .get_all(header::COOKIE)
        .iter()
        .filter_map(|v| v.to_str().ok())
        .flat_map(|line| line.split(';'))
        .filter_map(move |c| c.trim().strip_prefix(name)?.strip_prefix('='))
        .take(4)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_name_is_trusted_in_every_spelling() {
        for name in [
            "x-nextgen-user",
            "x_nextgen_user",
            "x.nextgen-user",
            "x-nextgen_groups",
            "x-forwarded-user",
            "x_forwarded_for",
            "remote-user",
            "remote_user",
            "x~real|ip",
            "forwarded",
            "x-ms-client-principal",
            "x-ms-client-principal-id",
        ] {
            assert!(trusted(name), "{name}");
        }
        for name in
            ["x-nextgen", "x-auth-token", "x-user-id", "remote-users", "authorization", "forwarded-", "accept", "x-goog-api-key"]
        {
            assert!(!trusted(name), "{name}");
        }
        assert!(looks_like_framing("content_length") && looks_like_framing("transfer.encoding"));
        assert!(!looks_like_framing("Content-Length") && !looks_like_framing("content-type"));
    }

    #[test]
    fn cookies_of_ours_go_no_further() {
        let mut h = HeaderMap::new();
        h.append("cookie", HeaderValue::from_static("a=1; __Host-nextgen-sign-in=x;b=2"));
        h.append("cookie", HeaderValue::from_static(" __host-NEXTGEN-other=y; c=3"));
        assert_eq!(cookies(&h, "__Host-nextgen-sign-in").collect::<Vec<_>>(), ["x"]);
        take_out_our_cookies(&mut h);
        assert_eq!(h.get_all("cookie").iter().collect::<Vec<_>>(), ["a=1; b=2; c=3"]);
        h.append("set-cookie", HeaderValue::from_static("__Host-nextgen-sign-in=; Max-Age=0"));
        h.append("set-cookie", HeaderValue::from_static("mine=1"));
        take_out_set_cookies(&mut h);
        assert_eq!(h.get_all("set-cookie").iter().collect::<Vec<_>>(), ["mine=1"]);
    }
}
