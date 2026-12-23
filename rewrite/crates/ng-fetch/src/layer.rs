//! One layer, from its blob to its tar stream. The blob was hashed before this reads it; what comes
//! out is hashed again, against the config's word for it, and counted.

use crate::fault::compare;
use crate::limits;
use crate::tar::{TooMuch, broken};
use flate2::bufread::MultiGzDecoder;
use ng_crypto::Sha256;
use ng_model::Hash;
use ng_nodeproto::v1::Fault;
use ruzstd::decoding::errors::{FrameDecoderError, ReadFrameHeaderError};
use ruzstd::decoding::{BlockDecodingStrategy, FrameDecoder};
use std::io::{self, BufRead, BufReader, Read};

/// A layer's tar stream.
pub struct Unpacked<'a> {
    from: Box<dyn Read + 'a>,
    hash: Sha256,
    /// What all layers together may still unpack to.
    left: &'a mut u64,
}

impl<'a> Unpacked<'a> {
    /// Tells how the blob is compressed by its first bytes, as container tools do: a manifest's
    /// word for it is often wrong, and a wrong guess ends as a layer that cannot be read.
    pub fn new(blob: impl Read + 'a, left: &'a mut u64) -> Result<Unpacked<'a>, Fault> {
        let mut blob = BufReader::with_capacity(128 << 10, blob);
        let start = blob.fill_buf().map_err(|e| broken(&e))?;
        let from: Box<dyn Read + 'a> = match start {
            [0x1f, 0x8b, ..] => Box::new(MultiGzDecoder::new(blob)),
            // A frame, or one that a reader passes over.
            [0x28, 0xb5, 0x2f, 0xfd, ..] | [0x50..=0x5f, 0x2a, 0x4d, 0x18, ..] => {
                Box::new(Zstd::new(blob))
            }
            _ => Box::new(blob),
        };
        Ok(Unpacked {
            from,
            hash: Sha256::default(),
            left,
        })
    }

    /// Reads what is left, and holds the whole stream to the hash the config gives.
    pub fn finish(mut self, want: Hash) -> Result<(), Fault> {
        io::copy(&mut self, &mut io::sink()).map_err(|e| broken(&e))?;
        compare(
            "a layer, unpacked, against the config",
            want,
            Hash(self.hash.finish()),
        )
    }
}

impl Read for Unpacked<'_> {
    fn read(&mut self, out: &mut [u8]) -> io::Result<usize> {
        let n = self.from.read(out)?;
        self.hash.update(&out[..n]);
        *self.left = self
            .left
            .checked_sub(n as u64)
            .ok_or_else(|| io::Error::other(TooMuch))?;
        Ok(n)
    }
}

/// Every frame of a zstd stream, one after the other. `ruzstd` reads one. A frame's own checksum
/// is passed over: all that comes out is held to a SHA-256.
struct Zstd<R> {
    from: R,
    decoder: FrameDecoder,
}

impl<R: BufRead> Zstd<R> {
    fn new(from: R) -> Zstd<R> {
        let mut decoder = FrameDecoder::new();
        decoder.set_max_window_size(limits::WINDOW);
        Zstd { from, decoder }
    }

    /// Opens the next frame with something in it. False at the stream's end.
    fn next_frame(&mut self) -> io::Result<bool> {
        while !self.from.fill_buf()?.is_empty() {
            match self.decoder.init(&mut self.from) {
                Ok(()) => return Ok(true),
                Err(FrameDecoderError::ReadFrameHeaderError(ReadFrameHeaderError::SkipFrame {
                    length,
                    ..
                })) => {
                    let n = io::copy(&mut self.from.by_ref().take(length.into()), &mut io::sink())?;
                    if n != u64::from(length) {
                        return Err(io::ErrorKind::UnexpectedEof.into());
                    }
                }
                Err(e) => return Err(io::Error::other(e)),
            }
        }
        Ok(false)
    }
}

impl<R: BufRead> Read for Zstd<R> {
    fn read(&mut self, out: &mut [u8]) -> io::Result<usize> {
        while self.decoder.can_collect() == 0 {
            if self.decoder.is_finished() {
                if !self.next_frame()? {
                    return Ok(0);
                }
            } else {
                self.decoder
                    .decode_blocks(&mut self.from, BlockDecodingStrategy::UptoBlocks(1))
                    .map_err(io::Error::other)?;
            }
        }
        self.decoder.read(out)
    }
}
