//! Values that are checked when they are read, so that no code after the codec meets one out of
//! its bounds. Each states its rule in the version's description, so a changed rule changes the
//! pin.

use crate::wire::{Definitions, Wire};
use ng_model::Raw;
use serde::{Deserialize, Deserializer, Serialize, Serializer, de};
use std::fmt;
use std::net::Ipv6Addr;
use std::str::FromStr;

/// Bytes in lowercase hex, from `MIN` to `MAX` of them.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Bytes<const MIN: usize, const MAX: usize>(Vec<u8>);

/// The same, for a value that must not reach a log: it has no accessor but [`Secret::expose`],
/// and prints as its length.
#[derive(Clone)]
pub struct Secret<const MIN: usize, const MAX: usize>(Vec<u8>);

macro_rules! byte_string {
    ($name:ident) => {
        impl<const MIN: usize, const MAX: usize> $name<MIN, MAX> {
            /// `None` when the length is out of the type's bounds.
            pub fn new(bytes: Vec<u8>) -> Option<Self> {
                (MIN..=MAX).contains(&bytes.len()).then_some(Self(bytes))
            }
        }

        impl<const MIN: usize, const MAX: usize> Serialize for $name<MIN, MAX> {
            fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
                // ng-model's Raw holds the one form of bytes in JSON.
                Raw(self.0.clone()).serialize(s)
            }
        }

        impl<'de, const MIN: usize, const MAX: usize> Deserialize<'de> for $name<MIN, MAX> {
            fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
                Self::new(Raw::deserialize(d)?.0).ok_or_else(|| de::Error::custom("a length out of bounds"))
            }
        }
    };
}

byte_string!(Bytes);
byte_string!(Secret);

fn length(min: usize, max: usize) -> String {
    if min == max { format!("{min} bytes in hex") } else { format!("{min} to {max} bytes in hex") }
}

impl<const MIN: usize, const MAX: usize> Wire for Bytes<MIN, MAX> {
    fn name() -> String {
        length(MIN, MAX)
    }
    fn define(_: &mut Definitions) {}
}

impl<const MIN: usize, const MAX: usize> Wire for Secret<MIN, MAX> {
    fn name() -> String {
        format!("secret, {}", length(MIN, MAX))
    }
    fn define(_: &mut Definitions) {}
}

impl<const MIN: usize, const MAX: usize> Bytes<MIN, MAX> {
    pub fn as_slice(&self) -> &[u8] {
        &self.0
    }
}

impl<const MIN: usize, const MAX: usize> Secret<MIN, MAX> {
    /// The value itself. Named so that a review finds every place that takes it.
    pub fn expose(&self) -> &[u8] {
        &self.0
    }
}

impl<const MIN: usize, const MAX: usize> fmt::Debug for Secret<MIN, MAX> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "[{} secret bytes]", self.0.len())
    }
}

/// A count of at most `MAX`, for what a reader makes room for.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct UpTo<const MAX: u32>(u32);

impl<const MAX: u32> UpTo<MAX> {
    pub fn new(n: u32) -> Option<UpTo<MAX>> {
        (n <= MAX).then_some(UpTo(n))
    }

    pub fn get(self) -> u32 {
        self.0
    }
}

impl<const MAX: u32> Serialize for UpTo<MAX> {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        s.serialize_u32(self.0)
    }
}

impl<'de, const MAX: u32> Deserialize<'de> for UpTo<MAX> {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<UpTo<MAX>, D::Error> {
        UpTo::new(u32::deserialize(d)?).ok_or_else(|| de::Error::custom("a count out of bounds"))
    }
}

impl<const MAX: u32> Wire for UpTo<MAX> {
    fn name() -> String {
        format!("u32 to {MAX}")
    }
    fn define(_: &mut Definitions) {}
}

/// At most `MAX` of something, so that as many always fit a frame.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AtMost<T, const MAX: usize>(Vec<T>);

impl<T, const MAX: usize> AtMost<T, MAX> {
    pub fn new(all: Vec<T>) -> Option<AtMost<T, MAX>> {
        (all.len() <= MAX).then_some(AtMost(all))
    }

    pub fn as_slice(&self) -> &[T] {
        &self.0
    }
}

impl<T: Serialize, const MAX: usize> Serialize for AtMost<T, MAX> {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        self.0.serialize(s)
    }
}

impl<'de, T: Deserialize<'de>, const MAX: usize> Deserialize<'de> for AtMost<T, MAX> {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<AtMost<T, MAX>, D::Error> {
        AtMost::new(Vec::deserialize(d)?).ok_or_else(|| de::Error::custom("too many"))
    }
}

impl<T: Wire, const MAX: usize> Wire for AtMost<T, MAX> {
    fn name() -> String {
        format!("[{}], at most {MAX}", T::name())
    }
    fn define(into: &mut Definitions) {
        T::define(into);
    }
}

/// Text with a rule, held as a `String`: made and read only through `FromStr`.
macro_rules! ruled_text {
    ($(#[$m:meta])* $name:ident, $rule:literal, $ok:expr) => {
        $(#[$m])*
        #[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
        pub struct $name(String);

        impl $name {
            pub fn as_str(&self) -> &str {
                &self.0
            }
        }

        impl FromStr for $name {
            type Err = &'static str;
            fn from_str(s: &str) -> Result<$name, &'static str> {
                let ok: fn(&str) -> bool = $ok;
                if ok(s) { Ok($name(s.to_owned())) } else { Err($rule) }
            }
        }

        impl fmt::Display for $name {
            fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str(&self.0)
            }
        }

        impl Serialize for $name {
            fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
                s.serialize_str(&self.0)
            }
        }

        impl<'de> Deserialize<'de> for $name {
            fn deserialize<D: Deserializer<'de>>(d: D) -> Result<$name, D::Error> {
                String::deserialize(d)?.parse().map_err(de::Error::custom)
            }
        }

        impl Wire for $name {
            fn name() -> String {
                stringify!($name).to_owned()
            }
            fn define(into: &mut Definitions) {
                into.write(stringify!($name), format!("= {}\n", $rule));
            }
        }
    };
}

fn label(s: &str) -> bool {
    let b = s.as_bytes();
    matches!(b.len(), 1..=63)
        && b.iter().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || *c == b'-')
        && !s.starts_with('-')
        && !s.ends_with('-')
}

ruled_text!(
    /// An object's name, by the rule of `ng-kinds`.
    Name,
    "1 to 63 lowercase letters, digits and hyphens, with no hyphen first or last",
    label
);

ruled_text!(
    /// A DNS name a route or a sign-in is served on. No wildcard and no final dot.
    Host,
    "a DNS name of at most 253 bytes, its labels lowercase letters, digits and hyphens",
    |s| s.len() <= 253 && s.split('.').all(label)
);

ruled_text!(
    /// Where a browser is sent, or a provider is asked: over TLS and in no other way.
    Url,
    "https:// and a host, then a path and a query or none: at most 2048 visible ASCII characters, with no user and no fragment",
    |s| {
        let host = s.strip_prefix("https://").and_then(|rest| rest.split(['/', '?']).next());
        s.len() <= 2048 && s.bytes().all(|b| b.is_ascii_graphic() && b != b'#' && b != b'\\') && host.is_some_and(|h| !h.is_empty() && !h.contains('@'))
    }
);

fn hex(s: &str, digits: usize) -> bool {
    s.len() == digits && s.bytes().all(|c| matches!(c, b'0'..=b'9' | b'a'..=b'f'))
}

ruled_text!(
    /// The name of a volume's repository at the backup target, as `ng-crypto` derives it. The node puts
    /// it behind the target's address, so it is nothing but this.
    Repository,
    "32 lowercase hex digits of the tenant's identity, a hyphen, and 32 that are derived",
    |s| s.split_once('-').is_some_and(|(tenant, volume)| hex(tenant, 32) && hex(volume, 32))
);

ruled_text!(
    /// An authority's pin, as `ng-crypto` writes and reads it.
    AuthorityPin,
    "sha384: and 96 lowercase hex digits, of the authority's public key as DER",
    |s| s.strip_prefix("sha384:").is_some_and(|h| hex(h, 96))
);

/// What a tool printed, at most 512 bytes. It is shown to a person and never read by code: it has
/// no `PartialEq` and no accessor but `Display`, so a match on it does not compile.
#[derive(Clone, Debug)]
pub struct Detail(String);

impl Detail {
    pub const MAX: usize = 512;

    /// The first 512 bytes of `text`, cut between characters.
    pub fn new(text: &str) -> Detail {
        Detail(text[..text.floor_char_boundary(Detail::MAX)].to_owned())
    }
}

impl fmt::Display for Detail {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

impl Serialize for Detail {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        s.serialize_str(&self.0)
    }
}

impl<'de> Deserialize<'de> for Detail {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Detail, D::Error> {
        let s = String::deserialize(d)?;
        if s.len() <= Detail::MAX { Ok(Detail(s)) } else { Err(de::Error::custom("a detail over 512 bytes")) }
    }
}

impl Wire for Detail {
    fn name() -> String {
        "Detail".to_owned()
    }
    fn define(into: &mut Definitions) {
        into.write("Detail", "= text of at most 512 bytes, shown to a person and never read by code\n".to_owned());
    }
}

/// An IPv6 prefix, written `ADDRESS/LENGTH`, with no bit set past its length.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Prefix {
    address: Ipv6Addr,
    length: u8,
}

impl Prefix {
    pub fn new(address: Ipv6Addr, length: u8) -> Option<Prefix> {
        let host = u128::MAX.checked_shr(length.into()).unwrap_or(0);
        (length <= 128 && address.to_bits() & host == 0).then_some(Prefix { address, length })
    }

    pub fn address(self) -> Ipv6Addr {
        self.address
    }

    pub fn length(self) -> u8 {
        self.length
    }

    pub fn holds(self, a: Ipv6Addr) -> bool {
        (a.to_bits() ^ self.address.to_bits()).leading_zeros() >= self.length.into()
    }
}

impl fmt::Display for Prefix {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}/{}", self.address, self.length)
    }
}

impl Serialize for Prefix {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        s.collect_str(self)
    }
}

impl<'de> Deserialize<'de> for Prefix {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Prefix, D::Error> {
        let s = String::deserialize(d)?;
        s.split_once('/')
            .and_then(|(a, l)| Prefix::new(a.parse().ok()?, l.parse().ok()?))
            .ok_or_else(|| de::Error::custom("not an IPv6 prefix"))
    }
}

impl Wire for Prefix {
    fn name() -> String {
        "IPv6 prefix".to_owned()
    }
    fn define(_: &mut Definitions) {}
}
