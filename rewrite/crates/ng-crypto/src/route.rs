//! The authority of the cluster's own domain (ADR 0025): it signs the certificates of routes under
//! that domain and nothing else.
//!
//! Its key is derived from the root key under a label of its own and is never stored, so it is the
//! same after a restart and after a restore. Its root says, as a critical constraint, that it
//! vouches for names under the domain and for no address: whoever installs it on a device trusts
//! the cluster for those names and for no others.

use crate::authority::{AuthorityKey, signing};
use crate::root::{Purpose, RootKey};
use crate::{CryptoError, random};
use aws_lc_rs::signature::{ECDSA_P256_SHA256_ASN1_SIGNING, EcdsaKeyPair, KeyPair as _};
use rcgen::{
    BasicConstraints, CertificateParams, CidrSubnet, DistinguishedName, DnType, ExtendedKeyUsagePurpose, GeneralSubtree, IsCa, Issuer,
    KeyPair, KeyUsagePurpose, NameConstraints, PKCS_ECDSA_P256_SHA256, PublicKeyData, SanType, SerialNumber, date_time_ymd,
};
use rustls::pki_types::{CertificateDer, PrivatePkcs8KeyDer};
use std::net::{Ipv4Addr, Ipv6Addr};
use std::time::Duration;

/// When the root starts and ends. Every device has to trust another before then.
const FROM: (i32, u8, u8) = (2026, 1, 1);
const UNTIL: (i32, u8, u8) = (2046, 1, 1);

/// What the authority's key is made of.
pub struct RouteKey([u8; 48]);

impl RouteKey {
    pub fn new(root: &RootKey) -> Result<RouteKey, CryptoError> {
        root.derive(&Purpose::RouteAuthority).map(RouteKey)
    }
}

pub struct RouteAuthority {
    issuer: Issuer<'static, AuthorityKey>,
    domain: String,
    root: Vec<u8>,
}

/// A certificate that was just issued.
pub struct Issued {
    /// The certificate, then the root that signed it, each as DER.
    pub chain: Vec<Vec<u8>>,
    /// In hex.
    pub serial: String,
}

/// A P-256 key, as the certificate for it names it.
struct Public(Vec<u8>);

impl PublicKeyData for Public {
    fn der_bytes(&self) -> &[u8] {
        &self.0
    }
    fn algorithm(&self) -> &'static rcgen::SignatureAlgorithm {
        &PKCS_ECDSA_P256_SHA256
    }
}

/// The public half of a P-256 key that signs, given as PKCS #8.
pub fn public_half(key: &[u8]) -> Result<Vec<u8>, CryptoError> {
    let pair = EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_ASN1_SIGNING, key).map_err(|e| CryptoError::new("a certificate's key", e))?;
    Ok(pair.public_key().as_ref().to_vec())
}

/// What asks another authority for a certificate of these names, for a P-256 key given as PKCS #8:
/// a request of PKCS #10, as DER, signed with that key.
pub fn certificate_request(key: &[u8], names: &[&str]) -> Result<Vec<u8>, CryptoError> {
    let bad = |e: rcgen::Error| CryptoError::new("the request for a certificate", e);
    let key = KeyPair::from_pkcs8_der_and_sign_algo(&PrivatePkcs8KeyDer::from(key), &PKCS_ECDSA_P256_SHA256).map_err(bad)?;
    let mut params = CertificateParams::default();
    params.distinguished_name = DistinguishedName::new();
    params.subject_alt_names = dns_names(names)?;
    Ok(params.serialize_request(&key).map_err(bad)?.der().to_vec())
}

fn dns_names(names: &[&str]) -> Result<Vec<SanType>, CryptoError> {
    let one = |n: &&str| Ok(SanType::DnsName((*n).try_into()?));
    names.iter().map(one).collect::<Result<_, rcgen::Error>>().map_err(|e| CryptoError::new("a certificate's names", e))
}

/// No two certificates of one authority have one number, also of one key: a browser that knows two
/// refuses both.
fn serial() -> Result<Vec<u8>, CryptoError> {
    let mut number: [u8; 16] = random()?;
    // Above zero, and of one length.
    number[0] = number[0] & 0x7f | 0x40;
    Ok(number.to_vec())
}

impl RouteAuthority {
    /// Of a domain in lowercase. `kept` is the root as it was made first, as DER. A signature is
    /// another each time it is made, so a root that is made again has the same key and another
    /// fingerprint, and a person who compares the two would take it for a stranger's. One that is
    /// kept is used again only if it is this authority's for this domain.
    pub fn new(key: &RouteKey, domain: &str, kept: Option<&[u8]>) -> Result<RouteAuthority, CryptoError> {
        let bad = |e: rcgen::Error| CryptoError::new("the root of the cluster's own domain", e);
        let mut name = DistinguishedName::new();
        name.push(DnType::CommonName, RouteAuthority::name(domain));
        let mut params = CertificateParams::default();
        params.distinguished_name = name;
        params.serial_number = Some(SerialNumber::from(serial()?));
        params.is_ca = IsCa::Ca(BasicConstraints::Constrained(0));
        params.key_usages = vec![KeyUsagePurpose::KeyCertSign];
        params.name_constraints = Some(NameConstraints {
            permitted_subtrees: vec![GeneralSubtree::DnsName(domain.to_owned())],
            // A list of names says nothing of addresses, so all of these are shut out by name.
            excluded_subtrees: vec![
                GeneralSubtree::IpAddress(CidrSubnet::from_addr_prefix(Ipv4Addr::UNSPECIFIED.into(), 0)),
                GeneralSubtree::IpAddress(CidrSubnet::from_addr_prefix(Ipv6Addr::UNSPECIFIED.into(), 0)),
            ],
        });
        params.not_before = date_time_ymd(FROM.0, FROM.1, FROM.2);
        params.not_after = date_time_ymd(UNTIL.0, UNTIL.1, UNTIL.2);
        let key = signing(&key.0)?;
        let made = params.self_signed(&key).map_err(bad)?.der().to_vec();
        let root = kept.filter(|kept| alike(kept, &made)).map_or(made, <[u8]>::to_vec);
        Ok(RouteAuthority { issuer: Issuer::new(params, key), domain: domain.to_owned(), root })
    }

    /// What its certificates name as their issuer.
    pub fn name(domain: &str) -> String {
        format!("nextgen routes of {domain}")
    }

    /// When its root ends, in milliseconds since 1970.
    pub fn ends_ms() -> i64 {
        date_time_ymd(UNTIL.0, UNTIL.1, UNTIL.2).unix_timestamp() * 1000
    }

    /// Its certificate, as DER.
    pub fn root(&self) -> &[u8] {
        &self.root
    }

    /// For these names, each the domain or below it, and the key whose [`public_half`] this is. Both
    /// times are in milliseconds since 1970.
    pub fn issue(&self, names: &[&str], public: &[u8], from_ms: i64, until_ms: i64) -> Result<Issued, CryptoError> {
        let own = |name: &&str| {
            let name = name.strip_prefix("*.").unwrap_or(name);
            name == self.domain || name.strip_suffix(&self.domain).is_some_and(|before| before.ends_with('.'))
        };
        // The constraint holds only for who checks it.
        if names.is_empty() || !names.iter().all(own) {
            return Err(CryptoError(format!("this authority signs for {} and what is under it, and not for {}", self.domain, names.join(", "))));
        }
        self.sign(names, public, from_ms, until_ms)
    }

    fn sign(&self, names: &[&str], public: &[u8], from_ms: i64, until_ms: i64) -> Result<Issued, CryptoError> {
        let bad = |e: rcgen::Error| CryptoError::new("a route's certificate", e);
        let time = |ms: i64| date_time_ymd(1970, 1, 1) + Duration::from_millis(u64::try_from(ms).unwrap_or(0));
        let serial = serial()?;
        let mut params = CertificateParams::default();
        params.distinguished_name = DistinguishedName::new();
        params.serial_number = Some(SerialNumber::from(serial.clone()));
        params.subject_alt_names = dns_names(names)?;
        params.key_usages = vec![KeyUsagePurpose::DigitalSignature];
        params.extended_key_usages = vec![ExtendedKeyUsagePurpose::ServerAuth];
        params.use_authority_key_identifier_extension = true;
        (params.not_before, params.not_after) = (time(from_ms), time(until_ms));
        let certificate = params.signed_by(&Public(public.to_vec()), &self.issuer).map_err(bad)?;
        let serial = serial.iter().map(|b| format!("{b:02x}")).collect();
        Ok(Issued { chain: vec![certificate.der().to_vec(), self.root.clone()], serial })
    }
}

/// Whether two roots say the same to who trusts them: one name, one key, one constraint.
fn alike(one: &[u8], other: &[u8]) -> bool {
    let (one, other) = (CertificateDer::from(one), CertificateDer::from(other));
    let (one, other) = (webpki::anchor_from_trusted_cert(&one), webpki::anchor_from_trusted_cert(&other));
    one.ok().zip(other.ok()).is_some_and(|(one, other)| one == other)
}

#[cfg(test)]
mod tests {
    use super::*;
    use rustls::crypto::aws_lc_rs::default_provider;
    use rustls::pki_types::UnixTime;
    use webpki::{EndEntityCert, KeyUsage, anchor_from_trusted_cert};

    const DAY: i64 = 86_400_000;
    /// The first of January 2027.
    const NOW: i64 = 1_798_761_600_000;

    fn key(byte: &str) -> RouteKey {
        RouteKey::new(&RootKey::parse(&byte.repeat(32)).expect("a root key")).expect("a key")
    }

    fn authority(byte: &str, domain: &str, kept: Option<&[u8]>) -> RouteAuthority {
        RouteAuthority::new(&key(byte), domain, kept).expect("an authority")
    }

    fn public() -> Vec<u8> {
        public_half(&crate::signing_key().expect("a key")).expect("its public half")
    }

    /// Whether who trusts this root takes a chain, as a client that checks everything does.
    fn trusts(root: &[u8], chain: &[Vec<u8>], at: i64) -> Result<(), webpki::Error> {
        let (root, leaf) = (CertificateDer::from(root), CertificateDer::from(&chain[0][..]));
        let anchors = [anchor_from_trusted_cert(&root)?];
        let at = UnixTime::since_unix_epoch(Duration::from_millis(at.unsigned_abs()));
        let algorithms = default_provider().signature_verification_algorithms.all;
        EndEntityCert::try_from(&leaf)?.verify_for_usage(algorithms, &anchors, &[], at, KeyUsage::server_auth(), None, None).map(|_| ())
    }

    #[test]
    fn a_root_is_the_same_as_long_as_it_is_kept_and_no_other_is_taken_for_it() {
        let first = authority("07", "home.internal", None);
        let again = authority("07", "home.internal", None);
        let issued = first.issue(&["home.internal", "*.home.internal"], &public(), NOW, NOW + DAY).expect("issued");
        assert_ne!(first.root(), again.root());
        assert_eq!(trusts(again.root(), &issued.chain, NOW), Ok(()), "a device that has either trusts both");
        assert_eq!(authority("07", "home.internal", Some(first.root())).root(), first.root());
        for other in [authority("08", "home.internal", None), authority("07", "other.internal", None)] {
            assert_ne!(authority("07", "home.internal", Some(other.root())).root(), other.root());
            assert!(trusts(other.root(), &issued.chain, NOW).is_err());
        }
        assert_eq!(trusts(first.root(), &issued.chain, NOW + 2 * DAY).err().map(|e| matches!(e, webpki::Error::CertExpired { .. })), Some(true));
    }

    #[test]
    fn a_request_is_of_its_own_key_and_all_its_names() {
        let key = crate::signing_key().expect("a key");
        let request = certificate_request(&key, &["example.com", "*.example.com"]).expect("a request");
        let holds = |part: &[u8]| request.windows(part.len()).any(|w| w == part);
        assert!(holds(&public_half(&key).expect("its public half")) && holds(b"\x82\x0bexample.com") && holds(b"\x82\x0d*.example.com"));
        assert!(!holds(&public()));
    }

    /// Also when its key signs for a name outside, as whoever took the key could make it do.
    #[test]
    fn a_root_vouches_for_its_own_domain_alone() {
        let a = authority("07", "home.internal", None);
        for good in ["home.internal", "*.home.internal", "page.home.internal"] {
            let issued = a.issue(&[good], &public(), NOW, NOW + DAY).expect(good);
            assert_eq!(trusts(a.root(), &issued.chain, NOW), Ok(()), "{good}");
        }
        for bad in ["bank.example.com", "*.example.com", "nothome.internal", "other.internal"] {
            assert!(a.issue(&["home.internal", bad], &public(), NOW, NOW + DAY).is_err(), "{bad}");
            let forged = a.sign(&[bad], &public(), NOW, NOW + DAY).expect("signed");
            assert_eq!(trusts(a.root(), &forged.chain, NOW), Err(webpki::Error::NameConstraintViolation), "{bad}");
        }
        assert!(a.issue(&[], &public(), NOW, NOW + DAY).is_err());
    }
}
