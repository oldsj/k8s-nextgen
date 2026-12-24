//! Certificates as text, as a store's row, a browser and `curl` take them.

use crate::CryptoError;
use rustls::pki_types::CertificateDer;
use rustls::pki_types::pem::PemObject;

/// With the letters `+` and `/`, and `=` at the end.
pub fn base64(bytes: &[u8]) -> String {
    const LETTERS: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for three in bytes.chunks(3) {
        let at = |i: usize| u32::from(three.get(i).copied().unwrap_or(0));
        let bits = at(0) << 16 | at(1) << 8 | at(2);
        for (n, by) in [18, 12, 6, 0].into_iter().enumerate() {
            out.push(if n <= three.len() { char::from(LETTERS[(bits >> by & 63) as usize]) } else { '=' });
        }
    }
    out
}

/// A certificate, given as DER.
pub fn pem(der: &[u8]) -> String {
    let text = base64(der);
    let mut out = String::from("-----BEGIN CERTIFICATE-----\n");
    for line in text.as_bytes().chunks(64) {
        out.extend(line.iter().copied().map(char::from));
        out.push('\n');
    }
    out + "-----END CERTIFICATE-----\n"
}

/// The certificates in a text, in its order, each as DER.
pub fn from_pem(text: &str) -> Result<Vec<Vec<u8>>, CryptoError> {
    let all = CertificateDer::pem_slice_iter(text.as_bytes()).map(|c| c.map(|c| c.to_vec()));
    all.collect::<Result<_, _>>().map_err(|e| CryptoError::new("a certificate's text", e))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_certificate_is_read_as_it_was_written() {
        for long in [1, 2, 3, 47, 48, 49, 500] {
            let der: Vec<u8> = (0..long).map(|n| (n % 251) as u8).collect();
            assert_eq!(from_pem(&(pem(&der) + &pem(b"next"))).expect("text"), [der, b"next".to_vec()]);
        }
        assert_eq!(base64(b"fo"), "Zm8=");
        assert_eq!(base64(b"f"), "Zg==");
    }
}
