//! What went wrong, as the agent hears it. A detail is made of our words, numbers, digests and
//! host names. A server's own words are never in one: a server can send back the password it was
//! sent. A name from an image is escaped, since a person's terminal will show it.

use ng_model::Hash;
use ng_nodeproto::bounded::Detail;
use ng_nodeproto::v1::{Fault, ImageForm, Reason, Room};
use std::io;

pub fn fault(reason: Reason, detail: &str) -> Fault {
    Fault {
        reason,
        detail: Some(Detail::new(detail)),
    }
}

/// The image is not what an image must be.
pub fn form(what: ImageForm, detail: &str) -> Fault {
    fault(Reason::ImageForm { what }, detail)
}

/// The one comparison every byte of an image passes: what was declared, and what is there.
pub fn compare(what: &str, want: Hash, got: Hash) -> Result<(), Fault> {
    if want == got {
        return Ok(());
    }
    Err(fault(Reason::ImageDigest { want, got }, what))
}

/// Something of this machine failed, and not the image.
pub fn local(what: &str, e: &io::Error) -> Fault {
    Fault::internal(&format!("{what}: {e}"))
}

/// Fails when `need` is more than `most`, or than this folder's file system has room for.
pub fn room(need: u64, most: u64) -> Result<(), Fault> {
    let disk =
        rustix::fs::statvfs(".").map_err(|e| local("this folder's file system", &e.into()))?;
    let free = disk.f_bavail.saturating_mul(disk.f_frsize).min(most);
    if free < need {
        return Err(Fault {
            reason: Reason::NoRoom {
                of: Room::Disk,
                need,
                free,
            },
            detail: None,
        });
    }
    Ok(())
}

/// Bytes from an image, for a person: escaped, and not the whole of a long one.
pub fn shown(bytes: &[u8]) -> String {
    let cut = &bytes[..bytes.len().min(80)];
    format!(
        "\"{}\"{}",
        cut.escape_ascii(),
        if cut.len() < bytes.len() { "..." } else { "" }
    )
}

pub fn hex(hash: Hash) -> String {
    hash.0.iter().map(|b| format!("{b:02x}")).collect()
}
