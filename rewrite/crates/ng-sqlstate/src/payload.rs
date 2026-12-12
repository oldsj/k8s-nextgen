//! A normal entry's payload: `v u8` = 1, the release that wrote it `u32`, then the entry as
//! strict JSON: the proposal with the commit time and running time the leader's store stamped.

use ng_model::Proposal;
use serde::{Deserialize, Serialize};

/// The payload format this build writes and reads.
pub const VERSION: u8 = 1;
/// Bytes before the JSON.
pub const PREFIX: usize = 5;

/// A proposal with its stamp, as read back.
#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Stamped {
    pub time: i64,
    pub running: i64,
    pub proposal: Proposal,
}

#[derive(Serialize)]
struct StampedRef<'a> {
    time: i64,
    running: i64,
    proposal: &'a Proposal,
}

/// Encodes a proposal and its stamp as the payload of a normal entry.
pub fn encode(release: u32, time: i64, running: i64, proposal: &Proposal) -> Result<Vec<u8>, String> {
    let mut out = Vec::with_capacity(512);
    out.push(VERSION);
    out.extend_from_slice(&release.to_le_bytes());
    serde_json::to_writer(&mut out, &StampedRef { time, running, proposal }).map_err(|e| e.to_string())?;
    Ok(out)
}

/// Reads the format byte and the release, before the rest.
pub fn release_of(payload: &[u8]) -> Result<u32, String> {
    if payload.len() < PREFIX {
        return Err(format!("a payload of {} bytes is shorter than its prefix", payload.len()));
    }
    if payload[0] != VERSION {
        return Err(format!("payload format {}, this build reads format {VERSION}", payload[0]));
    }
    Ok(u32::from_le_bytes([payload[1], payload[2], payload[3], payload[4]]))
}

/// Decodes a payload whose release `release_of` has accepted.
pub fn decode(payload: &[u8]) -> Result<Stamped, String> {
    release_of(payload)?;
    serde_json::from_slice(&payload[PREFIX..]).map_err(|e| format!("the entry's JSON: {e}"))
}

/// The stamp alone, for a member that continues the clocks from its log at start.
pub fn stamp_of(payload: &[u8]) -> Result<(i64, i64), String> {
    let s = decode(payload)?;
    Ok((s.time, s.running))
}
