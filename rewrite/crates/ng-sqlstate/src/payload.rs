//! A normal entry's payload: `v u8` = 1, the release a member needs to read it `u32`, then the
//! entry as strict JSON: the proposal with the commit time and running time the leader's store
//! stamped.
//!
//! The release is the store's cluster version when the entry was written, not the writer's own:
//! until a finalize, what a later release writes must be read by the one before it, so that an
//! upgrade can still be taken back (ADR 0020).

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

/// What an entry counts for, in bytes: its payload, with every reference's target counted as if it
/// were resolved. A writer reads its own usage, and may not learn from it whether a name in a
/// tenant above is there (ADR 0022).
pub fn counted(payload: usize, p: &Proposal) -> usize {
    let open = p.refs.iter().flat_map(|s| &s.refs).filter(|r| r.target.is_none()).count();
    payload + open * TARGET
}

/// An identity's 32 hex digits in quotes, less the `null` in its place.
const TARGET: usize = 34 - 4;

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

/// The stamp, read from the front of the JSON this build writes (`{"time":N,"running":M,`)
/// without decoding the proposal; the whole decode when the front is in another form. Read for
/// every normal entry a member's log takes, so that a member that comes to lead stamps after it.
pub fn stamp_fast(payload: &[u8]) -> Result<(i64, i64), String> {
    release_of(payload)?;
    let j = &payload[PREFIX..];
    let num = |s: &[u8], key: &[u8]| -> Option<(i64, usize)> {
        let rest = s.strip_prefix(key)?;
        let n = rest.iter().take_while(|c| c.is_ascii_digit() || **c == b'-').count();
        let v = std::str::from_utf8(&rest[..n]).ok()?.parse::<i64>().ok()?;
        Some((v, key.len() + n))
    };
    if let Some((t, a)) = num(j, b"{\"time\":")
        && let Some((r, b)) = num(&j[a..], b",\"running\":")
        && j.get(a + b) == Some(&b',')
    {
        return Ok((t, r));
    }
    stamp_of(payload)
}

#[cfg(test)]
mod tests {
    use super::*;
    use ng_model::{Body, Class, FieldId, Fields, Gen, Hash, Id, Obligation, Op, Raw, Ref, RefSet, RowOp};

    fn proposal() -> Proposal {
        Proposal {
            base: None,
            generation: Gen(1),
            tenant: Id([0xab; 16]),
            actor: Id([1; 16]),
            body: Body::Changeset { id: Id([2; 16]), agent: None, diff: Hash([0xcd; 32]), changes: 1 },
            request: None,
            rows: vec![RowOp {
                op: Op::Insert,
                id: Id([2; 16]),
                tenant: Id([0xab; 16]),
                kind: Id([3; 16]),
                kind_rev: 1,
                class: Class::Declared,
                name: "a".into(),
                rev: 1,
                prev: 0,
                writer: Id([1; 16]),
                target: None,
                set: Fields::from([(FieldId(1), Raw(vec![0x0f, 0xa0]))]),
                old: Fields::new(),
            }],
            refs: vec![],
            resolves: vec![],
        }
    }

    /// Identities, hashes and field values are lowercase hex strings in an entry, and only that
    /// form is read back.
    #[test]
    fn the_fast_stamp_is_the_decoded_stamp() {
        let p = proposal();
        for (t, r) in [(0, 0), (7, 8), (1_797_154_147_136, 11_299), (-5, 3)] {
            let enc = encode(1, t, r, &p).unwrap();
            assert_eq!(stamp_fast(&enc).unwrap(), (t, r));
            assert_eq!(stamp_fast(&enc).unwrap(), stamp_of(&enc).unwrap());
        }
    }

    #[test]
    fn an_entry_counts_the_same_whether_its_reference_resolved() {
        let of = |target: Option<Id>| {
            let mut p = proposal();
            let r = Ref { pos: 0, kind: Id([4; 16]), tenant: Id([5; 16]), name: "edge".into(), target, obligation: Obligation::Dependency };
            p.refs = vec![RefSet { from: Id([2; 16]), field: FieldId(1), refs: vec![r] }];
            let len = encode(1, 7, 8, &p).unwrap().len();
            (len, counted(len, &p))
        };
        let (there, missing) = (of(Some(Id([6; 16]))), of(None));
        assert_eq!(there.1, missing.1);
        assert_eq!(there, (there.0, there.0));
        assert_ne!(there.0, missing.0);
    }

    #[test]
    fn byte_strings_are_lowercase_hex() {
        let p = proposal();
        let enc = encode(1, 7, 8, &p).unwrap();
        let text = std::str::from_utf8(&enc[PREFIX..]).unwrap();
        assert!(text.contains(r#""tenant":"abababababababababababababababab""#), "{text}");
        assert!(text.contains(&format!(r#""diff":"{}""#, "cd".repeat(32))), "{text}");
        assert!(text.contains(r#""set":{"1":"0fa0"}"#), "{text}");
        assert_eq!(decode(&enc).unwrap().proposal, p);
        let refuse = |from: &str, to: &str| {
            let bad = text.replacen(from, to, 1);
            assert_ne!(bad, text, "{from} is not in the entry");
            let mut b = enc[..PREFIX].to_vec();
            b.extend_from_slice(bad.as_bytes());
            assert!(decode(&b).is_err(), "{to} was read");
        };
        refuse(r#""0fa0""#, r#""0FA0""#);
        refuse(r#""0fa0""#, r#""0fa""#);
        refuse(r#""0fa0""#, "[15,160]");
        refuse(r#""tenant":"abababababababababababababababab""#, r#""tenant":"abab""#);
        refuse(r#""tenant":"abababababababababababababababab""#, &format!(r#""tenant":{:?}"#, [0xabu8; 16]));
    }
}
