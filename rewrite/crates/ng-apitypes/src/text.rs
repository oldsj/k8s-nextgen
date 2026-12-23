//! Identities, numbers and digests in the API's one text form.

use ng_model::Hash;
use serde::{Deserialize, Deserializer, Serialize, Serializer, de};
use std::fmt;
use std::str::FromStr;

macro_rules! text {
    ($name:ident, $what:literal) => {
        impl Serialize for $name {
            fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
                s.collect_str(self)
            }
        }

        impl<'de> Deserialize<'de> for $name {
            fn deserialize<D: Deserializer<'de>>(d: D) -> Result<$name, D::Error> {
                String::deserialize(d)?.parse().map_err(de::Error::custom)
            }
        }

        impl $name {
            /// Reads `s` and holds it to be written the one way.
            fn exactly(s: &str, read: Option<$name>) -> Result<$name, String> {
                read.filter(|v| v.to_string() == s).ok_or_else(|| format!(concat!("{:?} is not ", $what), s))
            }
        }
    };
}

fn bytes<const N: usize>(hex: &str) -> Option<[u8; N]> {
    let mut out = [0; N];
    for (i, b) in out.iter_mut().enumerate() {
        *b = u8::from_str_radix(hex.get(2 * i..2 * i + 2)?, 16).ok()?;
    }
    (hex.len() == 2 * N).then_some(out)
}

/// An identity: `01234567-89ab-cdef-0123-456789abcdef`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct Id(pub ng_model::Id);

impl fmt::Display for Id {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        for (i, b) in self.0.0.iter().enumerate() {
            let hyphen = if matches!(i, 4 | 6 | 8 | 10) { "-" } else { "" };
            write!(f, "{hyphen}{b:02x}")?;
        }
        Ok(())
    }
}

impl FromStr for Id {
    type Err = String;
    fn from_str(s: &str) -> Result<Id, String> {
        Id::exactly(s, bytes(&s.replace('-', "")).map(|b| Id(ng_model::Id(b))))
    }
}

text!(Id, "an identity");

macro_rules! numbered {
    ($(#[$m:meta])* $name:ident, $what:literal) => {
        $(#[$m])*
        #[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
        pub struct $name {
            /// How often the store was restored to an earlier point.
            pub generation: u32,
            pub n: u64,
        }

        impl fmt::Display for $name {
            fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                write!(f, "{}.{}", self.generation, self.n)
            }
        }

        impl FromStr for $name {
            type Err = String;
            fn from_str(s: &str) -> Result<$name, String> {
                let read = s.split_once('.').and_then(|(g, n)| Some($name { generation: g.parse().ok()?, n: n.parse().ok()? }));
                $name::exactly(s, read)
            }
        }

        text!($name, $what);
    };
}

numbered!(
    /// A point of the store's history: `1.42`.
    Index,
    "an index, such as 1.42"
);
numbered!(
    /// An object's revision: `1.3`.
    Rev,
    "a revision, such as 1.3"
);

/// `sha256:` and hex.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Digest(pub Hash);

impl fmt::Display for Digest {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("sha256:")?;
        self.0.0.iter().try_for_each(|b| write!(f, "{b:02x}"))
    }
}

impl FromStr for Digest {
    type Err = String;
    fn from_str(s: &str) -> Result<Digest, String> {
        Digest::exactly(s, s.strip_prefix("sha256:").and_then(bytes).map(|b| Digest(Hash(b))))
    }
}

text!(Digest, "a digest");

/// One value of a secret, base64 in JSON (RFC 4648, with its padding). It has no `Display`, and
/// neither its `Debug` nor an error in reading one holds any of it.
#[derive(Clone, PartialEq, Eq)]
pub struct SecretValue(Vec<u8>);

impl SecretValue {
    pub fn new(value: Vec<u8>) -> SecretValue {
        SecretValue(value)
    }

    /// The value itself. Whoever asks answers for where it goes.
    pub fn expose(&self) -> &[u8] {
        &self.0
    }
}

impl fmt::Debug for SecretValue {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "[{} secret bytes]", self.0.len())
    }
}

const BASE64: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

fn base64(value: &[u8]) -> String {
    let mut out = String::with_capacity(value.len().div_ceil(3) * 4);
    for three in value.chunks(3) {
        let n = three.iter().fold(0, |n, b| n << 8 | usize::from(*b)) << (8 * (3 - three.len()));
        for i in 0..4 {
            out.push(if i <= three.len() { char::from(BASE64[n >> (18 - 6 * i) & 63]) } else { '=' });
        }
    }
    out
}

fn unbase64(text: &str) -> Option<Vec<u8>> {
    let (fours, rest) = text.as_bytes().as_chunks::<4>();
    let mut out = Vec::with_capacity(fours.len() * 3);
    for four in fours {
        let held = four.iter().take_while(|c| **c != b'=').count();
        let digits = four[..held].iter().map(|c| BASE64.iter().position(|d| d == c));
        let n = digits.into_iter().try_fold(0, |n, d| Some(n << 6 | d?))? << (6 * (4 - held));
        out.extend((1..held).map(|i| u8::try_from(n >> (24 - 8 * i) & 255).unwrap_or_default()));
    }
    // One text for each value: what is not that text, a `=` inside or a bit left over, is none.
    (rest.is_empty() && base64(&out) == text).then_some(out)
}

impl Serialize for SecretValue {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        s.serialize_str(&base64(&self.0))
    }
}

impl<'de> Deserialize<'de> for SecretValue {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<SecretValue, D::Error> {
        // Read as any JSON first: the error of a `String`'s says what was there in its place.
        let read = if let serde_json::Value::String(s) = serde_json::Value::deserialize(d)? { unbase64(&s) } else { None };
        read.map(SecretValue).ok_or_else(|| de::Error::custom("a secret's value is not in base64"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_secret_value_has_one_text_and_shows_nothing() {
        for (value, text) in [("", ""), ("x", "eA=="), ("xy", "eHk="), ("xyz", "eHl6"), ("hunter2", "aHVudGVyMg==")] {
            let v = SecretValue::new(value.into());
            assert_eq!(serde_json::to_value(&v).expect("JSON"), text);
            assert_eq!(serde_json::from_value::<SecretValue>(text.into()).expect("read").expose(), value.as_bytes());
        }
        assert_eq!(format!("{:?}", SecretValue::new(b"hunter2".to_vec())), "[7 secret bytes]");
        assert!(!serde_json::from_str::<SecretValue>("7788").expect_err("a number").to_string().contains("7788"));
        for bad in ["hunter2", "eA", "eB==", "eA==eA==", "e===", "====", "e-_="] {
            let e = serde_json::from_value::<SecretValue>(bad.into()).expect_err(bad);
            assert!(!e.to_string().contains(bad), "{e}");
        }
    }
}
