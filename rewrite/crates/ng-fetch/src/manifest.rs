//! The documents between a declared digest and an image's layers. Each is hashed before it is read,
//! and what it says is held to [`limits`] before anything is fetched or made by it.

use crate::fault::{compare, form, hex};
use crate::limits;
use ng_crypto::sha256;
use ng_model::Hash;
use ng_nodeproto::v1::{Arch, Fault, ImageForm, Variable};
use serde::Deserialize;

const INDEXES: [&str; 2] = [
    "application/vnd.oci.image.index.v1+json",
    "application/vnd.docker.distribution.manifest.list.v2+json",
];
const MANIFESTS: [&str; 2] = [
    "application/vnd.oci.image.manifest.v1+json",
    "application/vnd.docker.distribution.manifest.v2+json",
];
const CONFIGS: [&str; 2] = [
    "application/vnd.oci.image.config.v1+json",
    "application/vnd.docker.container.image.v1+json",
];
/// How a layer's bytes are compressed is read from the bytes. A layer that is encrypted, or that
/// says it may not be given on, is none of these.
const LAYERS: [&str; 6] = [
    "application/vnd.oci.image.layer.v1.tar",
    "application/vnd.oci.image.layer.v1.tar+gzip",
    "application/vnd.oci.image.layer.v1.tar+zstd",
    "application/vnd.docker.image.rootfs.diff.tar",
    "application/vnd.docker.image.rootfs.diff.tar.gzip",
    "application/vnd.docker.image.rootfs.diff.tar.zstd",
];

/// What a registry is asked for.
pub const ACCEPT: [&str; 4] = [INDEXES[0], INDEXES[1], MANIFESTS[0], MANIFESTS[1]];

/// A blob a document names, with the size it must have.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Blob {
    pub hash: Hash,
    pub size: u64,
}

/// One image for one processor.
#[derive(Debug)]
pub struct Manifest {
    pub hash: Hash,
    pub config: Blob,
    pub layers: Vec<Blob>,
    /// Whether an index chose it for the processor asked for.
    pub chosen: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Descriptor {
    media_type: String,
    digest: String,
    size: u64,
    platform: Option<Platform>,
}

#[derive(Deserialize)]
struct Platform {
    os: String,
    architecture: String,
    variant: Option<String>,
}

/// An index or a manifest: which one is told by what it holds. One that holds both would be read
/// one way here and another way elsewhere, and is refused.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Document {
    schema_version: u32,
    media_type: Option<String>,
    manifests: Option<Vec<Descriptor>>,
    config: Option<Descriptor>,
    layers: Option<Vec<Descriptor>>,
}

fn architecture(arch: Arch) -> &'static str {
    match arch {
        Arch::Amd64 => "amd64",
        Arch::Arm64 => "arm64",
    }
}

/// Follows a declared digest, or a tag's document, to the manifest for `arch`. `get` gives the
/// bytes of one document: the first by the reference itself, the rest by digest. Every document
/// read is given back, so that `pull` can keep them.
pub fn chain(
    top: Option<Hash>,
    arch: Arch,
    mut get: impl FnMut(Option<Hash>) -> Result<Vec<u8>, Fault>,
) -> Result<(Manifest, Vec<Vec<u8>>), Fault> {
    let mut want = top;
    let mut size = None;
    let mut read = Vec::new();
    loop {
        let bytes = get(want)?;
        let hash = Hash(sha256(&bytes));
        if let Some(want) = want {
            compare("a manifest", want, hash)?;
        }
        if size.is_some_and(|size| size != bytes.len() as u64) {
            return Err(refuse("a manifest has another size than its index says"));
        }
        let next = document(&bytes, hash, arch, !read.is_empty())?;
        read.push(bytes);
        match next {
            Next::Manifest(manifest) => return Ok((manifest, read)),
            Next::Index(_) if read.len() == limits::DOCUMENTS => {
                return Err(refuse("an index in an index in an index"));
            }
            Next::Index(blob) => (want, size) = (Some(blob.hash), Some(blob.size)),
        }
    }
}

fn refuse(detail: &str) -> Fault {
    form(ImageForm::Manifest, detail)
}

enum Next {
    Index(Blob),
    Manifest(Manifest),
}

fn document(bytes: &[u8], hash: Hash, arch: Arch, chosen: bool) -> Result<Next, Fault> {
    let document: Document = serde_json::from_slice(bytes).map_err(|e| {
        refuse(&format!(
            "not a manifest or an index, at byte {} of line {}",
            e.column(),
            e.line()
        ))
    })?;
    if document.schema_version != 2 {
        return Err(refuse(&format!(
            "schema version {}",
            document.schema_version
        )));
    }
    let named = |types: [&str; 2]| {
        document
            .media_type
            .as_deref()
            .is_none_or(|t| types.contains(&t))
    };
    match (document.manifests, document.config, document.layers) {
        (Some(all), None, None) if named(INDEXES) => pick(&all, arch).map(Next::Index),
        (None, Some(config), Some(layers)) if named(MANIFESTS) => {
            if layers.is_empty() || layers.len() > limits::LAYERS {
                return Err(form(ImageForm::Size, &format!("{} layers", layers.len())));
            }
            let config = blob(&config, &CONFIGS, ImageForm::Config, limits::CONFIG)?;
            let layers: Vec<Blob> = layers
                .iter()
                .map(|l| blob(l, &LAYERS, ImageForm::Layer, limits::UNPACKED))
                .collect::<Result<_, _>>()?;
            // Each is under the limit, and there are few: no sum passes a u64.
            if layers.iter().map(|l| l.size).sum::<u64>() > limits::UNPACKED {
                return Err(form(ImageForm::Size, "the layers together"));
            }
            Ok(Next::Manifest(Manifest {
                hash,
                config,
                layers,
                chosen,
            }))
        }
        _ => Err(refuse("neither an index nor a manifest, or both")),
    }
}

/// The first entry for this processor, in its plain variant: one made for a newer processor would
/// stop at its first unknown instruction.
fn pick(all: &[Descriptor], arch: Arch) -> Result<Blob, Fault> {
    let plain = match arch {
        Arch::Amd64 => "v1",
        Arch::Arm64 => "v8",
    };
    let fits = |p: &Platform| {
        p.os == "linux"
            && p.architecture == architecture(arch)
            && p.variant
                .as_deref()
                .is_none_or(|v| v.is_empty() || v == plain)
    };
    let found = all
        .iter()
        .find(|d| d.platform.as_ref().is_some_and(fits))
        .ok_or_else(|| {
            form(
                ImageForm::Platform,
                &format!(
                    "an index of {}, none for linux/{}",
                    all.len(),
                    architecture(arch)
                ),
            )
        })?;
    let types = [INDEXES[0], INDEXES[1], MANIFESTS[0], MANIFESTS[1]];
    blob(found, &types, ImageForm::Manifest, limits::DOCUMENT)
}

fn blob(d: &Descriptor, types: &[&str], what: ImageForm, most: u64) -> Result<Blob, Fault> {
    if !types.contains(&d.media_type.as_str()) {
        return Err(form(
            what,
            &format!(
                "of the type {}",
                crate::fault::shown(d.media_type.as_bytes())
            ),
        ));
    }
    let hash = digest(&d.digest).ok_or_else(|| form(what, "a digest that is not a SHA-256"))?;
    if d.size > most {
        return Err(form(
            ImageForm::Size,
            &format!(
                "sha256:{} has {} bytes; the most is {most}",
                hex(hash),
                d.size
            ),
        ));
    }
    Ok(Blob { hash, size: d.size })
}

pub fn digest(text: &str) -> Option<Hash> {
    let hex = text.strip_prefix("sha256:")?;
    serde_json::from_value(serde_json::Value::String(hex.to_owned())).ok()
}

/// What an image's config says, checked but for its user, who is looked up in its files.
#[derive(Debug)]
pub struct Config {
    /// The hash of each layer, unpacked.
    pub layers: Vec<Hash>,
    pub command: Vec<String>,
    pub env: Vec<Variable>,
    pub user: String,
    pub folder: String,
    pub stop_signal: u8,
}

#[derive(Deserialize)]
struct ConfigFile {
    architecture: String,
    os: String,
    rootfs: RootFs,
    config: Option<Settings>,
}

#[derive(Deserialize)]
struct RootFs {
    diff_ids: Vec<String>,
}

#[derive(Default, Deserialize)]
#[serde(rename_all = "PascalCase")]
struct Settings {
    user: Option<String>,
    env: Option<Vec<String>>,
    entrypoint: Option<Vec<String>>,
    cmd: Option<Vec<String>>,
    working_dir: Option<String>,
    stop_signal: Option<String>,
}

/// The signal of a name, with or without its `SIG`, or of a number, as Linux has them on both
/// processors. What is none of them is `SIGTERM`, as for Docker.
fn signal(text: &str) -> u8 {
    const NAMES: [&str; 31] = [
        "HUP", "INT", "QUIT", "ILL", "TRAP", "ABRT", "BUS", "FPE", "KILL", "USR1", "SEGV", "USR2",
        "PIPE", "ALRM", "TERM", "STKFLT", "CHLD", "CONT", "STOP", "TSTP", "TTIN", "TTOU", "URG",
        "XCPU", "XFSZ", "VTALRM", "PROF", "WINCH", "IO", "PWR", "SYS",
    ];
    const FIRST_REAL: u8 = 34;
    const LAST: u8 = 64;
    let name = text.strip_prefix("SIG").unwrap_or(text);
    let real = || name.strip_prefix("RTMIN+")?.parse::<u8>().ok()?.checked_add(FIRST_REAL);
    let number = name.parse().ok().or_else(real).filter(|n| (1..=LAST).contains(n));
    let named = || NAMES.iter().position(|n| *n == name).and_then(|n| u8::try_from(n + 1).ok());
    number.or_else(named).unwrap_or(15)
}

pub fn config(bytes: &[u8], of: &Manifest, arch: Arch) -> Result<Config, Fault> {
    let refuse = |detail: &str| form(ImageForm::Config, detail);
    let file: ConfigFile = serde_json::from_slice(bytes).map_err(|e| {
        refuse(&format!(
            "not an image's config, at byte {} of line {}",
            e.column(),
            e.line()
        ))
    })?;
    // Where an index chose, its word is kept: configs that name the wrong processor are published.
    if !of.chosen && (file.os != "linux" || file.architecture != architecture(arch)) {
        return Err(form(
            ImageForm::Platform,
            "one manifest, for another processor or system",
        ));
    }
    let layers: Vec<Hash> = file
        .rootfs
        .diff_ids
        .iter()
        .map(|d| digest(d))
        .collect::<Option<_>>()
        .ok_or_else(|| refuse("a layer's hash"))?;
    if layers.len() != of.layers.len() {
        return Err(refuse(&format!(
            "it names {} layers, and the manifest {}",
            layers.len(),
            of.layers.len()
        )));
    }
    let set = file.config.unwrap_or_default();
    let env = set
        .env
        .unwrap_or_default()
        .into_iter()
        .map(|v| match v.split_once('=') {
            Some((name, value)) if !name.is_empty() => Ok(Variable {
                name: name.to_owned(),
                value: value.to_owned(),
            }),
            Some(_) | None => Err(refuse("a variable with no name or no value")),
        });
    let config = Config {
        layers,
        command: [
            set.entrypoint.unwrap_or_default(),
            set.cmd.unwrap_or_default(),
        ]
        .concat(),
        env: env.collect::<Result<_, _>>()?,
        user: set.user.unwrap_or_default(),
        // From the root when it does not say, as Docker does.
        folder: format!(
            "/{}",
            set.working_dir.unwrap_or_default().trim_start_matches('/')
        ),
        stop_signal: set.stop_signal.as_deref().map_or(15, signal),
    };
    let bytes = serde_json::to_vec(&(&config.command, &config.env, &config.user, &config.folder))
        .map_err(|_| refuse("its command and environment"))?
        .len();
    if bytes > limits::SETTINGS {
        let detail = format!(
            "a command and environment of {bytes} bytes; the most is {}",
            limits::SETTINGS
        );
        return Err(form(ImageForm::Size, &detail));
    }
    let texts = config.command.iter().chain([&config.user, &config.folder]);
    if texts
        .chain(config.env.iter().flat_map(|v| [&v.name, &v.value]))
        .any(|t| t.contains('\0'))
    {
        return Err(refuse(
            "a zero byte in its command, environment, user or folder",
        ));
    }
    Ok(config)
}

#[cfg(test)]
mod tests {
    use super::signal;

    #[test]
    fn signals_by_name_and_by_number() {
        for (text, want) in [
            ("SIGQUIT", 3),
            ("QUIT", 3),
            ("SIGSYS", 31),
            ("SIGRTMIN+3", 37),
            ("9", 9),
            ("", 15),
            ("0", 15),
            ("65", 15),
            ("SIGRTMIN+31", 15),
            ("SIGNONE", 15),
        ] {
            assert_eq!(signal(text), want, "{text:?}");
        }
    }
}
