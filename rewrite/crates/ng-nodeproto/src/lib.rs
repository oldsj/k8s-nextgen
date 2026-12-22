//! The node protocol (ADR 0033): every message between the control plane and a node, the frames
//! that carry them, the bytes a node signs, and what a failure on a node is called. Also the
//! messages between the programs of one node ([`local`]). No I/O and no cryptography: a caller
//! moves the bytes, and `ng-crypto` signs and hashes them.
//!
//! Each version is a module ([`v1`]), frozen when a release ships it. [`v1::description`]
//! writes out everything two ends must agree on, `pins/node-1.txt` holds it, and the test
//! `pins` fails when they differ. A new field is a new version once version 1 has shipped.
//!
//! What stays the same in every version, so that two ends of different releases can say so:
//!
//! - a connection's protocol name is [`LINK`] or [`BULK`], and its frames are [`frame`]'s;
//! - a hello is `{"body":{"protocol":N,...},"proof":...}` ([`hello_protocol`] reads N alone), at
//!   most [`frame::MAX_UNPROVEN`] bytes;
//! - a hello of a version the control plane does not speak is answered
//!   `{"Refused":{"Protocol":{"spoken":[N,...]}}}`.
#![forbid(unsafe_code)]

pub mod bounded;
pub mod frame;
pub mod local;
pub mod v1;
pub mod wire;

/// The link's protocol name in TLS (ALPN).
pub const LINK: &[u8] = b"ng-node/1";
/// The protocol name of a connection for contents and output, so that nothing large delays the
/// link.
pub const BULK: &[u8] = b"ng-bulk/1";

/// The version a hello is written in, read before its version's module reads the rest.
pub fn hello_protocol(payload: &[u8]) -> Result<u16, frame::FrameError> {
    // Unknown fields are let through here and nowhere else: they are another version's.
    #[derive(serde::Deserialize)]
    struct Hello {
        body: Body,
    }
    #[derive(serde::Deserialize)]
    struct Body {
        protocol: u16,
    }
    let hello: Hello = serde_json::from_slice(payload).map_err(|e| frame::FrameError::form(&e))?;
    Ok(hello.body.protocol)
}
