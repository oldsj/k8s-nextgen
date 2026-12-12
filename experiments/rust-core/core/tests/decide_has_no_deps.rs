//! The checks the compiler cannot make for the controller crate (decide/): it keeps no
//! dependencies and never links the standard library. Without them, `extern crate std` or one
//! line in Cargo.toml would give a controller's function the clock and the store back, and it
//! would still compile.

use std::fs;
use std::path::Path;

fn decide_dir() -> &'static Path {
    Path::new(concat!(env!("CARGO_MANIFEST_DIR"), "/../decide"))
}

#[test]
fn decide_has_no_dependencies() {
    let toml = fs::read_to_string(decide_dir().join("Cargo.toml")).unwrap();
    let mut in_deps = false;
    for line in toml.lines().map(str::trim) {
        if line.starts_with('[') {
            in_deps = line.contains("dependencies");
            continue;
        }
        assert!(!(in_deps && !line.is_empty() && !line.starts_with('#')), "decide/Cargo.toml declares a dependency: {line}");
    }
}

#[test]
fn decide_links_no_std() {
    let src = fs::read_to_string(decide_dir().join("src/lib.rs")).unwrap();
    assert!(src.contains("#![no_std]"), "decide/src/lib.rs is not no_std");
    assert!(src.contains("#![forbid(unsafe_code)]"), "decide/src/lib.rs allows unsafe code");
    // The one line allowed is the demonstration's, behind its feature.
    let escapes = src.lines().filter(|l| l.trim_start().starts_with("extern crate std")).count();
    assert!(escapes <= 1, "decide/src/lib.rs links std {escapes} times");
    assert!(src.contains("#[cfg(feature = \"demo-escape\")]\nextern crate std;"), "extern crate std outside the demonstration's feature");
}
