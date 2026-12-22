//! How a file names an authority: `sha384:` and the hex of the SHA-384 of its public key, the
//! DER `SubjectPublicKeyInfo`. The key and not the certificate, which is made again at each
//! start.

use crate::CryptoError;
use crate::keys::sha384;
use std::fmt;
use std::str::FromStr;

#[derive(Clone, Copy, PartialEq, Eq)]
pub struct Pin([u8; 48]);

impl Pin {
    pub(crate) fn of(public_der: &[u8]) -> Pin {
        Pin(sha384(public_der))
    }
}

impl fmt::Display for Pin {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("sha384:")?;
        self.0.iter().try_for_each(|b| write!(f, "{b:02x}"))
    }
}

impl fmt::Debug for Pin {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Display::fmt(self, f)
    }
}

impl FromStr for Pin {
    type Err = CryptoError;
    fn from_str(s: &str) -> Result<Pin, CryptoError> {
        let bad = || CryptoError(format!("{s:?} is no authority's pin: `sha384:` and 96 lowercase hex digits"));
        let hex = s.strip_prefix("sha384:").filter(|h| h.len() == 96).ok_or_else(bad)?;
        let mut out = [0; 48];
        for (i, byte) in out.iter_mut().enumerate() {
            let two = hex.get(2 * i..2 * i + 2).ok_or_else(bad)?;
            *byte = u8::from_str_radix(two, 16).map_err(|_| bad())?;
        }
        // One form: this also refuses capitals and the signs from_str_radix takes.
        let pin = Pin(out);
        if pin.to_string() == s { Ok(pin) } else { Err(bad()) }
    }
}

/// The authorities a client trusts: one, or two while a cluster moves to another.
#[derive(Clone, Debug)]
pub struct Pins(Vec<Pin>);

impl Pins {
    /// `None` for none: a client that trusts no one, or would trust anyone, cannot be made.
    pub fn new(pins: Vec<Pin>) -> Option<Pins> {
        (!pins.is_empty()).then_some(Pins(pins))
    }

    pub(crate) fn hold(&self, pin: Pin) -> bool {
        self.0.contains(&pin)
    }
}

impl From<Pin> for Pins {
    fn from(pin: Pin) -> Pins {
        Pins(vec![pin])
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_pin_has_one_form() {
        let pin = Pin::of(b"a key");
        let s = pin.to_string();
        assert_eq!(s.parse::<Pin>().expect("read"), pin);
        for bad in [&s[1..], &s[..102], &s.to_uppercase(), &format!("{s}00"), &format!("sha384:+{}", &s[8..]), "sha384:", ""] {
            assert!(bad.parse::<Pin>().is_err(), "{bad}");
        }
        assert!(format!("sha384:{}", "\u{e9}".repeat(48)).parse::<Pin>().is_err());
        assert!(Pins::new(Vec::new()).is_none());
    }
}
