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
use std::time::{Duration, Instant};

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

fn start(name: &str) -> Ngd {
    let ngd = env!("CARGO_BIN_EXE_ngd");
    let folder = PathBuf::from(env!("CARGO_TARGET_TMPDIR")).join(format!("answers-{name}-{}", std::process::id()));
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
    /// From here on asks with a new admin token of one tenant.
    fn act_in(&mut self, tenant: &str) {
        let mut add = Command::new(env!("CARGO_BIN_EXE_ngd"));
        add.args(["token", "add"]).arg(self.folder.join("tokens")).args(["below", "admin", tenant, "never"]);
        self.token = String::from_utf8(add.output().expect("ngd").stdout).expect("text").lines().last().expect("a token").to_owned();
    }

    /// Sends a request. Its answer is the caller's to read.
    fn send(&self, method: &str, path: &str, body: &[u8]) -> ClientStream {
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
        stream
    }

    fn ask(&self, method: &str, path: &str, body: &[u8]) -> (u16, Json) {
        let mut answer = Vec::new();
        self.send(method, path, body).read_to_end(&mut answer).expect("an answer");
        let answer = String::from_utf8(answer).expect("text");
        let (head, body) = answer.split_once("\r\n\r\n").expect("a head and a body");
        let status = head.split(' ').nth(1).and_then(|s| s.parse().ok()).expect("a status");
        let body = if head.contains("transfer-encoding: chunked") { joined(body) } else { body.to_owned() };
        (status, serde_json::from_str(&body).unwrap_or_else(|e| panic!("{path}: {e}: {body}")))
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

/// A body that came in chunks.
fn joined(mut rest: &str) -> String {
    let mut body = String::new();
    loop {
        let (size, after) = rest.split_once("\r\n").expect("a chunk's size");
        let size = usize::from_str_radix(size, 16).expect("a chunk's size");
        body.push_str(&after[..size]);
        rest = after[size..].strip_prefix("\r\n").expect("a chunk's end");
        if size == 0 {
            return body;
        }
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
    api::Changes { changes: vec![api::Change::Put { kind: kind.into(), name: name.into(), fields, made_from: None }] }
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
    let ngd = start("each");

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
    let digest = |of: &str| ngd.get::<Vec<api::Figure>>(of).iter().any(|f| f.name == "digest");
    assert!(!digest(path::STATUS) && digest("/v1/status?digest=1"));
    let controllers = ngd.get::<api::Controllers>(path::CONTROLLERS).controllers;
    let of = |built| controllers.iter().filter(|c| c.built == built).map(|c| c.name.as_str()).collect::<Vec<_>>();
    assert_eq!(of(true), ["certificates", "records", "secrets", "sessions", "instances", "diagnoses", "sign-in", "outcomes"]);
    assert!(of(false).contains(&"retirement"), "{controllers:?}");

    // The workload is of the newest revision, and the first was replaced before it ran.
    let outcomes = |of: &api::Applied| ngd.get::<api::Outcomes>(&format!("/v1/outcomes?changeset={}&wait_ms=200", of.changeset.expect("a changeset"))).outcomes;
    let of = |all: &[api::Outcome], kind: &str| all.iter().find(|o| o.kind == kind).map(|o| (o.name.clone(), o.state)).expect("an outcome");
    assert_eq!(of(&outcomes(&made), "file_content").1, api::OutcomeState::Converged);
    assert_eq!(of(&outcomes(&changed), "workload"), ("web".into(), api::OutcomeState::Progressing));
    let explained: api::Explained = ngd.get("/v1/explain?tenant=root&kind=workload&name=web");
    assert_eq!(explained.outcome.map(|o| o.rev), Some(changed.objects[0].rev));
    assert!(explained.controllers.iter().any(|c| c.controller == "instances" && matches!(c.now, api::Says::Waits { .. })), "{:?}", explained.controllers);
    assert!(ngd.get::<api::Page>("/v1/view?tenant=root&name=web").object.fields.iter().any(|f| f.default));
    ngd.get::<api::Problems>("/v1/problems?tenant=root");
    ngd.post::<api::Applied>(path::APPLY, 200, &apply(7, put("node", "n1", json!({"actor": id(9)}))));
    assert!(!ngd.get::<api::WhatIf>("/v1/what-if?node=n1&form=silent").limits.is_empty());
    for (what, want) in [("logs?tenant=root&name=web", "H0102"), ("what-if?node=n1&form=rebooted", "A0409"), ("what-if?node=n2&form=silent", "H0101")] {
        let (_, body) = ngd.ask("GET", &format!("/v1/{what}"), b"");
        assert_eq!(same::<api::Refused>(what, body).code.as_deref(), Some(want), "{what}");
    }

    let remove = |plan| api::NodeRemove { name: "n1".into(), request_id: id(8), plan };
    ngd.post::<api::NodeRemoved>(path::NODE_REMOVE, 200, &remove(true));
    for replayed in [false, true] {
        assert_eq!(ngd.post::<api::NodeRemoved>(path::NODE_REMOVE, 200, &remove(false)).replayed, replayed);
    }

    // The code of a sign-in is in its admit and in no answer, not to an admin of the root either.
    const CODE: &str = "ABCDEFGH";
    let sign_in = |plan| api::SignInAdmit { code: CODE.into(), request_id: id(20), plan };
    assert!(ngd.post::<api::SignInAdmitted>(path::SIGN_IN_ADMIT, 200, &sign_in(true)).id.is_none());
    let admitted: api::SignInAdmitted = ngd.post(path::SIGN_IN_ADMIT, 200, &sign_in(false));
    let one = admitted.id.expect("an identity");
    let list: api::SignIns = ngd.get(path::SIGN_INS);
    assert_eq!((list.sign_ins.len(), list.sign_ins[0].id, list.sign_ins[0].person.as_str(), list.sign_ins[0].ends), (1, one, "tester", admitted.ends));
    let of = format!("tenant=root&kind=sign_in&name={one}");
    let mut reads: Vec<String> = ["object", "history", "referrers", "explain"].map(|read| format!("/v1/{read}?{of}")).into();
    reads.extend(["object", "history"].map(|read| format!("/v1/{read}?id={one}")));
    reads.extend(["objects?tenant=root&kind=sign_in", "decisions?tenant=root", "changesets?tenant=root", "usage?tenant=root", "problems?tenant=root", "sign-ins"].map(|read| format!("/v1/{read}")));
    reads.push(format!("/v1/diff?tenant=root&from={}", list.index.to_string().rsplit('.').next().and_then(|n| n.parse::<u64>().ok()).expect("an index") - 1));
    reads.push(format!("/v1/view?tenant=root&name={one}"));
    for read in &reads {
        let (status, answer) = ngd.ask("GET", read, b"");
        assert!(!answer.to_string().contains(CODE), "{read} gives a sign-in's code: {answer}");
        // A page is of a workload alone.
        assert!(status == 200 || read.starts_with("/v1/view"), "{read}: {status} {answer}");
        let of_it = ["/v1/object?", "/v1/objects?", "/v1/history?", "/v1/diff?", "/v1/sign-ins"].iter().any(|r| read.starts_with(r));
        assert!(!of_it || answer.to_string().contains(&one.to_string()), "{read} says nothing of the sign-in: {answer}");
    }
    let ended: api::Applied = ngd.post(path::SIGN_IN_END, 200, &api::SignInEnd { id: one, request_id: id(21) });
    assert_eq!(ended.objects[0].op, api::WrittenOp::Retired);
    for read in reads.iter().filter(|r| ["/v1/history?", "/v1/diff?", "/v1/object?id"].iter().any(|of| r.starts_with(of))) {
        assert!(!ngd.ask("GET", read, b"").1.to_string().contains(CODE), "{read} gives the code of a sign-in that has ended");
    }

    let web: api::Object = ngd.get("/v1/object?tenant=root&kind=workload&name=web");
    let delete = api::Changes { changes: vec![api::Change::Delete { kind: "workload".into(), name: "web".into(), made_from: Some((&web).into()) }] };
    let gone: api::Applied = ngd.post(path::APPLY, 200, &apply(6, delete));
    assert!(gone.objects.iter().all(|o| o.op == api::WrittenOp::Retired), "{gone:?}");
}

/// Every route that is declared and not built says so to whom it will answer, and to no one else.
#[test]
fn a_route_that_is_not_built_says_so() {
    let mut ngd = start("declared");
    ngd.post::<api::Applied>(path::APPLY, 200, &apply(1, put("tenant", "a", json!({}))));
    let all = |ngd: &Ngd| {
        ng_api::NOT_BUILT.map(|(method, path, whom)| {
            let (status, body) = ngd.ask(method.as_str(), path, b"");
            (path, whom, status, same::<api::Refused>(path, body).code.expect("a code"))
        })
    };
    for (path, _, status, code) in all(&ngd) {
        assert_eq!((status, code.as_str()), (501, "P0525"), "{path}");
    }
    ngd.act_in("root/a");
    for (path, whom, status, code) in all(&ngd) {
        let want = if whom == ng_api::Whom::RootAdmin { (403, "A0101") } else { (501, "P0525") };
        assert_eq!((status, code.as_str()), want, "{path}");
    }
    // One that is built, and tells of every tenant's work.
    let (status, body) = ngd.ask("GET", path::CONTROLLERS, b"");
    assert_eq!((status, same::<api::Refused>(path::CONTROLLERS, body).code.as_deref()), (403, Some("A0101")));
    ngd.token = "nobody".into();
    for (path, _, status, code) in all(&ngd) {
        assert_eq!((status, code.as_str()), (401, "A0100"), "{path}");
    }
}

fn asked(tenant: &str, changeset: api::Changes) -> api::PlanRequest {
    api::PlanRequest { tenant: tenant.into(), changeset }
}

/// The answers of A4's rules: a value nobody gave, a warning on each kind of write, and a
/// reference into a tenant the reader may not see.
#[test]
fn a_default_a_warning_and_a_withheld_reference_are_their_types() {
    let mut ngd = start("rules");
    let field = |o: &api::Object, name: &str| o.fields.iter().find(|f| f.name == name).expect("the field").clone();

    ngd.post::<api::Applied>(path::APPLY, 200, &apply(1, web(8080)));
    let one: api::Object = ngd.get("/v1/object?tenant=root&kind=workload&name=web");
    assert_eq!(one.written_in, one.kind_rev);
    assert!(field(&one, "memory").default && !field(&one, "image").default, "{one:?}");
    let mut same_value = web(8080);
    let api::Change::Put { fields, .. } = &mut same_value.changes[0] else { panic!("a put") };
    fields.insert("memory".into(), field(&one, "memory").value);
    let plan: api::Plan = ngd.post(path::PLAN, 200, &asked("root", same_value));
    let memory = plan.objects[0].fields.iter().find(|f| f.name == "memory").expect("the memory");
    assert_eq!((memory.default, memory.old.as_ref()), (Some(false), Some(&memory.new)), "a default the writer now states");

    // A default the kind has since given up, for another and then for none.
    let note = |more: Json| {
        let mut size = json!({"id": 1, "name": "size", "type": {"base": "int"}});
        size.as_object_mut().expect("a field").extend(more.as_object().expect("a field").clone());
        put("kind", "note", json!({"class": "declared", "fields": [size]}))
    };
    ngd.post::<api::Applied>(path::APPLY, 200, &apply(2, note(json!({"default": 1}))));
    ngd.post::<api::Applied>(path::APPLY, 200, &apply(3, put("note", "n", json!({}))));
    for (n, now, today) in [(4, json!({"default": 2}), json!(2)), (5, json!({}), Json::Null)] {
        ngd.post::<api::Applied>(path::APPLY, 200, &apply(n, note(now)));
        let n: api::Object = ngd.get("/v1/object?tenant=root&kind=note&name=n");
        let size = field(&n, "size");
        assert_eq!((size.value, size.default, size.default_today), (json!(1), true, Some(today)));
    }
    let renamed = json!({"class": "declared", "fields": [{"id": 1, "name": "bytes", "type": {"base": "int"}}],
        "migration": [{"step": "rename", "field": "size", "to": "bytes"}]});
    ngd.post::<api::Applied>(path::APPLY, 200, &apply(11, put("kind", "note", renamed)));
    let note = |extra: i64| put("kind", "note", json!({"class": "declared", "fields": [{"name": "bytes", "type": {"base": "int"}},
        {"name": "extra", "type": {"base": "int"}, "default": extra}]}));
    let kinds = ngd.get::<api::Kinds>("/v1/kinds?tenant=root").kinds;
    let has = |what: &dyn Fn(&api::Kind) -> bool| kinds.iter().any(what);
    assert!(has(&|k| !k.migration.is_empty()) && has(&|k| !k.copies.is_empty()) && has(&|k| !k.diagnoses.is_empty()), "{kinds:?}");
    // An object written before the field was there reads the default the field came with.
    ngd.post::<api::Applied>(path::APPLY, 200, &apply(12, note(5)));
    ngd.post::<api::Applied>(path::APPLY, 200, &apply(13, note(6)));
    let kinds = ngd.get::<api::Kinds>("/v1/kinds?tenant=root").kinds;
    assert_eq!(kinds.iter().find(|k| k.name == "note").expect("the kind").unset["2"], json!(5));

    let node = |name: &str| put("node", name, json!({"actor": id(9), "memory_overcommit": "1.7"}));
    let warned = |w: &[api::Rejection]| assert!(w.len() == 1 && w[0].code == "W0120" && w[0].message.starts_with("warning[W0120]"), "{w:?}");
    warned(&ngd.post::<api::Plan>(path::PLAN, 200, &asked("root", node("n1"))).warnings);
    warned(&ngd.post::<api::Applied>(path::APPLY, 200, &apply(6, node("n1"))).warnings);
    let ask = api::ApproveRequest { tenant: "root".into(), request_id: id(7), changeset: node("n2"), for_person: None };
    warned(&ngd.post::<api::Approved>(path::APPROVE, 200, &ask).warnings);

    ngd.post::<api::Applied>(path::APPLY, 200, &apply(8, put("tenant", "a", json!({}))));
    ngd.act_in("root/a");
    ngd.post::<api::Applied>(path::APPLY, 200, &api::ChangesetRequest { tenant: "root/a".into(), ..apply(10, web(8080)) });
    let route = put("route", "web", json!({"host": "web.example.com", "to": "web", "port": 8080, "who": "public", "gateway": "edge"}));
    let plan: api::Plan = ngd.post(path::PLAN, 200, &asked("root/a", route));
    let gateway = plan.references.iter().find(|r| r.field == "gateway").expect("the gateway");
    assert_eq!((gateway.state, gateway.withheld, gateway.id, gateway.tenant.as_deref()), (api::RefState::Withheld, true, None, Some("root")));
    assert!(gateway.message.is_some());
}

/// A list longer than what the sockets hold, asked for by clients that do not read it: each is cut
/// off, which it can tell, and gives its turn back in time for another's read.
#[test]
fn a_list_that_is_not_taken_is_cut_off() {
    let ngd = start("cut");
    let kind = json!({"class": "declared", "fields": [{"id": 1, "name": "text", "type": {"base": "string"}}]});
    ngd.post::<api::Applied>(path::APPLY, 200, &apply(1, put("kind", "blob", kind)));
    for n in 0..40 {
        let text = json!({"text": "x".repeat(600_000)});
        ngd.post::<api::Applied>(path::APPLY, 200, &apply(n + 2, put("blob", &format!("b{n}"), text)));
    }
    let list = "/v1/objects?tenant=root&kind=blob";
    assert_eq!(ngd.get::<Vec<api::Object>>(list).len(), 40);

    // As many as this token has turns.
    let slow = [ngd.send("GET", list, b""), ngd.send("GET", list, b"")];
    std::thread::sleep(Duration::from_millis(300));
    let began = Instant::now();
    ngd.get::<api::Object>("/v1/object?tenant=root&kind=blob&name=b0");
    let waited = began.elapsed();
    assert!(waited > Duration::from_millis(500) && waited < Duration::from_secs(4), "another read waited {waited:?}");
    // The other one may have begun later, and is then let go later: what is read in time comes whole.
    let mut cut = 0;
    for mut client in slow {
        let mut got = Vec::new();
        // The connection ends, cleanly or not.
        let _ = client.read_to_end(&mut got);
        assert!(got.starts_with(b"HTTP/1.1 200 ") && got.len() > 1 << 16, "{} bytes", got.len());
        if got.ends_with(b"\r\n0\r\n\r\n") {
            assert!(got.len() > 40 * 600_000, "an answer that was cut off after {} bytes ends as a whole one", got.len());
        } else {
            cut += 1;
        }
    }
    assert!(cut > 0, "nobody was cut off");
}
