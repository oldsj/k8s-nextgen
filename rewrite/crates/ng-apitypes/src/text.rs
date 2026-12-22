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
