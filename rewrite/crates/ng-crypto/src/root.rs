//! The root key and what is derived from it.

use crate::CryptoError;
use aws_lc_rs::hkdf;

/// The cluster's root key: 32 bytes in a file only its owner reads. Everything that must be the
/// same after a restore is derived from it, each under a label of its own.
pub struct RootKey([u8; 32]);

/// What a derived key is for. The label names the algorithm and a number, so another one is
/// another key. A label is never changed: that would change the key.
pub(crate) enum Purpose {
    ClusterAuthority,
}

impl RootKey {
    /// From the file's text: 64 hex digits, and an optional line end.
    pub fn parse(text: &str) -> Result<RootKey, CryptoError> {
        // The text is a secret, so no error repeats a part of it.
        let bad = || CryptoError("the root key is not 64 lowercase hex digits".to_owned());
        let hex: &[u8; 64] = text.trim_ascii_end().as_bytes().try_into().map_err(|_| bad())?;
        let mut key = [0; 32];
        for (byte, two) in key.iter_mut().zip(hex.as_chunks::<2>().0) {
            let digit = |c: u8| match c {
                b'0'..=b'9' => Some(c - b'0'),
                b'a'..=b'f' => Some(c - b'a' + 10),
                _ => None,
            };
            *byte = digit(two[0]).zip(digit(two[1])).map(|(high, low)| high << 4 | low).ok_or_else(bad)?;
        }
        Ok(RootKey(key))
    }

    /// HKDF-SHA-384 with no salt, the label as its info.
    pub(crate) fn derive(&self, purpose: &Purpose) -> Result<[u8; 48], CryptoError> {
        let label: &[u8] = match purpose {
            Purpose::ClusterAuthority => b"nextgen cluster authority, ECDSA P-384, 1",
        };
        let mut out = [0; 48];
        hkdf::Salt::none(hkdf::HKDF_SHA384)
            .extract(&self.0)
            .expand(&[label], hkdf::HKDF_SHA384)
            .and_then(|okm| okm.fill(&mut out))
            .map_err(|e| CryptoError::new("deriving a key", e))?;
        Ok(out)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_root_key_has_one_form() {
        let hex = "0123456789abcdef".repeat(4);
        assert!(RootKey::parse(&hex).is_ok());
        assert!(RootKey::parse(&format!("{hex}\n")).is_ok());
        for bad in [&hex[1..], &format!("{hex}0"), &hex.to_uppercase(), &format!(" {hex}"), "", &hex.replace('0', "g")] {
            assert!(RootKey::parse(bad).is_err(), "{bad:?}");
        }
    }
}
