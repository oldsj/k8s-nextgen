//! Frames: a length in four bytes, most significant first, then that many bytes of JSON, at most
//! [`MAX_FRAME`], and [`MAX_UNPROVEN`] from a peer that has proved nothing yet.
//!
//! The bytes come from a machine that may be hostile, so:
//!
//! - a length over the limit is refused when its four bytes are read, and room is made as bytes
//!   arrive and not from the length a peer claims;
//! - a message has one form. What is read is written again and must give the same bytes, so an
//!   unknown field, a missing one, a repeated one, spare white space or another spelling of a
//!   value is refused. The bytes a node signed are then the bytes of what was understood;
//! - an error carries a position and never the text there, which may be a secret's;
//! - after an error the connection is over: a [`Decoder`] that failed answers nothing else.

use serde::Serialize;
use serde::de::DeserializeOwned;
use std::fmt;

/// The most bytes of JSON one frame carries.
pub const MAX_FRAME: usize = 1 << 20;

/// The most in a connection's first frame, a hello of any version or a `BulkOpen`: whoever sends
/// it has proved nothing yet.
pub const MAX_UNPROVEN: usize = 16 << 10;

/// The most room made for bytes that have not arrived.
const STEP: usize = 16 << 10;

/// Why a frame was refused, or could not be written.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FrameError {
    /// More bytes than this frame may have.
    TooLong { bytes: usize, most: usize },
    /// Not the JSON of the message expected here; `at` is the byte where that was seen.
    Form { at: usize },
    /// Read, but not written the one way this codec writes it.
    NotCanonical,
}

impl FrameError {
    pub(crate) fn form(e: &serde_json::Error) -> FrameError {
        FrameError::Form { at: e.column() }
    }
}

impl fmt::Display for FrameError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            FrameError::TooLong { bytes, most } => write!(f, "a frame of {bytes} bytes; the most is {most}"),
            FrameError::Form { at } => write!(f, "a frame that is not the message expected, at byte {at}"),
            FrameError::NotCanonical => f.write_str("a frame that is not in the protocol's one form"),
        }
    }
}

impl std::error::Error for FrameError {}

/// A message that is a frame of its own. Nothing else can be sent or read as one.
pub trait Frame: Serialize + DeserializeOwned + sealed::Sealed {
    /// The most bytes of JSON one of these has.
    const MOST: usize;
}

pub(crate) mod sealed {
    pub trait Sealed {}
}

macro_rules! frames {
    ($most:expr; $($t:ty),* $(,)?) => {$(
        impl $crate::frame::sealed::Sealed for $t {}
        impl $crate::frame::Frame for $t {
            const MOST: usize = $most;
        }
    )*};
}
pub(crate) use frames;

/// One message as a whole frame, its length included.
pub fn encode<M: Frame>(message: &M) -> Result<Vec<u8>, FrameError> {
    let mut out = vec![0; 4];
    serde_json::to_writer(&mut out, message).map_err(|e| FrameError::form(&e))?;
    let bytes = out.len() - 4;
    match u32::try_from(bytes) {
        Ok(n) if bytes <= M::MOST => out[..4].copy_from_slice(&n.to_be_bytes()),
        Ok(_) | Err(_) => return Err(FrameError::TooLong { bytes, most: M::MOST }),
    }
    Ok(out)
}

/// One frame's JSON as the message expected.
pub fn decode<M: Frame>(payload: &[u8]) -> Result<M, FrameError> {
    let message: M = serde_json::from_slice(payload).map_err(|e| FrameError::form(&e))?;
    let again = serde_json::to_vec(&message).map_err(|e| FrameError::form(&e))?;
    if again == payload { Ok(message) } else { Err(FrameError::NotCanonical) }
}

/// Puts frames together from whatever a connection gives. It asks for no byte past the frame it
/// is reading, so what follows a frame (a content's bytes) stays with the connection, and a
/// connection can go on with another decoder: one of [`MAX_UNPROVEN`] until its peer has proved
/// who it is, then one of [`MAX_FRAME`].
///
/// ```text
/// loop {
///     let n = connection.read(decoder.space())?;      // 0: the peer closed; see `between_frames`
///     if let Some(payload) = decoder.filled(n)? { ... decode::<ToNode>(&payload)? ... }
/// }
/// ```
#[derive(Debug)]
pub struct Decoder {
    /// The most bytes a frame may have here.
    most: usize,
    head: [u8; 4],
    /// The payload's length once its four bytes are here.
    need: Option<usize>,
    body: Vec<u8>,
    /// How much of `head`, or of `body` once `need` is known, has arrived.
    have: usize,
    failed: Option<FrameError>,
}

impl Decoder {
    pub fn new(most: usize) -> Decoder {
        Decoder { most, head: [0; 4], need: None, body: Vec::new(), have: 0, failed: None }
    }

    /// Where the next bytes go. Never empty, and never past the end of the frame being read.
    pub fn space(&mut self) -> &mut [u8] {
        match self.need {
            None => &mut self.head[self.have..],
            Some(need) => {
                let end = need.min(self.have + STEP);
                self.body.resize(end, 0);
                &mut self.body[self.have..end]
            }
        }
    }

    /// Takes the `n` bytes just read into [`Decoder::space`], and gives the frame's JSON when it
    /// is whole.
    pub fn filled(&mut self, n: usize) -> Result<Option<Vec<u8>>, FrameError> {
        if let Some(e) = self.failed {
            return Err(e);
        }
        let room = self.space().len();
        self.have += n.min(room);
        let need = match self.need {
            Some(need) => need,
            None if self.have < self.head.len() => return Ok(None),
            None => {
                let bytes = u32::from_be_bytes(self.head) as usize;
                // An empty frame is no message, and would leave no room to ask for.
                let refused = match bytes {
                    0 => Some(FrameError::Form { at: 0 }),
                    _ if bytes <= self.most => None,
                    _ => Some(FrameError::TooLong { bytes, most: self.most }),
                };
                if let Some(e) = refused {
                    self.have = 0;
                    self.failed = Some(e);
                    return Err(e);
                }
                self.have = 0;
                self.need = Some(bytes);
                bytes
            }
        };
        if self.have < need {
            return Ok(None);
        }
        self.have = 0;
        self.need = None;
        Ok(Some(std::mem::take(&mut self.body)))
    }

    /// Whether no part of a frame is waiting for the rest: a peer that closes here lost nothing.
    pub fn between_frames(&self) -> bool {
        self.need.is_none() && self.have == 0
    }
}
