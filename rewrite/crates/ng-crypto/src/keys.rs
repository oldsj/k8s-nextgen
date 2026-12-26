//! A node's key, hashes and random bytes.

use crate::CryptoError;
use aws_lc_rs::signature::{ECDSA_P256_SHA256_ASN1_SIGNING, ECDSA_P384_SHA384_FIXED, ECDSA_P384_SHA384_FIXED_SIGNING, EcdsaKeyPair, KeyPair, UnparsedPublicKey};
use aws_lc_rs::{digest, hmac, rand};

/// The DER of a P-384 public key before its point: SEQUENCE { SEQUENCE { id-ecPublicKey,
/// secp384r1 }, BIT STRING }.
const P384_DER: [u8; 23] = [
    0x30, 0x76, 0x30, 0x10, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01, 0x06, 0x05, 0x2b, 0x81, 0x04, 0x00, 0x22, 0x03,
    0x62, 0x00,
];

/// A node's P-384 key. It is made on the node and never leaves it.
pub struct NodeKey(EcdsaKeyPair);

impl NodeKey {
    pub fn generate() -> Result<NodeKey, CryptoError> {
        EcdsaKeyPair::generate(&ECDSA_P384_SHA384_FIXED_SIGNING).map(NodeKey).map_err(|e| CryptoError::new("making a key", e))
    }

    /// From what [`NodeKey::to_pkcs8`] gave.
    pub fn from_pkcs8(der: &[u8]) -> Result<NodeKey, CryptoError> {
        EcdsaKeyPair::from_pkcs8(&ECDSA_P384_SHA384_FIXED_SIGNING, der)
            .map(NodeKey)
            .map_err(|e| CryptoError::new("reading a P-384 key", e))
    }

    /// The private key, for the node's own disk.
    pub fn to_pkcs8(&self) -> Result<Vec<u8>, CryptoError> {
        self.0.to_pkcs8v1().map(|d| d.as_ref().to_vec()).map_err(|e| CryptoError::new("writing a key", e))
    }

    /// The public key as DER, 120 bytes.
    pub fn public(&self) -> Vec<u8> {
        p384_der(self.0.public_key().as_ref())
    }

    /// ECDSA with SHA-384, as the signature's two halves of 48 bytes.
    pub fn sign(&self, message: &[u8]) -> Result<Vec<u8>, CryptoError> {
        self.0.sign(&rand::SystemRandom::new(), message).map(|s| s.as_ref().to_vec()).map_err(|e| CryptoError::new("signing", e))
    }
}

/// A new P-256 key that signs, as PKCS #8. It is for whoever keeps it sealed.
pub fn signing_key() -> Result<Vec<u8>, CryptoError> {
    let made = EcdsaKeyPair::generate(&ECDSA_P256_SHA256_ASN1_SIGNING).and_then(|key| key.to_pkcs8v1());
    made.map(|der| der.as_ref().to_vec()).map_err(|e| CryptoError::new("making a P-256 key", e))
}

/// The DER of a P-384 public key, whose point is given uncompressed.
pub(crate) fn p384_der(point: &[u8]) -> Vec<u8> {
    [&P384_DER, point].concat()
}

/// The point in the DER of a P-384 public key, which has one form here: uncompressed, with nothing
/// after it.
pub(crate) fn p384_point(public: &[u8]) -> Option<&[u8]> {
    public.strip_prefix(&P384_DER).filter(|point| point.len() == 97 && point[0] == 4)
}

/// Whether `signature` is over `message` by the key whose DER `public` is. A key has one form
/// here, uncompressed P-384 with nothing after it, so a node's key can be compared as bytes.
pub fn node_signed(public: &[u8], message: &[u8], signature: &[u8]) -> bool {
    p384_point(public).is_some_and(|point| UnparsedPublicKey::new(&ECDSA_P384_SHA384_FIXED, point).verify(message, signature).is_ok())
}

pub fn sha256(bytes: &[u8]) -> [u8; 32] {
    let mut h = Sha256::default();
    h.update(bytes);
    h.finish()
}

/// SHA-256 over bytes that come in parts.
#[derive(Clone)]
pub struct Sha256(digest::Context);

impl Default for Sha256 {
    fn default() -> Sha256 {
        Sha256(digest::Context::new(&digest::SHA256))
    }
}

impl Sha256 {
    pub fn update(&mut self, bytes: &[u8]) {
        self.0.update(bytes);
    }

    pub fn finish(self) -> [u8; 32] {
        let mut out = [0; 32];
        out.copy_from_slice(self.0.finish().as_ref());
        out
    }
}

pub(crate) fn sha384(bytes: &[u8]) -> [u8; 48] {
    let mut out = [0; 48];
    out.copy_from_slice(digest::digest(&digest::SHA384, bytes).as_ref());
    out
}

pub fn hmac_sha384(key: &[u8], message: &[u8]) -> [u8; 48] {
    let mut out = [0; 48];
    out.copy_from_slice(hmac::sign(&hmac::Key::new(hmac::HMAC_SHA384, key), message).as_ref());
    out
}

/// Whether `mac` is [`hmac_sha384`] of these, compared in a time that says nothing of either.
pub fn hmac_sha384_holds(key: &[u8], message: &[u8], mac: &[u8]) -> bool {
    hmac::verify(&hmac::Key::new(hmac::HMAC_SHA384, key), message, mac).is_ok()
}

/// `N` bytes from the system's random source.
pub fn random<const N: usize>() -> Result<[u8; N], CryptoError> {
    let mut out = [0; N];
    rand::fill(&mut out).map_err(|e| CryptoError::new("the system's random source", e))?;
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_node_key_signs_and_nothing_else_passes() {
        let key = NodeKey::generate().expect("a key");
        let key = NodeKey::from_pkcs8(&key.to_pkcs8().expect("written")).expect("read");
        let (public, sig) = (key.public(), key.sign(b"message").expect("signed"));
        assert_eq!((public.len(), sig.len()), (120, 96));
        assert!(node_signed(&public, b"message", &sig));
        assert!(!node_signed(&public, b"another", &sig));
        let other = NodeKey::generate().expect("a key").public();
        assert!(!node_signed(&other, b"message", &sig));
        // The same point in a form that is not the one.
        let y_is_odd = public[119] & 1;
        let compressed = [&P384_DER, &[2 + y_is_odd][..], &public[24..72]].concat();
        assert!(!node_signed(&compressed, b"message", &sig));
        assert!(!node_signed(&public[23..], b"message", &sig));
        assert!(!node_signed(&[&public[..], &[0]].concat(), b"message", &sig));
        assert!(!node_signed(&[], b"", &[]));
        // The curve's group order is no valid half: r = s = 0.
        assert!(!node_signed(&public, b"message", &[0; 96]));
    }

    /// RFC 4231, test case 2, and FIPS 180-2's "abc".
    #[test]
    fn known_answers() {
        let hex = |b: &[u8]| b.iter().map(|b| format!("{b:02x}")).collect::<String>();
        let mac = hmac_sha384(b"Jefe", b"what do ya want for nothing?");
        assert_eq!(hex(&mac), "af45d2e376484031617f78d2b58a6b1b9c7ef464f5a01b47e42ec3736322445e8e2240ca5e69e2c78b3239ecfab21649");
        assert!(hmac_sha384_holds(b"Jefe", b"what do ya want for nothing?", &mac));
        assert!(!hmac_sha384_holds(b"Jefe", b"what do ya want for nothing?", &mac[..47]));
        assert_eq!(hex(&sha256(b"abc")), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
    }
}
