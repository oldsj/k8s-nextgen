//! The cluster's authority: it signs the control plane's certificate and nothing else.
//!
//! Its key is derived from the root key, so it is the same at each start and after a restore, and
//! nothing about it is stored. Its own certificate is made again at each start: clients pin the
//! key. The certificate says, as a critical constraint, that the authority vouches for one name
//! and for no address, for any other program that is told to trust it.

use crate::CryptoError;
use crate::pin::Pin;
use crate::root::{Purpose, RootKey};
use crate::tls::SERVER_NAME;
use aws_lc_rs::agreement;
use aws_lc_rs::encoding::{AsBigEndian, EcPublicKeyUncompressedBin};
use aws_lc_rs::signature::{ECDSA_P384_SHA384_ASN1_SIGNING, EcdsaKeyPair, KeyPair};
use rcgen::{
    BasicConstraints, CertificateParams, CidrSubnet, DistinguishedName, DnType, ExtendedKeyUsagePurpose, GeneralSubtree, IsCa,
    Issuer, KeyUsagePurpose, NameConstraints, PKCS_ECDSA_P384_SHA384, PublicKeyData, SanType, SigningKey, date_time_ymd,
};
use rustls::SignatureScheme;
use rustls::crypto::aws_lc_rs::sign::any_ecdsa_type;
use rustls::pki_types::CertificateDer;
use rustls::server::{ClientHello, ResolvesServerCert};
use rustls::sign::CertifiedKey;
use std::fmt;
use std::net::{Ipv4Addr, Ipv6Addr};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, SystemTime};

/// How long the control plane's certificate lives. Another is made at two thirds of it.
const LIFE: Duration = Duration::from_secs(7 * 24 * 3600);
/// When the authority's certificate starts, and every certificate it signs.
const START: (i32, u8, u8) = (2026, 1, 1);

/// The authority's private key, as `rcgen` signs with it.
struct AuthorityKey(EcdsaKeyPair);

impl PublicKeyData for AuthorityKey {
    fn der_bytes(&self) -> &[u8] {
        self.0.public_key().as_ref()
    }
    fn algorithm(&self) -> &'static rcgen::SignatureAlgorithm {
        &PKCS_ECDSA_P384_SHA384
    }
}

impl SigningKey for AuthorityKey {
    fn sign(&self, message: &[u8]) -> Result<Vec<u8>, rcgen::Error> {
        let signed = self.0.sign(&aws_lc_rs::rand::SystemRandom::new(), message);
        signed.map(|s| s.as_ref().to_vec()).map_err(|_| rcgen::Error::RemoteKeyError)
    }
}

struct Leaf {
    made: SystemTime,
    key: Arc<CertifiedKey>,
}

pub struct Authority {
    issuer: Issuer<'static, AuthorityKey>,
    certificate: CertificateDer<'static>,
    pin: Pin,
    leaf: Mutex<Leaf>,
}

impl Authority {
    /// The authority of the cluster whose root key this is, with a certificate for its control
    /// plane ready.
    pub fn new(root: &RootKey) -> Result<Authority, CryptoError> {
        let key = derived_key(root)?;
        let mut name = DistinguishedName::new();
        name.push(DnType::CommonName, "nextgen cluster authority");
        let mut params = CertificateParams::default();
        params.distinguished_name = name;
        params.is_ca = IsCa::Ca(BasicConstraints::Constrained(0));
        params.key_usages = vec![KeyUsagePurpose::KeyCertSign];
        params.name_constraints = Some(NameConstraints {
            permitted_subtrees: vec![GeneralSubtree::DnsName(SERVER_NAME.to_owned())],
            // A list of names says nothing of addresses, so all of these are shut out by name.
            excluded_subtrees: vec![
                GeneralSubtree::IpAddress(CidrSubnet::from_addr_prefix(Ipv4Addr::UNSPECIFIED.into(), 0)),
                GeneralSubtree::IpAddress(CidrSubnet::from_addr_prefix(Ipv6Addr::UNSPECIFIED.into(), 0)),
            ],
        });
        // The authority ends when its key is replaced, not on a date: a node that was off for a
        // year must find its cluster again. RFC 5280, 4.1.2.5, gives this date for "no end".
        params.not_before = date_time_ymd(START.0, START.1, START.2);
        params.not_after = date_time_ymd(9999, 12, 31);
        let certificate = params.self_signed(&key).map_err(|e| CryptoError::new("the authority's certificate", e))?;
        let pin = Pin::of(&key.subject_public_key_info());
        let issuer = Issuer::new(params, key);
        let certificate = certificate.der().clone();
        let leaf = Mutex::new(issue(&issuer, &certificate, SystemTime::now())?);
        Ok(Authority { issuer, certificate, pin, leaf })
    }

    pub fn pin(&self) -> Pin {
        self.pin
    }

    /// The control plane's certificate at `now`: the one there is, or another when that one is
    /// two thirds through its life or was made in a future the clock has left. Nothing wakes for
    /// it: a handshake asks.
    fn leaf(&self, now: SystemTime) -> Arc<CertifiedKey> {
        // Poisoned: a handshake panicked with the lock held. What is there is still whole.
        let mut leaf = self.leaf.lock().unwrap_or_else(PoisonError::into_inner);
        let fresh = now.duration_since(leaf.made).is_ok_and(|age| age < LIFE * 2 / 3);
        // If another cannot be made, the old one has a third of its life left for a next try.
        if !fresh && let Ok(next) = issue(&self.issuer, &self.certificate, now) {
            *leaf = next;
        }
        Arc::clone(&leaf.key)
    }
}

/// The authority's P-384 key, whose number is the derived 48 bytes themselves.
fn derived_key(root: &RootKey) -> Result<AuthorityKey, CryptoError> {
    let secret = root.derive(&Purpose::ClusterAuthority)?;
    // 48 bytes at or past the curve's order are no key: one root key in 2^190.
    let bad = |e: &dyn fmt::Display| CryptoError::new("this root key gives no authority; make another", e);
    let private = agreement::PrivateKey::from_private_key(&agreement::ECDH_P384, &secret).map_err(|e| bad(&e))?;
    let public = private.compute_public_key().map_err(|e| bad(&e))?;
    let point: EcPublicKeyUncompressedBin<'_> = public.as_be_bytes().map_err(|e| bad(&e))?;
    EcdsaKeyPair::from_private_key_and_public_key(&ECDSA_P384_SHA384_ASN1_SIGNING, &secret, point.as_ref())
        .map(AuthorityKey)
        .map_err(|e| bad(&e))
}

/// A certificate for the control plane, on a fresh key that is held in memory only.
fn issue(issuer: &Issuer<'_, AuthorityKey>, root: &CertificateDer<'static>, now: SystemTime) -> Result<Leaf, CryptoError> {
    let bad = |e: &dyn fmt::Display| CryptoError::new("the control plane's certificate", e);
    let since_1970 = now.duration_since(SystemTime::UNIX_EPOCH).map_err(|e| bad(&e))?;
    let now_utc = date_time_ymd(1970, 1, 1) + since_1970;
    let mut params = CertificateParams::default();
    params.distinguished_name = DistinguishedName::new();
    params.subject_alt_names = vec![SanType::DnsName(SERVER_NAME.try_into().map_err(|e| bad(&e))?)];
    params.key_usages = vec![KeyUsagePurpose::DigitalSignature];
    params.extended_key_usages = vec![ExtendedKeyUsagePurpose::ServerAuth];
    // Not the hour it was made: a machine that starts with its clock behind can still connect.
    params.not_before = date_time_ymd(START.0, START.1, START.2);
    params.not_after = now_utc + LIFE;
    let key = rcgen::KeyPair::generate_for(&PKCS_ECDSA_P384_SHA384).map_err(|e| bad(&e))?;
    let certificate = params.signed_by(&key, issuer).map_err(|e| bad(&e))?;
    let key = any_ecdsa_type(&key.into()).map_err(|e| bad(&e))?;
    Ok(Leaf { made: now, key: Arc::new(CertifiedKey::new(vec![certificate.der().clone(), root.clone()], key)) })
}

impl fmt::Debug for Authority {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "Authority({})", self.pin)
    }
}

impl ResolvesServerCert for Authority {
    fn resolve(&self, hello: ClientHello<'_>) -> Option<Arc<CertifiedKey>> {
        let signs = hello.signature_schemes().contains(&SignatureScheme::ECDSA_NISTP384_SHA384);
        signs.then(|| self.leaf(SystemTime::now()))
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    pub(crate) fn authority(byte: &str) -> Authority {
        Authority::new(&RootKey::parse(&byte.repeat(32)).expect("a root key")).expect("an authority")
    }

    /// A chain for `name` that the authority of this root key signed, whatever its constraints say.
    pub(crate) fn chain_for(byte: &str, name: SanType, usage: ExtendedKeyUsagePurpose) -> Vec<CertificateDer<'static>> {
        let authority = authority(byte);
        let mut params = CertificateParams::default();
        params.subject_alt_names = vec![name];
        params.extended_key_usages = vec![usage];
        let key = rcgen::KeyPair::generate_for(&PKCS_ECDSA_P384_SHA384).expect("a key");
        let leaf = params.signed_by(&key, &authority.issuer).expect("signed");
        vec![leaf.der().clone(), authority.certificate.clone()]
    }

    impl Authority {
        /// What its control plane shows now.
        pub(crate) fn served(&self) -> Vec<CertificateDer<'static>> {
            self.leaf(SystemTime::now()).cert.clone()
        }
    }

    #[test]
    fn the_same_root_key_is_the_same_authority() {
        assert_eq!(authority("07").pin(), authority("07").pin());
        assert_ne!(authority("07").pin(), authority("08").pin());
    }

    #[test]
    fn a_certificate_is_made_again_at_two_thirds_of_its_life() {
        let a = authority("07");
        let made = a.leaf.lock().expect("whole").made;
        let first = a.leaf(made);
        assert!(Arc::ptr_eq(&first, &a.leaf(made + LIFE / 2)));
        let second = a.leaf(made + LIFE * 2 / 3);
        assert!(!Arc::ptr_eq(&first, &second));
        assert_ne!(first.cert[0], second.cert[0]);
        assert_eq!(first.cert[1], second.cert[1]);
        // The clock was ahead, and is set right: a certificate from the future is no use.
        assert!(!Arc::ptr_eq(&second, &a.leaf(made)));
    }
}
