//! The resolver: answers instances' questions for the names outside the cluster that each declares.
//!
//! An instance is known by the address it asks from, which the node's rules hold it to. A name it does
//! not declare does not exist for it, and one it declares has IPv4 addresses and nothing else. The
//! addresses come from the machine's own name servers. Before an answer goes out, the agent opens
//! them to that instance, and may leave some out: a name's owner chooses what it points at.
//!
//! An answer holds for as long as its records say, within [`HOLDS_AT_LEAST`] and [`HOLDS_AT_MOST`]. Until
//! then the same name is asked of no server again for this instance and the agent is asked nothing, so an
//! instance that asks without end costs the time of this program alone. Of that it has a part: the node's
//! rules count its datagrams, and this program what it asks over connections. What is known is known for
//! one instance: the time an answer takes tells it of no other that asked.
//!
//! With no agent, what is known is answered, and what is new waits for the next one.

use crate::agent::{next, write_all};
use crate::confine::{Asks, confine};
use hickory_proto::op::{Edns, Message, MessageType, OpCode, Query, ResponseCode};
use hickory_proto::rr::rdata::A;
use hickory_proto::rr::{Name, RData, Record, RecordType};
use ng_model::Id;
use ng_nodeproto::bounded::Host;
use ng_nodeproto::frame::{Decoder, MAX_FRAME, decode, encode};
use ng_nodeproto::local::{FromResolver, Lookups, ToResolver};
use rustix::net::sockopt;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::io;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::os::fd::OwnedFd;
use std::path::Path;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream, UdpSocket, UnixStream};
use tokio::sync::{mpsc, oneshot};
use tokio::task::JoinHandle;
use tokio::time::{Instant, sleep, timeout};

const FILES: u64 = 512;
const HOLDS_AT_LEAST: Duration = Duration::from_secs(30);
const HOLDS_AT_MOST: Duration = Duration::from_secs(3600);
/// A name that no server knows, or that has no address, is asked for again after this.
const NOTHING_HOLDS: Duration = Duration::from_secs(5);
/// The most addresses of a name.
const ADDRESSES: usize = 16;
/// A server has so long, and each is asked so often.
const SERVER_WITHIN: Duration = Duration::from_millis(1500);
const ROUNDS: usize = 2;
/// The agent has so long to open what a name was looked up as.
const AGENT_WITHIN: Duration = Duration::from_secs(5);
const AGAIN: Duration = Duration::from_millis(200);
/// The questions to the agent that are held for it. One more waits, for as long as any does.
const FOR_THE_AGENT: usize = 64;
/// Of one instance, the questions that wait at a time, and the connections.
const WAITING_EACH: usize = 64;
const CONNECTIONS_EACH: usize = 8;
/// Over its connections an instance may ask as often as the node's rules let it with datagrams: 100
/// times a second, and 200 times at once. What comes sooner waits.
const ASKS_EACH: Duration = Duration::from_millis(10);
const ASKS_AT_ONCE: Duration = Duration::from_secs(2);
/// A connection with no question on it is closed after this long.
const QUIET: Duration = Duration::from_secs(10);
/// The longest datagram, and what a client that names no size takes.
const DATAGRAM: usize = 1232;
const DATAGRAM_PLAIN: usize = 512;
const LONGEST_QUESTION: usize = 4096;

/// A name's addresses until then, or none.
#[derive(Clone)]
struct Found {
    addresses: Vec<Ipv4Addr>,
    exists: bool,
    until: Instant,
}

/// What a name was last looked up as. Locked while it is asked for, so that it is asked for once.
type Known = Arc<tokio::sync::Mutex<Option<Found>>>;

#[derive(Default)]
struct Table {
    servers: Vec<SocketAddr>,
    names: HashMap<Ipv6Addr, (Id, HashSet<Host>)>,
    known: HashMap<(Id, Host), Known>,
    /// What each instance may be told of a name.
    told: HashMap<(Id, Host), Found>,
    /// The questions to the agent that have no answer yet.
    waiting: HashMap<u64, oneshot::Sender<Option<Vec<Ipv4Addr>>>>,
    asks: u64,
    /// By who asks: questions and connections now.
    busy: HashMap<IpAddr, (usize, usize)>,
    /// By who asks over connections: when all it asked is paid for, at one each [`ASKS_EACH`].
    paid: HashMap<IpAddr, Instant>,
}

struct Shared {
    table: Mutex<Table>,
    /// To the agent.
    out: mpsc::Sender<FromResolver>,
}

/// A question to the agent, for as long as somebody waits for its answer.
struct Waits<'a> {
    shared: &'a Shared,
    ask: u64,
}

impl Drop for Waits<'_> {
    fn drop(&mut self) {
        self.shared.table().waiting.remove(&self.ask);
    }
}

/// One of the questions, or of the connections, that an instance has a bounded number of.
struct Turn {
    shared: Arc<Shared>,
    from: IpAddr,
    connection: bool,
}

impl Drop for Turn {
    fn drop(&mut self) {
        let mut t = self.shared.table();
        if let Some(busy) = t.busy.get_mut(&self.from) {
            *(if self.connection { &mut busy.1 } else { &mut busy.0 }) -= 1;
            if *busy == (0, 0) {
                t.busy.remove(&self.from);
            }
        }
    }
}

/// Serves until it is ended.
pub fn run(socket: &Path) -> Result<(), String> {
    confine(FILES, Asks::Servers)?;
    eprintln!("ng-edge: resolver, confined");
    let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().map_err(|e| format!("its thread: {e}"))?;
    runtime.block_on(async {
        let (out, mut asked) = mpsc::channel(FOR_THE_AGENT);
        let shared = Arc::new(Shared { table: Mutex::default(), out });
        let (mut serving, mut last): (Vec<JoinHandle<()>>, _) = (Vec::new(), String::new());
        loop {
            let why = match UnixStream::connect(socket).await {
                Ok(agent) => talk(&shared, &agent, &mut asked, &mut serving).await,
                Err(e) => e.to_string(),
            };
            if why != last {
                eprintln!("ng-edge: the agent's socket: {why}; what is known is answered, and it is dialed again");
                last = why;
            }
            sleep(AGAIN).await;
        }
    })
}

/// Follows one connection until it ends, and says why it did.
async fn talk(shared: &Arc<Shared>, agent: &UnixStream, asked: &mut mpsc::Receiver<FromResolver>, serving: &mut Vec<JoinHandle<()>>) -> String {
    let mut decoder = Decoder::new(MAX_FRAME);
    let (mut servers, mut names) = (Vec::new(), BTreeMap::<Id, Lookups>::new());
    let (mut came, mut given) = (Vec::new(), Vec::new());
    loop {
        tokio::select! {
            Some(ask) = asked.recv() => {
                // Nobody may wait for it any more, if no agent was here for a while.
                let FromResolver::Open { ask: number, .. } = &ask;
                if !shared.table().waiting.contains_key(number) {
                    continue;
                }
                let sent = match encode(&ask) {
                    Ok(frame) => write_all(agent, &frame).await,
                    Err(e) => return format!("a question cannot be sent: {e}"),
                };
                if let Err(e) = sent {
                    return e.to_string();
                }
            }
            frame = next(agent, &mut decoder, &mut came) => {
                let (frame, fds) = match frame {
                    Ok(came) => came,
                    Err(e) => return e,
                };
                match decode::<ToResolver>(&frame) {
                    Ok(ToResolver::Servers(all)) => {
                        servers = all;
                        if !fds.is_empty() {
                            given = fds;
                        }
                    }
                    Ok(_) if !fds.is_empty() => return "descriptors came with a message that has none".into(),
                    Ok(ToResolver::Put(l)) => drop(names.insert(l.instance, l)),
                    Ok(ToResolver::Drop(id)) => drop(names.remove(&id)),
                    Ok(ToResolver::Act) => {
                        shared.act(&servers, &names);
                        if !given.is_empty() {
                            serving.drain(..).for_each(|task| task.abort());
                            match listen(shared, std::mem::take(&mut given)) {
                                Ok(tasks) => serving.extend(tasks),
                                Err(e) => return format!("the sockets it was given: {e}"),
                            }
                        }
                    }
                    Ok(ToResolver::Opened { ask, addresses }) => {
                        if let Some(waits) = shared.table().waiting.remove(&ask) {
                            let _ = waits.send(addresses);
                        }
                    }
                    Err(e) => return e.to_string(),
                }
            }
        }
    }
}

/// Answers on the two sockets: datagrams, then connections.
fn listen(shared: &Arc<Shared>, fds: Vec<OwnedFd>) -> io::Result<[JoinHandle<()>; 2]> {
    let [udp, tcp]: [OwnedFd; 2] = fds.try_into().map_err(|_| io::Error::other("one came and not two"))?;
    if sockopt::socket_acceptconn(&udp)? || !sockopt::socket_acceptconn(&tcp)? {
        return Err(io::Error::other("the second listens and the first does not"));
    }
    let (udp, tcp) = (std::net::UdpSocket::from(udp), std::net::TcpListener::from(tcp));
    udp.set_nonblocking(true)?;
    tcp.set_nonblocking(true)?;
    let (udp, tcp) = (Arc::new(UdpSocket::from_std(udp)?), TcpListener::from_std(tcp)?);
    Ok([tokio::spawn(shared.clone().datagrams(udp)), tokio::spawn(shared.clone().connections(tcp))])
}

impl Shared {
    fn table(&self) -> MutexGuard<'_, Table> {
        self.table.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// From now on these names are answered, and no other.
    fn act(&self, servers: &[SocketAddr], names: &BTreeMap<Id, Lookups>) {
        let mut t = self.table();
        t.servers = servers.to_vec();
        t.names = names.values().map(|l| (l.address, (l.instance, l.names.iter().cloned().collect()))).collect();
        t.known.retain(|(id, name), _| names.get(id).is_some_and(|l| l.names.contains(name)));
        // What an instance may be told goes by all it declares.
        t.told.clear();
    }

    fn turn(self: &Arc<Self>, from: IpAddr, connection: bool) -> Option<Turn> {
        let mut t = self.table();
        let busy = t.busy.entry(from).or_default();
        let (count, most) = if connection { (&mut busy.1, CONNECTIONS_EACH) } else { (&mut busy.0, WAITING_EACH) };
        if *count >= most {
            return None;
        }
        *count += 1;
        Some(Turn { shared: self.clone(), from, connection })
    }

    /// How long this question waits, so that no instance asks more often than it may.
    fn waits(&self, from: IpAddr) -> Duration {
        let (mut t, now) = (self.table(), Instant::now());
        t.paid.retain(|_, at| *at > now);
        let paid = t.paid.entry(from).or_insert(now);
        *paid += ASKS_EACH;
        paid.saturating_duration_since(now).saturating_sub(ASKS_AT_ONCE)
    }

    async fn datagrams(self: Arc<Self>, socket: Arc<UdpSocket>) {
        let mut question = vec![0; LONGEST_QUESTION];
        loop {
            let (length, from) = match socket.recv_from(&mut question).await {
                Ok(got) => got,
                Err(e) => {
                    eprintln!("ng-edge: datagrams: {e}");
                    sleep(AGAIN).await;
                    continue;
                }
            };
            // One more than it may have waiting is dropped, and its sender asks again.
            let Some(turn) = self.turn(from.ip(), false) else { continue };
            let (shared, socket, question) = (self.clone(), socket.clone(), question[..length].to_vec());
            tokio::spawn(async move {
                if let Some(answer) = shared.answer(from.ip(), &question, true).await {
                    let _ = socket.send_to(&answer, from).await;
                }
                drop(turn);
            });
        }
    }

    async fn connections(self: Arc<Self>, listener: TcpListener) {
        loop {
            let (mut stream, from) = match listener.accept().await {
                Ok(got) => got,
                Err(e) => {
                    eprintln!("ng-edge: connections: {e}");
                    sleep(AGAIN).await;
                    continue;
                }
            };
            let Some(turn) = self.turn(from.ip(), true) else { continue };
            let shared = self.clone();
            tokio::spawn(async move {
                while let Ok(Ok(question)) = timeout(QUIET, read_one(&mut stream)).await {
                    sleep(shared.waits(from.ip())).await;
                    let Some(answer) = shared.answer(from.ip(), &question, false).await else { break };
                    if !matches!(timeout(QUIET, write_one(&mut stream, &answer)).await, Ok(Ok(()))) {
                        break;
                    }
                }
                drop(turn);
            });
        }
    }

    /// The answer to a question. None: it is none.
    async fn answer(&self, from: IpAddr, question: &[u8], datagram: bool) -> Option<Vec<u8>> {
        let asked = match Message::from_vec(question) {
            Ok(asked) if asked.metadata.message_type == MessageType::Query => asked,
            Ok(_) => return None,
            Err(_) => {
                let id = u16::from_be_bytes(question.get(..2)?.try_into().ok()?);
                return Message::error_msg(id, OpCode::Query, ResponseCode::FormErr).to_vec().ok();
            }
        };
        let mut reply = Message::response(asked.metadata.id, asked.metadata.op_code);
        reply.metadata.recursion_desired = asked.metadata.recursion_desired;
        reply.metadata.recursion_available = true;
        let mut takes = DATAGRAM_PLAIN;
        if let Some(edns) = &asked.edns {
            takes = usize::from(edns.max_payload()).clamp(DATAGRAM_PLAIN, DATAGRAM);
            let mut mine = Edns::new();
            mine.set_max_payload(DATAGRAM as u16);
            reply.set_edns(mine);
        }
        match asked.queries.as_slice() {
            _ if asked.metadata.op_code != OpCode::Query => reply.metadata.response_code = ResponseCode::NotImp,
            [one] => {
                reply.add_query(one.clone());
                match self.look_up(from, one).await {
                    Ok(found) => {
                        let left = u32::try_from(found.until.saturating_duration_since(Instant::now()).as_secs()).unwrap_or(0).max(1);
                        reply.add_answers(found.addresses.iter().map(|a| Record::from_rdata(one.name().clone(), left, RData::A(A(*a)))));
                        if !found.exists {
                            reply.metadata.response_code = ResponseCode::NXDomain;
                        }
                    }
                    Err(()) => reply.metadata.response_code = ResponseCode::ServFail,
                }
            }
            _ => reply.metadata.response_code = ResponseCode::FormErr,
        }
        let bytes = reply.to_vec().ok()?;
        // The client asks again over a connection.
        if datagram && bytes.len() > takes { reply.truncate().to_vec().ok() } else { Some(bytes) }
    }

    /// What this instance is told of this name.
    async fn look_up(&self, from: IpAddr, question: &Query) -> Result<Found, ()> {
        let nothing = |exists| Ok(Found { addresses: Vec::new(), exists, until: Instant::now() + NOTHING_HOLDS });
        let name = question.name().to_ascii().trim_end_matches('.').to_ascii_lowercase().parse::<Host>();
        let (instance, name, known) = {
            let mut t = self.table();
            let IpAddr::V6(from) = from else { return nothing(false) };
            let Some(((instance, declared), name)) = t.names.get(&from).zip(name.ok()) else { return nothing(false) };
            if !declared.contains(&name) {
                return nothing(false);
            }
            let instance = *instance;
            if question.query_type() != RecordType::A {
                return nothing(true);
            }
            if let Some(told) = t.told.get(&(instance, name.clone())).filter(|f| f.until > Instant::now()) {
                return Ok(told.clone());
            }
            let known = t.known.entry((instance, name.clone())).or_default().clone();
            (instance, name, known)
        };
        let found = self.ask_servers(&name, &known).await?;
        if found.addresses.is_empty() {
            return Ok(found);
        }
        let addresses = self.ask_agent(instance, &name, &found).await.ok_or(())?;
        let told = Found { exists: true, addresses, until: found.until };
        let mut t = self.table();
        // Unless it is declared no longer.
        if t.names.values().any(|(id, names)| *id == instance && names.contains(&name)) {
            t.told.insert((instance, name), told.clone());
        }
        Ok(told)
    }

    /// Has the agent open the addresses to the instance. Those that it may be told.
    async fn ask_agent(&self, instance: Id, name: &Host, found: &Found) -> Option<Vec<Ipv4Addr>> {
        let (answers, answer) = oneshot::channel();
        let waits = {
            let mut t = self.table();
            t.asks += 1;
            let ask = t.asks;
            t.waiting.insert(ask, answers);
            Waits { shared: self, ask }
        };
        let for_ms = u32::try_from(found.until.saturating_duration_since(Instant::now()).as_millis()).unwrap_or(0);
        let question = FromResolver::Open { ask: waits.ask, instance, name: name.clone(), addresses: found.addresses.clone(), for_ms };
        let answered = async {
            self.out.send(question).await.ok()?;
            answer.await.ok()?
        };
        timeout(AGENT_WITHIN, answered).await.ok()?
    }

    async fn ask_servers(&self, name: &Host, known: &Known) -> Result<Found, ()> {
        let mut known = known.lock().await;
        if let Some(found) = known.as_ref().filter(|f| f.until > Instant::now()) {
            return Ok(found.clone());
        }
        let servers = self.table().servers.clone();
        let asked = Name::from_ascii(format!("{name}.")).map_err(drop)?;
        for server in servers.iter().cycle().take(servers.len() * ROUNDS) {
            if let Ok(Ok(found)) = timeout(SERVER_WITHIN, ask_server(*server, &asked)).await {
                *known = Some(found.clone());
                return Ok(found);
            }
        }
        Err(())
    }
}

/// Asks one server: with a datagram, and over a connection where the answer does not fit in one.
async fn ask_server(server: SocketAddr, name: &Name) -> io::Result<Found> {
    let mut question = Message::query();
    question.metadata.recursion_desired = true;
    question.add_query(Query::query(name.clone(), RecordType::A));
    let bytes = question.to_vec().map_err(io::Error::other)?;
    let any: IpAddr = if server.is_ipv4() { Ipv4Addr::UNSPECIFIED.into() } else { Ipv6Addr::UNSPECIFIED.into() };
    let socket = UdpSocket::bind((any, 0)).await?;
    // From then on only what comes from this server is read.
    socket.connect(server).await?;
    socket.send(&bytes).await?;
    let mut buffer = vec![0; LONGEST_QUESTION];
    let is_answer = |m: &Message| {
        m.metadata.message_type == MessageType::Response && m.metadata.id == question.metadata.id && m.queries.first().is_some_and(|q| q.name() == name && q.query_type() == RecordType::A)
    };
    let answer = loop {
        let length = socket.recv(&mut buffer).await?;
        // Another's guess is passed over, and the right one may still come.
        if let Ok(m) = Message::from_vec(&buffer[..length])
            && is_answer(&m)
        {
            break m;
        }
    };
    let answer = if answer.metadata.truncation {
        let mut stream = TcpStream::connect(server).await?;
        write_one(&mut stream, &bytes).await?;
        Message::from_vec(&read_one(&mut stream).await?).ok().filter(is_answer).ok_or_else(|| io::Error::other("another answer"))?
    } else {
        answer
    };
    let code = answer.metadata.response_code;
    if code == ResponseCode::NXDomain {
        return Ok(Found { addresses: Vec::new(), exists: false, until: Instant::now() + NOTHING_HOLDS });
    }
    if code == ResponseCode::NoError { Ok(found(name, &answer.answers)) } else { Err(io::Error::other(code.to_string())) }
}

/// The addresses of a name in an answer: its own, and those of the names it stands for.
fn found(name: &Name, records: &[Record]) -> Found {
    let (mut names, mut ttl) = (vec![name.clone()], u32::MAX);
    // Each name leads to one other, and none twice.
    while let Some((to, t)) = records.iter().find_map(|r| {
        let RData::CNAME(to) = &r.data else { return None };
        (Some(&r.name) == names.last() && !names.contains(&to.0)).then(|| (to.0.clone(), r.ttl))
    }) {
        ttl = ttl.min(t);
        names.push(to);
    }
    let mut addresses = Vec::new();
    for r in records.iter().filter(|r| names.contains(&r.name)) {
        if let RData::A(a) = &r.data
            && addresses.len() < ADDRESSES
            && !addresses.contains(&a.0)
        {
            addresses.push(a.0);
            ttl = ttl.min(r.ttl);
        }
    }
    let holds = if addresses.is_empty() { NOTHING_HOLDS } else { Duration::from_secs(ttl.into()).clamp(HOLDS_AT_LEAST, HOLDS_AT_MOST) };
    Found { addresses, exists: true, until: Instant::now() + holds }
}

async fn read_one(stream: &mut TcpStream) -> io::Result<Vec<u8>> {
    let length = usize::from(stream.read_u16().await?);
    let mut message = vec![0; length];
    stream.read_exact(&mut message).await?;
    Ok(message)
}

async fn write_one(stream: &mut TcpStream, message: &[u8]) -> io::Result<()> {
    let length = u16::try_from(message.len()).map_err(io::Error::other)?;
    stream.write_all(&[&length.to_be_bytes(), message].concat()).await
}

#[cfg(test)]
mod tests {
    use super::*;
    use hickory_proto::rr::rdata::CNAME;

    fn name(of: &str) -> Name {
        Name::from_ascii(of).expect("a name")
    }

    /// Whoever answers for one name must not be able to say anything of another.
    #[test]
    fn only_the_names_own_addresses_count() {
        let a = |of: &str, last, ttl| Record::from_rdata(name(of), ttl, RData::A(A(Ipv4Addr::new(9, 9, 9, last))));
        let stands_for = |of: &str, to: &str| Record::from_rdata(name(of), 7200, RData::CNAME(CNAME(name(to))));
        let all = [a("other.test.", 1, 60), stands_for("Asked.test.", "b.test."), stands_for("b.test.", "asked.test."), a("b.test.", 2, 7200), a("b.test.", 2, 7200)];
        let got = found(&name("asked.test."), &all);
        assert_eq!(got.addresses, [Ipv4Addr::new(9, 9, 9, 2)]);
        let holds = got.until - Instant::now();
        assert!(holds <= HOLDS_AT_MOST && holds > HOLDS_AT_MOST - Duration::from_secs(5), "{holds:?}");
        let got = found(&name("asked.test."), &[a("asked.test.", 3, 0)]);
        assert!(got.until - Instant::now() > HOLDS_AT_LEAST - Duration::from_secs(5));
        assert!(found(&name("asked.test."), &all[..1]).addresses.is_empty());
    }

    /// An instance that goes on asking while there is no agent fills nothing, and the next agent hears
    /// only of what somebody still waits for.
    #[test]
    fn a_question_nobody_waits_for_is_gone() {
        let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().expect("a thread");
        runtime.block_on(async {
            let (out, mut asked) = mpsc::channel(FOR_THE_AGENT);
            let shared = Arc::new(Shared { table: Mutex::default(), out });
            let to = Ipv4Addr::new(9, 9, 9, 9);
            let found = Found { addresses: vec![to], exists: true, until: Instant::now() + HOLDS_AT_LEAST };
            let host: Host = "asked.test".parse().expect("a name");
            let ask = |of| shared.ask_agent(Id([of; 16]), &host, &found);
            for _ in 0..FOR_THE_AGENT + 8 {
                assert!(timeout(Duration::from_millis(1), ask(1)).await.is_err(), "no agent answers");
            }
            assert!(shared.table().waiting.is_empty());

            let (agent, here) = UnixStream::pair().expect("a pair");
            let answers = async {
                let mut decoder = Decoder::new(MAX_FRAME);
                let frame = loop {
                    here.readable().await.expect("readable");
                    if let Ok(n) = here.try_read(decoder.space())
                        && let Some(frame) = decoder.filled(n).expect("a frame")
                    {
                        break frame;
                    }
                };
                let FromResolver::Open { ask, instance, .. } = decode(&frame).expect("a question");
                assert_eq!(instance, Id([2; 16]), "the first that the next agent hears");
                let told = encode(&ToResolver::Opened { ask, addresses: Some(vec![to]) }).expect("an answer");
                write_all(&here, &told).await.expect("sent");
                std::future::pending::<()>().await;
            };
            let mut serving = Vec::new();
            let got = tokio::select! {
                why = talk(&shared, &agent, &mut asked, &mut serving) => panic!("{why}"),
                () = answers => None,
                got = ask(2) => got,
            };
            assert_eq!(got, Some(vec![to]));
            assert!(shared.table().waiting.is_empty());
        });
    }

    /// 100 a second and 200 at once, and one instance's do not count for another.
    #[test]
    fn questions_over_connections_are_paced() {
        let shared = Shared { table: Mutex::default(), out: mpsc::channel(1).0 };
        let of = |last| IpAddr::from(Ipv6Addr::new(0xfd00, 0, 0, 0, 0, 0, 0, last));
        let begun = Instant::now();
        assert!((0..200).all(|_| shared.waits(of(1)).is_zero()));
        let last = (0..300).map(|_| shared.waits(of(1))).last().expect("one");
        assert!(last <= ASKS_EACH * 300 && last + begun.elapsed() >= ASKS_EACH * 300, "{last:?}");
        assert!(shared.waits(of(2)).is_zero());
    }
}
