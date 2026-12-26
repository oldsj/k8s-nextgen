//! Where a volume's backups are at the target, and what opens them, for `scripts/node/backups-run.sh`: by
//! the function that `ngd` orders them with, from the cluster's root key.
//!
//! ```text
//! repository ROOT-KEY-FILE TENANT-ID VOLUME
//! ```
//!
//! Prints the repository's name and its key in hex, with a space between.

use ng_crypto::{RootKey, SealKey};
use std::error::Error;

fn main() -> Result<(), Box<dyn Error>> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let [file, tenant, volume] = args.as_slice() else { return Err("usage: repository ROOT-KEY-FILE TENANT-ID VOLUME".into()) };
    let tenant = u128::from_str_radix(&tenant.replace('-', ""), 16)?.to_be_bytes();
    let of = SealKey::new(&RootKey::parse(&std::fs::read_to_string(file)?)?)?.repository(tenant, volume)?;
    let key: String = of.key.iter().map(|b| format!("{b:02x}")).collect();
    println!("{} {key}", of.name);
    Ok(())
}
