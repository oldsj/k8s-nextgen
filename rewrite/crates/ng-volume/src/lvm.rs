//! What is said to LVM and read from it. A label is a logical volume's tags, so the one command that
//! makes a volume gives it its label, and the label goes where the volume goes.

use crate::{ASIDE, HERE, SNAPSHOT, hex, no, run};
use ng_model::Id;
use ng_nodeproto::bounded::Prefix;
use ng_nodeproto::v1::{Fault, Reason, Tool};
use serde::Deserialize;
use std::fs::File;
use std::path::PathBuf;
use std::thread::sleep;
use std::time::{Duration, Instant};

/// The tag of a group that this node may keep volumes in: `make_group` gives it, or a person.
pub const GROUP: &str = "nextgen.group";
const VOLUME: &str = "nextgen.volume=";
const CLUSTER: &str = "nextgen.cluster=";
const NAME: &str = "nextgen.name=";
const FS: &str = "nextgen.fs=";
const BEING_MADE: &str = "nextgen.being-made";
/// The volume that it was before it became this one.
const WAS: &str = "nextgen.was=";
/// The run of backups that a snapshot was made for.
const RUN: &str = "nextgen.run=";

/// How long `udev` has to name a device after the command that made it.
const NAMED_WITHIN: Duration = Duration::from_secs(10);

/// Whether a volume has all that makes it one.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Mark {
    BeingMade,
    None,
}

/// What a logical volume says of itself.
#[derive(Clone, Debug)]
pub struct Label {
    pub volume: Option<Id>,
    pub cluster: Option<Prefix>,
    /// The tenant's path and the volume's name.
    pub name: Option<String>,
    /// The UUID of its file system.
    pub fs: Option<String>,
    pub mark: Mark,
    /// Of one that became of a copy: the identity that this had.
    pub was: Option<Id>,
    /// All its tags, as LVM has them.
    pub text: String,
}

impl Label {
    /// That of a volume that is about to be made.
    pub fn of(id: Id, cluster: Prefix, name: &str, fs: &str) -> Result<Label, Fault> {
        // LVM's own rule for a tag (lvm(8)). A comma in one would make it two.
        let plain = |c: char| c.is_ascii_alphanumeric() || "_+.-/=!:#&".contains(c);
        if name.is_empty() || !name.chars().all(plain) {
            return Err(Fault::internal(&format!("{name:?} is no name for a label")));
        }
        Ok(Label::read(&format!("{VOLUME}{},{CLUSTER}{cluster},{NAME}{name},{FS}{fs},{BEING_MADE}", hex(id))))
    }

    pub fn read(tags: &str) -> Label {
        let word = |key: &str| tags.split(',').find_map(|t| t.strip_prefix(key));
        let id = |key: &str| word(key).and_then(|v| serde_json::from_value(v.into()).ok());
        Label {
            volume: id(VOLUME),
            was: id(WAS),
            cluster: word(CLUSTER).and_then(|v| serde_json::from_value(v.into()).ok()),
            name: word(NAME).map(str::to_owned),
            fs: word(FS).map(str::to_owned),
            mark: if tags.split(',').any(|t| t == BEING_MADE) { Mark::BeingMade } else { Mark::None },
            text: tags.to_owned(),
        }
    }
}

/// A logical volume of the group.
#[derive(Clone, Debug)]
pub struct Lv {
    pub name: String,
    pub label: Label,
    pub active: bool,
    /// It is no snapshot, has none and is no part of another.
    pub plain: bool,
    /// A run of backups has a snapshot of it here.
    pub snapped: bool,
    pub bytes: u64,
    /// Part of it is on a disk that is not here.
    pub partial: bool,
}

impl Lv {
    /// The volume it says it is, if it is called so too.
    pub fn identity(&self) -> Option<Id> {
        let called = self.name.strip_prefix(ASIDE).or_else(|| self.name.strip_prefix(HERE))?;
        self.label.volume.filter(|id| hex(*id) == called)
    }

    /// A copy that has become another volume by its label, and is not called so yet: the identity that it
    /// had, by which it is called, and the one that it has.
    pub fn became(&self) -> Option<(Id, Id)> {
        let was = self.label.was.filter(|was| self.name.strip_prefix(ASIDE) == Some(&hex(*was)))?;
        self.label.volume.filter(|now| *now != was).map(|now| (was, now))
    }
}

/// The group, in bytes.
#[derive(Clone, Copy, Debug)]
pub struct Vg {
    pub size: u64,
    pub free: u64,
    /// What every logical volume's size is a multiple of.
    pub extent: u64,
}

/// Every value is text.
#[derive(Deserialize)]
struct Report<Row> {
    report: Vec<Part<Row>>,
}

#[derive(Deserialize)]
struct Part<Row> {
    #[serde(alias = "vg", alias = "lv", alias = "pv")]
    rows: Vec<Row>,
}

fn bad(what: &str) -> Fault {
    Fault::internal(&format!("LVM's report: {what}"))
}

fn bytes(text: &str) -> Result<u64, Fault> {
    text.parse().map_err(|_| bad(&format!("{text:?} is no size")))
}

/// What one of LVM's three commands that report says, a row for each thing.
fn report<Row: for<'de> Deserialize<'de>>(name: &str, columns: &str, of: &[&str], lock: &File) -> Result<Vec<Row>, Fault> {
    let args = [&["--reportformat", "json", "--units", "b", "--nosuffix", "-o", columns], of].concat();
    let out = run(Tool::Lvm, name, &args, lock)?;
    let read = serde_json::from_slice::<Report<Row>>(&out).map_err(|e| bad(&e.to_string()))?;
    Ok(read.report.into_iter().flat_map(|p| p.rows).collect())
}

/// None: no group of this name is here. An error: it is not one that this node may use.
pub fn group(name: &str, lock: &File) -> Result<Option<Vg>, Fault> {
    #[derive(Deserialize)]
    struct Row {
        vg_tags: String,
        vg_size: String,
        vg_free: String,
        vg_extent_size: String,
    }
    let rows: Vec<Row> = report("vgs", "vg_tags,vg_size,vg_free,vg_extent_size", &["-S", &format!("vg_name={name}")], lock)?;
    let row = match rows.as_slice() {
        [] => return Ok(None),
        [row] => row,
        [_, _, ..] => return Err(Fault::internal(&format!("two volume groups here are called {name}"))),
    };
    if !row.vg_tags.split(',').any(|t| t == GROUP) {
        return Err(Fault::internal(&format!("the volume group {name} was not given to this node, which `vgchange --addtag {GROUP} {name}` does")));
    }
    let extent = bytes(&row.vg_extent_size)?;
    if extent == 0 {
        return Err(bad("an extent of no bytes"));
    }
    Ok(Some(Vg { size: bytes(&row.vg_size)?, free: bytes(&row.vg_free)?, extent }))
}

/// The disks of every group of this name, each with the group's tags.
pub fn disks(group: &str, lock: &File) -> Result<Vec<(PathBuf, bool)>, Fault> {
    #[derive(Deserialize)]
    struct Row {
        pv_name: String,
        vg_tags: String,
    }
    let rows: Vec<Row> = report("pvs", "pv_name,vg_tags", &["-S", &format!("vg_name={group}")], lock)?;
    Ok(rows.into_iter().map(|r| (r.pv_name.into(), r.vg_tags.split(',').any(|t| t == GROUP))).collect())
}

/// Every logical volume of the group that is called as ours are.
pub fn volumes(group: &str, lock: &File) -> Result<Vec<Lv>, Fault> {
    #[derive(Deserialize)]
    struct Row {
        lv_name: String,
        lv_tags: String,
        lv_active: String,
        lv_role: String,
        lv_health_status: String,
        lv_size: String,
    }
    let (snapshots, rows): (Vec<Row>, Vec<Row>) =
        report::<Row>("lvs", "lv_name,lv_tags,lv_active,lv_role,lv_health_status,lv_size", &[group], lock)?.into_iter().partition(|r| r.lv_name.starts_with(SNAPSHOT));
    let read = |r: Row| {
        Ok(Lv {
            label: Label::read(&r.lv_tags),
            active: r.lv_active == "active",
            plain: r.lv_role == "public",
            snapped: r.lv_name.strip_prefix(HERE).is_some_and(|of| snapshots.iter().any(|s| s.lv_name.strip_prefix(SNAPSHOT) == Some(of))),
            partial: r.lv_health_status == "partial",
            bytes: bytes(&r.lv_size)?,
            name: r.lv_name,
        })
    };
    rows.into_iter().filter(|r| r.lv_name.starts_with(HERE)).map(read).collect()
}

/// What a run of backups made of a volume.
#[derive(Clone, Debug)]
pub struct Snapshot {
    pub name: String,
    pub volume: Id,
    pub cluster: Option<Prefix>,
    pub run: Id,
    /// What it takes of the group.
    pub bytes: u64,
    /// The size of its volume.
    pub of: u64,
    /// How much of that is used, in hundredths. None: it holds nothing that can be read any more, or it
    /// was never made whole.
    pub used: Option<f64>,
}

/// Every snapshot in the group that a run of backups made, by its name and its label.
pub fn snapshots(group: &str, lock: &File) -> Result<Vec<Snapshot>, Fault> {
    #[derive(Deserialize)]
    struct Row {
        lv_name: String,
        lv_tags: String,
        lv_size: String,
        origin: String,
        origin_size: String,
        lv_snapshot_invalid: String,
        data_percent: String,
    }
    let rows: Vec<Row> = report("lvs", "lv_name,lv_tags,lv_size,origin,origin_size,lv_snapshot_invalid,data_percent", &[group], lock)?;
    let mut all = Vec::new();
    for r in rows {
        let label = Label::read(&r.lv_tags);
        let run = r.lv_tags.split(',').find_map(|t| t.strip_prefix(RUN)).and_then(|v| serde_json::from_value(v.into()).ok());
        let (Some(volume), Some(run)) = (label.volume, run) else { continue };
        if r.lv_name != format!("{SNAPSHOT}{}", hex(volume)) {
            continue;
        }
        let is_whole = r.origin == format!("{HERE}{}", hex(volume)) && r.lv_snapshot_invalid.is_empty();
        let used = r.data_percent.parse::<f64>().ok().filter(|used| is_whole && *used < 100.0);
        all.push(Snapshot { name: r.lv_name, volume, cluster: label.cluster, run, bytes: bytes(&r.lv_size)?, of: r.origin_size.parse().unwrap_or(0), used });
    }
    Ok(all)
}

/// The commands that suspend a volume in use. Each waits for no other command of LVM's, and none has
/// `dmeventd` started, which would be one more process beside the volume.
const AT_ONCE: &str = "global{wait_for_locks=0} activation{monitoring=0}";
/// For a command that finds a snapshot which an earlier run left: LVM would start `dmeventd` for that too.
const UNWATCHED: &str = "activation{monitoring=0}";

fn command(name: &str, words: &[&str]) -> Vec<String> {
    [&[name, "--config", AT_ONCE, "-q"], words].concat().into_iter().map(str::to_owned).collect()
}

/// Makes a snapshot of a volume, on a device that takes no write: whoever mounts it changes nothing, and
/// ext4 refuses one whose journal it would have to play first.
pub fn snapshot(group: &str, volume: Id, cluster: Prefix, run: Id, bytes: u64) -> Vec<String> {
    let id = hex(volume);
    let tags = [format!("{VOLUME}{id}"), format!("{CLUSTER}{cluster}"), format!("{RUN}{}", hex(run))];
    let (size, name, of) = (format!("{bytes}b"), format!("{SNAPSHOT}{id}"), format!("{group}/{HERE}{id}"));
    let mut words = vec!["-y", "--snapshot", "-p", "r", "-L", &size, "-n", &name];
    words.extend(tags.iter().flat_map(|t| ["--addtag", t.as_str()]));
    words.push(&of);
    command("lvcreate", &words)
}

pub fn remove_snapshot(group: &str, name: &str) -> Vec<String> {
    command("lvremove", &["-y", &format!("{group}/{name}")])
}

pub fn extend_snapshot(group: &str, name: &str, bytes: u64) -> Vec<String> {
    command("lvextend", &["-y", "-L", &format!("{bytes}b"), &format!("{group}/{name}")])
}

/// Has the kernel hold a volume as LVM has it written down.
pub fn refresh(group: &str, volume: Id) -> Vec<String> {
    command("lvchange", &["--refresh", &format!("{group}/{HERE}{}", hex(volume))])
}

/// Whether the kernel has a device of this volume, in whatever group, set aside or not: without LVM,
/// for a group that is not here. A boot begins with none.
pub fn is_active(id: Id) -> bool {
    // The device mapper doubles a name's own hyphens.
    let ends = [HERE, ASIDE].map(|before| format!("-{}{}", before.replace('-', "--"), hex(id)));
    let all = std::fs::read_dir("/sys/block").into_iter().flatten().flatten();
    let name = |e: std::fs::DirEntry| std::fs::read_to_string(e.path().join("dm/name")).ok();
    all.filter_map(name).any(|n| ends.iter().any(|end| n.trim_end().ends_with(end)))
}

/// Whether anyone has the device open, by the kernel's count: a mount in any namespace has. What is
/// neither "open" nor nothing at all is no answer, and counts as open.
pub fn is_open(group: &str, name: &str, lock: &File) -> Result<bool, Fault> {
    #[derive(Deserialize)]
    struct Row {
        lv_device_open: String,
    }
    let rows: Vec<Row> = report("lvs", "lv_device_open", &[&format!("{group}/{name}")], lock)?;
    match rows.as_slice() {
        [row] => Ok(!row.lv_device_open.is_empty()),
        _ => Err(bad(&format!("{} rows for {name}", rows.len()))),
    }
}

/// Makes a logical volume with this label and the mark, in one step: it is there with all of it, or
/// not at all. Never a thin one, whose blocks could run out under the instances.
pub fn create(group: &str, name: &str, bytes: u64, label: &Label, lock: &File) -> Result<(), Fault> {
    let size = format!("{bytes}b");
    let mut args = vec!["-q", "-y", "--type", "linear", "-W", "y", "-Z", "y", "-L", &size, "-n", name];
    args.extend(label.text.split(',').flat_map(|t| ["--addtag", t]));
    args.push(group);
    run(Tool::Lvm, "lvcreate", &args, lock).map(|_| ())
}

/// It is made: nothing formats it from here on.
pub fn unmark(group: &str, lv: &Lv, lock: &File) -> Result<(), Fault> {
    run(Tool::Lvm, "lvchange", &["-q", "--deltag", BEING_MADE, &format!("{group}/{}", lv.name)], lock).map(|_| ())
}

/// Has a copy be another volume by its label, which says what it was too. One command, and so one step: the
/// label is the one or the other.
pub fn relabel(group: &str, lv: &Lv, was: Id, now: Id, lock: &File) -> Result<(), Fault> {
    let is_its = |t: &&str| t.starts_with(VOLUME) || t.starts_with(WAS);
    let mut args = vec!["-q"];
    args.extend(lv.label.text.split(',').filter(is_its).flat_map(|t| ["--deltag", t]));
    let (is, before, of) = (format!("{VOLUME}{}", hex(now)), format!("{WAS}{}", hex(was)), format!("{group}/{}", lv.name));
    args.extend(["--addtag", &is, "--addtag", &before, &of]);
    run(Tool::Lvm, "lvchange", &args, lock).map(|_| ())
}

/// Its device, which is there once this returns.
pub fn device(group: &str, lv: &Lv, lock: &File) -> Result<PathBuf, Fault> {
    if !lv.active {
        run(Tool::Lvm, "lvchange", &["--config", UNWATCHED, "-q", "-a", "y", &format!("{group}/{}", lv.name)], lock)?;
    }
    named(group, &lv.name)
}

/// Takes the device away. LVM does not where somebody has it open.
pub fn deactivate(group: &str, lv: &Lv, lock: &File) -> Result<(), Fault> {
    if lv.active {
        run(Tool::Lvm, "lvchange", &["--config", UNWATCHED, "-q", "-a", "n", &format!("{group}/{}", lv.name)], lock)?;
    }
    Ok(())
}

/// The device of a logical volume that is active.
pub fn named(group: &str, name: &str) -> Result<PathBuf, Fault> {
    let device = PathBuf::from(format!("/dev/{group}/{name}"));
    let until = Instant::now() + NAMED_WITHIN;
    while !device.exists() {
        if Instant::now() > until {
            return Err(no(Reason::Tool { tool: Tool::Lvm, exit: 0 }, &format!("{} is active, and nothing names it", device.display())));
        }
        sleep(Duration::from_millis(20));
    }
    Ok(device)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// What is formatted, removed or given to an instance is judged by these words.
    #[test]
    fn a_label_is_read_as_it_was_written() {
        let id = Id([0xab; 16]);
        let cluster: Prefix = serde_json::from_value("fd12:3456:789a::/48".into()).expect("a prefix");
        let written = Label::of(id, cluster, "home/db", "11111111-2222-3333-4444-555555555555").expect("a label");
        assert_eq!((written.volume, written.cluster, written.name.as_deref(), written.mark), (Some(id), Some(cluster), Some("home/db"), Mark::BeingMade));
        // LVM gives them in another order.
        let made = written.text.split(',').rev().filter(|t| *t != BEING_MADE).collect::<Vec<_>>().join(",");
        assert_eq!(Label::read(&made).mark, Mark::None);
        for not in ["", "a,b", "a b", "a@b"] {
            assert!(Label::of(id, cluster, not, "x").is_err(), "{not:?}");
        }
        let lv = |name: String, tags: &str| Lv { name, label: Label::read(tags), active: true, plain: true, snapped: false, bytes: 0, partial: false };
        let hex = "ab".repeat(16);
        assert_eq!(lv(format!("ngv-{hex}"), &made).identity(), Some(id));
        assert_eq!(lv(format!("ngv-aside-{hex}"), &made).identity(), Some(id));
        assert_eq!(lv(format!("ngv-{}", "cd".repeat(16)), &made).identity(), None, "a label on another's volume");
        assert_eq!(lv(format!("ngv-{hex}"), "").identity(), None, "no label");

        // A copy that becomes another volume is neither until it is called so.
        let (was, now) = (Id([0xcd; 16]), format!("{made},nextgen.was={}", "cd".repeat(16)));
        let half = lv(format!("ngv-aside-{}", "cd".repeat(16)), &now);
        assert_eq!((half.identity(), half.became()), (None, Some((was, id))));
        for called in [format!("ngv-{hex}"), format!("ngv-aside-{hex}")] {
            assert_eq!((lv(called.clone(), &now).identity(), lv(called, &now).became()), (Some(id), None));
        }
    }

    #[test]
    fn a_report_is_read_whichever_command_made_it() {
        #[derive(Deserialize)]
        struct Row {
            lv_name: String,
        }
        let read = |text: &str| serde_json::from_str::<Report<Row>>(text).map(|r| r.report.into_iter().flat_map(|p| p.rows).map(|r| r.lv_name).collect::<Vec<_>>());
        assert_eq!(read(r#"{"report": [{"lv": [{"lv_name": "a"}, {"lv_name": "b"}]}]}"#).expect("a report"), ["a", "b"]);
        assert!(read(r#"{"report": [{"vg": []}], "log": []}"#).expect("a report").is_empty());
        assert!(read(r#"{"report": [{}]}"#).is_err(), "nothing said is not nothing there");
    }
}
