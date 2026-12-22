//! The version's description, its pinned hash, and the recorded frames.

mod samples;

use ng_nodeproto::frame::{Decoder, MAX_FRAME};
use ng_nodeproto::v1;
use sha2::{Digest, Sha256};
use std::path::{Path, PathBuf};

fn root() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../..")
}

fn read(path: &str) -> String {
    std::fs::read_to_string(root().join(path)).unwrap_or_else(|e| panic!("{path}: {e}"))
}

/// The description is the file's text, and the file's hash is the pinned one. While version 1 is
/// open, a change is written again with the example `describe` and pinned with `sha256sum` in
/// the same commit. Once a release has shipped it, a change is a new version.
#[test]
fn pinned() {
    let file = read("pins/node-1.txt");
    let now = v1::description();
    if let Some((i, (was, is))) = file.lines().zip(now.lines()).enumerate().find(|(_, (a, b))| a != b) {
        panic!("pins/node-1.txt differs at line {}: it says {was:?}, the types say {is:?}", i + 1);
    }
    assert_eq!(file, now, "pins/node-1.txt has another length than the description");
    let hash: String = Sha256::digest(&file).iter().map(|b| format!("{b:02x}")).collect();
    assert_eq!(read("pins/SHA256SUMS"), format!("{hash}  node-1.txt\n"));
}

/// Every recorded frame is read, arriving a few bytes at a time, and written again as it was.
/// They are what this build writes too, and between them they hold every variant of every enum.
#[test]
fn golden() {
    let mut recorded = String::new();
    for (kind, now) in samples::all() {
        let file = read(&format!("golden/node-1/{kind}.jsonl"));
        assert_eq!(file, now, "golden/node-1/{kind}.jsonl is not what this build writes");
        for line in file.lines() {
            let mut frame = u32::try_from(line.len()).expect("a frame's length").to_be_bytes().to_vec();
            frame.extend_from_slice(line.as_bytes());
            let (mut d, mut rest, mut payload) = (Decoder::new(MAX_FRAME), frame.as_slice(), None);
            while !rest.is_empty() {
                assert!(payload.is_none(), "{kind}: the frame ended before its bytes");
                let n = d.space().len().min(rest.len()).min(7);
                d.space()[..n].copy_from_slice(&rest[..n]);
                payload = d.filled(n).unwrap_or_else(|e| panic!("{kind}: {e}: {line}"));
                rest = &rest[n..];
            }
            let payload = payload.unwrap_or_else(|| panic!("{kind}: no frame in {line}"));
            assert!(d.between_frames());
            assert_eq!(samples::again(kind, &payload), Ok(frame), "{line}");
        }
        recorded.push_str(&file);
    }
    let text = v1::description();
    let mut variants = 0;
    for enumeration in text.split("\n\n").filter(|d| d.lines().next().is_some_and(|l| l.ends_with(" one of"))) {
        for line in enumeration.lines().skip(1).filter(|l| l.starts_with("  ") && !l.starts_with("    ")) {
            let name = line.split_whitespace().next().expect("a variant");
            assert!(recorded.contains(&format!("\"{name}\"")), "no recorded frame holds {name}");
            variants += 1;
        }
    }
    assert!(variants > 70, "only {variants} variants were looked for");
}

/// Writes the recorded frames: `cargo test -p ng-nodeproto --test pins -- --ignored record`.
/// Only while the version is open.
#[test]
#[ignore = "writes golden/node-1"]
fn record() {
    for (kind, now) in samples::all() {
        std::fs::write(root().join(format!("golden/node-1/{kind}.jsonl")), now).expect("written");
    }
}
