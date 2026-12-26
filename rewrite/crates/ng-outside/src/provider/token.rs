//! The keys that an identity provider signs with, and what is checked of its ID token before a word
//! of it counts (OpenID Connect Core 1.0, 3.1.3.7). A token is refused unless every check holds, and
//! what is said of a refusal has nothing of the token.
//!
//! `jsonwebtoken` checks the signature, `exp`, `nbf` and that the client is in `aud`, and refuses a
//! token that is without one of the claims named to it. The rest is done here: which algorithms are
//! taken and which key has to fit, `iss` as one text, `azp`, `iat`, `nonce`, and the form of every
//! value that is kept.

use jsonwebtoken::errors::ErrorKind;
use jsonwebtoken::{Algorithm, DecodingKey, DecodingKeyKind, Validation, decode, decode_header, get_current_timestamp};
use serde_json::{Map, Value as Json, json};

/// What a token may be signed with. Never `none`, and none that signs with a secret both ends know:
/// whoever knows the client's could then sign in anyone.
const ALGS: [(&str, Algorithm); 9] = [
    ("RS256", Algorithm::RS256),
    ("RS384", Algorithm::RS384),
    ("RS512", Algorithm::RS512),
    ("PS256", Algorithm::PS256),
    ("PS384", Algorithm::PS384),
    ("PS512", Algorithm::PS512),
    ("ES256", Algorithm::ES256),
    ("ES384", Algorithm::ES384),
    ("EdDSA", Algorithm::EdDSA),
];
const RSA: &[Algorithm] = &[Algorithm::RS256, Algorithm::RS384, Algorithm::RS512, Algorithm::PS256, Algorithm::PS384, Algorithm::PS512];

/// Members of a key that say something secret. A provider that publishes one has given it away.
const SECRET: [&str; 8] = ["d", "p", "q", "dp", "dq", "qi", "oth", "k"];

const MOST_KEYS: usize = 64;
/// The most bytes of a key's own name, of a person's name and of a subject.
const MOST_TEXT: usize = 255;
/// The most groups that a person may be in, and the most bytes of the name of one. A route's group
/// is no longer.
const MOST_GROUPS: usize = 64;
const MOST_GROUP: usize = 128;

/// Seconds that this clock and the provider's may be apart.
const SPARE: u64 = 60;
/// Seconds since a token was made. It was asked for just now.
const OLDEST: u64 = 600;

fn algorithm(name: &str) -> Option<Algorithm> {
    ALGS.iter().find(|(n, _)| *n == name).map(|(_, a)| *a)
}

/// Those of a list that a token may be signed with.
pub(super) fn taken(offered: &Json) -> Vec<&'static str> {
    let offered = offered.as_array().map(Vec::as_slice).unwrap_or_default();
    ALGS.iter().map(|(name, _)| *name).filter(|name| offered.iter().any(|o| o == name)).collect()
}

pub(super) fn names() -> String {
    ALGS.map(|(name, _)| name).join(", ")
}

/// A public key that tokens may be signed with.
pub(super) struct Key {
    id: Option<String>,
    /// The algorithms of its kind, or the one that it is for.
    signs: Vec<Algorithm>,
    key: DecodingKey,
    /// What of it is kept: nothing but what makes the key.
    kept: Json,
}

impl Key {
    /// None: it is not for signing, or not one that is taken.
    fn of(j: &Json) -> Option<Key> {
        let text = |name: &str| j[name].as_str();
        let other_use = j.get("use").is_some_and(|u| u != "sig");
        let other_work = j.get("key_ops").is_some_and(|ops| !ops.as_array().is_some_and(|all| all.iter().any(|o| o == "verify")));
        if other_use || other_work || SECRET.iter().any(|name| j.get(name).is_some()) {
            return None;
        }
        // Compared without the first byte, which says that a point's two halves follow.
        let halves = |key: &DecodingKey, half: usize| key.try_get_as_bytes().is_ok_and(|b| b.len() == 1 + 2 * half);
        let (signs, key, mut kept) = match (text("kty")?, text("crv")) {
            ("RSA", _) => {
                let (n, e) = (text("n")?, text("e")?);
                let key = DecodingKey::from_rsa_components(n, e).ok()?;
                if !sound(&key) {
                    return None;
                }
                (RSA, key, json!({"kty": "RSA", "n": n, "e": e}))
            }
            ("EC", Some(curve @ ("P-256" | "P-384"))) => {
                let (x, y) = (text("x")?, text("y")?);
                let key = DecodingKey::from_ec_components(x, y).ok()?;
                let (signs, half): (&[Algorithm], _) = if curve == "P-256" { (&[Algorithm::ES256], 32) } else { (&[Algorithm::ES384], 48) };
                if !halves(&key, half) {
                    return None;
                }
                (signs, key, json!({"kty": "EC", "crv": curve, "x": x, "y": y}))
            }
            ("OKP", Some("Ed25519")) => {
                let x = text("x")?;
                let key = DecodingKey::from_ed_components(x).ok()?;
                if key.try_get_as_bytes().ok()?.len() != 32 {
                    return None;
                }
                (&[Algorithm::EdDSA][..], key, json!({"kty": "OKP", "crv": "Ed25519", "x": x}))
            }
            (_, _) => return None,
        };
        let mut signs = signs.to_vec();
        if let Some(only) = j.get("alg") {
            kept["alg"] = only.clone();
            let only = algorithm(only.as_str()?)?;
            signs.retain(|a| *a == only);
        }
        let id = match j.get("kid") {
            None => None,
            Some(id) => Some(id.as_str().filter(|id| id.len() <= MOST_TEXT)?.to_owned()),
        };
        if let Some(id) = &id {
            kept["kid"] = json!(id);
        }
        (!signs.is_empty()).then_some(Key { id, signs, key, kept })
    }
}

/// Whether an RSA key has 2048 to 4096 bits and an exponent that is in use.
fn sound(key: &DecodingKey) -> bool {
    let DecodingKeyKind::RsaModulusExponent { n, e } = key.kind() else { return false };
    let zeros = n.iter().take_while(|b| **b == 0).count();
    let bits = n.get(zeros).map_or(0, |first| 8 * (n.len() - zeros) - first.leading_zeros() as usize);
    let exponent = e.iter().try_fold(0_u32, |all, b| all.checked_mul(256)?.checked_add(u32::from(*b)));
    (2048..=4096).contains(&bits) && exponent.is_some_and(|e| e >= 3 && e % 2 == 1)
}

/// The keys of a set that tokens may be signed with, or why there is none.
pub(super) fn keys(set: &Json) -> Result<Vec<Key>, String> {
    let all = set["keys"].as_array().ok_or("its answer is not a set of keys")?;
    if all.len() > MOST_KEYS {
        return Err(format!("it has more than {MOST_KEYS} keys"));
    }
    let keys: Vec<Key> = all.iter().filter_map(Key::of).collect();
    if keys.is_empty() { Err("none of its keys is a public one for signing, of a kind that is taken".into()) } else { Ok(keys) }
}

/// The set as it is kept.
pub(super) fn kept(keys: &[Key]) -> Json {
    json!({"keys": keys.iter().map(|k| &k.kept).collect::<Vec<_>>()})
}

/// What a token has to be, and whose.
pub(super) struct Wanted<'a> {
    pub issuer: &'a str,
    pub client: &'a str,
    pub nonce: &'a [u8],
    /// Those that the provider said it signs with.
    pub algs: &'a Json,
    /// The claim that has the name to show.
    pub name: &'a str,
}

/// Who a token is of.
#[derive(Debug, PartialEq, Eq)]
pub(super) struct Person {
    pub subject: String,
    pub name: String,
    pub groups: Vec<String>,
}

#[derive(Debug)]
pub(super) enum No {
    /// It names a key that is not among these. The provider may have a new one.
    Key,
    /// Why the token is refused, in words of ours.
    Token(String),
}

fn no<T>(why: &str) -> Result<T, No> {
    Err(No::Token(why.to_owned()))
}

/// Who a provider's token says has signed in.
pub(super) fn check(token: &str, keys: &[Key], want: &Wanted<'_>) -> Result<Person, No> {
    // `none` is no algorithm to the library, so such a token has no header that it reads.
    let Ok(head) = decode_header(token) else { return no("its token is none, or is signed with nothing that is taken") };
    if !taken(want.algs).into_iter().filter_map(algorithm).any(|a| a == head.alg) {
        return no("its token is signed with an algorithm that is not taken, or that it said it does not use");
    }
    let mut fits = keys.iter().filter(|k| k.signs.contains(&head.alg) && (head.kid.is_none() || k.id == head.kid));
    let (Some(key), None) = (fits.next(), fits.next()) else { return Err(No::Key) };

    let mut rules = Validation::new(head.alg);
    rules.leeway = SPARE;
    rules.validate_nbf = true;
    rules.set_audience(&[want.client]);
    rules.set_issuer(&[want.issuer]);
    rules.set_required_spec_claims(&["exp", "iss", "aud", "sub"]);
    let said = match decode::<Map<String, Json>>(token, &key.key, &rules) {
        Ok(token) => token.claims,
        Err(e) => return no(why(e.kind())),
    };

    let text = |name: &str| said.get(name).and_then(Json::as_str);
    // The library also takes a list with the issuer in it.
    if text("iss") != Some(want.issuer) {
        return no("its token is of another issuer");
    }
    let several = said.get("aud").and_then(Json::as_array).is_some_and(|all| all.len() > 1);
    if (several || said.contains_key("azp")) && text("azp") != Some(want.client) {
        return no("its token was made for another client");
    }
    let (now, made) = (get_current_timestamp(), said.get("iat").and_then(Json::as_f64).unwrap_or(0.0));
    if made > (now + SPARE) as f64 || made < now.saturating_sub(OLDEST + SPARE) as f64 {
        return no("its token was not made just now, by this machine's clock");
    }
    if text("nonce").map(str::as_bytes) != Some(want.nonce) {
        return no("its token is not the answer to this sign-in");
    }
    let Some(subject) = text("sub").filter(|s| clean(s, MOST_TEXT)) else { return no("its token names nobody, or in a form that is not taken") };
    let name = match want.name {
        "sub" => Some(subject),
        // The JSON value true, and not the text of it.
        "email" => text("email").filter(|_| said.get("email_verified") == Some(&Json::Bool(true))),
        other => text(other),
    };
    let Some(name) = name.filter(|n| clean(n, MOST_TEXT)) else {
        return Err(No::Token(format!("its token has no {} that can be shown{}", want.name, if want.name == "email" { " and that it says is verified" } else { "" })));
    };
    Ok(Person { subject: subject.to_owned(), name: name.to_owned(), groups: groups(said.get("groups"))? })
}

/// All of them or none: one who is in more than are taken would else be kept out for no reason that
/// anyone can see.
fn groups(said: Option<&Json>) -> Result<Vec<String>, No> {
    let Some(said) = said else { return Ok(Vec::new()) };
    let Some(all) = said.as_array() else { return no("it names the person's groups in another form than a list") };
    if all.len() > MOST_GROUPS {
        return Err(No::Token(format!("it says that the person is in more than {MOST_GROUPS} groups, and no more are taken")));
    }
    let one = |g: &Json| g.as_str().filter(|g| clean(g, MOST_GROUP)).map(str::to_owned);
    let words = || No::Token(format!("it names a group with nothing, with more than {MOST_GROUP} bytes, or with characters that do not show"));
    all.iter().map(|g| one(g).ok_or_else(words)).collect()
}

/// Text that can be told in a header and stays the same on the way: an application would take two
/// that differ in a space at an end for one.
fn clean(text: &str, most: usize) -> bool {
    (1..=most).contains(&text.len()) && !text.chars().any(|c| c.is_control() || unseen(c)) && text.trim() == text
}

/// Whether a character has no width, or changes the direction that others are read in. With one of them
/// two names or two groups look the same and are not.
fn unseen(c: char) -> bool {
    matches!(c, '\u{ad}' | '\u{34f}' | '\u{61c}' | '\u{115f}' | '\u{1160}' | '\u{17b4}' | '\u{17b5}' | '\u{180b}'..='\u{180f}'
        | '\u{200b}'..='\u{200f}' | '\u{2028}'..='\u{202e}' | '\u{2060}'..='\u{206f}' | '\u{3164}' | '\u{fe00}'..='\u{fe0f}'
        | '\u{feff}' | '\u{ffa0}' | '\u{fff0}'..='\u{fffb}' | '\u{e0000}'..='\u{e0fff}')
}

/// The library's refusal in our words, since its own may repeat a part of the token.
fn why(e: &ErrorKind) -> &'static str {
    if matches!(e, ErrorKind::ExpiredSignature) {
        "its token is over, by this machine's clock"
    } else if matches!(e, ErrorKind::ImmatureSignature) {
        "its token is not good yet, by this machine's clock"
    } else if matches!(e, ErrorKind::InvalidIssuer) {
        "its token is of another issuer"
    } else if matches!(e, ErrorKind::InvalidAudience) {
        "its token was made for another client"
    } else if matches!(e, ErrorKind::MissingRequiredClaim(_)) {
        "its token does not say by whom, for whom, of whom or until when it is"
    } else {
        "its token is not signed by the key that it names, or has no form that is read"
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use jsonwebtoken::jwk::Jwk;
    use jsonwebtoken::{EncodingKey, Header, encode};
    use ng_crypto::signing_key;

    const NONCE: &str = "00112233445566778899aabbccddeeff";
    const ISSUER: &str = "https://id.test/realm";

    /// A provider's key, and the set that has its public half.
    fn signer(id: &str) -> (EncodingKey, Json) {
        let key = EncodingKey::from_ec_der(&signing_key().unwrap());
        let mut public = serde_json::to_value(Jwk::from_encoding_key(&key, Algorithm::ES256).unwrap()).unwrap();
        public["kid"] = json!(id);
        (key, json!({"keys": [public]}))
    }

    fn claims() -> Json {
        let now = get_current_timestamp();
        json!({"iss": ISSUER, "aud": "gateway", "sub": "u-1", "exp": now + 300, "iat": now, "nonce": NONCE})
    }

    fn wanted<'a>(algs: &'a Json, name: &'a str) -> Wanted<'a> {
        Wanted { issuer: ISSUER, client: "gateway", nonce: NONCE.as_bytes(), algs, name }
    }

    fn signed(key: &EncodingKey, id: Option<&str>, claims: &Json) -> String {
        let head = Header { kid: id.map(str::to_owned), ..Header::new(Algorithm::ES256) };
        encode(&head, claims, key).unwrap()
    }

    /// What comes of the right token but for these claims; null takes one out.
    fn with(changes: Json, name: &str) -> Result<Person, No> {
        let (key, set) = signer("k");
        let mut all = claims();
        for (claim, value) in changes.as_object().unwrap() {
            if value.is_null() { all.as_object_mut().unwrap().remove(claim); } else { all[claim] = value.clone(); }
        }
        check(&signed(&key, Some("k"), &all), &keys(&set).unwrap(), &wanted(&json!(["ES256"]), name))
    }

    #[test]
    fn every_claim_that_is_wrong_or_missing_refuses_the_token() {
        let now = get_current_timestamp();
        assert_eq!(with(json!({}), "sub").unwrap(), Person { subject: "u-1".into(), name: "u-1".into(), groups: vec![] });
        for wrong in [
            json!({"iss": "https://id.test/realm/"}),
            json!({"iss": [ISSUER]}),
            json!({"iss": null}),
            json!({"aud": "another"}),
            json!({"aud": ["another"]}),
            json!({"aud": []}),
            json!({"aud": null}),
            json!({"aud": ["gateway", "another"]}),
            json!({"aud": ["gateway", "another"], "azp": "another"}),
            json!({"azp": "another"}),
            json!({"azp": 7}),
            json!({"exp": now - 61}),
            json!({"exp": null}),
            json!({"exp": "never"}),
            json!({"nbf": now + 120}),
            json!({"iat": now + 120}),
            json!({"iat": now - 700}),
            json!({"iat": null}),
            json!({"nonce": "ffeeddccbbaa99887766554433221100"}),
            json!({"nonce": ""}),
            json!({"nonce": null}),
            json!({"sub": null}),
            json!({"sub": ""}),
            json!({"sub": 1}),
            json!({"sub": " u-1"}),
            json!({"sub": "u-1\nx: y"}),
            json!({"sub": "u".repeat(256)}),
        ] {
            assert!(matches!(with(wrong.clone(), "sub"), Err(No::Token(_))), "{wrong}");
        }
        for right in [json!({"aud": ["gateway"]}), json!({"aud": ["gateway", "another"], "azp": "gateway"}), json!({"exp": now - 30}), json!({"iat": now + 30})] {
            assert!(with(right.clone(), "sub").is_ok(), "{right}");
        }
    }

    #[test]
    fn a_name_is_the_claim_that_was_declared_or_none() {
        let named = |changes, name| with(changes, name).map(|p| p.name);
        assert_eq!(named(json!({"preferred_username": "Zoë"}), "preferred_username").unwrap(), "Zoë");
        assert_eq!(named(json!({"email": "z@id.test", "email_verified": true}), "email").unwrap(), "z@id.test");
        for (changes, name) in [
            (json!({}), "preferred_username"),
            (json!({"preferred_username": "a\u{7}"}), "preferred_username"),
            // Another's name with a character that has no width, and one read from right to left.
            (json!({"preferred_username": "z\u{200b}oe"}), "preferred_username"),
            (json!({"preferred_username": "\u{202e}eoz"}), "preferred_username"),
            (json!({"email": "z@id.test"}), "email"),
            (json!({"email": "z@id.test", "email_verified": "true"}), "email"),
        ] {
            assert!(matches!(named(changes.clone(), name), Err(No::Token(_))), "{changes}");
        }
    }

    #[test]
    fn groups_are_taken_whole_or_the_person_is_refused() {
        let many = |n: usize| (0..n).map(|n| format!("g{n}")).collect::<Vec<_>>();
        assert_eq!(with(json!({"groups": ["family", "A, B"]}), "sub").unwrap().groups, ["family", "A, B"]);
        assert_eq!(with(json!({"groups": many(64)}), "sub").unwrap().groups.len(), 64);
        for wrong in [json!(many(65)), json!("family"), json!(["family", 7]), json!(["g".repeat(129)]), json!([""]), json!(["a\nb"]), json!({"family": true})] {
            assert!(matches!(with(json!({"groups": wrong}), "sub"), Err(No::Token(_))), "{wrong}");
        }
    }

    /// The body of a right token under another head or another signature.
    #[test]
    fn a_token_is_signed_by_a_key_of_the_provider_in_a_way_that_is_taken() {
        let ((key, set), (other, _)) = (signer("k"), signer("k"));
        let (known, algs) = (keys(&set).unwrap(), json!(["ES256"]));
        let of = |token: &str, algs: &Json| check(token, &known, &wanted(algs, "sub"));
        let right = signed(&key, Some("k"), &claims());
        assert!(of(&right, &algs).is_ok());
        assert!(of(&signed(&key, None, &claims()), &algs).is_ok(), "the only key there is");
        assert!(matches!(of(&signed(&other, Some("k"), &claims()), &algs), Err(No::Token(_))), "another's key under this one's name");
        assert!(matches!(of(&signed(&key, Some("new"), &claims()), &algs), Err(No::Key)));
        assert!(matches!(of(&right, &json!(["RS256"])), Err(No::Token(_))), "the provider said that it signs in another way");

        let (body, _) = right.rsplit_once('.').unwrap();
        let (_, claimed) = body.split_once('.').unwrap();
        // {"alg":"none"}, and the same with a type.
        for head in ["eyJhbGciOiJub25lIn0", "eyJhbGciOiJub25lIiwidHlwIjoiSldUIn0"] {
            for signature in ["", right.rsplit_once('.').unwrap().1] {
                assert!(matches!(of(&format!("{head}.{claimed}.{signature}"), &json!(["none", "ES256"])), Err(No::Token(_))));
            }
        }
        // With a secret both ends know, whatever the provider says it uses.
        let shared = encode(&Header::new(Algorithm::HS256), &claims(), &EncodingKey::from_secret(b"the client's secret").unwrap()).unwrap();
        assert!(matches!(of(&shared, &json!(["HS256", "ES256"])), Err(No::Token(_))));
        for broken in ["", "a.b.c", body, &format!("{right}x"), &format!("{right}.")] {
            assert!(of(broken, &algs).is_err(), "{broken}");
        }

        // Two keys fit and nothing says which.
        let two = json!({"keys": [set["keys"][0], signer("l").1["keys"][0]]});
        assert!(matches!(check(&signed(&key, None, &claims()), &keys(&two).unwrap(), &wanted(&algs, "sub")), Err(No::Key)));
    }

    #[test]
    fn a_key_is_public_for_signing_and_large_enough() {
        let (_, set) = signer("k");
        let good = set["keys"][0].clone();
        let but = |changes: Json| {
            let mut key = good.clone();
            key.as_object_mut().unwrap().extend(changes.as_object().unwrap().clone());
            json!({"keys": [key]})
        };
        assert_eq!(kept(&keys(&but(json!({"use": "sig", "x5u": "https://elsewhere.test/"}))).unwrap()), json!({"keys": [good]}), "nothing else of it is kept");
        for wrong in [
            json!({"use": "enc"}),
            json!({"key_ops": ["sign"]}),
            json!({"d": "AA"}),
            json!({"kty": "oct", "k": "AA"}),
            json!({"crv": "P-384"}),
            json!({"crv": "P-521"}),
            json!({"alg": "HS256"}),
            json!({"alg": "ES384"}),
            json!({"alg": 7}),
            json!({"x": "AA"}),
            json!({"kid": "k".repeat(256)}),
        ] {
            assert!(keys(&but(wrong.clone())).is_err(), "{wrong}");
        }
        // Six bits a letter, all ones: 1536, 2048, 4096 and 6144 of them.
        let ones = |letters: usize, last: &str| "_".repeat(letters) + last;
        let (short, least, most, long) = (ones(256, ""), ones(341, "w"), ones(682, "8"), ones(1024, ""));
        let rsa = |n: &str, e: &str| keys(&json!({"keys": [{"kty": "RSA", "n": n, "e": e}]})).is_ok();
        assert!(rsa(&least, "AQAB") && rsa(&most, "AQAB") && rsa(&least, "Aw"));
        // The exponents 1, 4 and one of five bytes.
        assert!(!rsa(&short, "AQAB") && !rsa(&long, "AQAB") && !rsa(&least, "AQ") && !rsa(&least, "BA") && !rsa(&least, "AQAAAAE"));
        assert!(keys(&json!({"keys": vec![good.clone(); 65]})).is_err());
        assert!(keys(&json!({"keys": []})).is_err() && keys(&json!([])).is_err());
    }
}
