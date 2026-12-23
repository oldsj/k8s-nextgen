//! `ng-fetch build`: from the blobs in this folder to one EROFS file, with no network.
//!
//! The layers are read twice. The first reading makes the tree and writes nothing, so what the
//! image will take is known, and refused if it is too much, before a byte of it is on the disk.
//! The second sends the bytes of each file that survived to `mkfs.erofs`.

use crate::fault::{compare, fault, form, hex, local, room, shown};
use crate::layer::Unpacked;
use crate::manifest::{self, Blob, Config};
use crate::tar::{self, Entry, Kind, Reader, broken};
use crate::tree::{Merged, Place, Tree};
use crate::{limits, user};
use ng_crypto::{Sha256, sha256};
use ng_model::Hash;
use ng_nodeproto::bounded::Detail;
use ng_nodeproto::local::{Built, ImageConfig, ToFetch};
use ng_nodeproto::v1::{At, Fault, Image, ImageForm, Reason, Tool};
use rustix::process::{Resource, Rlimit, getrlimit, setrlimit};
use std::fs::{self, File};
use std::io::{self, BufWriter, Read, Seek, Write};
use std::os::unix::process::ExitStatusExt;
use std::process::{Command, Stdio};

/// The image file's name in the folder.
pub const IMAGE: &str = "image.erofs";

pub fn build(order: &ToFetch) -> Result<Built, Fault> {
    let Image::Oci {
        at: At::Digest(top),
        ..
    } = &order.image
    else {
        return Err(Fault::internal(
            "a build is ordered by digest: for a tag, the one `pull` answered",
        ));
    };
    // `mkfs.erofs` inherits both. The first holds each file it writes to the most the order allows.
    limit(Resource::Fsize, order.most)?;
    limit(Resource::Cpu, limits::PROCESSOR)?;
    new_enough()?;

    let (manifest, _) = manifest::chain(Some(*top), order.arch, |want| match want {
        Some(hash) => read(hash, limits::DOCUMENT),
        None => Err(Fault::internal("a document with no digest")),
    })?;
    let bytes = read(manifest.config.hash, limits::CONFIG)?;
    compare("the config", manifest.config.hash, Hash(sha256(&bytes)))?;
    let config = manifest::config(&bytes, &manifest, order.arch)?;
    let blobs = manifest
        .layers
        .iter()
        .map(checked)
        .collect::<Result<Vec<_>, _>>()?;

    let (tree, merged) = merge(&blobs, &config)?;
    let whole = merged.content + merged.rest;
    if whole > order.most {
        let detail = format!(
            "the image file may take {whole} bytes; the most is {}",
            order.most
        );
        return Err(form(ImageForm::Size, &detail));
    }
    // `mkfs.erofs` keeps every file's bytes beside the image until it is done.
    room(whole + merged.content)?;

    let made = make(&tree, &merged, &blobs, &config, manifest.hash)
        .and_then(|a| user::find(&config.user, &a.passwd, &a.group));
    let (user, groups) = made.inspect_err(|_| {
        // An image that cannot run is of no use, nor is half of one. If this fails, the agent
        // removes the folder.
        let _ = fs::remove_file(IMAGE);
    })?;
    let image = File::open(IMAGE).map_err(|e| local("the image file", &e))?;
    // The agent will write down that this image is here: it must be, after a power cut too.
    image
        .sync_all()
        .and_then(|()| File::open(".")?.sync_all())
        .map_err(|e| local("the image file", &e))?;
    let (sha256, bytes) = hash(&image).map_err(|e| local("the image file", &e))?;
    // The manifests and the config stay, to say what this image is. The layers are in it now.
    for layer in &manifest.layers {
        match fs::remove_file(hex(layer.hash)) {
            // An image may name one layer twice.
            Err(e) if e.kind() != io::ErrorKind::NotFound => {
                return Err(local("removing a layer", &e));
            }
            Ok(()) | Err(_) => {}
        }
    }
    Ok(Built {
        manifest: manifest.hash,
        sha256,
        bytes,
        config: ImageConfig {
            command: config.command,
            env: config.env,
            user,
            groups,
            folder: config.folder,
            stop_signal: config.stop_signal,
            tmp_is_empty: tree.tmp_is_empty(),
        },
    })
}

/// The first reading.
fn merge(blobs: &[File], config: &Config) -> Result<(Tree, Merged), Fault> {
    let mut tree = Tree::new();
    read_layers(
        blobs,
        config,
        |_| true,
        |entry, place, _| tree.apply(entry, place),
    )?;
    let merged = tree.merged()?;
    Ok((tree, merged))
}

fn limit(what: Resource, most: u64) -> Result<(), Fault> {
    let most = Some(getrlimit(what).maximum.map_or(most, |now| now.min(most)));
    setrlimit(
        what,
        Rlimit {
            current: most,
            maximum: most,
        },
    )
    .map_err(|e| local("a limit of this process", &e.into()))
}

/// A document of this folder, not checked yet.
fn read(hash: Hash, most: u64) -> Result<Vec<u8>, Fault> {
    let name = hex(hash);
    let mut bytes = Vec::new();
    File::open(&name)
        .and_then(|f| f.take(most).read_to_end(&mut bytes))
        .map_err(|e| local(&format!("sha256:{name}"), &e))?;
    Ok(bytes)
}

/// A layer's blob, opened and hashed whole. It is read from here on through this one descriptor.
fn checked(blob: &Blob) -> Result<File, Fault> {
    let name = hex(blob.hash);
    let file = File::open(&name).map_err(|e| local(&format!("sha256:{name}"), &e))?;
    let (got, _) = hash(&file).map_err(|e| local(&format!("sha256:{name}"), &e))?;
    compare("a layer", blob.hash, got)?;
    Ok(file)
}

fn hash(mut file: &File) -> io::Result<(Hash, u64)> {
    let mut hash = Sha256::default();
    let mut part = vec![0; 1 << 20];
    let mut bytes = 0;
    loop {
        match file.read(&mut part)? {
            0 => return Ok((Hash(hash.finish()), bytes)),
            n => {
                hash.update(&part[..n]);
                bytes += n as u64;
            }
        }
    }
}

/// Reads the layers that are `wanted`, the lowest first, and gives each entry to `visit`.
fn read_layers<'a>(
    blobs: &'a [File],
    config: &Config,
    wanted: impl Fn(usize) -> bool,
    mut visit: impl FnMut(Entry, Place, &mut Reader<Unpacked<'_>>) -> Result<(), Fault>,
) -> Result<(), Fault> {
    let mut left = limits::UNPACKED;
    let mut one = |layer: usize, mut blob: &'a File, want: Hash| {
        blob.rewind().map_err(|e| local("a layer", &e))?;
        let mut reader = Reader::new(Unpacked::new(blob, &mut left)?);
        let mut nth = 0;
        while let Some(entry) = reader.next()? {
            let has_bytes = matches!(entry.kind, Kind::File(size) if size > 0);
            visit(entry, Place { layer, nth }, &mut reader)?;
            nth += usize::from(has_bytes);
        }
        reader.into_inner().finish(want)
    };
    for (layer, (blob, want)) in blobs.iter().zip(&config.layers).enumerate() {
        if wanted(layer) {
            one(layer, blob, *want).map_err(|f| {
                let detail = f.detail.map(|d| d.to_string()).unwrap_or_default();
                fault(
                    f.reason,
                    &format!("layer {} of {}: {detail}", layer + 1, blobs.len()),
                )
            })?;
        }
    }
    Ok(())
}

/// The image's lists of users and of groups, where it has them.
#[derive(Default)]
struct Accounts {
    passwd: Vec<u8>,
    group: Vec<u8>,
}

/// A program to start, with nothing of this one's environment but where programs are.
fn program(name: &str) -> Command {
    let mut command = Command::new(name);
    command
        .env_clear()
        // The agent's word for which `mkfs.erofs`: the bundle's.
        .envs(std::env::var_os("PATH").map(|path| ("PATH", path)))
        .env("TMPDIR", ".");
    command
}

/// Refuses a `mkfs.erofs` older than the bundle's, such as a distribution's own. 1.7.1 gives each
/// file a time some seconds off, and takes what follows the first 4 GiB of a file for further
/// entries, so that a file's contents could put into the image what no layer has.
fn new_enough() -> Result<(), Fault> {
    let said = program("mkfs.erofs")
        .arg("-V")
        .stdin(Stdio::null())
        .output()
        .map_err(|e| local("starting mkfs.erofs", &e))?
        .stdout;
    // "mkfs.erofs (erofs-utils) 1.9.4", or "mkfs.erofs 1.7.1" and an exit status of 1.
    let line = said.split(|b| *b == b'\n').next().unwrap_or_default();
    if version(line).is_some_and(|v| v >= limits::MKFS_EROFS) {
        return Ok(());
    }
    let (a, b, c) = limits::MKFS_EROFS;
    Err(Fault::internal(&format!(
        "mkfs.erofs {a}.{b}.{c} or later is needed; the one found answers {}",
        shown(line)
    )))
}

/// The version at the end of a line. What follows the numbers, as in `1.10-rc1`, does not count.
fn version(line: &[u8]) -> Option<(u32, u32, u32)> {
    let word = std::str::from_utf8(line).ok()?.split_whitespace().last()?;
    let end = word.find(|c: char| c != '.' && !c.is_ascii_digit());
    let mut parts = word[..end.unwrap_or(word.len())].split('.');
    let mut part = || parts.next().map_or(Some(0), |p| p.parse().ok());
    Some((part()?, part()?, part()?))
}

/// Runs `mkfs.erofs` over the merged stream. The file it makes has nothing in it of when, where or
/// by whom it was made: the same image gives the same bytes.
fn make(
    tree: &Tree,
    merged: &Merged,
    blobs: &[File],
    config: &Config,
    manifest: Hash,
) -> Result<Accounts, Fault> {
    // Each of these replaces itself by the next:
    //
    // - `env` has the limit on a file's size come back as an error and not as a signal. It first
    //   tries to make the image file 2 TiB long, to hold files' bytes back at its far end. Refused
    //   that, it holds them in TMPDIR, which is /tmp unless it is told.
    // - `setpriv` has the kernel end it with this process: its reader of a stream that stops short
    //   never ends by itself.
    // - The options are PLAN.md's, section 4, rule 10: no extended attributes; each file's own time;
    //   1970 for the time the file system was made; and as its UUID the start of the manifest's
    //   digest, where `mkfs.erofs` would take a random one.
    let id = hex(manifest);
    let id = [&id[..8], &id[8..12], &id[12..16], &id[16..20], &id[20..32]].join("-");
    let mut child = program("env")
        .args(["--ignore-signal=XFSZ", "setpriv", "--pdeathsig", "KILL"])
        .args(["mkfs.erofs", "--quiet", "-x-1", "-T0", "--mkfs-time"])
        .args(["-U", &id, "--tar=f", IMAGE])
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| local("starting mkfs.erofs", &e))?;
    let (Some(stream), Some(mut errors)) = (child.stdin.take(), child.stderr.take()) else {
        return Err(Fault::internal("mkfs.erofs has no pipes"));
    };
    let errors = std::thread::spawn(move || {
        let mut said = Vec::new();
        // The start is enough; the rest is read so that it is never held up. An error ends both.
        let _ = errors.by_ref().take(1024).read_to_end(&mut said);
        let _ = io::copy(&mut errors, &mut io::sink());
        said
    });
    let sent = send(tree, merged, blobs, config, stream);
    if sent.as_ref().is_err_and(|f| f.reason != GONE) {
        child.kill().map_err(|e| local("stopping mkfs.erofs", &e))?;
    }
    let status = child
        .wait()
        .map_err(|e| local("waiting for mkfs.erofs", &e))?;
    let said = errors.join().unwrap_or_default();
    match sent {
        Err(f) if f.reason != GONE => Err(f),
        Ok(accounts) if status.success() => Ok(accounts),
        Ok(_) | Err(_) => {
            const XCPU: i32 = 24;
            if status.signal() == Some(XCPU) {
                return Err(form(
                    ImageForm::Size,
                    "mkfs.erofs ran for longer than an image may take",
                ));
            }
            // It says only that it failed when the disk is full, which another may have filled.
            room(1 << 20)?;
            let exit = status
                .code()
                .or(status.signal().map(|s| 128 + s))
                .unwrap_or(-1);
            let reason = Reason::Tool {
                tool: Tool::MkfsErofs,
                exit,
            };
            Err(Fault {
                reason,
                detail: Some(Detail::new(&said.trim_ascii().escape_ascii().to_string())),
            })
        }
    }
}

/// `mkfs.erofs` stopped reading. Its exit status, once it has one, says why.
const GONE: Reason = Reason::Tool {
    tool: Tool::MkfsErofs,
    exit: -1,
};

fn stopped(e: &io::Error) -> Fault {
    match e.kind() == io::ErrorKind::BrokenPipe {
        true => Fault {
            reason: GONE,
            detail: None,
        },
        false => broken(e),
    }
}

/// Writes the merged stream: what has no bytes, the files in the order the layers have them, and
/// last the names that are links to one of those.
fn send(
    tree: &Tree,
    merged: &Merged,
    blobs: &[File],
    config: &Config,
    stream: impl Write,
) -> Result<Accounts, Fault> {
    let mut out = BufWriter::with_capacity(128 << 10, stream);
    let mut files = Vec::new();
    let mut links = Vec::new();
    for at in 0..merged.named.len() {
        match tree.entry(&merged.named, at) {
            (_, Some(place)) => files.push((place, at)),
            (
                Entry {
                    kind: Kind::HardLink(_),
                    ..
                },
                None,
            ) => links.push(at),
            (entry, None) => tar::write_entry(&mut out, &entry).map_err(|e| stopped(&e))?,
        }
    }
    files.sort_unstable();
    let mut accounts = Accounts::default();
    let place_of = |path: &[u8]| match tree.file(path) {
        Some((_, size)) if size > limits::ACCOUNTS => Err(form(
            ImageForm::Size,
            &format!("{} of {size} bytes", shown(path)),
        )),
        found => Ok(found.map(|(place, _)| place)),
    };
    let (passwd, group) = (place_of(b"etc/passwd")?, place_of(b"etc/group")?);
    let mut next = files.iter().peekable();
    let holds = |layer| files.binary_search_by(|(p, _)| p.layer.cmp(&layer)).is_ok();
    read_layers(blobs, config, holds, |entry, place, reader| {
        // What has no bytes has the place of the next file that does, and must not take its turn.
        let Kind::File(size @ 1..) = entry.kind else {
            return Ok(());
        };
        let Some((_, at)) = next.next_if(|(p, _)| *p == place) else {
            return Ok(());
        };
        let (wanted, _) = tree.entry(&merged.named, *at);
        tar::write_entry(&mut out, &wanted).map_err(|e| stopped(&e))?;
        let kept = match Some(place) {
            p if p == passwd => Some(&mut accounts.passwd),
            p if p == group => Some(&mut accounts.group),
            _ => None,
        };
        match kept {
            Some(kept) => reader.copy(kept).and_then(|()| out.write_all(kept)),
            None => reader.copy(&mut out),
        }
        .and_then(|()| tar::pad(&mut out, size))
        .map_err(|e| stopped(&e))
    })?;
    if next.next().is_some() {
        return Err(Fault::internal("a layer changed between two readings"));
    }
    for at in links {
        tar::write_entry(&mut out, &tree.entry(&merged.named, at).0).map_err(|e| stopped(&e))?;
    }
    tar::write_end(&mut out)
        .and_then(|()| out.flush())
        .map_err(|e| stopped(&e))?;
    Ok(accounts)
}

#[cfg(test)]
mod tests {
    //! The merge under random and damaged layers. What it makes of them is compared with another
    //! tool's work by scripts/node/images.sh; here it must hold its promises to `mkfs.erofs`, and
    //! must not panic, over far more of them.

    use super::*;
    use rustix::fs::{MemfdFlags, memfd_create};
    use std::collections::HashMap;

    /// SplitMix64: the same numbers every time.
    struct Random(u64);

    impl Random {
        fn below(&mut self, n: usize) -> usize {
            self.0 = self.0.wrapping_add(0x9e37_79b9_7f4a_7c15);
            let mut z = self.0;
            z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
            z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
            ((z ^ (z >> 31)) % n as u64) as usize
        }

        fn path(&mut self) -> Vec<u8> {
            const PARTS: [&[u8]; 12] = [
                b"a",
                b"a",
                b"b",
                b"b",
                b"c",
                b"\xff",
                b"..",
                b".",
                b"",
                b".wh.a",
                b".wh..wh..opq",
                &[b'n'; 130],
            ];
            let parts: Vec<&[u8]> = (0..=self.below(3))
                .map(|_| PARTS[self.below(PARTS.len())])
                .collect();
            parts.join(&b'/')
        }

        fn layer(&mut self) -> Vec<u8> {
            let mut out = Vec::new();
            for _ in 0..self.below(8) {
                let kind = match self.below(10) {
                    0..=3 => Kind::File([0, 1, 512, 700][self.below(4)]),
                    4 | 5 => Kind::Folder,
                    6 => Kind::Symlink(self.path()),
                    7 | 8 => Kind::HardLink(self.path()),
                    _ => Kind::Character(1, 3),
                };
                let size = if let Kind::File(size) = kind { size } else { 0 };
                let entry = Entry {
                    name: self.path(),
                    kind,
                    mode: 0o644,
                    uid: 1,
                    gid: 2,
                    mtime: 3,
                };
                tar::write_entry(&mut out, &entry).unwrap();
                out.extend((0..size).map(|_| self.below(256) as u8));
                tar::pad(&mut out, size).unwrap();
            }
            tar::write_end(&mut out).unwrap();
            out
        }

        /// Spoils a few bytes, and most times makes the header's sum right again, or nothing past it
        /// would be reached.
        fn damage(&mut self, layer: &mut Vec<u8>) {
            for _ in 0..=self.below(3) {
                let at = self.below(layer.len());
                layer[at] = [self.below(256) as u8, b'7', 0, 0xff, b'S', b'x'][self.below(6)];
                let block = &mut layer[at / 512 * 512..][..512];
                if self.below(8) > 0 {
                    block[148..156].fill(b' ');
                    let sum: u32 = block.iter().map(|b| u32::from(*b)).sum();
                    block[148..156].copy_from_slice(format!("{sum:06o}\0 ").as_bytes());
                }
            }
            if self.below(10) == 0 {
                layer.truncate(self.below(layer.len()));
            }
        }
    }

    fn stream(layers: &[Vec<u8>]) -> Result<Vec<u8>, Fault> {
        let blobs: Vec<File> = layers
            .iter()
            .map(|layer| {
                let mut file = File::from(memfd_create("layer", MemfdFlags::CLOEXEC).unwrap());
                file.write_all(layer).unwrap();
                file
            })
            .collect();
        let config = Config {
            layers: layers.iter().map(|l| Hash(sha256(l))).collect(),
            command: Vec::new(),
            env: Vec::new(),
            user: String::new(),
            folder: String::new(),
            stop_signal: 15,
        };
        let (tree, merged) = merge(&blobs, &config)?;
        let mut out = Vec::new();
        send(&tree, &merged, &blobs, &config, &mut out)?;
        Ok(out)
    }

    /// Reads the merged stream with another's reader: each name once and within the image, each
    /// folder before what is in it, each hard link after the file it names. Gives how many entries.
    fn sound(stream: &[u8]) -> usize {
        let mut seen: HashMap<Vec<u8>, ::tar::EntryType> = HashMap::new();
        for entry in ::tar::Archive::new(stream).entries().unwrap() {
            let mut entry = entry.unwrap();
            let name = entry.path_bytes().into_owned();
            let kind = entry.header().entry_type();
            if seen.is_empty() {
                assert_eq!((&name[..], kind), (&b"./"[..], ::tar::EntryType::Directory));
            } else {
                let parts: Vec<&[u8]> = name.split(|b| *b == b'/').collect();
                assert!(
                    parts.iter().all(|p| !matches!(*p, b"" | b"." | b"..")),
                    "{}",
                    shown(&name)
                );
                if parts.len() > 1 {
                    let above = parts[..parts.len() - 1].join(&b'/');
                    assert_eq!(
                        seen.get(&above),
                        Some(&::tar::EntryType::Directory),
                        "{}",
                        shown(&name)
                    );
                }
            }
            if kind.is_hard_link() {
                let to = seen.get(&*entry.link_name_bytes().unwrap());
                assert!(
                    to.is_some_and(|to| !to.is_dir() && !to.is_hard_link()),
                    "{}",
                    shown(&name)
                );
            }
            io::copy(&mut entry, &mut io::sink()).unwrap();
            assert!(seen.insert(name, kind).is_none());
        }
        seen.len()
    }

    #[test]
    fn versions() {
        for (line, want) in [
            ("mkfs.erofs (erofs-utils) 1.9.4", Some((1, 9, 4))),
            ("mkfs.erofs 1.7.1", Some((1, 7, 1))),
            ("mkfs.erofs (erofs-utils) 1.10", Some((1, 10, 0))),
            ("mkfs.erofs (erofs-utils) 2.0-rc1", Some((2, 0, 0))),
            ("mkfs.erofs", None),
            ("", None),
        ] {
            assert_eq!(version(line.as_bytes()), want, "{line}");
        }
        assert!((1, 9, 3) < limits::MKFS_EROFS && limits::MKFS_EROFS < (1, 10, 0));
    }

    #[test]
    fn random_layers_merge_soundly() {
        let mut random = Random(1);
        let (mut merged, mut refused, mut largest) = (0, 0, 0);
        for round in 0..60_000 {
            let mut layers: Vec<Vec<u8>> = (0..=random.below(3)).map(|_| random.layer()).collect();
            if round % 2 == 1 {
                let which = random.below(layers.len());
                random.damage(&mut layers[which]);
            }
            match stream(&layers) {
                Ok(stream) => {
                    merged += 1;
                    largest = largest.max(sound(&stream));
                }
                // Whatever a layer holds, it is the layer that is at fault, and not this program.
                Err(f) => {
                    refused += 1;
                    assert!(matches!(f.reason, Reason::ImageForm { .. }), "{f:?}");
                }
            }
        }
        // Both ends of the merge were reached, and often.
        assert!(
            merged > 5_000 && refused > 5_000 && largest > 8,
            "{merged} merged, {refused} refused, {largest}"
        );
    }
}
