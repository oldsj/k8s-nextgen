//! Whether a bundle is one that we released: a signature over its `SHA256SUMS`, ECDSA P-384 with
//! SHA-384 as DER, which is what `openssl dgst -sha384 -sign` makes. So the private key needs no tool
//! of ours, and never comes near a machine that builds.

use crate::CryptoError;
use aws_lc_rs::signature::{ECDSA_P384_SHA384_ASN1, UnparsedPublicKey};
use rustls::pki_types::SubjectPublicKeyInfoDer;
use rustls::pki_types::pem::PemObject;

/// The public halves that a release is signed by, each as `openssl pkey -pubout` writes it: the
/// present one, and the next one from the release before it is first used. **None is there yet: the
/// key is made before the first release, and until then nothing here can say that a bundle is ours.**
#[cfg(not(feature = "test-key"))]
fn keys() -> Result<Vec<String>, CryptoError> {
    const RELEASED: [&str; 0] = [];
    Ok(RELEASED.map(str::to_owned).to_vec())
}

/// A build with the feature `test-key` has the one key of this file, and no other build looks there.
/// The name is in the program, by which bundle/build.sh knows such a build and makes no bundle of it.
#[cfg(feature = "test-key")]
fn keys() -> Result<Vec<String>, CryptoError> {
    const TEST_KEY: &str = "/etc/nextgen-test-key.pem";
    std::fs::read_to_string(TEST_KEY).map(|key| vec![key]).map_err(|e| CryptoError::new(TEST_KEY, e))
}

/// Whether one of our keys signed `message`, and why not.
pub fn released(message: &[u8], signature: &[u8]) -> Result<(), CryptoError> {
    let keys = keys()?;
    if keys.is_empty() {
        return Err(CryptoError("this build of nextgen has no key of a release, so it can check no signature".to_owned()));
    }
    for key in keys {
        if signed_by(&key, message, signature)? {
            return Ok(());
        }
    }
    Err(CryptoError("no key of a release made this signature".to_owned()))
}

fn signed_by(key: &str, message: &[u8], signature: &[u8]) -> Result<bool, CryptoError> {
    let der = SubjectPublicKeyInfoDer::from_pem_slice(key.as_bytes()).map_err(|e| CryptoError::new("a release's key", e))?;
    let point = crate::keys::p384_point(&der).ok_or_else(|| CryptoError("a release's key is no P-384 key".to_owned()))?;
    Ok(UnparsedPublicKey::new(&ECDSA_P384_SHA384_ASN1, point).verify(message, signature).is_ok())
}

#[cfg(test)]
mod tests {
    use super::*;
    use aws_lc_rs::rand::SystemRandom;
    use aws_lc_rs::signature::{ECDSA_P384_SHA384_ASN1_SIGNING, EcdsaKeyPair, KeyPair};

    #[test]
    fn a_bundle_passes_by_our_key_alone() {
        let made = || {
            let key = EcdsaKeyPair::generate(&ECDSA_P384_SHA384_ASN1_SIGNING).expect("a key");
            let der = crate::keys::p384_der(key.public_key().as_ref());
            (format!("-----BEGIN PUBLIC KEY-----\n{}\n-----END PUBLIC KEY-----\n", crate::pem::base64(&der)), key)
        };
        let ((ours, key), (theirs, _)) = (made(), made());
        let signature = key.sign(&SystemRandom::new(), b"the sums").expect("signed");
        let signed = |by: &str, message: &[u8], signature: &[u8]| signed_by(by, message, signature).expect("a key");
        assert!(signed(&ours, b"the sums", signature.as_ref()));
        assert!(!signed(&ours, b"other sums", signature.as_ref()));
        assert!(!signed(&theirs, b"the sums", signature.as_ref()));
        assert!(!signed(&ours, b"the sums", b""));
        assert!(signed_by("no key", b"the sums", signature.as_ref()).is_err());
    }

    /// Until there is a key, nothing passes.
    #[cfg(not(feature = "test-key"))]
    #[test]
    fn a_build_with_no_key_takes_nothing() {
        assert!(released(b"", b"").is_err());
    }
}
