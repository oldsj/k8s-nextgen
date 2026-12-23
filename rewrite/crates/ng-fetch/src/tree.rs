//! The merged image, in memory: names, attributes, and where each file's bytes are. No path of an
//! image is ever a path of this machine. Links are followed here, in this tree, and never leave it.
//!
//! The rules are the OCI layer specification's, and `umoci`'s where that says nothing;
//! scripts/node/images.sh holds the two against each other.

use crate::fault::{form, shown};
use crate::limits;
use crate::tar::{Entry, Kind, bad};
use ng_nodeproto::v1::{Fault, ImageForm};
use std::collections::BTreeMap;
use std::rc::Rc;

type Index = usize;
const ROOT: Index = 0;

pub struct Tree {
    /// Never shorter: what is replaced stays here, so its length bounds all that was ever made.
    inodes: Vec<Inode>,
    /// Entries read, and the bytes of names held.
    entries: usize,
    names: usize,
    /// The layer being merged, counted from 1.
    layer: usize,
}

struct Inode {
    node: Node,
    mode: u32,
    uid: u32,
    gid: u32,
    mtime: i64,
}

enum Node {
    Folder {
        children: BTreeMap<Rc<[u8]>, Child>,
        /// The layer that has already hidden what lies under this from before it.
        cleared: usize,
    },
    /// The file's size, and where its bytes are.
    File(u64, Place),
    Symlink(Rc<[u8]>),
    Character(u32, u32),
    BlockDevice(u32, u32),
    Fifo,
}

#[derive(Clone, Copy)]
struct Child {
    inode: Index,
    /// The last layer with an entry for this name or for something under it. A whiteout hides
    /// what came from layers below its own only.
    layer: usize,
}

/// The nth file with bytes of a layer, both counted from 0.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct Place {
    pub layer: usize,
    pub nth: usize,
}

/// One step of a path that was followed: its name, and the folder there, if there is one yet.
type Step = (Rc<[u8]>, Option<Index>);

/// The merged image as a list, in an order that has each folder before what is in it.
pub struct Merged {
    pub named: Vec<Named>,
    /// The bytes of all files, each filled to a block, and room for the rest of the image file.
    pub content: u64,
    pub rest: u64,
}

pub struct Named {
    parent: usize,
    name: Rc<[u8]>,
    inode: Index,
    /// The earlier name of the same file, if it has one.
    first: Option<usize>,
}

impl Tree {
    pub fn new() -> Tree {
        // The root is 0755 and root's whatever a layer says, as in containerd and Docker, where a
        // layer's own entry for it changes nothing a container sees. Images are published whose
        // entry would shut everyone but root out.
        let root = Inode {
            node: folder(),
            mode: 0o755,
            uid: 0,
            gid: 0,
            mtime: 0,
        };
        Tree {
            inodes: vec![root],
            entries: 0,
            names: 0,
            layer: 0,
        }
    }

    /// Applies one entry. Entries come in the order of the layers, the lowest first, and in each
    /// layer's own. `place` is where the entry's bytes are, if it is a file and has any.
    pub fn apply(&mut self, e: Entry, place: Place) -> Result<(), Fault> {
        self.layer = place.layer + 1;
        self.entries += 1;
        if self.entries > limits::ENTRIES {
            return Err(form(
                ImageForm::Size,
                &format!("more than {} entries", limits::ENTRIES),
            ));
        }
        let mut path: Vec<&[u8]> = parts(&e.name).collect();
        if e.name.len() > limits::PATH || path.contains(&&b".."[..]) {
            return Err(bad(&format!("the name {}", shown(&e.name))));
        }
        let Some(name) = path.pop() else {
            return if matches!(e.kind, Kind::Folder) {
                Ok(())
            } else {
                Err(bad("an entry for the root that is no folder"))
            };
        };
        if path.iter().any(|p| p.starts_with(b".wh.")) {
            return Err(bad(&format!(
                "a name kept for whiteouts, as a folder: {}",
                shown(&e.name)
            )));
        }
        if let Some(hidden) = name.strip_prefix(b".wh.") {
            return self.whiteout(&path, hidden);
        }
        let through = || bad(&format!("{}: a path through a file", shown(&e.name)));
        let steps = self.follow(&path)?.ok_or_else(through)?;
        let folder = self.enter(&steps)?;
        let node = match e.kind {
            Kind::Folder => {
                if let Some(old) = self.child(folder, name).filter(|c| self.is_folder(c.inode)) {
                    // The one case where what is there stays: its attributes change, not its contents.
                    let inode = &mut self.inodes[old.inode];
                    (inode.mode, inode.uid, inode.gid, inode.mtime) =
                        (e.mode, e.uid, e.gid, e.mtime);
                    return self.put(&steps, folder, name, old.inode);
                }
                self::folder()
            }
            Kind::HardLink(to) => {
                // What had this name goes first, so a link to itself, or to what was under it, is
                // a link to nothing, as it is on a disk.
                self.remove(folder, name);
                let inode = self.linked(&to).ok_or_else(|| {
                    bad(&format!(
                        "{}: a hard link to {}, which is no file there",
                        shown(&e.name),
                        shown(&to)
                    ))
                })?;
                return self.put(&steps, folder, name, inode);
            }
            Kind::File(size) => Node::File(size, place),
            Kind::Symlink(to) => {
                if to.is_empty() || to.len() > limits::PATH {
                    return Err(bad(&format!(
                        "{}: a link's target of {} bytes",
                        shown(&e.name),
                        to.len()
                    )));
                }
                self.held(to.len())?;
                Node::Symlink(to.into())
            }
            Kind::Character(major, minor) => Node::Character(major, minor),
            Kind::BlockDevice(major, minor) => Node::BlockDevice(major, minor),
            Kind::Fifo => Node::Fifo,
        };
        // Linux gives every link these permissions, whatever its entry says.
        let mode = if matches!(node, Node::Symlink(_)) {
            0o777
        } else {
            e.mode
        };
        let inode = self.make(Inode {
            node,
            mode,
            uid: e.uid,
            gid: e.gid,
            mtime: e.mtime,
        })?;
        self.put(&steps, folder, name, inode)
    }

    /// Hides from this layer up what layers below it put at a name, or in a whole folder.
    fn whiteout(&mut self, path: &[&[u8]], hidden: &[u8]) -> Result<(), Fault> {
        if matches!(hidden, b"" | b"." | b"..") {
            return Err(bad(&format!("a whiteout of {}", shown(hidden))));
        }
        // A path that comes to nothing, or to a file, has nothing to hide.
        let Some(steps) = self.follow(path)? else {
            return Ok(());
        };
        let Some(folder) = steps.last().map_or(Some(ROOT), |s| s.1) else {
            return Ok(());
        };
        if hidden == b".wh..opq" {
            self.clear(folder);
        } else if let Some(child) = self.child(folder, hidden) {
            if child.layer == self.layer {
                self.clear(child.inode)
            } else {
                self.remove(folder, hidden)
            }
        }
        Ok(())
    }

    /// Removes everything under a folder that no entry of this layer named. Each folder is walked
    /// once a layer: whatever comes into it later is this layer's.
    fn clear(&mut self, from: Index) {
        let layer = self.layer;
        let mut todo = vec![from];
        while let Some(at) = todo.pop() {
            if let Node::Folder { children, cleared } = &mut self.inodes[at].node
                && *cleared != layer
            {
                *cleared = layer;
                children.retain(|_, child| child.layer == layer);
                todo.extend(children.values().map(|child| child.inode));
            }
        }
    }

    /// Follows a path through the links in this tree, to the folders on its way. `..` in a link's
    /// target stops at the root, as in a container. `None` when the way leads through a file.
    fn follow(&self, path: &[&[u8]]) -> Result<Option<Vec<Step>>, Fault> {
        let mut todo: Vec<&[u8]> = path.iter().rev().copied().collect();
        let mut steps: Vec<Step> = Vec::new();
        let mut hops = 0;
        while let Some(name) = todo.pop() {
            if name == b".." {
                steps.pop();
                continue;
            }
            let here = steps.last().map_or(Some(ROOT), |s| s.1);
            let child = here.and_then(|folder| self.child(folder, name));
            match child.map(|c| (c.inode, &self.inodes[c.inode].node)) {
                None => steps.push((name.into(), None)),
                Some((inode, Node::Folder { .. })) => steps.push((name.into(), Some(inode))),
                Some((_, Node::Symlink(to))) => {
                    hops += 1;
                    if hops > limits::HOPS {
                        return Err(bad(&format!(
                            "{}: too many links",
                            shown(&path.join(&b'/'))
                        )));
                    }
                    if to.starts_with(b"/") {
                        steps.clear();
                    }
                    let at = todo.len();
                    todo.extend(parts(to));
                    todo[at..].reverse();
                }
                Some((
                    _,
                    Node::File(..) | Node::Character(..) | Node::BlockDevice(..) | Node::Fifo,
                )) => return Ok(None),
            }
            if steps.len() > limits::DEPTH {
                return Err(bad(&format!(
                    "a path of more than {} folders",
                    limits::DEPTH
                )));
            }
        }
        Ok(Some(steps))
    }

    /// The folder at the end of a followed path, with the folders made that were not there.
    fn enter(&mut self, steps: &[Step]) -> Result<Index, Fault> {
        let mut at = ROOT;
        for (name, there) in steps {
            at = match there {
                Some(inode) => *inode,
                None => {
                    let inode = self.make(Inode {
                        node: folder(),
                        mode: 0o755,
                        uid: 0,
                        gid: 0,
                        mtime: 0,
                    })?;
                    self.insert(at, name, inode)?;
                    inode
                }
            };
        }
        Ok(at)
    }

    /// Gives an inode its name, in place of what had it, and marks the name and every folder above
    /// it as this layer's.
    fn put(
        &mut self,
        steps: &[Step],
        folder: Index,
        name: &[u8],
        inode: Index,
    ) -> Result<(), Fault> {
        let length = steps.iter().map(|(name, _)| name.len() + 1).sum::<usize>() + name.len();
        if length > limits::PATH {
            return Err(bad(&format!("a path of {length} bytes")));
        }
        self.insert(folder, name, inode)?;
        let mut at = ROOT;
        for (name, _) in steps {
            let layer = self.layer;
            if let Node::Folder { children, .. } = &mut self.inodes[at].node
                && let Some(child) = children.get_mut(&name[..])
            {
                child.layer = layer;
                at = child.inode;
            }
        }
        Ok(())
    }

    fn insert(&mut self, folder: Index, name: &[u8], inode: Index) -> Result<(), Fault> {
        if name.len() > limits::NAME {
            return Err(bad(&format!(
                "a name of {} bytes; the most is {}",
                name.len(),
                limits::NAME
            )));
        }
        self.held(name.len())?;
        let layer = self.layer;
        if let Node::Folder { children, .. } = &mut self.inodes[folder].node {
            children.insert(name.into(), Child { inode, layer });
            if children.len() > limits::FOLDER {
                return Err(form(
                    ImageForm::Size,
                    &format!("a folder of more than {} entries", limits::FOLDER),
                ));
            }
        }
        Ok(())
    }

    fn remove(&mut self, folder: Index, name: &[u8]) {
        if let Node::Folder { children, .. } = &mut self.inodes[folder].node {
            children.remove(name);
        }
    }

    fn child(&self, folder: Index, name: &[u8]) -> Option<Child> {
        match &self.inodes[folder].node {
            Node::Folder { children, .. } => children.get(name).copied(),
            Node::File(..)
            | Node::Symlink(_)
            | Node::Character(..)
            | Node::BlockDevice(..)
            | Node::Fifo => None,
        }
    }

    fn is_folder(&self, inode: Index) -> bool {
        matches!(self.inodes[inode].node, Node::Folder { .. })
    }

    /// What a hard link names: a file of any type but a folder. A link in its last place is
    /// itself the target.
    fn linked(&self, to: &[u8]) -> Option<Index> {
        let mut path: Vec<&[u8]> = parts(to).collect();
        let name = path.pop()?;
        if path.contains(&&b".."[..]) {
            return None;
        }
        let steps = self.follow(&path).ok()??;
        let child = self.child(steps.last().map_or(Some(ROOT), |s| s.1)?, name)?;
        (!self.is_folder(child.inode)).then_some(child.inode)
    }

    fn make(&mut self, inode: Inode) -> Result<Index, Fault> {
        // A path of many new folders makes each of them, so they count as entries do.
        if self.inodes.len() > limits::ENTRIES {
            return Err(form(
                ImageForm::Size,
                &format!("more than {} files and folders", limits::ENTRIES),
            ));
        }
        self.inodes.push(inode);
        Ok(self.inodes.len() - 1)
    }

    fn held(&mut self, bytes: usize) -> Result<(), Fault> {
        self.names += bytes;
        if self.names > limits::NAMES {
            return Err(form(
                ImageForm::Size,
                &format!("names of more than {} bytes", limits::NAMES),
            ));
        }
        Ok(())
    }

    /// Whether the image has nothing in `/tmp`, or no `/tmp`.
    pub fn tmp_is_empty(&self) -> bool {
        self.child(ROOT, b"tmp")
            .is_none_or(|c| match &self.inodes[c.inode].node {
                Node::Folder { children, .. } => children.is_empty(),
                Node::File(..)
                | Node::Symlink(_)
                | Node::Character(..)
                | Node::BlockDevice(..)
                | Node::Fifo => false,
            })
    }

    /// Where the bytes of a file are, its path followed through every link, and how many there are.
    pub fn file(&self, path: &[u8]) -> Option<(Place, u64)> {
        let mut path: Vec<Rc<[u8]>> = parts(path).map(Rc::from).collect();
        for _ in 0..limits::HOPS {
            let name = path.pop()?;
            let steps = self
                .follow(&path.iter().map(|p| &p[..]).collect::<Vec<_>>())
                .ok()??;
            let folder = steps.last().map_or(Some(ROOT), |s| s.1)?;
            match &self.inodes[self.child(folder, &name)?.inode].node {
                Node::File(size, place) => return (*size > 0).then_some((*place, *size)),
                Node::Symlink(to) => {
                    path = if to.starts_with(b"/") {
                        Vec::new()
                    } else {
                        steps.into_iter().map(|s| s.0).collect()
                    };
                    path.extend(parts(to).map(Rc::from));
                }
                Node::Folder { .. } | Node::Character(..) | Node::BlockDevice(..) | Node::Fifo => {
                    return None;
                }
            }
        }
        None
    }

    /// Lists what is left when every layer is in, and what it will take on disk.
    pub fn merged(&self) -> Result<Merged, Fault> {
        let mut named = vec![Named {
            parent: 0,
            name: [].into(),
            inode: ROOT,
            first: None,
        }];
        let mut first: Vec<Option<usize>> = vec![None; self.inodes.len()];
        let (mut content, mut paths) = (0u64, 0);
        let mut todo = vec![(0, 0)];
        while let Some((at, length)) = todo.pop() {
            let Node::Folder { children, .. } = &self.inodes[named[at].inode].node else {
                continue;
            };
            for (name, child) in children {
                let length = length + name.len() + 1;
                paths += length;
                if paths > limits::PATHS {
                    return Err(form(
                        ImageForm::Size,
                        &format!("paths of more than {} bytes", limits::PATHS),
                    ));
                }
                let earlier = first[child.inode];
                first[child.inode].get_or_insert(named.len());
                match &self.inodes[child.inode].node {
                    Node::Folder { .. } => todo.push((named.len(), length)),
                    Node::File(size, _) if *size > limits::FILE => {
                        let detail = format!(
                            "{}: {size} bytes; the most is {}",
                            shown(name),
                            limits::FILE
                        );
                        return Err(form(ImageForm::Size, &detail));
                    }
                    Node::File(size, _) if earlier.is_none() => {
                        content = size
                            .checked_next_multiple_of(4096)
                            .and_then(|n| n.checked_add(content))
                            .ok_or_else(|| form(ImageForm::Size, "its files together"))?;
                    }
                    Node::File(..)
                    | Node::Symlink(_)
                    | Node::Character(..)
                    | Node::BlockDevice(..)
                    | Node::Fifo => {}
                }
                named.push(Named {
                    parent: at,
                    name: name.clone(),
                    inode: child.inode,
                    first: earlier,
                });
            }
        }
        // An inode of 64 bytes, a name's record of 12, a link's target: each less than this.
        let rest = (named.len() * 256 + self.names + (1 << 20)) as u64;
        Ok(Merged {
            named,
            content,
            rest,
        })
    }

    /// One line of the list as an entry of the merged stream, and where its bytes are.
    pub fn entry(&self, all: &[Named], at: usize) -> (Entry, Option<Place>) {
        let inode = &self.inodes[all[at].inode];
        let mut place = None;
        let kind = match (&inode.node, all[at].first) {
            (_, Some(first)) => Kind::HardLink(path(all, first)),
            (Node::Folder { .. }, None) => Kind::Folder,
            (Node::File(size, from), None) => {
                place = (*size > 0).then_some(*from);
                Kind::File(*size)
            }
            (Node::Symlink(to), None) => Kind::Symlink(to.to_vec()),
            (Node::Character(major, minor), None) => Kind::Character(*major, *minor),
            (Node::BlockDevice(major, minor), None) => Kind::BlockDevice(*major, *minor),
            (Node::Fifo, None) => Kind::Fifo,
        };
        let name = if at == 0 {
            b"./".to_vec()
        } else {
            path(all, at)
        };
        (
            Entry {
                name,
                kind,
                mode: inode.mode,
                uid: inode.uid,
                gid: inode.gid,
                mtime: inode.mtime,
            },
            place,
        )
    }
}

fn path(all: &[Named], mut at: usize) -> Vec<u8> {
    let mut parts = Vec::new();
    while at != 0 {
        parts.push(&all[at].name[..]);
        at = all[at].parent;
    }
    parts.reverse();
    parts.join(&b'/')
}

fn folder() -> Node {
    Node::Folder {
        children: BTreeMap::new(),
        cleared: 0,
    }
}

/// The names in a path. A leading slash, a double one and a `.` say nothing.
fn parts(path: &[u8]) -> impl Iterator<Item = &[u8]> {
    path.split(|b| *b == b'/')
        .filter(|p| !p.is_empty() && *p != b".")
}
