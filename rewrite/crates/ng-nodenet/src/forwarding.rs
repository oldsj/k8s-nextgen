//! Whether the machine passes packets on from one link to another. That is a setting of the whole
//! machine, one for IPv4 and one for IPv6, and instances need both: a call goes from one link to
//! another, and what leaves the cluster goes to the machine's own.
//!
//! Where the machine forwards already, nothing is changed. Where it does not, the agent turns it on
//! once an instance declares something that needs it: a mark on the disk in memory first, then the
//! rules that keep what is not an instance's from being forwarded, then the setting. It turns it off
//! again in the other order when the node has nothing left. The mark is gone after a restart of the
//! machine, as the setting is.
//!
//! A machine that forwards IPv6 takes no route from its router's advertisements any more, unless a
//! link says `accept_ra` 2. Every link that took them, and the default for new ones, is given that,
//! so none loses its way out.

use crate::NetPlan;
use std::fs;
use std::io::{self, ErrorKind};
use std::path::Path;

const V4: Family = Family { setting: "/proc/sys/net/ipv4/ip_forward", mark: "forwards-ipv4" };
const V6: Family = Family { setting: "/proc/sys/net/ipv6/conf/all/forwarding", mark: "forwards-ipv6" };
const LINKS: &str = "/proc/sys/net/ipv6/conf";

struct Family {
    setting: &'static str,
    mark: &'static str,
}

/// The families that the agent turned on: what is not an instance's is not forwarded there.
#[derive(Clone, Copy, Debug, Default)]
pub(crate) struct Guard {
    pub v4: bool,
    pub v6: bool,
}

fn is(path: &str, value: &str) -> io::Result<bool> {
    Ok(fs::read_to_string(path)?.trim() == value)
}

fn accept_ra(link: &str) -> String {
    format!("{LINKS}/{link}/accept_ra")
}

/// The links that take routes from advertisements while the machine does not forward.
fn advised() -> io::Result<Vec<String>> {
    let mut found = Vec::new();
    for entry in fs::read_dir(LINKS)? {
        let name = entry?.file_name().to_string_lossy().into_owned();
        // `all` is not read for this. Ours are links to instances.
        if name != "all" && !name.starts_with("ngv") && !name.starts_with("ngp") && is(&accept_ra(&name), "1").unwrap_or(false) {
            found.push(name);
        }
    }
    Ok(found)
}

/// Marks what the agent is about to turn on. Called before the rules are put in place, which go by
/// the answer.
pub(crate) fn begin(want: &NetPlan, keep: &Path) -> io::Result<Guard> {
    let mark = |family: &Family, needed: bool| {
        let at = keep.join(family.mark);
        if at.exists() {
            return Ok(true);
        }
        if !needed || is(family.setting, "1")? {
            return Ok(false);
        }
        let links = if family.setting == V6.setting { advised()?.join("\n") } else { String::new() };
        fs::create_dir_all(keep)?;
        let new = at.with_extension("new");
        fs::write(&new, links)?;
        fs::rename(&new, &at)?;
        Ok::<_, io::Error>(true)
    };
    Ok(Guard { v4: mark(&V4, !want.outside.is_empty())?, v6: mark(&V6, !want.calls.is_empty())? })
}

/// Turns on what is marked. The rules are in place.
pub(crate) fn turn_on(guard: Guard, keep: &Path) -> io::Result<()> {
    if guard.v6 && !is(V6.setting, "1")? {
        for link in fs::read_to_string(keep.join(V6.mark))?.lines() {
            // It may have gone.
            if is(&accept_ra(link), "1").unwrap_or(false) {
                fs::write(accept_ra(link), "2")?;
            }
        }
        fs::write(V6.setting, "1")?;
    }
    if guard.v4 && !is(V4.setting, "1")? {
        fs::write(V4.setting, "1")?;
    }
    Ok(())
}

/// Turns off what the agent turned on. The rules are still in place.
pub(crate) fn undo(keep: &Path) -> io::Result<()> {
    for family in [V4, V6] {
        let at = keep.join(family.mark);
        let links = match fs::read_to_string(&at) {
            Ok(links) => links,
            Err(e) if e.kind() == ErrorKind::NotFound => continue,
            Err(e) => return Err(e),
        };
        fs::write(family.setting, "0")?;
        for link in links.lines() {
            if is(&accept_ra(link), "2").unwrap_or(false) {
                fs::write(accept_ra(link), "1")?;
            }
        }
        fs::remove_file(at)?;
    }
    Ok(())
}
