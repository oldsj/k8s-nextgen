//! The OCI spec of one execution, as `experiments/x8-sandbox-root` shows it to hold.

use crate::{Execution, Mount, Place, UserRange};
use serde_json::{Map, Value, json};
use std::path::Path;

/// What root inside has, over what is inside. No process of an instance has one on the node.
const CAPABILITIES: [&str; 9] = [
    "CAP_CHOWN",
    "CAP_DAC_OVERRIDE",
    "CAP_FOWNER",
    "CAP_FSETID",
    "CAP_KILL",
    "CAP_SETGID",
    "CAP_SETUID",
    "CAP_SETPCAP",
    "CAP_NET_BIND_SERVICE",
];

const OPEN_FILES: u32 = 65_536;

pub(crate) fn spec(e: &Execution, at: &Place) -> Value {
    let mapped = json!([{"containerID": 0, "hostID": e.range.start(), "size": UserRange::SIZE}]);
    let mut mounts = vec![
        json!({"destination": "/proc", "type": "proc", "source": "proc"}),
        json!({"destination": "/dev", "type": "tmpfs", "source": "tmpfs", "options": ["nosuid", "strictatime", "mode=755", "size=65536k"]}),
        json!({"destination": "/dev/pts", "type": "devpts", "source": "devpts",
               "options": ["nosuid", "noexec", "newinstance", "ptmxmode=0666", "mode=0620", "gid=5"]}),
        json!({"destination": "/dev/shm", "type": "tmpfs", "source": "shm", "options": ["nosuid", "noexec", "nodev", "mode=1777", "size=65536k"]}),
        json!({"destination": "/sys", "type": "sysfs", "source": "sysfs", "options": ["nosuid", "noexec", "nodev", "ro"]}),
    ];
    let mut annotations = Map::new();
    // Every file of the node's through the gofer, a volume's too, so that gVisor's kernel can open none
    // itself: the filter it runs under depends on it (rule 2). `runsc` finds a mount by its source, and
    // refuses two names for one.
    let mut bind = |name: &str, from: &Path, to: &str, how: &str| {
        for (key, value) in [("source", json!(from)), ("type", json!("bind")), ("share", json!("shared")), ("directfs", json!("off"))] {
            annotations.insert(format!("dev.gvisor.spec.mount.{name}.{key}"), value);
        }
        json!({"destination": to, "type": "bind", "source": from, "options": ["bind", how, "nosuid", "nodev"]})
    };
    // Before what is declared, which may be put over them.
    mounts.push(bind("hosts", &at.hosts(), "/etc/hosts", "ro"));
    mounts.push(bind("resolver", &at.resolver(), "/etc/resolv.conf", "ro"));
    mounts.push(bind("hostname", &at.hostname(), "/etc/hostname", "ro"));
    for (n, m) in e.mounts.iter().enumerate() {
        mounts.push(match m {
            Mount::Volume { from, to, read_only } => {
                let first = e.mounts.iter().position(|o| matches!(o, Mount::Volume { from: other, .. } if other == from)).unwrap_or(n);
                let mut mount = bind(&format!("m{first}"), from, to, if *read_only { "ro" } else { "rw" });
                mount["uidMappings"] = mapped.clone();
                mount["gidMappings"] = mapped.clone();
                mount
            }
            Mount::File { to, .. } => bind(&format!("m{n}"), &at.file(n), to, "ro"),
            Mount::Secrets(_) => bind(&format!("m{n}"), &at.secrets(), m.to(), "ro"),
            Mount::Memory { to, most, owner, mode } => {
                let options = [format!("mode={mode:04o}"), format!("size={most}"), format!("uid={}", owner.uid.get()), format!("gid={}", owner.gid.get())];
                let options: Vec<&str> = ["nosuid", "nodev"].into_iter().chain(options.iter().map(String::as_str)).collect();
                json!({"destination": to, "type": "tmpfs", "source": "memory", "options": options})
            }
        });
    }
    for (key, value) in [
        ("source", json!(e.image)),
        ("type", json!("erofs")),
        // The overlay's file is made in the root folder, on the execution's own filesystem (rule 8).
        ("overlay", json!("self")),
        ("options", json!(format!("size={}", e.limits.overlay))),
    ] {
        annotations.insert(format!("dev.gvisor.spec.rootfs.{key}"), value);
    }
    let env = e.env.iter().map(|v| format!("{}={}", v.name, v.value));
    // The spec is in memory only, and gone once `runsc` has read it.
    let env = env.chain(e.secret_env.iter().map(|v| format!("{}={}", v.name, crate::text(&v.value).unwrap_or_default())));
    json!({
        "ociVersion": "1.2.0",
        "hostname": at.host(),
        "root": {"path": at.root(), "readonly": false},
        "process": {
            "terminal": false,
            "user": {"uid": e.user.uid.get(), "gid": e.user.gid.get(), "additionalGids": e.groups.iter().map(|g| g.get()).collect::<Vec<_>>()},
            "args": e.argv,
            "env": env.collect::<Vec<_>>(),
            "cwd": e.folder,
            "capabilities": {"bounding": CAPABILITIES, "effective": CAPABILITIES, "permitted": CAPABILITIES},
            "noNewPrivileges": true,
            "rlimits": [{"type": "RLIMIT_NOFILE", "hard": OPEN_FILES, "soft": OPEN_FILES}],
        },
        "mounts": mounts,
        "linux": {
            "namespaces": [
                {"type": "pid"}, {"type": "mount"}, {"type": "ipc"}, {"type": "uts"}, {"type": "user"},
                {"type": "network", "path": e.netns},
            ],
            "uidMappings": mapped,
            "gidMappings": mapped,
            "cgroupsPath": at.cgroup_name(),
            // The cgroup is made with its limits before this is read (rule 6). They are here too
            // for gVisor, which shows them to the application.
            "resources": {
                "memory": {"limit": e.limits.memory, "swap": e.limits.memory},
                "pids": {"limit": e.limits.processes},
            },
        },
        "annotations": annotations,
    })
}
