//! Version 1. Open until a release ships it; then frozen, and a change is version 2.
//!
//! The order on a link: the node sends a [`Hello`], the control plane answers an [`Opening`],
//! and after a `Welcome` each end sends [`ToControl`] and [`ToNode`], the node a whole [`Report`]
//! first. The first two are types of their own, so neither a second hello nor a report before one
//! can be read.
//!
//! No message names a path, a command or a user of the node (ADR 0033). A path, a command or a
//! user here is inside an instance's sandbox.

use crate::bounded::{AtMost, AuthorityPin, Bytes, Detail, Host, Name, Prefix, Repository, Secret, UpTo, Url};
use crate::frame::{FrameError, MAX_FRAME, MAX_UNPROVEN, frames};
use crate::wire;
use crate::wire::{Definitions, Wire};
use ng_model::{Gen, Hash, Id};
use std::collections::BTreeMap;
use std::fmt;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
use std::num::{NonZeroU16, NonZeroU32};
use std::str::FromStr;

/// What a hello of this version says in `protocol`.
pub const PROTOCOL: u16 = 1;

/// What a node's proof signs first, so that a signature means one thing only.
pub const PROOF_CONTEXT: &str = "nextgen node 1";

/// A connection's exporter (RFC 9266, `tls-exporter`): 32 bytes both ends have and no other
/// connection does.
pub type Exporter = [u8; 32];

/// The secret of a join file, sent once, in the first hello.
pub type EnrollToken = Secret<32, 32>;

/// The key under which a bulk connection proves its session.
pub type BulkKey = Secret<32, 32>;

/// What a volume's repository of backups is opened with.
pub type RepositoryKey = Secret<32, 32>;

frames!(MAX_UNPROVEN; Hello, BulkOpen);
frames!(MAX_FRAME; Opening, ToControl, ToNode, BulkAsk, BulkAnswer);

// ---- Joining. ----

wire! {
    /// The file that lets one machine join as one node, once and before its time. A person
    /// carries it from the control plane to the machine. JSON, on its own.
    pub struct Join {
        /// The control plane, `ADDRESS:PORT`.
        pub server: String,
        /// The authorities to trust there. At least one.
        pub authority: Vec<AuthorityPin>,
        pub node: Name,
        /// Goes back in the first hello, as `enroll`.
        pub token: EnrollToken,
    }
}

// ---- Opening a session. ----

wire! {
    /// A node's first frame. `proof` signs [`transcript`] with the node's key: 96 bytes, the two
    /// halves of an ECDSA P-384 signature with SHA-384.
    pub struct Hello {
        pub body: HelloBody,
        pub proof: Bytes<96, 96>,
    }
}

wire! {
    /// Who a node is and what it can do: everything the proof covers. What it runs is in its
    /// first report.
    pub struct HelloBody {
        /// The version this hello is written in, first in every version (`hello_protocol`).
        pub protocol: u16,
        pub release: u32,
        pub node: Name,
        /// Made when the machine joined. A machine joined again under the same name has another.
        pub incarnation: Id,
        /// The operating system's boot. Another boot than the last one says that executions the
        /// node no longer lists are gone, and did not fail.
        pub boot: Id,
        /// The agent's process. A second process of one incarnation is refused while the first
        /// has the session.
        pub run: Id,
        /// The node's P-384 public key as DER. The private half never leaves the node.
        pub key: Bytes<120, 120>,
        /// Only in the first hello, and only after the server was checked: it binds the key.
        pub enroll: Option<EnrollToken>,
        pub facts: Facts,
    }
}

wire! {
    /// What the node can do and what it has. Each is something the node enforces or measured.
    pub struct Facts {
        pub arch: Arch,
        pub kernel: String,
        /// The number of the bundle that its programs came in. 0: it is not known.
        pub bundle: u32,
        pub runtime: Runtime,
        pub classes: Vec<Isolation>,
        pub delivers: Vec<Delivers>,
        pub cpus: NonZeroU32,
        pub memory: Memory,
        /// The volume group. None: the node keeps no volume.
        pub group: Option<Space>,
        pub disk: Space,
    }
}

wire! {
    /// The `runsc` that starts what is started now. What runs already may have been started by another
    /// (`ExecState::runtime`).
    #[derive(PartialEq, Eq)]
    pub struct Runtime {
        /// The SHA-256 of its file.
        pub id: Hash,
        /// As it says it itself, for a person.
        pub version: String,
    }
}

wire! {
    /// The machine's memory in two parts, so that what is offered is never more than there is.
    #[derive(PartialEq, Eq)]
    pub struct Memory {
        /// What instances may be given.
        pub offered: u64,
        /// What the node keeps, for the system and for the platform's own programs.
        pub kept: u64,
    }
}

wire! {
    /// Room in two parts; the whole is their sum.
    #[derive(PartialEq, Eq)]
    pub struct Space {
        pub used: u64,
        pub free: u64,
    }
}

wire! {
    #[derive(Copy, PartialEq, Eq)]
    pub enum Arch {
        Amd64,
        Arm64,
    }
}

wire! {
    /// An isolation class of ADR 0013 that a node has shown it can run.
    #[derive(Copy, PartialEq, Eq)]
    pub enum Isolation {
        Sandbox,
    }
}

wire! {
    /// Something an instance may ask for that a node can give it. A workload goes only to a node
    /// that delivers all it asks for, so a node is never sent what its release would act on
    /// wrongly.
    #[derive(Copy, PartialEq, Eq, PartialOrd, Ord)]
    pub enum Delivers {
        /// Folders in memory that the instance's user may write to.
        Scratch,
        Files,
        Secrets,
        Volumes,
        Calls,
        Outside,
        /// A port that the application answers on IPv4 alone, reached from other instances.
        Ipv4Relay,
        /// A gateway that signs people in, and lets nobody else through a route that asks for it.
        SignIn,
        /// Runs of backups of its volumes.
        Backups,
        /// Volumes that are made from something ([`MadeFrom`]). One that does not say so is not sent
        /// such a volume.
        Restores,
    }
}

impl Delivers {
    pub const ALL: &[Delivers] = &[
        Delivers::Scratch,
        Delivers::Files,
        Delivers::Secrets,
        Delivers::Volumes,
        Delivers::Calls,
        Delivers::Outside,
        Delivers::Ipv4Relay,
        Delivers::SignIn,
        Delivers::Backups,
        Delivers::Restores,
    ];

    /// As the store's `node_facts` has it.
    pub fn word(self) -> &'static str {
        match self {
            Delivers::Scratch => "scratch",
            Delivers::Files => "files",
            Delivers::Secrets => "secrets",
            Delivers::Volumes => "volumes",
            Delivers::Calls => "calls",
            Delivers::Outside => "outside",
            Delivers::Ipv4Relay => "ipv4-relay",
            Delivers::SignIn => "sign-in",
            Delivers::Backups => "backups",
            Delivers::Restores => "restores",
        }
    }

    /// None: a later release wrote the word, and nothing here asks for what it means.
    pub fn from_word(word: &str) -> Option<Delivers> {
        Delivers::ALL.iter().copied().find(|d| d.word() == word)
    }
}

wire! {
    /// The control plane's first frame.
    pub enum Opening {
        Welcome(Welcome),
        Refused(Refusal),
    }
}

wire! {
    pub struct Welcome {
        pub session: SessionNo,
        pub cluster_version: u32,
        pub address: Ipv6Addr,
        pub prefix: Prefix,
        pub ping_ms: NonZeroU32,
        /// The session ends when neither end has heard the other for this long.
        pub expires_ms: NonZeroU32,
        pub bulk_key: BulkKey,
    }
}

wire! {
    /// A session, ordered by these three in turn: the store's recovery generation, the term of
    /// the member that opened it, and how many that member had opened. No two members lead in one
    /// term, nor one member in two of its processes, so a number sorts after every earlier one
    /// and nothing is written for it. Its text is `1.7.12`.
    #[derive(Copy, PartialEq, Eq, PartialOrd, Ord)]
    pub struct SessionNo {
        pub generation: Gen,
        pub term: u64,
        pub count: u64,
    }
}

impl fmt::Display for SessionNo {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}.{}.{}", self.generation.0, self.term, self.count)
    }
}

impl FromStr for SessionNo {
    type Err = &'static str;
    fn from_str(s: &str) -> Result<SessionNo, &'static str> {
        let read = || {
            let mut parts = s.split('.');
            let no = SessionNo { generation: Gen(parts.next()?.parse().ok()?), term: parts.next()?.parse().ok()?, count: parts.next()?.parse().ok()? };
            // One text for each number.
            (no.to_string() == s).then_some(no)
        };
        read().ok_or("a session is GENERATION.TERM.COUNT")
    }
}

wire! {
    /// Why there is no session, or no longer one. The control plane closes the connection after
    /// it.
    #[derive(PartialEq, Eq)]
    pub enum Refusal {
        /// The control plane speaks these versions and not the hello's. In this form in every
        /// version.
        Protocol { spoken: Vec<u16> },
        /// The node's release is below the oldest one the cluster takes.
        Release { oldest: u32 },
        /// The proof does not hold, or the key is not the one bound to this node. One answer for
        /// every cause: the control plane's own view says which.
        NotAdmitted,
        /// The join file is genuine and its time has passed.
        EnrollmentEnded,
        /// The join file is genuine and has bound another key.
        EnrollmentUsed,
        /// Another process or another machine has this node's session. It ends within this time
        /// unless it speaks.
        Held { for_ms: u32 },
        /// The control plane cannot say yet: it is starting, or cannot read its store.
        NotReady { retry_ms: u32 },
        /// Another machine joined as this node. Every instance here stops.
        Replaced,
        /// The node was removed from the cluster. Every instance here stops.
        Removed,
    }
}

/// The bytes a hello's proof signs: the context, the connection's exporter, then the hello
/// without its proof. The first two have one length each, so no two hellos share a transcript.
pub fn transcript(exporter: &Exporter, body: &HelloBody) -> Result<Vec<u8>, FrameError> {
    let mut out = Vec::from(PROOF_CONTEXT);
    out.extend_from_slice(exporter);
    serde_json::to_writer(&mut out, body).map_err(|e| FrameError::form(&e))?;
    Ok(out)
}

// ---- From the node. ----

wire! {
    #[allow(clippy::large_enum_variant, reason = "one is held at a time, on its way in or out")]
    pub enum ToControl {
        Report(Report),
        /// The oldest that are not stored yet, sent until `EndsStored` names them. More follow
        /// then.
        Ends(AtMost<End, 100>),
        Pong(u64),
        /// Has the control plane sign someone in by a provider. An `Exchanged` follows.
        Exchange(Exchange),
    }
}

wire! {
    /// What a browser brought back from an identity provider. The control plane exchanges the code at
    /// the provider, since a gateway holds no client secret. A node may ask for a gateway of its own set
    /// and for no other, at most 64 at a time. What is not answered in 30 s is dropped at both ends.
    pub struct Exchange {
        /// The node's own number for it.
        pub ask: u64,
        pub gateway: Id,
        pub provider: Id,
        pub code: Secret<1, 4096>,
        /// What the gateway made the browser's PKCE challenge from.
        pub verifier: Secret<43, 128>,
        /// What the provider's token must repeat.
        pub nonce: Secret<16, 64>,
    }
}

wire! {
    /// The node's state, whole, sent when something in it changed, and as the first frame after a
    /// `Welcome`: nothing is decided for the node before it.
    pub struct Report {
        pub session: SessionNo,
        pub seq: u64,
        /// The version of the set the node has finished applying.
        pub applied: Option<u64>,
        /// Every execution the node has a record of, ended ones too. A record is on its disk
        /// before the process starts, so what is not here has not run there, or its end is
        /// stored and the set asks for it no longer.
        pub executions: Vec<ExecState>,
        pub volumes: Vec<VolumeState>,
        pub gateways: Vec<GatewayState>,
        /// Live sign-ins of the node's set that a person ended at one of its gateways, each until
        /// the set holds it no more: the control plane then ends it at every other gateway too.
        pub signed_out: Vec<Id>,
        /// A line for each run of backups that the set asks for, until the set asks no more.
        pub backups: Vec<BackupState>,
        /// Only when they changed since the hello or the last report that had them.
        pub facts: Option<Facts>,
    }
}

wire! {
    /// One execution of an instance, named by the node that started it.
    #[derive(Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
    pub struct ExecId(pub Id);
}

wire! {
    pub struct ExecState {
        pub id: ExecId,
        pub instance: Id,
        pub generation: u64,
        /// The manifest the image reference came to, once known.
        pub image: Option<Hash>,
        /// The `runsc` that started it ([`Runtime::id`]). None: nothing did yet, or it is not known.
        pub runtime: Option<Hash>,
        /// How long it has been in this phase, on the node's clock.
        pub for_ms: u64,
        pub phase: Phase,
    }
}

wire! {
    pub enum Phase {
        Fetching,
        Starting,
        Running { readiness: Readiness, memory: MemoryUse },
        Stopping,
        /// Its process ran and ended; how is in its `End`. Reported until the node may forget it
        /// ([`record_may_go`]), so that a job which is done is not taken for one that never ran.
        Ended,
        /// It did not start, and is tried again.
        Failed(Fault),
    }
}

wire! {
    #[derive(PartialEq, Eq)]
    pub enum Readiness {
        /// Every declared port has answered for this long.
        Ready { for_ms: u64 },
        /// These have not. None named: none was tried yet.
        NotReady { ports: Vec<PortState> },
    }
}

wire! {
    /// A declared port that does not answer other instances.
    #[derive(PartialEq, Eq)]
    pub struct PortState {
        pub port: NonZeroU16,
        pub answers: Answers,
    }
}

wire! {
    /// Where such a port does accept a connection.
    #[derive(Copy, PartialEq, Eq)]
    pub enum Answers {
        Nowhere,
        /// Only on IPv4, which no other instance can reach (R0110).
        OnlyIpv4,
    }
}

wire! {
    #[derive(PartialEq, Eq)]
    pub struct MemoryUse {
        pub used: u64,
        pub peak: u64,
        /// Processes the kernel ended for memory while the main one went on.
        pub killed: u32,
    }
}

wire! {
    /// How an execution's main process ended, from its supervisor's record on the node's disk. A
    /// node keeps the newest 20 of an instance.
    pub struct End {
        pub id: ExecId,
        pub instance: Id,
        pub generation: u64,
        pub exit: Exit,
        /// When, by the node's own clock, in milliseconds since 1970, UTC. Shown to a person;
        /// nothing is decided by it, since that clock may be wrong.
        pub ended_at_ms: i64,
        pub ran_ms: u64,
        pub was_ready: bool,
        /// The kernel ended a process of it for memory.
        pub out_of_memory: bool,
        /// A process of it could not start, since it had as many as it may.
        pub process_limit: bool,
        pub memory_peak: u64,
        pub last_output: Bytes<0, 4096>,
        /// How many ends of this instance just before this one the node did not keep.
        pub not_kept: u32,
    }
}

/// Whether a node may remove the record of an execution that has ended: its end is `stored`, and
/// the set the node has applied asks no longer for that instance at that generation. With no set
/// yet it may not. A record that went sooner would leave an agent that starts again with a job
/// to run and nothing to say that it ran.
pub fn record_may_go(instance: Id, generation: u64, stored: bool, set: Option<&BTreeMap<ItemId, Item>>) -> bool {
    let Some(set) = set else { return false };
    let asked = matches!(set.get(&ItemId::Instance(instance)), Some(Item::Instance(i)) if i.generation == generation);
    stored && !asked
}

wire! {
    #[derive(Copy, PartialEq, Eq)]
    pub enum Exit {
        Code(u8),
        Signal(u8),
        /// The supervisor was lost with the status, as in a power cut; or the machine's drain ended
        /// it, and the status says nothing of the application.
        Lost,
    }
}

wire! {
    pub struct VolumeState {
        pub volume: Id,
        pub phase: VolumePhase,
    }
}

wire! {
    /// What the node knows of a volume's data. A report has a line for each volume that the set
    /// names, and for each that is here with this cluster's label. No line, like no item, says
    /// nothing: only `Gone` says that the data is not here any more.
    pub enum VolumePhase {
        /// Nothing can be said yet: its volume group is not here, as after a boot, or the node is
        /// not done with what the set asks for.
        NotReady,
        /// It is being made from what its item names, and no instance is given it. So many of so many
        /// bytes are here. `why`: the last try came to this, and there is another.
        Making { done: u64, of: u64, why: Option<Fault> },
        /// Its data is here.
        Made,
        /// And an instance has it.
        Mounted,
        /// Set aside, with all it holds.
        Aside,
        /// Its volume group is here, and nothing of the volume is in it. Only of one that is asked
        /// for as `Aside` or `Gone`: one that should be here is `VolumeMissing`.
        Gone,
        Failed(Fault),
    }
}

wire! {
    pub struct BackupState {
        pub run: Id,
        pub phase: BackupPhase,
    }
}

wire! {
    pub enum BackupPhase {
        /// It has begun, or waits for another run here.
        Running,
        Ended {
            /// From when the node first saw the order until just before the first volume was frozen, on
            /// the clock that counts since its boot. All that was synced by then is in the run.
            after_ms: u64,
            /// How long the volumes were frozen.
            frozen_ms: u64,
            members: AtMost<MemberEnd, MAX_MEMBERS>,
        },
        /// The whole run, with nothing to say of any one member.
        Failed(Fault),
    }
}

wire! {
    /// Said by the volume's identity and never by its place in the order: a backup under another
    /// volume's name would be restored as that one's data.
    pub struct MemberEnd {
        pub volume: Id,
        pub end: BackupEnd,
    }
}

wire! {
    pub enum BackupEnd {
        /// It is at the target, and a second program found it whole there.
        Good {
            /// Its identifier at the target.
            backup: Hash,
            /// What the volume held.
            bytes: u64,
            /// What of that the target did not have yet.
            sent: u64,
            /// Which part of the repository's data was read back.
            read: Option<Part>,
        },
        Failed(Fault),
    }
}

wire! {
    /// The packs of a repository in `of` parts, by their first byte, and the `n`th of them. Both are
    /// from 1 to 256.
    #[derive(Copy, PartialEq, Eq)]
    pub struct Part {
        pub n: NonZeroU16,
        pub of: NonZeroU16,
    }
}

wire! {
    pub struct GatewayState {
        pub gateway: Id,
        pub phase: GatewayPhase,
    }
}

wire! {
    pub enum GatewayPhase {
        Serving,
        Failed(Fault),
    }
}

// ---- What went wrong, as a code with its figures. The control plane makes the words. ----

wire! {
    pub struct Fault {
        pub reason: Reason,
        pub detail: Option<Detail>,
    }
}

impl Fault {
    /// A failure with no code of its own, and what is known of it.
    pub fn internal(detail: &str) -> Fault {
        Fault { reason: Reason::Internal, detail: Some(Detail::new(detail)) }
    }

    /// The answer of a function whose signature is here before its body.
    pub fn not_built() -> Fault {
        Fault::internal("declared, not built (P0525)")
    }
}

wire! {
    #[derive(PartialEq, Eq)]
    pub enum Reason {
        ImageNotFound,
        ImageAuth,
        ImageUnreachable,
        ImageDigest { want: Hash, got: Hash },
        ImageForm { what: ImageForm },
        NoRoom { of: Room, need: u64, free: u64 },
        /// A user past 65535 in an instance with a volume or a secret's file, whose owners a
        /// sandbox's range must hold.
        UserRange { uid: u32 },
        /// A name the image does not hold.
        UserUnknown,
        /// It was made here, and is not here.
        VolumeMissing { volume: Id },
        /// What is there under the volume's name is not the volume, or is another store's volume of
        /// that name. Nothing is made beside it.
        VolumeForeign { volume: Id },
        /// The volume group has not that much free, so it was not made.
        VolumeNoRoom { volume: Id, need: u64, free: u64 },
        /// Something still has it open: what cannot be given back of an execution that is over. No
        /// other gets it until that has gone. A restart of the machine ends it.
        VolumeHeld { volume: Id },
        /// It is here, and its file system has recorded an error, cannot be mounted, or is not the
        /// one that was made for it. Nothing repairs it unasked, since a repair can throw data away.
        VolumeFailed { volume: Id },
        SecretMissing { secret: Id, version: u64 },
        /// The declared file at this path inside the instance has other bytes than declared.
        FileDigest { path: String },
        PathToPeer { node: Id },
        /// Of a gateway: the node does not hold its address. It holds these.
        AddressMissing { addresses: Vec<IpAddr> },
        /// Of a gateway: another program listens on this port of its address.
        PortTaken { port: NonZeroU16 },
        /// The identity provider was asked and said no.
        ProviderRefused,
        ProviderUnreachable,
        Tool { tool: Tool, exit: i32 },
        Internal,
        /// It asks for what this node's release cannot do. Nothing was done.
        NotDelivered,
        /// The backup target gave no answer.
        TargetUnreachable,
        /// It answered, and does not take the login or what was sent.
        TargetRefused,
        /// The target lacks the newest good backup that the order names, or its repository, or this key
        /// does not open that. Nothing was made or written there.
        HistoryGone { volume: Id },
        /// The snapshot ran full before all of it was sent.
        SnapshotFull { volume: Id },
        /// The volumes could not be held still together, so there is no one instant.
        NotFrozen,
        /// It was stopped on the way, as by a restart of the agent.
        Cut,
        /// Something in the volume could not be read.
        Unreadable { volume: Id },
        /// What the target has of it was read back, and is not whole.
        CheckFailed { volume: Id },
        /// It took longer than it may.
        TimeOver,
    }
}

wire! {
    /// The part of an image that is not what it must be.
    #[derive(Copy, PartialEq, Eq)]
    pub enum ImageForm {
        Manifest,
        Config,
        Layer,
        /// It has none for this node's processor.
        Platform,
        /// More bytes or more entries than an image may have.
        Size,
    }
}

wire! {
    #[derive(Copy, PartialEq, Eq)]
    pub enum Room {
        Memory,
        Disk,
    }
}

wire! {
    /// A program the node runs and did not write.
    #[derive(Copy, PartialEq, Eq)]
    pub enum Tool {
        Runsc,
        Ip,
        Nft,
        Lvm,
        MkfsErofs,
        MkfsExt4,
        Mount,
        Restic,
        Fsfreeze,
    }
}

// ---- To the node. ----

wire! {
    #[expect(clippy::large_enum_variant, reason = "one is held at a time, and a set is mostly instances")]
    pub enum ToNode {
        /// Opens a change of the set to `version`. `from` is the version it changes, or null for
        /// a whole set, as a session's first is. A node at another version than `from` closes the
        /// connection and gets a whole one. Nothing is acted on before `SetEnd` agrees.
        SetBegin { version: u64, from: Option<u64> },
        Put(Item),
        Drop(ItemId),
        /// `digest` is the SHA-256 of `set_transcript` over the whole set.
        SetEnd { version: u64, digest: Hash },
        /// The decisions that hold these ends have committed, or nothing is left to hold them.
        /// The node sends them no more. Their records go later ([`record_may_go`]).
        EndsStored(Vec<ExecId>),
        Ping(u64),
        /// Asks for part of an execution's output, sent on a bulk connection that names `ask`.
        OutputWanted { ask: u64, exec: ExecId, from: OutputFrom, most: UpTo<MAX_CONTENT> },
        /// Answers the `Exchange` with this number.
        Exchanged { ask: u64, said: Exchanged },
        /// The session is over, for this reason.
        Refused(Refusal),
    }
}

wire! {
    pub enum Exchanged {
        /// The sign-in that was made. Who it is of comes with its `LiveSignIn` and by no other way, so
        /// that one mechanism ends them all; that item may come before this or after it.
        In(Id),
        No(Fault),
    }
}

wire! {
    #[derive(Copy, PartialEq, Eq)]
    pub enum OutputFrom {
        /// The last bytes there are.
        End,
        /// From this position, counted from the execution's first byte.
        Byte(u64),
    }
}

wire! {
    /// One thing a node should have. What there is more of as the cluster grows is an item each,
    /// so that every item fits a frame.
    #[expect(clippy::large_enum_variant, reason = "one is held at a time, and a set is mostly instances")]
    pub enum Item {
        Instance(Instance),
        Volume(Volume),
        SecretVersion(SecretVersion),
        Gateway(Gateway),
        Route(Route),
        Certificate(Certificate),
        SignIn(SignIn),
        LiveSignIn(LiveSignIn),
        Call(Call),
        Backup(Backup),
    }
}

wire! {
    /// An item's name in the set. It says the kind, so nothing is dropped as another kind.
    #[derive(Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
    pub enum ItemId {
        Instance(Id),
        Volume(Id),
        /// Two versions of one secret may be on a node at once.
        SecretVersion { secret: Id, version: u64 },
        Gateway(Id),
        Route(Id),
        Certificate(Id),
        /// The sign-in of the gateway with this identity.
        SignIn(Id),
        LiveSignIn(Id),
        /// What one instance may reach of one workload.
        Call { caller: Id, callee: Id },
        /// The run with this identity.
        Backup(Id),
    }
}

impl Item {
    pub fn id(&self) -> ItemId {
        match self {
            Item::Instance(i) => ItemId::Instance(i.id),
            Item::Volume(v) => ItemId::Volume(v.id),
            Item::SecretVersion(s) => ItemId::SecretVersion { secret: s.secret, version: s.version },
            Item::Gateway(g) => ItemId::Gateway(g.id),
            Item::Route(r) => ItemId::Route(r.id),
            Item::Certificate(c) => ItemId::Certificate(c.id),
            Item::SignIn(s) => ItemId::SignIn(s.gateway),
            Item::LiveSignIn(l) => ItemId::LiveSignIn(l.id),
            Item::Call(c) => ItemId::Call { caller: c.caller, callee: c.callee },
            Item::Backup(b) => ItemId::Backup(b.run),
        }
    }

    /// Its JSON, as `Put` carries it: the bytes a set's digest names by their hash. They hold what
    /// the item holds, a secret's value too.
    pub fn json(&self) -> Result<Vec<u8>, FrameError> {
        serde_json::to_vec(self).map_err(|e| FrameError::form(&e))
    }
}

/// The bytes a set's digest is taken over: the JSON of every item's name and the SHA-256 of
/// [`Item::json`], in the order of the names. So two ends that agree have the same contents, and
/// not only the same names.
pub fn set_transcript(items: &BTreeMap<ItemId, Hash>) -> Result<Vec<u8>, FrameError> {
    serde_json::to_vec(&items.iter().collect::<Vec<_>>()).map_err(|e| FrameError::form(&e))
}

wire! {
    /// One instance at one generation. A change of anything in it but `stop_grace_ms`, `outside`,
    /// `private` and `login`, which hold at once, comes with another generation.
    pub struct Instance {
        pub id: Id,
        /// What a tenant's instances on one node share is counted by this.
        pub tenant: Id,
        pub workload: Id,
        pub generation: u64,
        pub image: Image,
        /// Whether its registry may be at a private address: the root lists one at or above the
        /// image. If not, no connection is made to such an address, and the fault does not say so.
        pub private: bool,
        /// With what the image is asked for at its registry. None: with no login. Another one
        /// restarts nothing.
        pub login: Option<RegistryLogin>,
        /// Empty: the image's own.
        pub command: Vec<String>,
        /// Set over the image's own, in this order.
        pub env: Vec<Variable>,
        /// None: the image's own.
        pub user: Option<User>,
        pub ports: Vec<Port>,
        /// What its application may use. A folder in memory has a quarter of it.
        pub memory: u64,
        /// The most that its sandbox may take of the node's memory, with all that runs in it.
        pub limit: u64,
        /// The most its root may hold over the image's files.
        pub root_bytes: u64,
        /// Folders in memory, empty at each start, of the user it starts as. Each path is
        /// absolute.
        pub scratch: Vec<String>,
        pub mounts: Vec<MountAt>,
        pub files: Vec<FileAt>,
        pub secrets: Vec<SecretAt>,
        pub outside: Vec<Outside>,
        pub address: Ipv6Addr,
        pub isolation: Isolation,
        pub lifecycle: Lifecycle,
        pub stop_grace_ms: u32,
    }
}

wire! {
    /// Something that can be run, by its digest or by a name that comes to one.
    #[derive(PartialEq, Eq)]
    pub enum Image {
        Oci { repository: String, at: At },
    }
}

wire! {
    #[derive(PartialEq, Eq)]
    pub enum At {
        Tag(String),
        /// An index, a Docker manifest list or one manifest.
        Digest(Hash),
    }
}

wire! {
    /// A user of a registry, and where the password is: a field of an item `SecretVersion`.
    #[derive(PartialEq, Eq)]
    pub struct RegistryLogin {
        pub user: String,
        pub secret: Id,
        pub version: u64,
        pub field: String,
    }
}

wire! {
    #[derive(PartialEq, Eq)]
    pub struct Variable {
        pub name: String,
        pub value: String,
    }
}

wire! {
    /// The numbers the application sees. A sandbox's range holds 0 to 65535; an image may start as
    /// a higher one, which the node runs or answers with `UserRange`.
    #[derive(Copy, PartialEq, Eq)]
    pub struct User {
        pub uid: UpTo<MAX_USER>,
        pub gid: UpTo<MAX_USER>,
    }
}

wire! {
    /// A port the instance answers on.
    #[derive(Copy, PartialEq, Eq)]
    pub struct Port {
        pub port: NonZeroU16,
        /// The application answers on IPv4 alone, so the node passes connections on to it there.
        pub ipv4: bool,
    }
}

wire! {
    /// Where a volume is inside an instance. The volume is an item of its own.
    #[derive(PartialEq, Eq)]
    pub struct MountAt {
        pub volume: Id,
        pub path: String,
    }
}

wire! {
    /// A declared file. Its content is asked for with `BulkAsk::File`.
    #[derive(PartialEq, Eq)]
    pub struct FileAt {
        pub path: String,
        pub mode: UpTo<0o777>,
        /// None: the user the instance starts as.
        pub owner: Option<UpTo<MAX_USER>>,
        pub sha256: Hash,
        pub bytes: u32,
    }
}

wire! {
    /// A secret an instance reads. Its value is in the item `SecretVersion`.
    #[derive(PartialEq, Eq)]
    pub struct SecretAt {
        pub secret: Id,
        pub version: u64,
        /// None: the whole secret, a folder with a file for each field.
        pub field: Option<String>,
        pub to: SecretTo,
    }
}

wire! {
    #[derive(PartialEq, Eq)]
    pub enum SecretTo {
        File {
            path: String,
            mode: UpTo<0o777>,
            /// None: the user the instance starts as.
            owner: Option<UpTo<MAX_USER>>,
        },
        /// An environment variable of this name.
        Variable(String),
    }
}

wire! {
    /// Something outside the cluster that an instance may reach, on one TCP port.
    #[derive(PartialEq, Eq)]
    pub struct Outside {
        pub to: Reach,
        pub port: NonZeroU16,
    }
}

wire! {
    #[derive(PartialEq, Eq)]
    pub enum Reach {
        /// The addresses this name has when the instance looks it up.
        Name(Host),
        /// The addresses that share the first `length` bits.
        Ipv4 { address: Ipv4Addr, length: UpTo<32> },
        /// Every public address.
        Internet,
    }
}

wire! {
    /// What one instance on this node may reach of one workload. An item for each such pair,
    /// since the callers of a workload grow with the cluster. A change of it restarts nothing.
    pub struct Call {
        /// The instance.
        pub caller: Id,
        /// The workload.
        pub callee: Id,
        /// What the caller knows the workload by.
        pub name: Host,
        pub ports: Vec<NonZeroU16>,
        /// None: it is placed nowhere now.
        pub at: Vec<Callee>,
    }
}

wire! {
    #[derive(Copy, PartialEq, Eq)]
    pub struct Callee {
        pub instance: Id,
        pub address: Ipv6Addr,
    }
}

/// The highest user or group number a signed 32-bit reader takes.
pub const MAX_USER: u32 = 2_147_483_647;

wire! {
    #[derive(Copy, PartialEq, Eq)]
    pub enum Lifecycle {
        /// Started again when it ends.
        Service,
        /// Done when it ends with 0.
        Job,
    }
}

wire! {
    /// A volume that is, or was, fixed on this node. Of one that no item names, nothing is asked:
    /// what is here of it stays as it is.
    pub struct Volume {
        pub id: Id,
        /// Its tenant's path and its name, `root/home/db`, for its label on the node: by that a store
        /// that starts anew knows it, and a person.
        pub name: String,
        pub class: VolumeClass,
        pub bytes: u64,
        /// This node has reported the volume made, and the store has that. If its data is not there,
        /// that is `VolumeMissing`, and the node makes no empty one in its place. Until then no
        /// instance is given it.
        pub existing: bool,
        pub want: Want,
        /// What its data is to be made from. Only while it is not made, and only for a node that
        /// delivers `Restores`; to any other the volume is not sent. None: a new one is empty. A node
        /// that cannot make it so makes nothing, and says `NotDelivered`.
        pub from: Option<MadeFrom>,
    }
}

wire! {
    pub enum MadeFrom {
        /// The backup with this identifier at the target.
        Backup { repository: Repository, key: RepositoryKey, target: Target, backup: Hash },
        /// The volume that had this identity and was set aside here. It becomes this one, and nothing
        /// is copied.
        Copy { volume: Id },
    }
}

wire! {
    /// One run of backups: volumes of one tenant that are on this node, all at one instant or not at
    /// all. The set holds it until the store has its end. One that leaves the set before is stopped, and
    /// its snapshots go.
    pub struct Backup {
        pub run: Id,
        /// The runs of a node take turns by this.
        pub tenant: Id,
        /// By the control plane's clock, in milliseconds since 1970, UTC. The run's instant is counted
        /// from this, so that a wrong clock on a node changes nothing.
        pub ordered_at_ms: i64,
        pub target: Target,
        pub members: AtMost<Member, MAX_MEMBERS>,
    }
}

/// The most volumes of one run.
pub const MAX_MEMBERS: usize = 32;

wire! {
    /// Where backups are, and the login there. A server of restic's REST protocol.
    pub struct Target {
        pub address: Url,
        pub user: String,
        pub password: Secret<1, 4096>,
        /// The authorities to trust there, as PEM. None: those that the machine trusts.
        pub ca: Option<String>,
    }
}

wire! {
    pub struct Member {
        pub volume: Id,
        pub repository: Repository,
        pub key: RepositoryKey,
        /// The identifier of the newest good backup that the store knows at this target. With it the node
        /// never makes a repository: one that is missing, that this key does not open or that lacks this
        /// backup ends the member as `HistoryGone`. None: there is none yet, and a missing repository is
        /// made.
        pub newest: Option<Hash>,
        /// What of the repository's data is read back. None: nothing but its lists.
        pub read: Option<Part>,
    }
}

wire! {
    /// What the store asks of a volume's data.
    #[derive(Copy, PartialEq, Eq)]
    pub enum Want {
        /// Ready for an instance: made if it never was, and taken back if it was set aside.
        Here,
        /// The volume is deleted: set aside, with all it holds.
        Aside,
        /// The time of what was set aside is over: removed. Nothing but a copy that was set aside is.
        Gone,
    }
}

wire! {
    #[derive(Copy, PartialEq, Eq)]
    pub enum VolumeClass {
        /// On this node's own disk.
        Pinned,
    }
}

wire! {
    /// One version of a secret, sent only to a node that runs something that reads it.
    pub struct SecretVersion {
        pub secret: Id,
        pub version: u64,
        pub fields: Vec<SecretField>,
    }
}

wire! {
    pub struct SecretField {
        pub name: String,
        pub value: Secret<0, 65536>,
    }
}

wire! {
    pub struct Gateway {
        pub id: Id,
        /// It listens here, on 443 and, to send people to 443, on 80.
        pub address: IpAddr,
        /// The root of the cluster's own authority for routes, as DER, which it gives to anyone on port
        /// 80. None: no domain here has its certificates from the cluster.
        pub root: Option<Bytes<1, 8192>>,
    }
}

wire! {
    pub struct Route {
        pub id: Id,
        pub gateway: Id,
        pub host: Host,
        pub who: Who,
        /// None while none is issued. The gateway then serves nothing for the name, and never
        /// without TLS.
        pub certificate: Option<Id>,
        pub port: NonZeroU16,
        pub backends: Vec<Backend>,
    }
}

wire! {
    /// Who a route lets in.
    #[derive(PartialEq, Eq)]
    pub enum Who {
        Public,
        /// Anyone who is signed in.
        SignedIn,
        /// Someone signed in who is in one of these. None named: no one.
        Groups(Vec<String>),
        /// These persons. None named: no one.
        Members(Vec<Id>),
    }
}

impl Who {
    /// Whether it lets in whoever this sign-in is of, or, with `None`, someone who is not signed in.
    pub fn lets_in(&self, signed_in: Option<&LiveSignIn>) -> bool {
        match (self, signed_in) {
            (Who::Public, _) | (Who::SignedIn, Some(_)) => true,
            (Who::SignedIn | Who::Groups(_) | Who::Members(_), None) => false,
            (Who::Groups(named), Some(l)) => l.groups.iter().any(|g| named.contains(g)),
            (Who::Members(named), Some(l)) => l.person.is_some_and(|p| named.contains(&p)),
        }
    }
}

wire! {
    #[derive(PartialEq, Eq)]
    pub struct Backend {
        pub instance: Id,
        pub address: Ipv6Addr,
    }
}

wire! {
    pub struct Certificate {
        pub id: Id,
        /// The certificate, then those that signed it, each as DER.
        pub chain: Vec<Bytes<1, 65536>>,
        /// As PKCS #8 DER.
        pub key: Secret<1, 8192>,
    }
}

wire! {
    /// How a gateway signs people in. It always shows a code, which someone with a token admits: then
    /// there is a `LiveSignIn` with that code.
    pub struct SignIn {
        pub gateway: Id,
        pub host: Host,
        pub certificate: Option<Id>,
        /// Newest first: the gateway signs its cookies with the first and takes any.
        pub keys: Vec<SignInKey>,
        /// The other way in, beside the code. None: no provider is declared, or it was never read.
        pub provider: Option<Provider>,
    }
}

wire! {
    pub struct SignInKey {
        pub version: u64,
        pub key: Secret<32, 32>,
    }
}

wire! {
    /// What a gateway needs to send a browser to an identity provider and take it back. No client
    /// secret is in it: the control plane exchanges the code ([`Exchange`]).
    pub struct Provider {
        pub id: Id,
        pub authorize: Url,
        /// The client's ID at the provider.
        pub client: String,
        pub scopes: Vec<String>,
        /// Whether the provider says that it checks a PKCE challenge. One is sent in any case.
        pub pkce: bool,
        /// Where a browser goes to end its sign-in at the provider too.
        pub end_session: Option<Url>,
    }
}

wire! {
    /// A browser that someone with a token admitted, or that came back from an identity provider, and
    /// that has not been signed out. It is sent to every gateway that signs people in, since one
    /// sign-in is good at all of them.
    pub struct LiveSignIn {
        pub id: Id,
        /// None: the store knows no such person. A route for members then stays shut.
        pub person: Option<Id>,
        /// For the header the gateway passes on.
        pub name: String,
        /// Whose word it is. None: the cluster's own, of `person`.
        pub vouched: Option<Vouched>,
        /// As the provider said them at this sign-in.
        pub groups: Vec<String>,
        /// Milliseconds since 1970, UTC.
        pub ends_ms: i64,
        /// None: it was made by no code. The gateway that asked was told its identity.
        pub code: Option<Admitted>,
    }
}

wire! {
    /// A provider's own name for someone. It is unique at that issuer alone, so an application is
    /// given both, and never one for the other's.
    #[derive(PartialEq, Eq)]
    pub struct Vouched {
        pub issuer: String,
        pub subject: String,
    }
}

wire! {
    /// The code that someone admitted. Whoever admits one does not say which gateway showed it, and
    /// only that one can match it.
    pub struct Admitted {
        /// What the browser was shown.
        pub code: Secret<8, 8>,
        /// When it opens nothing any more, soon after it was admitted, so that a guessed one can
        /// match only the newest sign-ins. Milliseconds since 1970, UTC.
        pub ends_ms: i64,
    }
}

// ---- The bulk connection. ----

wire! {
    /// Its first frame. `mac` is the HMAC-SHA-384 of the bulk connection's own exporter under
    /// the session's `bulk_key`, so neither can be used on another connection.
    pub struct BulkOpen {
        pub session: SessionNo,
        pub mac: Bytes<48, 48>,
    }
}

wire! {
    /// What the node does next on it, one after another.
    pub enum BulkAsk {
        /// Asks for a declared file's content. A `BulkAnswer` follows, then the content's bytes.
        File { sha256: Hash },
        /// Answers `OutputWanted`: the bytes follow this frame.
        Output {
            ask: u64,
            /// The position of the first byte that follows.
            from: u64,
            /// Whether the execution has ended, so that no more will come after these.
            ended: bool,
            content: Content,
        },
    }
}

wire! {
    pub enum BulkAnswer {
        Content(Content),
        /// No instance placed on this node declares it.
        NotYours,
    }
}

wire! {
    /// The raw bytes after a frame.
    #[derive(PartialEq, Eq)]
    pub struct Content {
        pub bytes: UpTo<MAX_CONTENT>,
        pub sha256: Hash,
    }
}

/// The most bytes that follow one frame.
pub const MAX_CONTENT: u32 = 1 << 20;

// ---- The description. ----

/// Everything two ends of this version must agree on. `pins/node-1.txt` is this text.
pub fn description() -> String {
    let mut all = Definitions::default();
    Join::define(&mut all);
    Hello::define(&mut all);
    Opening::define(&mut all);
    ToControl::define(&mut all);
    ToNode::define(&mut all);
    BulkOpen::define(&mut all);
    BulkAsk::define(&mut all);
    BulkAnswer::define(&mut all);
    format!(
        "\
The node protocol, version {PROTOCOL}. Written by the build: cargo run -p ng-nodeproto --example describe

names: link {link}, bulk {bulk}
frame: 4 bytes of length, most significant first, then as many bytes of JSON, at most {MAX_FRAME}, a Hello and a BulkOpen at most {MAX_UNPROVEN}
JSON: no white space, every field in the order below, an enum as {{\"Name\":value}} or \"Name\"
file: Join, which a person carries to the machine
link: the node sends Hello, the control plane Opening; then ToControl, a Report first, and ToNode
bulk: the node sends BulkOpen; then a BulkAsk at a time, each with its answer and its bytes, at most {MAX_CONTENT}
exporter: 32 bytes, label EXPORTER-Channel-Binding, no context
proof: ECDSA P-384 with SHA-384, over {PROOF_CONTEXT:?}, the exporter, the JSON of HelloBody
bulk proof: HMAC-SHA-384 under Welcome.bulk_key, over the exporter
set digest: SHA-256 of the JSON of [[ItemId, SHA-256 of the Item's JSON], ...], by ItemId's variants in the order below, then their values

{all}",
        link = String::from_utf8_lossy(crate::LINK),
        bulk = String::from_utf8_lossy(crate::BULK),
        all = all.text(),
    )
}
