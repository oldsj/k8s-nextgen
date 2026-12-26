//! Controllers' functions, with no standard library and no dependencies. Owned by track C.
//!
//! A controller's function here is pure by construction (ADR 0030): it takes its view, its
//! observations and its due times by shared reference, as plain data with no cell, lock or
//! atomic inside, and returns a value. It cannot write what it was given (`&T`), reach the
//! store (this crate depends on nothing, and `checks/deps.sh` fails on any dependency), or read
//! a clock, a file or a socket (`#![no_std]`: `core` and `alloc` have none). `checks/deps.sh`
//! also fails on `static`, `unsafe` and any `extern crate` but `alloc` in this crate's source.
//! The three compile checks `decide-write`, `decide-store` and `decide-clock` hold the first
//! three; `src/mistakes.rs` holds the mistakes they make.
//!
//! Only the runtime, outside this crate, writes anything: it proposes the decision, registers
//! the due times and the observations, and gives each decision its request identity.
#![no_std]
#![forbid(unsafe_code)]

extern crate alloc;

pub mod backups;
pub mod budget;
pub mod certificates;
pub mod copies;
pub mod diagnoses;
pub mod instances;
pub mod outcomes;
pub mod records;
pub mod times;
pub mod volumes;

#[cfg(any(feature = "mistake-write-view", feature = "mistake-store", feature = "mistake-clock"))]
mod mistakes;
