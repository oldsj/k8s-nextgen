//! The root key and what is derived from it.

use crate::CryptoError;
use aws_lc_rs::aead::{AES_256_GCM, Aad, NONCE_LEN, Nonce, RandomizedNonceKey};
use aws_lc_rs::hkdf;

/// The cluster's root key: 32 bytes in a file only its owner reads. Everything that must be the
/// same after a restore is derived from it, each under a label of its own.
pub struct RootKey([u8; 32]);

/// What a derived key is for. The label names the algorithm and a number, so another one is
/// another key. A label is never changed: that would change the key.
pub(crate) enum Purpose {
    ClusterAuthority,
    RouteAuthority,
    JoinFiles,
    Secrets,
    SecretRequests,
    SecretMarks,
    DnsRecords,
    Repositories,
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
            Purpose::RouteAuthority => b"nextgen route authority, ECDSA P-384, 1",
            Purpose::JoinFiles => b"nextgen join files, HMAC-SHA-384, 1",
            Purpose::Secrets => b"nextgen secrets, AES-256-GCM, 1",
            Purpose::SecretRequests => b"nextgen secret requests, HMAC-SHA-384, 1",
            Purpose::SecretMarks => b"nextgen secret marks, HMAC-SHA-384, 1",
            Purpose::DnsRecords => b"nextgen DNS records, HMAC-SHA-384, 1",
            Purpose::Repositories => b"nextgen backup repositories, HKDF-SHA-384, 1",
        };
        derived(&self.0, &[label])
    }
}

/// HKDF-SHA-384 with no salt, and these parts one after the other as its info.
fn derived(key: &[u8], info: &[&[u8]]) -> Result<[u8; 48], CryptoError> {
    let mut out = [0; 48];
    hkdf::Salt::none(hkdf::HKDF_SHA384)
        .extract(key)
        .expand(info, hkdf::HKDF_SHA384)
        .and_then(|okm| okm.fill(&mut out))
        .map_err(|e| CryptoError::new("deriving a key", e))?;
    Ok(out)
}

/// What a join file's token is made and known by. Nothing of a file is kept: the token holds its
/// own end, and a MAC over it and the node's identity.
pub struct JoinKey([u8; 48]);

impl JoinKey {
    pub fn new(root: &RootKey) -> Result<JoinKey, CryptoError> {
        root.derive(&Purpose::JoinFiles).map(JoinKey)
    }

    fn mac(&self, node: [u8; 16], until: [u8; 8]) -> [u8; 48] {
        crate::hmac_sha384(&self.0, &[&node[..], &until].concat())
    }

    /// A token for the node with this identity, good until a time in milliseconds since 1970.
    pub fn token(&self, node: [u8; 16], until: i64) -> [u8; 32] {
        let until = until.to_be_bytes();
        let mut out = [0; 32];
        out[..8].copy_from_slice(&until);
        out[8..].copy_from_slice(&self.mac(node, until)[..24]);
        out
    }

    /// Until when a token is good. None: it was not made here for this node.
    pub fn until(&self, node: [u8; 16], token: &[u8]) -> Option<i64> {
        let (until, mac) = token.split_first_chunk::<8>()?;
        // The full MAC of each side's 24 bytes is compared, so the time says nothing of them.
        let key = self.mac(node, *until);
        let ours = crate::hmac_sha384(&key, &key[..24]);
        (mac.len() == 24 && crate::hmac_sha384_holds(&key, mac, &ours)).then(|| i64::from_be_bytes(*until))
    }
}

/// What the values of secrets are sealed under, what the store keeps of a request that has one, and
/// what tells that a controller made one. And the base of the keys of volumes' backups.
pub struct SealKey {
    values: RandomizedNonceKey,
    requests: [u8; 48],
    marks: [u8; 48],
    repositories: [u8; 48],
}

/// Where the backups of one volume are at the target, and what opens them.
pub struct Repository {
    pub name: String,
    pub key: [u8; 32],
}

impl SealKey {
    pub fn new(root: &RootKey) -> Result<SealKey, CryptoError> {
        let key = root.derive(&Purpose::Secrets)?;
        let values = RandomizedNonceKey::new(&AES_256_GCM, &key[..32]).map_err(|e| CryptoError::new("the sealing key", e))?;
        Ok(SealKey { values, requests: root.derive(&Purpose::SecretRequests)?, marks: root.derive(&Purpose::SecretMarks)?, repositories: root.derive(&Purpose::Repositories)? })
    }

    /// The nonce, which is random, then the value encrypted, then its tag. It opens under the same
    /// name and no other.
    pub fn seal(&self, name: &[u8], mut value: Vec<u8>) -> Result<Vec<u8>, CryptoError> {
        let nonce = self.values.seal_in_place_append_tag(Aad::from(name), &mut value).map_err(|e| CryptoError::new("sealing", e))?;
        Ok([&nonce.as_ref()[..], &value].concat())
    }

    /// None: it was not sealed under this key and this name, or it was changed since.
    pub fn open(&self, name: &[u8], sealed: &[u8]) -> Option<Vec<u8>> {
        let (nonce, value) = sealed.split_first_chunk::<NONCE_LEN>()?;
        let mut value = value.to_vec();
        let open = self.values.open_in_place(Nonce::from(nonce), Aad::from(name), &mut value).ok()?.len();
        value.truncate(open);
        Some(value)
    }

    /// Tells one request from another, and lets nobody without the key try guesses of its values.
    pub fn request(&self, content: &[u8]) -> [u8; 48] {
        crate::hmac_sha384(&self.requests, content)
    }

    /// The mark of a secret that a controller made (ADR 0029), over whose it is and what it has.
    pub fn mark(&self, content: &[u8]) -> [u8; 48] {
        crate::hmac_sha384(&self.marks, content)
    }

    /// The repository of a volume's backups (ADR 0029), by the identity of its tenant and its name
    /// there. A tenant that is deleted and made again has another identity, and so none of the earlier
    /// one's. The identity stands in the name, so that who has the root key and lost the store can
    /// derive the key of each repository that is found at the target.
    ///
    /// **What this gives can never change once a backup exists:** nothing would open it any more.
    pub fn repository(&self, tenant: [u8; 16], volume: &str) -> Result<Repository, CryptoError> {
        let length = |b: &[u8]| u64::try_from(b.len()).unwrap_or(u64::MAX).to_be_bytes();
        let of = |label: &[u8]| {
            // Each with its length, so that no two pairs come to the same bytes.
            derived(&self.repositories, &[label, &length(&tenant), &tenant, &length(volume.as_bytes()), volume.as_bytes()])
        };
        let hex = |b: &[u8]| b.iter().map(|b| format!("{b:02x}")).collect::<String>();
        let name = format!("{}-{}", hex(&tenant), hex(&of(b"name")?[..16]));
        let mut key = [0; 32];
        key.copy_from_slice(&of(b"key")?[..32]);
        Ok(Repository { name, key })
    }
}

/// By what the cluster knows a DNS record that it wrote (ADR 0025), also one that its store has
/// forgotten: a store from a backup has the same key.
pub struct RecordKey([u8; 48]);

impl RecordKey {
    pub fn new(root: &RootKey) -> Result<RecordKey, CryptoError> {
        root.derive(&Purpose::DnsRecords).map(RecordKey)
    }

    /// Over the record's name and what it holds. It is published beside the record.
    pub fn mark(&self, content: &[u8]) -> [u8; 48] {
        crate::hmac_sha384(&self.0, content)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_token_is_for_one_node_until_one_time() {
        let key = |digit: &str| JoinKey::new(&RootKey::parse(&digit.repeat(64)).expect("a key")).expect("derived");
        let token = key("1").token([1; 16], 5000);
        assert_eq!(key("1").until([1; 16], &token), Some(5000));
        assert_eq!(key("1").until([2; 16], &token), None);
        assert_eq!(key("2").until([1; 16], &token), None);
        assert_eq!(key("1").until([1; 16], &token[..31]), None);
        for i in 0..32 {
            let mut other = token;
            other[i] ^= 1;
            assert_eq!(key("1").until([1; 16], &other), None, "byte {i}");
        }
    }

    #[test]
    fn a_value_opens_under_its_own_key_and_name_only() {
        let key = |digit: &str| SealKey::new(&RootKey::parse(&digit.repeat(64)).expect("a key")).expect("derived");
        let sealed = key("1").seal(b"a", b"hunter2".to_vec()).expect("sealed");
        assert_eq!(key("1").open(b"a", &sealed).as_deref(), Some(&b"hunter2"[..]));
        assert_ne!(key("1").seal(b"a", b"hunter2".to_vec()).expect("sealed"), sealed, "one nonce twice");
        assert_eq!(key("1").open(b"b", &sealed), None);
        assert_eq!(key("2").open(b"a", &sealed), None);
        for i in 0..sealed.len() {
            let mut other = sealed.clone();
            other[i] ^= 1;
            assert_eq!(key("1").open(b"a", &other), None, "byte {i}");
            assert_eq!(key("1").open(b"a", &sealed[..i]), None, "cut at {i}");
        }
        assert_ne!(key("1").request(b"a"), key("2").request(b"a"));
    }

    /// Another answer than these would leave every backup that was ever made with nothing to open it.
    /// They were worked out apart from this code. A test that fails here is right, and the code is not.
    #[test]
    fn a_volumes_repository_never_changes() {
        let key = SealKey::new(&RootKey::parse(&"5a".repeat(32)).expect("a key")).expect("derived");
        let tenant: [u8; 16] = std::array::from_fn(|i| u8::try_from(i).expect("small"));
        let of = |tenant, volume| key.repository(tenant, volume).expect("a repository");
        let r = of(tenant, "db");
        assert_eq!(r.name, "000102030405060708090a0b0c0d0e0f-35d7b0b2c7f16a045f51ee34af7498f1");
        assert_eq!(r.key.map(|b| format!("{b:02x}")).concat(), "359aed7042615a4a652ac36b48d087eed2d33261e027baf5a7584393dab908e2");
        for other in [of([0; 16], "db"), of(tenant, "db2")] {
            assert!(other.name != r.name && other.key != r.key);
        }
    }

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
