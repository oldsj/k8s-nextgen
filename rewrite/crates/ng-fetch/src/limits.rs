//! Every limit on what an image may cost, in one place. Each is checked before the memory or the
//! disk is spent. What passes one ends in `ImageForm { Size }` or in the reason of the part it is in.

/// A manifest or an index: what the distribution specification asks a registry to take.
pub const DOCUMENT: u64 = 4 << 20;

/// Documents from the declared digest to the manifest: an index, an index inside it, the manifest.
pub const DOCUMENTS: usize = 3;

/// The oldest `mkfs.erofs` that `build` takes: the bundle's own (PLAN.md, section 4, the pins).
pub const MKFS_EROFS: (u32, u32, u32) = (1, 9, 4);

/// An image's config. Docker's own limit; most are under 30 KiB.
pub const CONFIG: u64 = 4 << 20;

/// What a config says about running the image, counted as JSON: what a workload's own command and
/// environment may take together (PLAN.md, section 3), so the answer always fits a frame.
pub const SETTINGS: usize = 256 << 10;

/// Layers. Docker builds at most 127.
pub const LAYERS: usize = 256;

/// All layers unpacked, together. It bounds time and no disk, since the first reading writes
/// nothing. The largest public images, for machine learning, unpack to about 40 GiB.
pub const UNPACKED: u64 = 64 << 30;

/// The window a zstd layer may ask for, held in memory twice at most: what the `zstd` tool takes
/// without being told otherwise, and what its highest level makes.
pub const WINDOW: u64 = 128 << 20;

/// Entries of all layers, and the files and folders ever made from them. 490,000 took 127 MiB here
/// and 280 MiB in `mkfs.erofs`, which holds more for longer names: 100,000 of 150 bytes took 84 MiB.
/// The largest of the images in scripts/node/images.sh, Home Assistant, has 182,789.
pub const ENTRIES: usize = 500_000;

/// Entries of one folder. `mkfs.erofs` looks through a whole folder for each new name: 40,000 take
/// it 15 s, and twice as many more than four times that.
pub const FOLDER: usize = 40_000;

/// One file of the merged image. It was set for `mkfs.erofs` 1.7.1, which crashes on one byte more.
/// 1.9.4 takes a file of 5 GB whole; the limit can go up once gVisor is shown to read one.
pub const FILE: u64 = (1 << 31) - 1;

/// The bytes of all names and link targets held in memory.
pub const NAMES: usize = 64 << 20;

/// The bytes of all paths of the merged image, written out whole. `mkfs.erofs` holds each.
pub const PATHS: usize = 256 << 20;

/// One path, and one link's target: what Linux takes, with its closing zero.
pub const PATH: usize = 4095;

/// One name in a path. Linux takes 255 bytes. This too was set for `mkfs.erofs` 1.7.1, which cuts
/// that to 254 and says nothing; 1.9.4 keeps it.
pub const NAME: usize = 254;

/// Folders above a path. Linux has no limit but the path's; a merge walks each of them.
pub const DEPTH: usize = 256;

/// Links followed for one path, as Linux does.
pub const HOPS: usize = 40;

/// An extended header or a long name of a tar entry, held whole in memory. Go's reader, which most
/// container tools use, has the same limit.
pub const HEADER: u64 = 1 << 20;

/// Pieces of one sparse file. Each is held in memory.
pub const PIECES: usize = 65_536;

/// An image's `/etc/passwd` or `/etc/group`, read to find its user.
pub const ACCOUNTS: u64 = 1 << 20;

/// Processor time of this program, and again of `mkfs.erofs`, in seconds: whatever the limits
/// above let through ends. A layer is read twice, and a GiB of programs in gzip took under 4 s a
/// reading, so the 64 GiB above take about 8 minutes.
pub const PROCESSOR: u64 = 1800;

/// Blobs fetched at once: what Docker does.
pub const AT_ONCE: usize = 3;

/// Redirects followed for one request. A registry needs one or two.
pub const REDIRECTS: usize = 5;

/// Seconds to connect, and seconds a connection may say nothing.
pub const CONNECT: u64 = 10;
pub const SILENCE: u64 = 30;

/// Seconds for a whole answer that is no blob, and for a blob's to begin, redirects included: a
/// document of the largest size at the slowest rate below.
pub const ANSWER: u64 = 300;

/// The slowest a blob may arrive, in bytes a second over its whole length, after a minute's grace:
/// a server that sends one byte before each silence is cut off.
pub const SLOWEST: u64 = 16 << 10;
