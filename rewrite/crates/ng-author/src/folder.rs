//! What an evaluation may read: files under the entry file's folder, by the parent. The child
//! asks by a path relative to it, and is not trusted to have checked the path.

use crate::limits::{FILE_BYTES, FILES, READ_BYTES};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fs::{self, File};
use std::io::{ErrorKind, Read};
use std::path::{Component, Path, PathBuf};

pub struct Folder {
    /// With every link resolved.
    real: PathBuf,
    /// The entry file's name in it. The person named it, so it may itself be a link.
    entry: String,
    bytes: u64,
    /// What was given, by relative path.
    pub texts: BTreeMap<String, String>,
}

/// Why a file is not given.
#[derive(Debug, Serialize, Deserialize)]
pub enum No {
    /// It may not be imported.
    Refused(String),
    /// It is past a limit on what is read.
    Limit(String),
}

fn refused(why: &str) -> No {
    No::Refused(why.to_owned())
}

impl Folder {
    /// The folder of `file`, and the file's name in it.
    pub fn of(file: &Path) -> Result<(Folder, String), String> {
        let name = file
            .file_name()
            .and_then(|n| n.to_str())
            .ok_or("its name is not text")?;
        let folder = match file.parent() {
            Some(p) if p != Path::new("") => p,
            Some(_) | None => Path::new("."),
        };
        let real = fs::canonicalize(folder).map_err(|e| format!("its folder: {e}"))?;
        Ok((
            Folder {
                real,
                entry: name.to_owned(),
                bytes: 0,
                texts: BTreeMap::new(),
            },
            name.to_owned(),
        ))
    }

    /// The text of the file at `path`, such as `base/web.ts`.
    pub fn read(&mut self, path: &str) -> Result<String, No> {
        if let Some(text) = self.texts.get(path) {
            return Ok(text.clone());
        }
        let relative = Path::new(path);
        // Only names, no `..` and no root; and a source file or data, whatever else lies there.
        let plain = !path.is_empty()
            && relative
                .components()
                .all(|c| matches!(c, Component::Normal(_)));
        if !plain || !(path.ends_with(".ts") || path.ends_with(".json")) {
            return Err(refused("it is no .ts or .json file of this folder"));
        }
        let real = fs::canonicalize(self.real.join(relative)).map_err(|e| {
            refused(if e.kind() == ErrorKind::NotFound {
                "there is no such file"
            } else {
                "it cannot be read"
            })
        })?;
        if path != self.entry && !real.starts_with(&self.real) {
            return Err(refused("it is a link that leaves the folder"));
        }
        // Looked at before it is opened: a pipe in its place would be waited on.
        let meta = fs::metadata(&real).map_err(|_| refused("it cannot be read"))?;
        if !meta.is_file() {
            return Err(refused("it is not a regular file"));
        }
        if self.texts.len() >= FILES {
            return Err(No::Limit(format!("it reads more than {FILES} files")));
        }
        let mut bytes = Vec::new();
        let read = File::open(&real).and_then(|f| f.take(FILE_BYTES + 1).read_to_end(&mut bytes));
        let n = read.map_err(|_| refused("it cannot be read"))? as u64;
        if n > FILE_BYTES {
            return Err(No::Limit(format!(
                "{path} is larger than {} MiB",
                FILE_BYTES >> 20
            )));
        }
        self.bytes += n;
        if self.bytes > READ_BYTES {
            return Err(No::Limit(format!(
                "its files are more than {} MiB together",
                READ_BYTES >> 20
            )));
        }
        let text = String::from_utf8(bytes).map_err(|_| refused("it is not text in UTF-8"))?;
        self.texts.insert(path.to_owned(), text.clone());
        Ok(text)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::symlink;

    /// The parent's own check: what a child that was taken over could ask for.
    #[test]
    fn only_files_of_the_folder() {
        let top = std::env::temp_dir().join(format!("ng-author-folder-{}", std::process::id()));
        let inside = top.join("inside");
        fs::create_dir_all(inside.join("sub")).expect("folders");
        for f in [
            "secret.ts",
            "inside/page.ts",
            "inside/sub/a.json",
            "inside/key.pem",
        ] {
            fs::write(top.join(f), f).expect("a file");
        }
        symlink(top.join("secret.ts"), inside.join("out.ts")).expect("a link");
        symlink(&top, inside.join("up")).expect("a link");
        symlink(inside.join("sub"), inside.join("in")).expect("a link");
        symlink("/dev/zero", inside.join("zero.ts")).expect("a link");

        let (mut folder, entry) = Folder::of(&inside.join("page.ts")).expect("the folder");
        for good in [entry.as_str(), "sub/a.json", "in/a.json"] {
            assert!(folder.read(good).is_ok(), "{good}");
        }
        let absolute = top.join("secret.ts");
        for bad in [
            "../secret.ts",
            "sub/../../secret.ts",
            "out.ts",
            "up/secret.ts",
            "zero.ts",
            "key.pem",
            "sub",
            "",
            "none.ts",
            absolute.to_str().expect("text"),
        ] {
            assert!(folder.read(bad).is_err(), "{bad}");
        }
        fs::remove_dir_all(&top).expect("removed");
    }
}
