//! Every command: its words, its flags, the route it asks and its help, each said once. The
//! arguments are read by it (`args.rs`), and `nextgen help` prints it.

use crate::args::Args;
use crate::fail::Fail;
use crate::{
    Out, backup, cluster, machine, raise, read, restore, secret, view, volume, write,
};
use ng_apitypes::path;
use std::fmt::Write;

pub struct Command {
    /// One word or two.
    pub name: &'static str,
    pub words: &'static str,
    pub flags: &'static [Flag],
    /// Where it asks the control plane. Empty: it runs on this machine.
    pub route: &'static str,
    pub help: &'static str,
    pub run: fn(&Args, &mut Out) -> Result<u8, Fail>,
}

#[derive(Clone, Copy)]
pub struct Flag {
    pub name: &'static str,
    /// What it takes. Empty: it is a switch.
    pub value: &'static str,
    pub help: &'static str,
}

const fn flag(name: &'static str, value: &'static str, help: &'static str) -> Flag {
    Flag { name, value, help }
}

const TENANT: Flag = flag(
    "--tenant",
    "T",
    "the tenant's path, such as root/home; else the credential's",
);
const FILE: Flag = flag("-f", "FILE.ts", "the source file");
const PLAN: Flag = flag("--plan", "", "say what it would do, and write nothing");
const NO_WAIT: Flag = flag(
    "--no-wait",
    "",
    "end once it is written, and not when what became of it is known",
);
const TIMEOUT: Flag = flag(
    "--timeout",
    "TIME",
    "how long to wait at most, 5m if left out",
);
const REQUEST: Flag = flag(
    "--request-id",
    "ID",
    "of an earlier request whose answer was lost: it is done once at most",
);
const AT: Flag = flag("--at", "INDEX", "as it was at that index, such as 1.42");
const ID: Flag = flag(
    "--id",
    "ID",
    "the object's identity, in place of KIND NAME and --tenant",
);
const STAGE: Flag = flag(
    "--stage",
    "",
    "make the version, and leave what runs an older one as it is",
);
const EXACT: Flag = flag("--exact", "", "keep a newline at the end of a value");
const UNSIGNED: Flag = flag(
    "--unsigned",
    "",
    "take a bundle that nobody signed, such as one of your own build",
);
const TOKENS: Flag = flag(
    "--file",
    "FILE",
    "the file of tokens, /etc/nextgen/tokens if left out",
);

/// The help of a command follows its name, so it is a sentence without its subject.
pub const COMMANDS: &[Command] = &[
    Command {
        name: "apply",
        words: "",
        flags: &[
            FILE,
            flag("--approval", "ID", "what was approved, in place of a file"),
            TENANT,
            PLAN,
            NO_WAIT,
            TIMEOUT,
            REQUEST,
        ],
        route: path::APPLY,
        help: "writes what a source file declares, and waits for what becomes of it",
        run: write::apply,
    },
    Command {
        name: "plan",
        words: "",
        flags: &[FILE, TENANT],
        route: path::PLAN,
        help: "says what apply would do, and writes nothing",
        run: write::plan,
    },
    Command {
        name: "approve",
        words: "",
        flags: &[
            FILE,
            TENANT,
            flag("--for", "PERSON", "who alone may apply it"),
            REQUEST,
        ],
        route: path::APPROVE,
        help: "lets this one change be applied, as it is planned now",
        run: write::approve,
    },
    Command {
        name: "delete",
        words: "KIND NAME",
        flags: &[TENANT, PLAN, NO_WAIT, TIMEOUT, REQUEST],
        route: path::APPLY,
        help: "deletes an object, and waits until nothing of it runs",
        run: write::delete,
    },
    Command {
        name: "outcomes",
        words: "CHANGESET",
        flags: &[flag("--wait", "", "until all is decided"), TIMEOUT],
        route: path::OUTCOMES,
        help: "says what became of a changeset",
        run: write::outcomes,
    },
    Command {
        name: "get",
        words: "KIND NAME",
        flags: &[
            TENANT,
            ID,
            AT,
            flag("--field", "NAME", "this field's value alone"),
        ],
        route: path::OBJECT,
        help: "shows an object as it is declared",
        run: read::get,
    },
    Command {
        name: "list",
        words: "KIND",
        flags: &[TENANT, AT],
        route: path::OBJECTS,
        help: "lists the objects of a kind",
        run: read::list,
    },
    Command {
        name: "history",
        words: "KIND NAME",
        flags: &[TENANT, ID],
        route: path::HISTORY,
        help: "shows each revision of an object, who wrote it and what it changed",
        run: read::history,
    },
    Command {
        name: "changesets",
        words: "",
        flags: &[TENANT],
        route: path::CHANGESETS,
        help: "lists what was written to a tenant, and by whom",
        run: read::changesets,
    },
    Command {
        name: "diff",
        words: "",
        flags: &[
            TENANT,
            flag("--from", "INDEX", "such as 1.42"),
            flag("--to", "INDEX", "now if left out"),
        ],
        route: path::DIFF,
        help: "shows what changed in a tenant between two indexes",
        run: read::diff,
    },
    Command {
        name: "kinds",
        words: "",
        flags: &[
            TENANT,
            flag(
                "--types",
                "DIR",
                "write DIR/kinds.d.ts, from which an editor knows them",
            ),
        ],
        route: path::KINDS,
        help: "lists the kinds that a tenant may declare",
        run: read::kinds,
    },
    Command {
        name: "problems",
        words: "",
        flags: &[TENANT],
        route: path::PROBLEMS,
        help: "lists what is wrong now in a tenant and below it",
        run: view::problems,
    },
    Command {
        name: "explain",
        words: "KIND NAME",
        flags: &[TENANT, ID],
        route: path::EXPLAIN,
        help: "says what became of an object, what of it runs, what is wrong and what comes next",
        run: view::explain,
    },
    Command {
        name: "view",
        words: "workload NAME",
        flags: &[TENANT, ID],
        route: path::VIEW,
        help: "shows a workload on one page: what is declared, what runs and what is wrong",
        run: view::view,
    },
    Command {
        name: "logs",
        words: "workload NAME",
        flags: &[
            TENANT,
            flag("--follow", "", "go on with what comes, until it ends"),
            flag("--previous", "", "of the generation before the newest"),
            flag(
                "--from",
                "BYTE",
                "from this byte of the output on; else its last 64 KiB",
            ),
        ],
        route: path::LOGS,
        help: "prints what a workload wrote to its output",
        run: view::logs,
    },
    Command {
        name: "what-if node",
        words: "NAME",
        flags: &[flag(
            "--form",
            "silent|rebooted",
            "what happens to the node",
        )],
        route: path::WHAT_IF,
        help: "says what would come of a node's loss, and does nothing",
        run: view::what_if,
    },
    Command {
        name: "secret set",
        words: "NAME FIELD...",
        flags: &[TENANT, PLAN, STAGE, EXACT, REQUEST],
        route: path::SECRET_APPLY,
        help: "makes a version with these fields changed. FIELD is typed without an echo, FIELD=@FILE is a file's and FIELD=- the input's",
        run: secret::set,
    },
    Command {
        name: "secret stage",
        words: "NAME FIELD...",
        flags: &[TENANT, PLAN, EXACT, REQUEST],
        route: path::SECRET_APPLY,
        help: "is secret set --stage",
        run: secret::stage,
    },
    Command {
        name: "secret generate",
        words: "NAME FIELD...",
        flags: &[TENANT, PLAN, STAGE, REQUEST],
        route: path::SECRET_APPLY,
        help: "makes a version in which the cluster chose these fields, and nobody sees them",
        run: secret::generate,
    },
    Command {
        name: "secret import",
        words: "NAME",
        flags: &[
            TENANT,
            flag(
                "--env-file",
                "FILE",
                "lines of FIELD=VALUE; quotes around a value go, and nothing in it is expanded",
            ),
            PLAN,
            STAGE,
            REQUEST,
        ],
        route: path::SECRET_APPLY,
        help: "makes a version with the fields of a file",
        run: secret::import,
    },
    Command {
        name: "secret unset",
        words: "NAME FIELD...",
        flags: &[TENANT, PLAN, STAGE, REQUEST],
        route: path::SECRET_APPLY,
        help: "makes a version without these fields",
        run: secret::unset,
    },
    Command {
        name: "secret roll",
        words: "NAME",
        flags: &[TENANT, PLAN, REQUEST],
        route: path::SECRET_APPLY,
        help: "moves what reads a secret to its newest version",
        run: secret::roll,
    },
    Command {
        name: "secret hold",
        words: "NAME",
        flags: &[
            TENANT,
            flag("--workload", "NAME", "which reads the secret"),
            flag("--version", "N", "the version it is to stay at"),
            PLAN,
            NO_WAIT,
            TIMEOUT,
        ],
        route: path::APPLY,
        help: "keeps a workload at one version. Write version: N in its source too, or the next apply of that ends it",
        run: secret::hold,
    },
    Command {
        name: "secret destroy",
        words: "NAME",
        flags: &[
            TENANT,
            flag("--version", "N", "the version whose value goes, for good"),
            PLAN,
            REQUEST,
        ],
        route: path::SECRET_APPLY,
        help: "destroys the value of one version that nothing runs",
        run: secret::destroy,
    },
    Command {
        name: "secret show",
        words: "NAME",
        flags: &[TENANT],
        route: path::OBJECT,
        help: "shows a secret's fields and versions, and which version each reader has. Never a value",
        run: secret::show,
    },
    Command {
        name: "secret list",
        words: "",
        flags: &[TENANT],
        route: path::SECRETS,
        help: "lists the secrets of a tenant",
        run: secret::list,
    },
    Command {
        name: "volume list",
        words: "",
        flags: &[TENANT],
        route: path::OBJECTS,
        help: "lists the volumes of a tenant",
        run: volume::list,
    },
    Command {
        name: "volume show",
        words: "NAME",
        flags: &[TENANT],
        route: path::EXPLAIN,
        help: "says where a volume's data is, and what is wrong with it",
        run: volume::show,
    },
    Command {
        name: "volume replace",
        words: "NAME",
        flags: &[
            TENANT,
            flag("--empty", "", "an empty one: nothing brings the data back"),
            PLAN,
            NO_WAIT,
            TIMEOUT,
        ],
        route: path::APPLY,
        help: "gives up the data of a volume that was lost, and has another made",
        run: volume::replace,
    },
    Command {
        name: "volume restore",
        words: "VOLUME",
        flags: &[
            TENANT,
            flag(
                "--at",
                "TIME",
                "as the volumes were then, such as 2026-12-26T08:00:00Z; else the newest backups",
            ),
            flag("--run", "R", "from this run of backups"),
            flag(
                "--only",
                "V,...",
                "these volumes alone; else all of the application",
            ),
            flag(
                "--undo",
                "",
                "not from a backup: puts back what was in place before it was replaced last",
            ),
            PLAN,
            flag("--yes", "", "do not ask"),
            flag(
                "--no-wait",
                "",
                "end once it is written; the same command again waits, and lets the workloads go",
            ),
            flag(
                "--timeout",
                "TIME",
                "how long to wait at most; else until every volume is made",
            ),
        ],
        route: path::RESTORE,
        help: "brings the volumes of an application back from their backups, all as of one time, or undoes that",
        run: restore::restore,
    },
    Command {
        name: "backup now",
        words: "VOLUME",
        flags: &[
            TENANT,
            flag("--no-wait", "", "end once the run is ordered"),
            flag(
                "--timeout",
                "TIME",
                "how long to wait at most; else until the run has ended",
            ),
        ],
        route: path::BACKUP_NOW,
        help: "backs up a volume now, with those that are backed up together with it",
        run: backup::now,
    },
    Command {
        name: "backup list",
        words: "",
        flags: &[TENANT, flag("--volume", "V", "of this volume alone")],
        route: path::BACKUPS,
        help: "lists the runs of backups in a tenant, and what became of each volume in them",
        run: backup::list,
    },
    Command {
        name: "node list",
        words: "",
        flags: &[],
        route: path::OBJECTS,
        help: "lists the nodes",
        run: cluster::node_list,
    },
    Command {
        name: "node add",
        words: "NAME",
        flags: &[
            flag(
                "--out",
                "FILE",
                "where the join file goes, NAME.join if left out",
            ),
            REQUEST,
        ],
        route: path::NODE_ADD,
        help: "makes the file with which one machine joins as this node",
        run: cluster::node_add,
    },
    Command {
        name: "node remove",
        words: "NAME",
        flags: &[PLAN, REQUEST],
        route: path::NODE_REMOVE,
        help: "ends a node: its session, its facts and its key",
        run: cluster::node_remove,
    },
    Command {
        name: "sign-in admit",
        words: "CODE",
        flags: &[PLAN, flag("--yes", "", "do not ask"), REQUEST],
        route: path::SIGN_IN_ADMIT,
        help: "signs in, as you, the browser that shows this code",
        run: cluster::sign_in_admit,
    },
    Command {
        name: "sign-in list",
        words: "",
        flags: &[],
        route: path::SIGN_INS,
        help: "lists the browsers that are signed in",
        run: cluster::sign_in_list,
    },
    Command {
        name: "sign-in end",
        words: "ID",
        flags: &[REQUEST],
        route: path::SIGN_IN_END,
        help: "ends a sign-in",
        run: cluster::sign_in_end,
    },
    Command {
        name: "authority",
        words: "",
        flags: &[],
        route: path::AUTHORITY,
        help: "says how to know this cluster's authority, and that of its own domain",
        run: cluster::authority,
    },
    Command {
        name: "authority root",
        words: "",
        flags: &[],
        route: path::AUTHORITY,
        help: "prints the root certificate of the cluster's own domain, for a device to trust",
        run: cluster::authority_root,
    },
    Command {
        name: "token add",
        words: "",
        flags: &[
            flag("--person", "NAME", "whose it is"),
            flag("--role", "admin|reader", "what it may do"),
            flag("--tenant", "T", "where, and below it"),
            flag(
                "--expires",
                "TIME",
                "such as 12h or 30d, or never; 90d if left out",
            ),
            flag("--agent", "NAME", "an agent that acts for the person"),
            flag(
                "--out",
                "FILE",
                "write a credential file for them, and do not print the token",
            ),
            TOKENS,
        ],
        route: "",
        help: "makes a token. On the control plane's machine, as root",
        run: machine::token_add,
    },
    Command {
        name: "token remove",
        words: "",
        flags: &[
            flag("--hash", "START", "the token's, as token list has it"),
            TOKENS,
        ],
        route: "",
        help: "ends a token at once. On the control plane's machine, as root",
        run: machine::token_remove,
    },
    Command {
        name: "token list",
        words: "",
        flags: &[TOKENS],
        route: "",
        help: "says whose each token is and when it ends. On the control plane's machine, as root",
        run: machine::token_list,
    },
    Command {
        name: "install",
        words: "",
        flags: &[
            flag("--cluster", "NAME", "the cluster's name"),
            flag(
                "--person",
                "NAME",
                "who gets the first token, an admin of the root",
            ),
            flag(
                "--address",
                "IP",
                "where it listens; else the machine's one address",
            ),
            flag(
                "--volumes",
                "DISK|file:SIZE",
                "where volumes go; else this node keeps none",
            ),
            flag(
                "--bundle",
                "DIR",
                "the unpacked bundle; else the folder this program is in",
            ),
            UNSIGNED,
        ],
        route: "",
        help: "makes a cluster on this machine, as root",
        run: machine::install,
    },
    Command {
        name: "join",
        words: "FILE",
        flags: &[UNSIGNED],
        route: "",
        help: "makes this machine the node that a join file is for, as root, from the unpacked bundle",
        run: machine::join,
    },
    Command {
        name: "raise",
        words: "FOLDER",
        flags: &[
            PLAN,
            flag("--go-on", "", "go on with the raise that is open, with no FOLDER"),
            flag("--back", "", "put back what was there before, while that can be, with no FOLDER"),
            flag("--mend", "", "go on though what is installed does not answer"),
            flag(
                "--no-restart",
                "",
                "leave what runs on the gVisor that it was started with",
            ),
            UNSIGNED,
        ],
        route: "",
        help: "takes this machine to an unpacked bundle that is newer, as root",
        run: raise::raise,
    },
    Command {
        name: "remove",
        words: "",
        flags: &[flag(
            "--purge",
            "CLUSTER",
            "its name, or the node's where there is no control plane: the store, the keys and all data go too, with whatever else is in their folders",
        )],
        route: "",
        help: "takes from this machine what install or join put there, as root",
        run: machine::remove,
    },
];

/// The command that these words begin with, and how many of them are its name.
pub fn find(words: &[String]) -> Option<(&'static Command, usize)> {
    [2, 1].into_iter().find_map(|n| {
        let name = words.get(..n)?.join(" ");
        Some((COMMANDS.iter().find(|c| c.name == name)?, n))
    })
}

impl Command {
    /// Whether this release has it: its file says so. One that it has not is in no help.
    pub fn is_here(&self) -> bool {
        match self.name.split(' ').next() {
            Some("raise") => raise::HERE,
            Some(_) | None => true,
        }
    }

    /// `nextgen get KIND NAME [--tenant T]`
    fn line(&self) -> String {
        let gap = if self.words.is_empty() { "" } else { " " };
        format!("nextgen {}{gap}{}", self.name, self.words)
    }

    pub fn usage(&self) -> String {
        let mut out = format!("{}\n  {} {}.\n\n", self.line(), self.name, self.help);
        let typed = |f: &Flag| format!("{} {}", f.name, f.value);
        let json = flag("--json", "", "one JSON document in place of text");
        for f in self.flags.iter().chain([&json]) {
            let _ = writeln!(out, "  {:24} {}", typed(f), f.help);
        }
        if !self.route.is_empty() {
            let _ = write!(out, "\n  It asks the control plane at {}.", self.route);
        }
        out.trim_end().to_owned()
    }
}

fn of(group: &str) -> impl Iterator<Item = &'static Command> {
    COMMANDS
        .iter()
        .filter(|c| c.is_here())
        .filter(move |c| group.is_empty() || c.name.split(' ').next() == Some(group))
}

/// The one command whose name begins with this word, as `what-if` is of `what-if node`.
pub fn only(group: &str) -> Option<&'static Command> {
    let mut of = of(group);
    of.next().filter(|_| of.next().is_none())
}

/// Every command whose name begins with `group`, a line each.
pub fn commands(group: &str) -> String {
    let line = |c: &Command| format!("  {:42} {}\n", c.line(), c.help);
    of(group).map(line).collect::<String>().trim_end().to_owned()
}

pub fn usage() -> String {
    format!(
        "nextgen, the command line of a cluster

{}

  nextgen help COMMAND   its flags
  --json                 one JSON document in place of text, on every command
  NEXTGEN_CREDENTIAL     the credential file, else ${{XDG_CONFIG_HOME:-~/.config}}/nextgen/credential,
                         else what an install left on this machine for root, /etc/nextgen/credential

  Exit codes: 0 done, 1 an error, 2 refused, 3 over the tenant's share of writes,
  4 no connection, 5 an object failed or was replaced, or something is wrong or did not
  hold, and 6 the wait ended before all was decided.",
        commands("")
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::path::Path;

    #[test]
    fn each_flag_is_read_as_the_table_has_it_and_is_in_the_help() {
        for (n, c) in COMMANDS.iter().enumerate() {
            let words: Vec<String> = c.name.split(' ').map(str::to_owned).collect();
            let found = find(&words).map(|(found, len)| (found.name, len));
            assert_eq!(found, Some((c.name, words.len())));
            assert!(COMMANDS[..n].iter().all(|b| b.name != c.name), "{}", c.name);
            for f in c.flags {
                let read = |given: &[&str]| {
                    let given: Vec<String> = given.iter().map(|w| (*w).to_owned()).collect();
                    Args::parse(c, &given)
                };
                let one: &[&str] = if f.value.is_empty() {
                    &[f.name]
                } else {
                    &[f.name, "v"]
                };
                let args = read(one).expect("read");
                let want = if f.value.is_empty() { "" } else { "v" };
                assert_eq!(args.get(f.name), Some(want), "{} {}", c.name, f.name);
                assert!(read(&[one, one].concat()).is_err(), "{} {}", c.name, f.name);
                assert!(f.value.is_empty() || read(&[f.name]).is_err());
                assert!(c.usage().contains(f.name) && c.usage().contains(f.help));
            }
        }
    }

    /// Each `nextgen ...` in `text`, up to where the command ends.
    fn said(text: &str) -> Vec<&str> {
        let ends = |c: char| "`\"\n;,|<>()".contains(c);
        let word =
            |before: &str| before.ends_with(|c: char| c.is_alphanumeric() || "/_-.".contains(c));
        let at = text
            .match_indices("nextgen ")
            .filter(|(at, _)| !word(&text[..*at]));
        at.map(|(at, _)| text[at + 8..].split(ends).next().unwrap_or_default().trim())
            .collect()
    }

    /// Why a command that is said is not one. The flags it is said with are its own.
    fn unknown(said: &str) -> Option<String> {
        let words: Vec<String> = said.split_whitespace().map(str::to_owned).collect();
        let Some((c, n)) = find(&words) else {
            return Some(format!("no such command: {said}"));
        };
        let flags = words[n..]
            .iter()
            .filter(|w| w.starts_with('-') && w.len() > 1);
        let mut names = flags.map(|w| {
            w.split('=')
                .next()
                .unwrap_or(w)
                .trim_end_matches(['.', ':'])
        });
        let no = names.find(|w| *w != "--json" && !c.flags.iter().any(|f| f.name == *w))?;
        Some(format!("{} has no {no}: {said}", c.name))
    }

    #[test]
    fn every_command_that_a_message_or_a_page_names_is_there() {
        let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
        let read = |file: &str| fs::read_to_string(root.join(file)).expect(file);
        let mut wrong = Vec::new();

        let seed: serde_json::Value = serde_json::from_str(&read("seed/kinds.json")).expect("JSON");
        let kinds = seed["kinds"].as_array().expect("kinds").iter();
        let diagnoses = kinds.flat_map(|k| k["diagnoses"].as_array().into_iter().flatten());
        let texts = diagnoses.flat_map(|d| [&d["message"], &d["help"]]);
        let texts: Vec<&str> = texts.filter_map(|t| t.as_str()).collect();
        wrong.extend(texts.iter().flat_map(|t| said(t)).filter_map(unknown));

        // The views make most of theirs from the command's name: `of("get", ...)`.
        let sight = read("crates/ng-view/src/sight.rs");
        let verbs = sight
            .split("of(\"")
            .skip(1)
            .filter_map(|s| s.split('"').next());
        let verbs: Vec<&str> = verbs.collect();
        assert!(verbs.contains(&"history"), "{verbs:?}");
        wrong.extend(verbs.into_iter().filter_map(unknown));
        let own = [
            "ng-admission/src/restores.rs",
            "ng-view/src/restores.rs",
            "ng-view/src/sight.rs",
            "ng-view/src/words.rs",
            "ng-cli/src/api.rs",
            "ng-cli/src/backup.rs",
            "ng-cli/src/cluster.rs",
            "ng-cli/src/machine.rs",
            "ng-cli/src/raise.rs",
            "ng-cli/src/read.rs",
            "ng-cli/src/restore.rs",
            "ng-cli/src/secret.rs",
            "ng-cli/src/view.rs",
            "ng-cli/src/volume.rs",
            "ng-cli/src/write.rs",
        ];
        for file in own {
            let text = read(&format!("crates/{file}"));
            // A command whose name is put in there is held to the table by what puts it.
            let whole = said(&text).into_iter().filter(|s| !s.starts_with('{'));
            wrong.extend(whole.filter_map(unknown).map(|w| format!("{file}: {w}")));
        }
        let page = read("crates/ng-edge/src/gateway/signin.rs");
        let code = page
            .split("<pre>nextgen ")
            .nth(1)
            .expect("the page's command");
        let code = code.split('<').next().unwrap_or_default();
        wrong.extend(unknown(code));

        for page in ["getting-started.md", "an-application.md"] {
            let text = read(&format!("../docs/{page}"));
            let not = said(&text).into_iter().filter_map(unknown);
            wrong.extend(not.map(|w| format!("{page}: {w}")));
        }
        assert!(wrong.is_empty(), "{wrong:#?}");
    }
}
