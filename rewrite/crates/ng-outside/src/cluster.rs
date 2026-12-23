//! The cluster's own authority for the routes of its own domain, as the runtime asks it. It is no
//! system outside, and is asked as one: what it does reads a value, which no controller sees.

use ng_control::{System, parse_id, time, unanswered};
use ng_crypto::{RouteAuthority, RouteKey, from_pem, pem, public_half};
use ng_model::Id;
use ng_secrets::{NoValue, Secrets};
use serde_json::{Value as Json, json};
use std::pin::Pin;
use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};

pub(crate) const SYSTEM: &str = "cluster";
/// The field of an own secret that has its key.
pub(crate) const FIELD: &str = "key";
/// A device's clock may be this far behind.
const BEFORE_MS: i64 = 3_600_000;

pub(crate) struct Cluster {
    pub key: Arc<RouteKey>,
    pub secrets: Secrets,
}

impl System for Cluster {
    fn name(&self) -> &'static str {
        SYSTEM
    }

    /// Looks for the value of an own secret's version, and says `here`, or `lost` and why. With a
    /// domain in the step the version is a key to sign with, and there is a certificate for it.
    fn take(&self, _: Id, step: Json) -> Pin<Box<dyn Future<Output = Json> + Send + '_>> {
        let (key, secrets) = (Arc::clone(&self.key), self.secrets.clone());
        Box::pin(async move {
            let taken = tokio::task::spawn_blocking(move || {
                let Some((secret, version)) = step["secret"].as_str().and_then(parse_id).zip(step["version"].as_u64()) else { return unanswered("the step names no version of a secret") };
                let value = match secrets.delivered(secret, version) {
                    Ok(fields) => fields.into_iter().find(|f| f.name == FIELD).map(|f| f.value),
                    Err(NoValue::Missing) => return json!({"lost": "its file is not there"}),
                    Err(NoValue::Failed(why)) => {
                        eprintln!("ngd: version {version} of a key of the cluster's own cannot be read, and another is made: {why}");
                        return json!({"lost": "its file cannot be read, or does not open"});
                    }
                };
                let Some(value) = value else { return json!({"lost": format!("it has no field {FIELD}")}) };
                match step["domain"].as_str() {
                    None => json!({"here": true}),
                    Some(domain) => issued(&key, domain, value.expose(), &step).unwrap_or_else(|why| json!({"failed": why})),
                }
            });
            taken.await.unwrap_or_else(|_| unanswered("the authority came to a fault in its code"))
        })
    }
}

fn issued(key: &RouteKey, domain: &str, value: &[u8], step: &Json) -> Result<Json, String> {
    let says = |e: ng_crypto::CryptoError| e.to_string();
    let life = step["life_ms"].as_i64().ok_or("the step names no life")?;
    let now = SystemTime::now().duration_since(UNIX_EPOCH).ok().and_then(|d| i64::try_from(d.as_millis()).ok()).ok_or("this machine's clock is before 1970")?;
    // The root that devices may have by now, which is the last of the chain that is served.
    let kept = from_pem(step["kept"].as_str().unwrap_or_default()).map_err(says)?.pop();
    let authority = RouteAuthority::new(key, domain, kept.as_deref()).map_err(says)?;
    let names = [domain.to_owned(), format!("*.{domain}")];
    let of: Vec<&str> = names.iter().map(String::as_str).collect();
    let made = authority.issue(&of, &public_half(value).map_err(says)?, now - BEFORE_MS, now + life).map_err(says)?;
    let chain: String = made.chain.iter().map(|der| pem(der)).collect();
    Ok(json!({
        "here": true, "names": names, "issuer": RouteAuthority::name(domain), "serial": made.serial, "chain": chain,
        "not_before": time(now - BEFORE_MS), "not_after": time(now + life), "renew_at": time(now + life / 3 * 2),
    }))
}
