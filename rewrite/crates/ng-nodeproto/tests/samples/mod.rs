//! One or more of every message of version 1, with every variant of every enum in it somewhere
//! (the test `golden` checks that). The recorded frames in `golden/node-1` are these.
#![allow(dead_code, reason = "each test file uses a part")]

use ng_model::{Gen, Hash, Id};
use ng_nodeproto::bounded::{AtMost, Bytes, Detail, Prefix, Repository, Secret, UpTo};
use ng_nodeproto::frame::{Frame, encode};
use ng_nodeproto::v1::*;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
use std::num::{NonZeroU16, NonZeroU32};

fn id(n: u8) -> Id {
    Id([n; 16])
}

fn exec(n: u8) -> ExecId {
    ExecId(id(n))
}

fn bytes<const A: usize, const B: usize>(b: &[u8]) -> Bytes<A, B> {
    Bytes::new(b.to_vec()).expect("in bounds")
}

fn secret<const A: usize, const B: usize>(b: &[u8]) -> Secret<A, B> {
    Secret::new(b.to_vec()).expect("in bounds")
}

fn port(n: u16) -> NonZeroU16 {
    NonZeroU16::new(n).expect("not 0")
}

fn some_u32(n: u32) -> NonZeroU32 {
    NonZeroU32::new(n).expect("not 0")
}

fn address(n: u16) -> Ipv6Addr {
    Ipv6Addr::new(0xfd00, 0x6e67, 1, 0, 0, 0, 0, n)
}

const SESSION: SessionNo = SessionNo { generation: Gen(1), term: 7, count: 12 };

fn facts(group: Option<Space>, arch: Arch) -> Facts {
    Facts {
        arch,
        kernel: "6.8.0-79-generic".into(),
        bundle: 3,
        runtime: Runtime { id: Hash([12; 32]), version: "runsc release-20261221.0".into() },
        classes: vec![Isolation::Sandbox],
        delivers: if group.is_some() { Delivers::ALL.into() } else { Vec::new() },
        cpus: some_u32(2),
        memory: Memory { offered: 1 << 30, kept: 1 << 29 },
        group,
        disk: Space { used: 7 << 30, free: 33 << 30 },
    }
}

fn state(n: u8, phase: Phase) -> ExecState {
    ExecState { id: exec(n), instance: id(n + 1), generation: 3, image: Some(Hash([n; 32])), runtime: Some(Hash([12; 32])), for_ms: 1500, phase }
}

fn part(n: u16, of: u16) -> Option<Part> {
    Some(Part { n: port(n), of: port(of) })
}

fn target(ca: Option<&str>) -> Target {
    Target { address: "https://backups.example.com:8000/home".parse().expect("a URL"), user: "nextgen".into(), password: secret(b"hunter2"), ca: ca.map(Into::into) }
}

fn repository() -> Repository {
    format!("{}-{}", "02".repeat(16), "0b".repeat(16)).parse().expect("a repository's name")
}

/// A run of the most volumes that one may have.
pub fn backup() -> Backup {
    let member = |n: usize| Member {
        volume: id(u8::try_from(n + 100).expect("few")),
        repository: repository(),
        key: secret(&[13; 32]),
        newest: (n > 0).then_some(Hash([14; 32])),
        read: if n > 0 { part(17, 256) } else { None },
    };
    Backup { run: id(35), tenant: id(2), ordered_at_ms: 1_800_000_000_000, target: target(None), members: AtMost::new((0..MAX_MEMBERS).map(member).collect()).expect("the most") }
}

/// Every reason, each in a fault.
fn faults() -> Vec<Fault> {
    let reasons = vec![
        Reason::ImageNotFound,
        Reason::ImageAuth,
        Reason::ImageUnreachable,
        Reason::ImageDigest { want: Hash([1; 32]), got: Hash([2; 32]) },
        Reason::ImageForm { what: ImageForm::Manifest },
        Reason::ImageForm { what: ImageForm::Config },
        Reason::ImageForm { what: ImageForm::Layer },
        Reason::ImageForm { what: ImageForm::Platform },
        Reason::ImageForm { what: ImageForm::Size },
        Reason::NoRoom { of: Room::Memory, need: 9, free: 8 },
        Reason::VolumeNoRoom { volume: id(3), need: 9, free: 8 },
        Reason::NoRoom { of: Room::Disk, need: 9, free: 8 },
        Reason::UserRange { uid: 70000 },
        Reason::UserUnknown,
        Reason::VolumeMissing { volume: id(5) },
        Reason::VolumeForeign { volume: id(5) },
        Reason::VolumeHeld { volume: id(5) },
        Reason::VolumeFailed { volume: id(5) },
        Reason::SecretMissing { secret: id(6), version: 2 },
        Reason::FileDigest { path: "/etc/app.conf".into() },
        Reason::PathToPeer { node: id(7) },
        Reason::AddressMissing { addresses: vec![IpAddr::V4(Ipv4Addr::new(192, 0, 2, 8)), IpAddr::V6(address(2))] },
        Reason::PortTaken { port: port(443) },
        Reason::ProviderRefused,
        Reason::ProviderUnreachable,
        Reason::Internal,
        Reason::NotDelivered,
        Reason::TargetUnreachable,
        Reason::TargetRefused,
        Reason::HistoryGone { volume: id(5) },
        Reason::SnapshotFull { volume: id(5) },
        Reason::NotFrozen,
        Reason::Cut,
        Reason::Unreadable { volume: id(5) },
        Reason::CheckFailed { volume: id(5) },
        Reason::TimeOver,
    ];
    let tools = [Tool::Runsc, Tool::Ip, Tool::Nft, Tool::Lvm, Tool::MkfsErofs, Tool::MkfsExt4, Tool::Mount, Tool::Restic, Tool::Fsfreeze];
    let detail = || Some(Detail::new("said \"no\": exit status 1"));
    let mut all: Vec<Fault> = reasons.into_iter().map(|reason| Fault { reason, detail: None }).collect();
    all.extend(tools.map(|tool| Fault { reason: Reason::Tool { tool, exit: -1 }, detail: detail() }));
    all
}

pub fn hello(enroll: bool) -> Hello {
    let body = HelloBody {
        protocol: PROTOCOL,
        release: 1,
        node: "node-1".parse().expect("a name"),
        incarnation: id(1),
        boot: id(2),
        run: id(3),
        key: bytes(&[4; 120]),
        enroll: enroll.then(|| secret(&[5; 32])),
        facts: if enroll { facts(None, Arch::Arm64) } else { facts(Some(Space { used: 0, free: 1 << 35 }), Arch::Amd64) },
    };
    Hello { body, proof: bytes(&[6; 96]) }
}

fn join() -> Join {
    Join {
        server: "192.0.2.1:7643".into(),
        authority: vec![format!("sha384:{}", "0a".repeat(48)).parse().expect("a pin")],
        node: "node-1".parse().expect("a name"),
        token: secret(&[5; 32]),
    }
}

fn openings() -> Vec<Opening> {
    let welcome = Welcome {
        session: SESSION,
        cluster_version: 1,
        address: address(2),
        prefix: Prefix::new(Ipv6Addr::new(0xfd00, 0x6e67, 1, 0, 0, 0, 0, 0), 48).expect("a prefix"),
        ping_ms: some_u32(10_000),
        expires_ms: some_u32(30_000),
        bulk_key: secret(&[7; 32]),
    };
    let refusals = [
        Refusal::Protocol { spoken: vec![1] },
        Refusal::Release { oldest: 1 },
        Refusal::NotAdmitted,
        Refusal::EnrollmentEnded,
        Refusal::EnrollmentUsed,
        Refusal::Held { for_ms: 12_000 },
        Refusal::NotReady { retry_ms: 200 },
        Refusal::Replaced,
        Refusal::Removed,
    ];
    std::iter::once(Opening::Welcome(welcome)).chain(refusals.map(Opening::Refused)).collect()
}

pub fn end(exit: Exit, output: &[u8], not_kept: u32) -> End {
    End {
        id: exec(10),
        instance: id(11),
        generation: 3,
        exit,
        ended_at_ms: 1_800_000_000_000,
        ran_ms: 98,
        was_ready: true,
        out_of_memory: false,
        process_limit: false,
        memory_peak: 3 << 20,
        last_output: bytes(output),
        not_kept,
    }
}

fn to_control() -> Vec<ToControl> {
    let running = |readiness| Phase::Running { readiness, memory: MemoryUse { used: 1 << 20, peak: 2 << 20, killed: 0 } };
    let silent = |answers| Readiness::NotReady { ports: vec![PortState { port: port(8080), answers }] };
    let mut executions = vec![
        state(10, Phase::Fetching),
        state(12, Phase::Starting),
        state(14, running(Readiness::Ready { for_ms: 1200 })),
        state(16, running(silent(Answers::OnlyIpv4))),
        state(18, running(silent(Answers::Nowhere))),
        state(20, Phase::Stopping),
        state(22, Phase::Ended),
    ];
    executions.extend(faults().into_iter().map(|f| state(30, Phase::Failed(f))));
    let volumes = [
        VolumePhase::NotReady,
        VolumePhase::Making { done: 0, of: 1 << 20, why: None },
        VolumePhase::Making { done: 9, of: 1 << 20, why: Some(Fault { reason: Reason::TargetUnreachable, detail: None }) },
        VolumePhase::Made,
        VolumePhase::Mounted,
        VolumePhase::Aside,
        VolumePhase::Gone,
        VolumePhase::Failed(Fault::not_built()),
    ];
    let good = |read| BackupEnd::Good { backup: Hash([14; 32]), bytes: 1 << 20, sent: 4096, read };
    let member = |n, end| MemberEnd { volume: id(n), end };
    let members = vec![member(5, good(part(17, 256))), member(27, good(None)), member(28, BackupEnd::Failed(Fault { reason: Reason::Cut, detail: None }))];
    let backups = [
        BackupPhase::Running,
        BackupPhase::Ended { after_ms: 900, frozen_ms: 240, members: AtMost::new(members).expect("few") },
        BackupPhase::Failed(Fault { reason: Reason::NotFrozen, detail: None }),
    ];
    let gateways = [GatewayPhase::Serving, GatewayPhase::Failed(Fault::not_built())];
    let ends = [Exit::Code(0), Exit::Signal(9), Exit::Lost].map(|exit| end(exit, b"bye\n", 0));
    vec![
        ToControl::Report(Report {
            session: SESSION,
            seq: 1,
            applied: Some(7),
            executions,
            volumes: volumes.map(|phase| VolumeState { volume: id(5), phase }).into(),
            gateways: gateways.map(|phase| GatewayState { gateway: id(8), phase }).into(),
            signed_out: vec![id(22)],
            backups: backups.map(|phase| BackupState { run: id(35), phase }).into(),
            facts: Some(facts(None, Arch::Arm64)),
        }),
        ToControl::Report(Report {
            session: SESSION,
            seq: 2,
            applied: None,
            executions: Vec::new(),
            volumes: Vec::new(),
            gateways: Vec::new(),
            signed_out: Vec::new(),
            backups: Vec::new(),
            facts: None,
        }),
        ToControl::Ends(AtMost::new(ends.into()).expect("few")),
        ToControl::Pong(17),
        ToControl::Exchange(Exchange {
            ask: 1,
            gateway: id(8),
            provider: id(32),
            code: secret(b"code"),
            verifier: secret(&[b'v'; 43]),
            nonce: secret(&[9; 16]),
        }),
    ]
}

/// An instance with one of everything it may ask for.
fn asks_for_all(plain: Instance) -> Instance {
    let user = |n| UpTo::new(n).expect("in bounds");
    let mode = |n| UpTo::new(n).expect("in bounds");
    let length = UpTo::new(24).expect("in bounds");
    let secret = |field: Option<&str>, to| SecretAt { secret: id(6), version: 2, field: field.map(Into::into), to };
    Instance {
        id: id(27),
        login: Some(RegistryLogin { user: "robot".into(), secret: id(6), version: 2, field: "password".into() }),
        ports: vec![Port { port: port(5432), ipv4: true }],
        scratch: vec!["/var/cache/page".into()],
        mounts: vec![MountAt { volume: id(5), path: "/data".into() }],
        files: vec![
            FileAt { path: "/etc/app.conf".into(), mode: mode(0o644), owner: None, sha256: Hash([1; 32]), bytes: 3 },
            FileAt { path: "/etc/app.key".into(), mode: mode(0o400), owner: Some(user(1000)), sha256: Hash([2; 32]), bytes: 0 },
        ],
        secrets: vec![
            secret(None, SecretTo::File { path: "/run/secrets/db".into(), mode: mode(0o400), owner: Some(user(1000)) }),
            secret(Some("password"), SecretTo::Variable("DB_PASSWORD".into())),
        ],
        outside: vec![
            Outside { to: Reach::Name("api.example.com".parse().expect("a host")), port: port(443) },
            Outside { to: Reach::Ipv4 { address: Ipv4Addr::new(192, 0, 2, 0), length }, port: port(25) },
            Outside { to: Reach::Internet, port: port(443) },
        ],
        ..plain
    }
}

pub fn items() -> Vec<Item> {
    let plain = |n, image, user, lifecycle| {
        Instance {
            id: id(n),
            tenant: id(2),
            workload: id(28),
            generation: 3,
            image,
            private: false,
            login: None,
            command: vec!["sh".into(), "-c".into(), "echo caf\u{e9} \u{1f600}".into()],
            env: vec![Variable { name: "A".into(), value: "tab\there".into() }],
            user,
            ports: vec![Port { port: port(8080), ipv4: false }],
            memory: 256 << 20,
            limit: 320 << 20,
            root_bytes: 256 << 20,
            scratch: Vec::new(),
            mounts: Vec::new(),
            files: Vec::new(),
            secrets: Vec::new(),
            outside: Vec::new(),
            address: address(11),
            isolation: Isolation::Sandbox,
            lifecycle,
            stop_grace_ms: 10_000,
        }
    };
    let page = || Image::Oci { repository: "registry.example/page".into(), at: At::Tag("1".into()) };
    let call = |callee, name: &str, at| {
        Item::Call(Call { caller: id(11), callee: id(callee), name: name.parse().expect("a host"), ports: vec![port(5432)], at })
    };
    let user = |n| UpTo::new(n).expect("in bounds");
    let volume_from = |n, existing, want, from| Item::Volume(Volume { id: id(n), name: "root/home/db".into(), class: VolumeClass::Pinned, bytes: 1 << 30, existing, want, from });
    let volume = |n, existing, want| volume_from(n, existing, want, None);
    let route = |n, who, certificate| {
        Item::Route(Route {
            id: id(n),
            gateway: id(8),
            host: "page.example.com".parse().expect("a host"),
            who,
            certificate,
            port: port(8080),
            backends: vec![Backend { instance: id(11), address: address(11) }],
        })
    };
    vec![
        Item::Instance(plain(11, page(), None, Lifecycle::Service)),
        Item::Instance(plain(
            26,
            Image::Oci { repository: "registry.example/page".into(), at: At::Digest(Hash([3; 32])) },
            Some(User { uid: user(1000), gid: user(MAX_USER) }),
            Lifecycle::Job,
        )),
        volume(5, true, Want::Here),
        Item::SecretVersion(SecretVersion {
            secret: id(6),
            version: 2,
            fields: vec![SecretField { name: "password".into(), value: secret(b"hunter2") }],
        }),
        Item::Gateway(Gateway { id: id(8), address: IpAddr::V4(Ipv4Addr::new(192, 0, 2, 7)), root: None }),
        Item::Gateway(Gateway { id: id(33), address: IpAddr::V6(address(3)), root: Some(bytes(&[0x30, 0])) }),
        route(9, Who::Public, None),
        route(23, Who::SignedIn, Some(id(13))),
        route(24, Who::Groups(vec!["family".into()]), Some(id(13))),
        route(25, Who::Members(vec![id(21)]), Some(id(13))),
        Item::Certificate(Certificate { id: id(13), chain: vec![bytes(&[0x30, 0]), bytes(&[0x30, 0])], key: secret(&[0x30, 0]) }),
        Item::SignIn(SignIn {
            gateway: id(8),
            host: "sign-in.example.com".parse().expect("a host"),
            certificate: Some(id(13)),
            keys: vec![SignInKey { version: 1, key: secret(&[8; 32]) }],
            provider: None,
        }),
        Item::SignIn(SignIn {
            gateway: id(33),
            host: "sign-in.example.net".parse().expect("a host"),
            certificate: None,
            keys: Vec::new(),
            provider: Some(Provider {
                id: id(32),
                authorize: "https://id.example.com/authorize?tenant=1".parse().expect("a URL"),
                client: "nextgen".into(),
                scopes: vec!["openid".into(), "groups".into()],
                pkce: true,
                end_session: Some("https://id.example.com/end".parse().expect("a URL")),
            }),
        }),
        Item::LiveSignIn(LiveSignIn {
            id: id(22),
            person: Some(id(21)),
            name: "someone".into(),
            vouched: None,
            groups: Vec::new(),
            ends_ms: 1_800_000_000_000,
            code: Some(Admitted { code: secret(b"ABCD2345"), ends_ms: 1_799_957_100_000 }),
        }),
        Item::LiveSignIn(LiveSignIn {
            id: id(34),
            person: None,
            name: "someone".into(),
            vouched: Some(Vouched { issuer: "https://id.example.com".into(), subject: "248289761001".into() }),
            groups: vec!["family".into()],
            ends_ms: 1_800_000_000_000,
            code: None,
        }),
        Item::Instance(asks_for_all(plain(27, page(), None, Lifecycle::Service))),
        call(29, "db", vec![Callee { instance: id(30), address: address(30) }]),
        call(31, "later", Vec::new()),
        volume(27, true, Want::Aside),
        volume(28, true, Want::Gone),
        volume_from(36, false, Want::Here, Some(MadeFrom::Backup { repository: repository(), key: secret(&[13; 32]), target: target(Some("-----BEGIN CERTIFICATE-----\n")), backup: Hash([14; 32]) })),
        volume_from(37, false, Want::Here, Some(MadeFrom::Copy { volume: id(27) })),
        Item::Backup(backup()),
    ]
}

fn to_node() -> Vec<ToNode> {
    let mut all = vec![ToNode::SetBegin { version: 7, from: None }, ToNode::SetBegin { version: 8, from: Some(7) }];
    let ids: Vec<ItemId> = items().iter().map(Item::id).collect();
    all.extend(items().into_iter().map(ToNode::Put));
    all.extend(ids.into_iter().map(ToNode::Drop));
    let most = UpTo::new(65536).expect("in bounds");
    all.extend([
        ToNode::SetEnd { version: 8, digest: Hash([9; 32]) },
        ToNode::EndsStored(vec![exec(10)]),
        ToNode::Ping(17),
        ToNode::OutputWanted { ask: 1, exec: exec(10), from: OutputFrom::End, most },
        ToNode::OutputWanted { ask: 2, exec: exec(10), from: OutputFrom::Byte(4096), most },
        ToNode::Exchanged { ask: 1, said: Exchanged::In(id(34)) },
        ToNode::Exchanged { ask: 2, said: Exchanged::No(Fault { reason: Reason::ProviderRefused, detail: None }) },
        ToNode::Refused(Refusal::Removed),
    ]);
    all
}

fn lines<M: Frame>(all: &[M]) -> String {
    let line = |m: &M| {
        let frame = encode(m).expect("a frame");
        String::from_utf8(frame[4..].to_vec()).expect("JSON is UTF-8") + "\n"
    };
    all.iter().map(line).collect()
}

/// Every message by its type's name, one to a line, as the recorded files have them.
pub fn all() -> Vec<(&'static str, String)> {
    let content = || Content { bytes: UpTo::new(3).expect("in bounds"), sha256: Hash([1; 32]) };
    let output = BulkAsk::Output { ask: 1, from: 4096, ended: true, content: content() };
    vec![
        ("Join", serde_json::to_string(&join()).expect("JSON") + "\n"),
        ("Hello", lines(&[hello(true), hello(false)])),
        ("Opening", lines(&openings())),
        ("ToControl", lines(&to_control())),
        ("ToNode", lines(&to_node())),
        ("BulkOpen", lines(&[BulkOpen { session: SESSION, mac: bytes(&[6; 48]) }])),
        ("BulkAsk", lines(&[BulkAsk::File { sha256: Hash([1; 32]) }, output])),
        ("BulkAnswer", lines(&[BulkAnswer::Content(content()), BulkAnswer::NotYours])),
    ]
}

/// Reads a payload as the type named and writes it again.
pub fn again(kind: &str, payload: &[u8]) -> Result<Vec<u8>, ng_nodeproto::frame::FrameError> {
    fn one<M: Frame>(payload: &[u8]) -> Result<Vec<u8>, ng_nodeproto::frame::FrameError> {
        encode(&ng_nodeproto::frame::decode::<M>(payload)?)
    }
    match kind {
        // A file and no frame: read here as one only to hold its form.
        "Join" => {
            let read: Join = serde_json::from_slice(payload).map_err(|_| ng_nodeproto::frame::FrameError::Form { at: 0 })?;
            let json = serde_json::to_vec(&read).expect("JSON");
            Ok([&u32::try_from(json.len()).expect("short").to_be_bytes()[..], &json].concat())
        }
        "Hello" => one::<Hello>(payload),
        "Opening" => one::<Opening>(payload),
        "ToControl" => one::<ToControl>(payload),
        "ToNode" => one::<ToNode>(payload),
        "BulkOpen" => one::<BulkOpen>(payload),
        "BulkAsk" => one::<BulkAsk>(payload),
        "BulkAnswer" => one::<BulkAnswer>(payload),
        other => panic!("no message {other}"),
    }
}
