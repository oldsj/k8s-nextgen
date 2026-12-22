//! `ng-apitypes` against what `ngd` answers: a real `ngd` in memory, over TLS, asked for every
//! read and write. Each answer is read as its type and written again, and must be the same
//! JSON, so a field the types do not know, or a renamed one, fails here.

use ng_apitypes::{self as api, Json, path};
use ng_crypto::{ClientStream, ClientTls, Pin};
use serde::Serialize;
use serde::de::DeserializeOwned;
use serde_json::json;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::TcpStream;
use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};

struct Ngd {
    child: Child,
    folder: PathBuf,
    address: String,
    tls: ClientTls,
    token: String,
}

impl Drop for Ngd {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        let _ = std::fs::remove_dir_all(&self.folder);
    }
}

fn start() -> Ngd {
    let ngd = env!("CARGO_BIN_EXE_ngd");
    let folder = PathBuf::from(env!("CARGO_TARGET_TMPDIR")).join(format!("answers-{}", std::process::id()));
    std::fs::create_dir_all(&folder).expect("a folder");
    let (tokens, key) = (folder.join("tokens"), folder.join("root-key"));
    std::fs::write(&key, "5a".repeat(32)).expect("a key");
    std::fs::set_permissions(&key, std::fs::Permissions::from_mode(0o600)).expect("its mode");
    let made = Command::new(ngd).args(["token", "add"]).arg(&tokens).args(["tester", "admin", "root", "never"]).output();
    let token = String::from_utf8(made.expect("ngd").stdout).expect("text").lines().last().expect("a token").to_owned();
    let mut child = Command::new(ngd)
        .args(["--store", "memory", "--listen", "127.0.0.1:0", "--tokens"])
        .arg(&tokens)
        .arg("--root-key")
        .arg(&key)
        .stdout(Stdio::piped())
        .spawn()
        .expect("ngd starts");
    let mut line = String::new();
    BufReader::new(child.stdout.take().expect("its output")).read_line(&mut line).expect("a line");
    let after = |what: &str| {
        let rest = &line[line.find(what).unwrap_or_else(|| panic!("no {what:?} in {line:?}")) + what.len()..];
        rest.split(',').next().expect("a word").trim().to_owned()
    };
    let pin: Pin = after("authority ").parse().expect("a pin");
    let tls = ClientTls::new(pin.into(), b"http/1.1").expect("TLS");
    Ngd { address: after("listening on "), child, folder, tls, token }
}

impl Ngd {
    fn ask(&self, method: &str, path: &str, body: &[u8]) -> (u16, Json) {
        let socket = TcpStream::connect(&self.address).expect("connected");
        let mut stream = ClientStream::connect(socket, &self.tls).expect("TLS");
        let head = format!(
            "{method} {path} HTTP/1.1\r\nHost: {}\r\nAuthorization: Bearer {}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            self.address,
            self.token,
            body.len()
        );
        stream.write_all(&[head.as_bytes(), body].concat()).expect("sent");
        stream.flush().expect("sent");
        let mut answer = Vec::new();
        stream.read_to_end(&mut answer).expect("an answer");
        let answer = String::from_utf8(answer).expect("text");
        let (head, body) = answer.split_once("\r\n\r\n").expect("a head and a body");
        let status = head.split(' ').nth(1).and_then(|s| s.parse().ok()).expect("a status");
        (status, serde_json::from_str(body).unwrap_or_else(|e| panic!("{path}: {e}: {body}")))
    }

    fn get<T: DeserializeOwned + Serialize>(&self, path: &str) -> T {
        let (status, json) = self.ask("GET", path, b"");
        assert_eq!(status, 200, "{path}: {json}");
        same(path, json)
    }

    fn post<T: DeserializeOwned + Serialize>(&self, path: &str, want: u16, body: &impl Serialize) -> T {
        let (status, json) = self.ask("POST", path, &serde_json::to_vec(body).expect("JSON"));
        assert_eq!(status, want, "{path}: {json}");
        same(path, json)
    }
}

fn same<T: DeserializeOwned + Serialize>(what: &str, json: Json) -> T {
    let read: T = serde_json::from_value(json.clone()).unwrap_or_else(|e| panic!("{what}: {e}: {json}"));
    assert_eq!(serde_json::to_value(&read).expect("JSON"), json, "{what}");
    read
}

fn id(n: u8) -> api::Id {
    api::Id(ng_model::Id([n; 16]))
}

fn put(kind: &str, name: &str, fields: Json) -> api::Changes {
    let Json::Object(fields) = fields else { panic!("fields are an object") };
    api::Changes { changes: vec![api::Change::Put { kind: kind.into(), name: name.into(), fields }] }
}

fn apply(n: u8, changeset: api::Changes) -> api::ChangesetRequest {
    api::ChangesetRequest { tenant: "root".into(), request_id: id(n), changeset }
}

fn web(port: u16) -> api::Changes {
    let files = json!([{"path": "/etc/a.conf", "text": "hello\n"}]);
    put("workload", "web", json!({"image": "registry.example/web:1", "ports": [{"port": port}], "files": files}))
}

#[test]
fn every_answer_is_its_type() {
    let ngd = start();

    let plan: api::Plan = ngd.post(path::PLAN, 200, &api::PlanRequest { tenant: "root".into(), changeset: web(8080) });
    assert!(plan.rejections.is_empty() && !plan.references.is_empty() && plan.objects.iter().all(|o| o.id.is_none()), "{plan:?}");
    let made: api::Applied = ngd.post(path::APPLY, 200, &apply(1, web(8080)));
    assert!(made.changeset.is_some() && made.objects.iter().all(|o| o.op == api::WrittenOp::Insert), "{made:?}");
    let again: api::Applied = ngd.post(path::APPLY, 200, &apply(1, web(8080)));
    assert!(again.replayed && again.changeset == made.changeset);
    let unchanged: api::Applied = ngd.post(path::APPLY, 200, &apply(2, web(8080)));
    assert!(unchanged.unchanged && unchanged.changeset.is_none());

    let ask =
        api::ApproveRequest { tenant: "root".into(), request_id: id(3), changeset: web(9090), for_person: Some("tester".into()) };
    let approved: api::Approved = ngd.post(path::APPROVE, 200, &ask);
    let of_it = api::ApprovedRequest { tenant: "root".into(), request_id: id(4), approval: approved.approval };
    let changed: api::Applied = ngd.post(path::APPLY, 200, &of_it);
    assert_eq!(changed.objects[0].op, api::WrittenOp::Update);

    let refused: api::Refused = ngd.post(path::APPLY, 409, &apply(5, put("workload", "Bad Name", json!({}))));
    assert!(!refused.rejections.is_empty());
    let refused: api::Refused = ngd.post(path::APPLY, 400, &json!({"tenant": "root"}));
    assert_eq!(refused.code.as_deref(), Some("A0400"));

    let one: api::Object = ngd.get("/v1/object?tenant=root&kind=workload&name=web");
    assert_eq!((one.state, one.refs.len()), (api::State::Live, 1));
    assert_eq!(ngd.get::<Vec<api::Object>>("/v1/objects?tenant=root&kind=workload").len(), 1);
    assert!(ngd.get::<Vec<api::Object>>("/v1/objects?tenant=root&kind=kind").len() > 5);
    assert_eq!(ngd.get::<Vec<api::Object>>("/v1/history?tenant=root&kind=workload&name=web").len(), 2);
    let content = ngd.get::<api::Files>("/v1/files?tenant=root").contents.remove(0).name;
    let referrers: api::Referrers = ngd.get(&format!("/v1/referrers?tenant=root&kind=file_content&name={content}"));
    assert_eq!((referrers.total, referrers.referrers.len()), (1, 1));
    assert!(!ngd.get::<api::Kinds>("/v1/kinds?tenant=root").kinds.is_empty());
    assert_eq!(ngd.get::<Vec<api::Changeset>>("/v1/changesets?tenant=root").len(), 2);
    let decisions = ngd.get::<api::Decisions>("/v1/decisions?tenant=root").decisions;
    assert!(decisions.iter().any(|d| d.reason == "approval"), "{decisions:?}");
    let diff: api::Diff = ngd.get(&format!("/v1/diff?tenant=root&from={}", made.index));
    let ports = |o: &api::Changed| o.op == api::ChangeOp::Update && o.fields.iter().any(|f| f.name == "ports");
    assert!(diff.objects.iter().any(ports), "{diff:?}");
    assert!(!ngd.get::<api::Usage>("/v1/usage?tenant=root").tenants[0].shares.is_empty());
    ngd.get::<Vec<api::Secret>>("/v1/secret/list?tenant=root");
    assert!(!ngd.get::<Vec<api::Figure>>(path::STATUS).is_empty());

    let delete = api::Changes { changes: vec![api::Change::Delete { kind: "workload".into(), name: "web".into() }] };
    let gone: api::Applied = ngd.post(path::APPLY, 200, &apply(6, delete));
    assert!(gone.objects.iter().all(|o| o.op == api::WrittenOp::Retired), "{gone:?}");
    let (status, body) = ngd.ask("GET", path::OUTCOMES, b"");
    assert_eq!((status, same::<api::Refused>("outcomes", body).code.as_deref()), (501, Some("P0525")));
}
