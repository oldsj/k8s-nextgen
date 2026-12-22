mod golog;
mod net;
mod pb;
mod seg;
mod server;
mod store;

use std::path::PathBuf;

fn flag(args: &[String], name: &str) -> Option<String> {
    args.iter().position(|a| a == name).and_then(|i| args.get(i + 1).cloned())
}

const USAGE: &str = "usage:
  rstore golog --dir D [--verify verify.txt] [--read read.jsonl] [--out entries.tsv]
  rstore run --dir D [--sync each|group|none] [--break ack-early|ack-local] [--id N --peers 1=IP,2=IP,3=IP [--init 1,2,3]]
             [--snapshot-every N] [--keep N] [--seg-mb 8] [--election-ms 300] [--pre-vote]
  rstore rebuild --dir D --out X.db
  rstore digest --db X.db
  rstore check --db X.db ACKFILE...";

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let cmd = args.get(1).map(|s| s.as_str()).unwrap_or("");
    let dir = flag(&args, "--dir").map(PathBuf::from);
    let path = |n: &str| flag(&args, n).map(PathBuf::from);
    let r: Result<(), String> = match cmd {
        "golog" => golog::run(dir.as_deref().expect("--dir"), path("--verify").as_deref(), path("--read").as_deref(), path("--out").as_deref()),
        "run" => {
            let known = ["--dir", "--sync", "--break", "--id", "--peers", "--init", "--snapshot-every", "--keep", "--seg-mb", "--election-ms", "--pre-vote"];
            for a in args.iter().skip(2).filter(|a| a.starts_with("--")) {
                if !known.contains(&a.as_str()) {
                    eprintln!("rstore run: unknown flag {a:?}");
                    std::process::exit(2);
                }
            }
            let mode = match flag(&args, "--sync").as_deref().unwrap_or("group") {
                "each" => store::SyncMode::Each,
                "group" => store::SyncMode::Group,
                "none" => store::SyncMode::None,
                m => panic!("--sync {m}"),
            };
            let brk = match flag(&args, "--break").as_deref() {
                Some("ack-early") => server::Break::AckEarly,
                Some("ack-local") => server::Break::AckLocal,
                None => server::Break::None,
                Some(b) => panic!("--break {b}"),
            };
            let num = |n: &str, d: u64| flag(&args, n).map(|v| v.parse::<u64>().expect(n)).unwrap_or(d);
            let peers = flag(&args, "--peers")
                .map(|p| p.split(',').map(|kv| { let (k, v) = kv.split_once('=').expect("--peers ID=IP,..."); (k.parse::<u64>().unwrap(), v.to_string()) }).collect())
                .unwrap_or_default();
            let id = num("--id", 1);
            let init: Vec<u64> = match flag(&args, "--init") {
                Some(v) => v.split(',').map(|x| x.parse().unwrap()).collect(),
                None if flag(&args, "--peers").is_none() => vec![id],
                None => vec![],
            };
            let o = server::Opts {
                id,
                dir: dir.expect("--dir"),
                peers,
                init,
                mode,
                brk,
                snapshot_every: num("--snapshot-every", 0),
                keep: num("--keep", 1000),
                seg_bytes: num("--seg-mb", 8) << 20,
                election_ms: num("--election-ms", 300),
                pre_vote: args.iter().any(|a| a == "--pre-vote"),
            };
            tokio::runtime::Builder::new_multi_thread().enable_all().build().unwrap().block_on(server::run(o))
        }
        "rebuild" => store::rebuild(dir.as_deref().expect("--dir"), &path("--out").expect("--out")).map(|(from, n)| println!("rebuilt from the snapshot at index {from} and {n} log entries after it")),
        "digest" => store::digest(&path("--db").expect("--db")).map(|(d, n)| println!("kv digest {d} rows {n}")),
        "check" => {
            let files: Vec<PathBuf> = args.iter().skip(2).filter(|a| !a.starts_with("--") && Some(a.as_str()) != flag(&args, "--db").as_deref()).map(PathBuf::from).collect();
            store::check(&path("--db").expect("--db"), &files).and_then(|ok| if ok { Ok(()) } else { Err("CHECK FAILED".into()) })
        }
        _ => Err(USAGE.into()),
    };
    if let Err(e) = r {
        eprintln!("rstore {cmd}: {e}");
        std::process::exit(1);
    }
}
