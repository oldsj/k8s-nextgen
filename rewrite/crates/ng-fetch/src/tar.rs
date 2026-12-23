//! Reads a layer's tar stream, whose every byte is a stranger's, and writes the merged one.
//!
//! The `tar` crate is not used for this: it reads a long name or an extended header whole into
//! memory at whatever size is claimed, and knows no sparse file of the extended form. Where tar
//! programs differ, this follows Go's `archive/tar`, which builds and unpacks nearly every image:
//! an entry then means here what it means to who made it.

use crate::fault::{form, shown};
use crate::limits;
use ng_nodeproto::v1::{Fault, ImageForm};
use std::io::{self, Read, Write};

const BLOCK: usize = 512;
type Block = [u8; BLOCK];

/// One entry, its name and link target as the image wrote them.
#[derive(Debug)]
pub struct Entry {
    pub name: Vec<u8>,
    pub kind: Kind,
    /// Permissions and the three special bits.
    pub mode: u32,
    pub uid: u32,
    pub gid: u32,
    /// Seconds since 1970.
    pub mtime: i64,
}

#[derive(Debug, PartialEq, Eq)]
pub enum Kind {
    /// With its size as a program sees it, the holes of a sparse file included.
    File(u64),
    Folder,
    Symlink(Vec<u8>),
    HardLink(Vec<u8>),
    Character(u32, u32),
    BlockDevice(u32, u32),
    Fifo,
}

pub fn bad(detail: &str) -> Fault {
    form(ImageForm::Layer, detail)
}

/// A layer that ends early, does not decompress, or is more than an image may be.
pub fn broken(e: &io::Error) -> Fault {
    match e.get_ref().is_some_and(|inner| inner.is::<TooMuch>()) {
        true => form(ImageForm::Size, &e.to_string()),
        false => bad(&format!("reading it: {e}")),
    }
}

/// What a reader below this one says when a layer unpacks to more than [`limits::UNPACKED`].
#[derive(Debug)]
pub struct TooMuch;

impl std::fmt::Display for TooMuch {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "the layers unpack to more than {} bytes",
            limits::UNPACKED
        )
    }
}

impl std::error::Error for TooMuch {}

/// The parts of an extended header that change what an entry is. An empty value takes one back.
#[derive(Default)]
struct Extended {
    path: Option<Vec<u8>>,
    link: Option<Vec<u8>>,
    size: Option<i64>,
    uid: Option<i64>,
    gid: Option<i64>,
    mtime: Option<i64>,
    sparse: Option<Sparse>,
}

/// GNU's sparse files, written as extended records in three versions.
#[derive(Default)]
struct Sparse {
    major: Vec<u8>,
    minor: Vec<u8>,
    name: Option<Vec<u8>>,
    size: Option<i64>,
    /// Offsets and lengths, one after the other.
    map: Vec<i64>,
}

pub struct Reader<R> {
    from: R,
    /// Bytes of the current entry not read yet, and the padding after them.
    left: u64,
    pad: u64,
    /// The current file's size, and the pieces of it that are in the stream, in order.
    size: u64,
    pieces: Vec<(u64, u64)>,
}

impl<R: Read> Reader<R> {
    pub fn new(from: R) -> Reader<R> {
        Reader {
            from,
            left: 0,
            pad: 0,
            size: 0,
            pieces: Vec::new(),
        }
    }

    /// What is after the archive's end, for a caller that hashes the whole stream.
    pub fn into_inner(self) -> R {
        self.from
    }

    /// The next entry, with its extended headers applied, or `None` at the archive's end.
    pub fn next(&mut self) -> Result<Option<Entry>, Fault> {
        let mut extended = Extended::default();
        let (mut long_name, mut long_link) = (None, None);
        let mut pending = false;
        loop {
            self.skip()?;
            let Some(block) = self.header()? else {
                if pending {
                    return Err(bad(
                        "it ends after an extended header, with no entry for it",
                    ));
                }
                return Ok(None);
            };
            let size = number(&block[124..136])?;
            let tag = block[156];
            match tag {
                b'x' => extended = parse_extended(&self.small(size)?)?,
                // Applies to all that follows, by POSIX. Every container tool ignores it.
                b'g' => self.body(size)?,
                b'L' => long_name = Some(until_zero(&self.small(size)?).to_vec()),
                b'K' => long_link = Some(until_zero(&self.small(size)?).to_vec()),
                _ => {
                    return self
                        .entry(&block, tag, size, extended, long_name, long_link)
                        .map(Some);
                }
            }
            pending |= tag != b'g';
        }
    }

    fn entry(
        &mut self,
        block: &Block,
        tag: u8,
        size: i64,
        x: Extended,
        long_name: Option<Vec<u8>>,
        long_link: Option<Vec<u8>>,
    ) -> Result<Entry, Fault> {
        let mut name = long_name.or(x.path).unwrap_or_else(|| header_name(block));
        let link = long_link
            .or(x.link)
            .unwrap_or_else(|| until_zero(&block[157..257]).to_vec());
        let sparse = x.sparse.filter(|s| {
            matches!(
                (&s.major[..], &s.minor[..]),
                (b"0", b"0" | b"1") | (b"1", b"0")
            ) || (s.major.is_empty() && s.minor.is_empty() && !s.map.is_empty())
        });
        let device = || -> Result<(u32, u32), Fault> {
            // What EROFS and the kernel hold: 12 bits and 20.
            let (major, minor) = (number(&block[329..337])?, number(&block[337..345])?);
            match (u32::try_from(major), u32::try_from(minor)) {
                (Ok(major @ 0..=0xfff), Ok(minor @ 0..=0xf_ffff)) => Ok((major, minor)),
                _ => Err(bad(&format!("{}: device {major}:{minor}", shown(&name)))),
            }
        };
        // Only a file has bytes after its header, whatever size another entry claims.
        let kind = match tag {
            // The oldest form has no type for a folder.
            0 if name.ends_with(b"/") => Kind::Folder,
            b'0' | 0 => {
                self.body(x.size.unwrap_or(size))?;
                match sparse {
                    None => self.pieces = vec![(0, self.left)],
                    Some(s) => {
                        if let Some(real) = s.name {
                            name = real;
                        }
                        let map = if s.major == b"1" {
                            self.map_in_front()?
                        } else {
                            s.map
                        };
                        self.sparse(s.size.unwrap_or(size), &map)?;
                    }
                }
                Kind::File(self.size)
            }
            b'S' if gnu(block) => {
                let (real, map) = self.old_sparse_map(block)?;
                self.body(x.size.unwrap_or(size))?;
                self.sparse(real, &map)?;
                Kind::File(self.size)
            }
            b'1' => Kind::HardLink(link),
            b'2' => Kind::Symlink(link),
            b'3' => device().map(|(major, minor)| Kind::Character(major, minor))?,
            b'4' => device().map(|(major, minor)| Kind::BlockDevice(major, minor))?,
            b'5' => Kind::Folder,
            b'6' => Kind::Fifo,
            _ => {
                return Err(bad(&format!(
                    "{}: an entry of type {}",
                    shown(&name),
                    shown(&[tag])
                )));
            }
        };
        if name.contains(&0)
            || matches!(&kind, Kind::Symlink(to) | Kind::HardLink(to) if to.contains(&0))
        {
            return Err(bad(&format!("{}: a zero byte in a name", shown(&name))));
        }
        let owner = |n: i64| match u32::try_from(n) {
            // The highest number means "no change" to Linux.
            Ok(n) if n != u32::MAX => Ok(n),
            Ok(_) | Err(_) => Err(bad(&format!("{}: owner {n}", shown(&name)))),
        };
        Ok(Entry {
            uid: owner(x.uid.map_or_else(|| number(&block[108..116]), Ok)?)?,
            gid: owner(x.gid.map_or_else(|| number(&block[116..124]), Ok)?)?,
            mtime: x.mtime.map_or_else(|| number(&block[136..148]), Ok)?,
            mode: (number(&block[100..108])? & 0o7777) as u32,
            name,
            kind,
        })
    }

    /// Writes the current file's bytes, holes as zeros.
    pub fn copy(&mut self, out: &mut dyn Write) -> io::Result<()> {
        let mut at = 0;
        for (from, length) in std::mem::take(&mut self.pieces) {
            io::copy(&mut io::repeat(0).take(from - at), out)?;
            exactly(io::copy(&mut self.from.by_ref().take(length), out)?, length)?;
            self.left -= length;
            at = from + length;
        }
        io::copy(&mut io::repeat(0).take(self.size - at), out)?;
        Ok(())
    }

    /// The next header, checked, or `None` at the end: two blocks of zeros, or nothing more.
    fn header(&mut self) -> Result<Option<Block>, Fault> {
        let Some(block) = self.block()? else {
            return Ok(None);
        };
        if block == [0; BLOCK] {
            return match self.block()? {
                None | Some([0, ..]) => Ok(None),
                Some(_) => Err(bad("one block of zeros between two entries")),
            };
        }
        let want = number(&block[148..156])?;
        let sum = |f: fn(u8) -> i64| -> i64 {
            block
                .iter()
                .enumerate()
                .map(|(i, b)| f(if (148..156).contains(&i) { b' ' } else { *b }))
                .sum()
        };
        // Some old programs added signed bytes.
        if want != sum(i64::from) && want != sum(|b| i64::from(b.cast_signed())) {
            return Err(bad("the checksum of a tar header"));
        }
        Ok(Some(block))
    }

    fn block(&mut self) -> Result<Option<Block>, Fault> {
        let mut block = [0; BLOCK];
        let mut have = 0;
        while have < BLOCK {
            match self.from.read(&mut block[have..]) {
                Ok(0) if have == 0 => return Ok(None),
                Ok(0) => return Err(bad("it ends inside a tar header")),
                Ok(n) => have += n,
                Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
                Err(e) => return Err(broken(&e)),
            }
        }
        Ok(Some(block))
    }

    /// Says that this many bytes follow the header.
    fn body(&mut self, size: i64) -> Result<(), Fault> {
        self.left = u64::try_from(size).map_err(|_| bad("a size below zero"))?;
        self.pad = self.left.wrapping_neg() % BLOCK as u64;
        self.size = self.left;
        self.pieces = Vec::new();
        Ok(())
    }

    /// Passes over what is left of the current entry.
    fn skip(&mut self) -> Result<(), Fault> {
        let n = io::copy(&mut self.from.by_ref().take(self.left), &mut io::sink())
            .map_err(|e| broken(&e))?;
        exactly(n, self.left).map_err(|e| broken(&e))?;
        // The last entry's padding may be missing: some programs leave it out.
        io::copy(&mut self.from.by_ref().take(self.pad), &mut io::sink())
            .map_err(|e| broken(&e))?;
        (self.left, self.pad) = (0, 0);
        Ok(())
    }

    /// The whole body of a special entry.
    fn small(&mut self, size: i64) -> Result<Vec<u8>, Fault> {
        self.body(size)?;
        if self.left > limits::HEADER {
            return Err(bad(&format!(
                "an extended header or long name of {} bytes",
                self.left
            )));
        }
        let mut all = Vec::new();
        self.from
            .by_ref()
            .take(self.left)
            .read_to_end(&mut all)
            .map_err(|e| broken(&e))?;
        exactly(all.len() as u64, self.left).map_err(|e| broken(&e))?;
        self.left = 0;
        Ok(all)
    }

    /// Makes the current entry a sparse file of `size` with these pieces.
    fn sparse(&mut self, size: i64, map: &[i64]) -> Result<(), Fault> {
        let wrong = || bad("the map of a sparse file");
        self.size = u64::try_from(size).map_err(|_| wrong())?;
        let (pairs, rest) = map.as_chunks::<2>();
        if !rest.is_empty() {
            return Err(wrong());
        }
        let (mut at, mut sum) = (0u64, 0u64);
        for [from, length] in pairs {
            let from = u64::try_from(*from).map_err(|_| wrong())?;
            let length = u64::try_from(*length).map_err(|_| wrong())?;
            let end = from
                .checked_add(length)
                .filter(|end| from >= at && *end <= self.size)
                .ok_or_else(wrong)?;
            sum += length;
            at = end;
            self.pieces.push((from, length));
        }
        // Bytes in the stream that belong to no piece would be read by one program and not by another.
        if sum == self.left {
            Ok(())
        } else {
            Err(wrong())
        }
    }

    /// GNU's old form: four pieces in the header, then blocks of 21 more.
    fn old_sparse_map(&mut self, head: &Block) -> Result<(i64, Vec<i64>), Fault> {
        let mut map = Vec::new();
        let mut take = |fields: &[u8]| -> Result<(), Fault> {
            for piece in fields.as_chunks::<24>().0 {
                if piece[0] == 0 {
                    break;
                }
                map.extend([number(&piece[..12])?, number(&piece[12..])?]);
            }
            if map.len() > 2 * limits::PIECES {
                Err(bad("a sparse file in too many pieces"))
            } else {
                Ok(())
            }
        };
        take(&head[386..482])?;
        let mut more = head[482];
        while more != 0 {
            let block = self
                .block()?
                .ok_or_else(|| bad("it ends inside the map of a sparse file"))?;
            take(&block[..504])?;
            more = block[504];
        }
        Ok((number(&head[483..495])?, map))
    }

    /// The form of version 1.0: decimal lines in front of the file's bytes, a count and then the
    /// pieces, filled up to a whole block.
    fn map_in_front(&mut self) -> Result<Vec<i64>, Fault> {
        let mut map = Vec::new();
        let mut line = Vec::new();
        let mut want = None;
        while want != Some(map.len()) {
            if self.left < BLOCK as u64 {
                return Err(bad("the map of a sparse file"));
            }
            let block = self
                .block()?
                .ok_or_else(|| bad("it ends inside the map of a sparse file"))?;
            self.left -= BLOCK as u64;
            for b in block {
                if want == Some(map.len()) {
                    break;
                }
                if b != b'\n' {
                    line.push(b);
                    // No number is longer, and a line without an end is not gathered.
                    if line.len() > 20 {
                        return Err(bad("the map of a sparse file"));
                    }
                    continue;
                }
                let n = decimal(&line)?;
                line.clear();
                match want {
                    Some(_) => map.push(n),
                    None => match usize::try_from(n) {
                        Ok(n) if n <= limits::PIECES => want = Some(2 * n),
                        Ok(_) | Err(_) => return Err(bad("a sparse file in too many pieces")),
                    },
                }
            }
        }
        Ok(map)
    }
}

fn exactly(have: u64, want: u64) -> io::Result<()> {
    if have == want {
        Ok(())
    } else {
        Err(io::ErrorKind::UnexpectedEof.into())
    }
}

fn until_zero(field: &[u8]) -> &[u8] {
    field.split(|b| *b == 0).next().unwrap_or(field)
}

fn gnu(block: &Block) -> bool {
    &block[257..265] == b"ustar  \0"
}

/// The name in the header itself, with the prefix that two of the formats have.
fn header_name(block: &Block) -> Vec<u8> {
    let name = until_zero(&block[..100]);
    let prefix: &[u8] = match &block[257..263] {
        b"ustar\0" if &block[508..] == b"tar\0" => &block[345..476],
        b"ustar\0" => &block[345..500],
        _ => &[],
    };
    match until_zero(prefix) {
        b"" => name.to_vec(),
        prefix => [prefix, name].join(&b'/'),
    }
}

/// A number of a header: octal digits, or, marked by the first bit, the number itself.
fn number(field: &[u8]) -> Result<i64, Fault> {
    let n = if field[0] & 0x80 != 0 {
        // Seven bits with a sign, then whole bytes: at most 95 bits.
        let start = i128::from((field[0] << 1).cast_signed() >> 1);
        i64::try_from(
            field[1..]
                .iter()
                .fold(start, |n, b| n * 256 + i128::from(*b)),
        )
        .ok()
    } else {
        let start = field
            .iter()
            .position(|b| !matches!(b, b' ' | 0))
            .unwrap_or(field.len());
        until_zero(&field[start..])
            .trim_ascii_end()
            .iter()
            .try_fold(0i64, |n, b| match b {
                b'0'..=b'7' => n.checked_mul(8)?.checked_add(i64::from(b - b'0')),
                _ => None,
            })
    };
    n.ok_or_else(|| bad(&format!("a number in a tar header: {}", shown(field))))
}

fn decimal(digits: &[u8]) -> Result<i64, Fault> {
    std::str::from_utf8(digits)
        .ok()
        .and_then(|s| s.parse().ok())
        .ok_or_else(|| {
            bad(&format!(
                "a number in an extended header: {}",
                shown(digits)
            ))
        })
}

/// `LENGTH KEY=VALUE\n`, again and again.
fn parse_extended(mut rest: &[u8]) -> Result<Extended, Fault> {
    let wrong = || bad("an extended header");
    let mut x = Extended::default();
    while !rest.is_empty() {
        let space = rest
            .iter()
            .take(20)
            .position(|b| *b == b' ')
            .ok_or_else(wrong)?;
        let length = usize::try_from(decimal(&rest[..space])?).map_err(|_| wrong())?;
        let record = rest.get(space + 1..length).ok_or_else(wrong)?;
        rest = &rest[length..];
        let record = record.strip_suffix(b"\n").ok_or_else(wrong)?;
        let equals = record.iter().position(|b| *b == b'=').ok_or_else(wrong)?;
        let (key, value) = (&record[..equals], &record[equals + 1..]);
        let bytes = || Some(value.to_vec()).filter(|v| !v.is_empty());
        let int = || bytes().map(|v| decimal(&v)).transpose();
        match key {
            b"path" => x.path = bytes(),
            b"linkpath" => x.link = bytes(),
            b"size" => x.size = int()?,
            b"uid" => x.uid = int()?,
            b"gid" => x.gid = int()?,
            b"mtime" => x.mtime = bytes().map(|v| seconds(&v)).transpose()?,
            _ => {
                if let Some(key) = key.strip_prefix(b"GNU.sparse.") {
                    let s = x.sparse.get_or_insert_default();
                    match key {
                        b"major" => s.major = value.to_vec(),
                        b"minor" => s.minor = value.to_vec(),
                        b"name" => s.name = bytes(),
                        b"size" | b"realsize" => s.size = int()?,
                        b"map" => {
                            s.map = bytes().map_or(Ok(Vec::new()), |v| {
                                v.split(|b| *b == b',').map(decimal).collect()
                            })?;
                        }
                        b"offset" if s.map.len() % 2 == 0 => s.map.push(decimal(value)?),
                        b"numbytes" if s.map.len() % 2 == 1 => s.map.push(decimal(value)?),
                        b"offset" | b"numbytes" => return Err(wrong()),
                        _ => {}
                    }
                }
            }
        }
    }
    Ok(x)
}

/// A time with a fraction, cut to the whole second before it.
fn seconds(text: &[u8]) -> Result<i64, Fault> {
    let mut parts = text.splitn(2, |b| *b == b'.');
    let whole = decimal(parts.next().unwrap_or_default())?;
    let fraction = parts.next().unwrap_or_default();
    if !fraction.iter().all(u8::is_ascii_digit) {
        return Err(bad("a time in an extended header"));
    }
    Ok(whole - i64::from(text.starts_with(b"-") && fraction.iter().any(|b| *b != b'0')))
}

/// Writes one entry of the merged stream, and its long name and target in front of it. The caller
/// writes a file's bytes and then [`pad`]. `mkfs.erofs` reads this: GNU's form, since its reader of
/// extended headers looks past their end.
pub fn write_entry(out: &mut dyn Write, e: &Entry) -> io::Result<()> {
    let (tag, size, link, device) = match &e.kind {
        Kind::File(size) => (b'0', *size, &[][..], (0, 0)),
        Kind::Folder => (b'5', 0, &[][..], (0, 0)),
        Kind::Symlink(to) => (b'2', 0, &to[..], (0, 0)),
        Kind::HardLink(to) => (b'1', 0, &to[..], (0, 0)),
        Kind::Character(major, minor) => (b'3', 0, &[][..], (*major, *minor)),
        Kind::BlockDevice(major, minor) => (b'4', 0, &[][..], (*major, *minor)),
        Kind::Fifo => (b'6', 0, &[][..], (0, 0)),
    };
    for (tag, text) in [(b'K', link), (b'L', &e.name[..])] {
        if text.len() > 100 {
            // With its closing zero, as GNU tar writes it.
            let size = text.len() as u64 + 1;
            write_header(out, b"././@LongLink", tag, size, &[], (0, 0), (0, 0, 0, 0))?;
            out.write_all(text)?;
            out.write_all(&[0])?;
            pad(out, size)?;
        }
    }
    // Its reader has no time before 1970.
    let times = (e.mode, e.uid, e.gid, u64::try_from(e.mtime).unwrap_or(0));
    write_header(out, &e.name, tag, size, link, device, times)
}

fn write_header(
    out: &mut dyn Write,
    name: &[u8],
    tag: u8,
    size: u64,
    link: &[u8],
    device: (u32, u32),
    (mode, uid, gid, mtime): (u32, u32, u32, u64),
) -> io::Result<()> {
    let mut block = [0; BLOCK];
    let mut text = |at: usize, text: &[u8]| {
        let n = text.len().min(100);
        block[at..at + n].copy_from_slice(&text[..n]);
    };
    text(0, name);
    text(157, link);
    block[156] = tag;
    block[257..265].copy_from_slice(b"ustar  \0");
    for (at, wide, n) in [
        (100, 8, u64::from(mode)),
        (108, 8, u64::from(uid)),
        (116, 8, u64::from(gid)),
        (124, 12, size),
        (136, 12, mtime),
        (329, 8, u64::from(device.0)),
        (337, 8, u64::from(device.1)),
    ] {
        let octal = format!("{n:0digits$o}", digits = wide - 1);
        if octal.len() < wide {
            block[at..at + wide - 1].copy_from_slice(octal.as_bytes());
        } else {
            // A sign bit, and the number in the field's last bytes. Eight bytes hold any of these.
            block[at] = 0x80;
            let bytes = n.to_be_bytes();
            let from = 8usize.saturating_sub(wide - 1);
            block[at + wide - (8 - from)..at + wide].copy_from_slice(&bytes[from..]);
        }
    }
    block[148..156].fill(b' ');
    let sum: u32 = block.iter().map(|b| u32::from(*b)).sum();
    block[148..156].copy_from_slice(format!("{sum:06o}\0 ").as_bytes());
    out.write_all(&block)
}

/// Fills a body of `size` bytes up to a whole block.
pub fn pad(out: &mut dyn Write, size: u64) -> io::Result<()> {
    let n = (size.wrapping_neg() % BLOCK as u64) as usize;
    out.write_all(&[0; BLOCK][..n])
}

pub fn write_end(out: &mut dyn Write) -> io::Result<()> {
    out.write_all(&[0; 2 * BLOCK])
}
