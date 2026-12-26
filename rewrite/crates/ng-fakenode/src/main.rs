//! A node with no machine under it, and the other peers a test of the control plane needs. Never in
//! the bundle. It decides nothing: a script says what the node says, and reads what it hears.
//!
//! ```text
//! ng-fakenode node JOIN KEY [wrong-proof] [no-token] [run HEX] [boot HEX] [release N] [delivers LIST] [memory GIB] [group GIB]
//! ng-fakenode bulk SERVER PIN SESSION HEX-KEY
//! ng-fakenode call SERVER PIN TOKEN METHOD PATH
//! ng-fakenode calls SERVER PIN
//! ng-fakenode silent SERVER PIN tcp|node|api COUNT
//! ```
//!
//! - `node` opens a session as the node of a join file, with the key in the file KEY, made when it is
//!   not there. It prints each message it gets as a line of JSON, `Welcome` or `Refused` first, and
//!   sends each line of its input, the JSON of a `ToControl`. Its boot is its run unless named.
//!   `delivers` names what it gives, as `Calls,Outside`; unless named it gives nothing.
//!   `memory` is what it has to give in GiB, 7 unless named, and `group` an empty volume group of as
//!   much, which it has none of unless named.
//! - `bulk` opens a bulk connection for a session and does what each line of its input says:
//!   `{"file": HEX}` asks for a content by its SHA-256 and prints the answer, and then the content as
//!   text; `{"output": [ASK, FROM, ENDED, TEXT]}` sends what an execution wrote.
//! - `call` sends one request to the API, its body from the input, and prints the answer's.
//! - `calls` sends one for each line of its input, `[TOKEN, METHOD, PATH, BODY]`, and prints a line
//!   for each: its status, its head and its body, with a character for each byte.
//! - `silent` opens that many connections, says nothing on any, prints `open` and holds them until
//!   its input ends.
#![forbid(unsafe_code)]

use ng_crypto::{ClientStream, ClientTls, NodeKey, Pin, Pins, hmac_sha384};
use ng_model::{Hash, Id};
use ng_nodeproto::bounded::{Bytes, UpTo};
use ng_nodeproto::frame::{Decoder, Frame, MAX_FRAME, decode, encode};
use ng_nodeproto::v1::{
    Arch, BulkAnswer, BulkAsk, BulkOpen, Content, Delivers, Facts, Hello, HelloBody, Isolation, Join, Memory, Opening, PROTOCOL, Runtime, SessionNo, Space, ToControl, ToNode,
    transcript,
};
use ng_nodeproto::{BULK, LINK};
use std::error::Error;
use std::io::{self, BufRead, ErrorKind, Read, Write};
use std::net::{TcpStream, ToSocketAddrs};
use std::num::NonZeroU32;
use std::process::ExitCode;
use std::sync::mpsc::channel;
use std::time::Duration;

type Done<T> = Result<T, Box<dyn Error>>;

const API: &[u8] = b"http/1.1";

fn dial(server: &str) -> Done<TcpStream> {
    let address = server.to_socket_addrs()?.next().ok_or("no address")?;
    let socket = TcpStream::connect_timeout(&address, Duration::from_secs(10))?;
    socket.set_nodelay(true)?;
    Ok(socket)
}

fn connect(server: &str, pin: &str, protocol: &[u8]) -> Done<ClientStream> {
    let pin: Pin = pin.parse().map_err(|_| "that is no authority's pin")?;
    Ok(ClientStream::connect(dial(server)?, &ClientTls::new(Pins::from(pin), protocol)?)?)
}

fn unhex(text: &str) -> Done<Vec<u8>> {
    let (pairs, rest) = text.as_bytes().as_chunks::<2>();
    if !rest.is_empty() {
        return Err("half a byte of hex".into());
    }
    pairs.iter().map(|p| Ok(u8::from_str_radix(std::str::from_utf8(p)?, 16)?)).collect()
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn id(text: &str) -> Done<Id> {
    Ok(serde_json::from_value(text.into())?)
}

/// The node's key in a file, made when there is none.
fn key(file: &str) -> Done<NodeKey> {
    match std::fs::read_to_string(file) {
        Ok(text) => Ok(NodeKey::from_pkcs8(&unhex(text.trim())?)?),
        Err(e) if e.kind() == ErrorKind::NotFound => {
            let key = NodeKey::generate()?;
            std::fs::write(file, hex(&key.to_pkcs8()?))?;
            Ok(key)
        }
        Err(e) => Err(e.into()),
    }
}

/// The next frame, waiting for no longer than the socket does. None: nothing whole came.
fn next(stream: &mut ClientStream, decoder: &mut Decoder) -> Done<Option<Vec<u8>>> {
    loop {
        match stream.read(decoder.space()) {
            Ok(0) => return Err("the control plane closed the connection".into()),
            Ok(n) => {
                if let Some(payload) = decoder.filled(n)? {
                    return Ok(Some(payload));
                }
            }
            Err(e) if matches!(e.kind(), ErrorKind::WouldBlock | ErrorKind::TimedOut) => return Ok(None),
            Err(e) => return Err(e.into()),
        }
    }
}

fn say(message: &impl Frame) -> Done<()> {
    // A frame is four bytes of length and its JSON.
    let mut out = io::stdout().lock();
    out.write_all(&encode(message)?[4..])?;
    out.write_all(b"\n")?;
    Ok(out.flush()?)
}

/// What a node with no machine says it is, with this much memory and 1 GiB more that it keeps.
fn facts(delivers: Vec<Delivers>, offered: u64, group: Option<Space>) -> Done<Facts> {
    Ok(Facts {
        arch: Arch::Amd64,
        kernel: "none".into(),
        bundle: 0,
        runtime: Runtime { id: Hash([0; 32]), version: "none".into() },
        classes: vec![Isolation::Sandbox],
        delivers,
        cpus: NonZeroU32::new(4).ok_or("no CPU")?,
        memory: Memory { offered, kept: 1 << 30 },
        group,
        disk: Space { used: 0, free: 100 << 30 },
    })
}

fn node(join: &str, key_file: &str, how: &[String]) -> Done<()> {
    let j: Join = serde_json::from_slice(std::fs::read(join)?.trim_ascii())?;
    let is = |what: &str| how.iter().any(|h| h == what);
    let named = |what: &str| how.iter().position(|h| h == what).and_then(|n| how.get(n + 1));
    let run = match named("run") {
        Some(text) => id(text)?,
        None => Id(ng_crypto::random()?),
    };
    let names = named("delivers").map(|list| list.split(',').collect::<Vec<_>>()).unwrap_or_default();
    let delivers = serde_json::from_value(names.into())?;
    let gib: u32 = named("memory").map_or(Ok(7), |n| n.parse())?;
    let empty = |gib: &str| Ok::<_, Box<dyn Error>>(Space { used: 0, free: u64::from(gib.parse::<u32>()?) << 30 });
    let group = named("group").map(|n| empty(n)).transpose()?;
    let key = key(key_file)?;
    let mut stream = connect(&j.server, j.authority.first().ok_or("no authority")?.as_str(), LINK)?;
    let public = key.public();
    let body = HelloBody {
        protocol: PROTOCOL,
        release: named("release").map_or(Ok(1), |n| n.parse())?,
        node: j.node,
        // Of its key, so that the same key is the same node over runs.
        incarnation: Id(*ng_crypto::sha256(&public).first_chunk().ok_or("no hash")?),
        boot: named("boot").map_or(Ok(run), |text| id(text))?,
        run,
        key: Bytes::new(public).ok_or("the key has another length")?,
        enroll: (!is("no-token")).then_some(j.token),
        facts: facts(delivers, u64::from(gib) << 30, group)?,
    };
    let mut exporter = stream.exporter()?;
    if is("wrong-proof") {
        // As a proof made on another connection would be.
        exporter[0] ^= 1;
    }
    let proof = key.sign(&transcript(&exporter, &body)?)?;
    stream.write_all(&encode(&Hello { body, proof: Bytes::new(proof).ok_or("the proof has another length")? })?)?;
    stream.flush()?;

    let mut decoder = Decoder::new(MAX_FRAME);
    let opening = loop {
        if let Some(payload) = next(&mut stream, &mut decoder)? {
            break decode::<Opening>(&payload)?;
        }
    };
    say(&opening)?;
    if matches!(opening, Opening::Refused(_)) {
        return Ok(());
    }
    let (lines, input) = channel();
    std::thread::spawn(move || {
        for line in io::stdin().lock().lines().map_while(Result::ok) {
            if lines.send(line).is_err() {
                return;
            }
        }
    });
    stream.socket().set_read_timeout(Some(Duration::from_millis(20)))?;
    loop {
        while let Ok(line) = input.try_recv() {
            stream.write_all(&encode(&decode::<ToControl>(line.as_bytes())?)?)?;
            stream.flush()?;
        }
        if let Some(payload) = next(&mut stream, &mut decoder)? {
            let message = decode::<ToNode>(&payload)?;
            if let ToNode::Ping(n) = &message {
                stream.write_all(&encode(&ToControl::Pong(*n))?)?;
                stream.flush()?;
            }
            say(&message)?;
        }
    }
}

/// What a line of the input of `bulk` says.
#[derive(serde::Deserialize)]
#[serde(rename_all = "lowercase")]
enum Line {
    File(Hash),
    Output(u64, u64, bool, String),
}

fn bulk(server: &str, pin: &str, session: &str, key: &str) -> Done<()> {
    let session: SessionNo = session.parse()?;
    let mut stream = connect(server, pin, BULK)?;
    let mac = hmac_sha384(&unhex(key)?, &stream.exporter()?);
    stream.write_all(&encode(&BulkOpen { session, mac: Bytes::new(mac.to_vec()).ok_or("the mac has another length")? })?)?;
    let mut decoder = Decoder::new(MAX_FRAME);
    for line in io::stdin().lock().lines() {
        match serde_json::from_str(&line?)? {
            Line::File(sha256) => {
                stream.write_all(&encode(&BulkAsk::File { sha256 })?)?;
                stream.flush()?;
                let answer = loop {
                    if let Some(payload) = next(&mut stream, &mut decoder)? {
                        break decode::<BulkAnswer>(&payload)?;
                    }
                };
                say(&answer)?;
                if let BulkAnswer::Content(Content { bytes, sha256 }) = answer {
                    let mut all = vec![0; bytes.get() as usize];
                    stream.read_exact(&mut all)?;
                    if Hash(ng_crypto::sha256(&all)) != sha256 {
                        return Err("other bytes came than it said".into());
                    }
                    println!("{}", String::from_utf8(all)?);
                }
            }
            Line::Output(ask, from, ended, text) => {
                let bytes = UpTo::new(u32::try_from(text.len())?).ok_or("that is too much at once")?;
                let content = Content { bytes, sha256: Hash(ng_crypto::sha256(text.as_bytes())) };
                stream.write_all(&encode(&BulkAsk::Output { ask, from, ended, content })?)?;
                stream.write_all(text.as_bytes())?;
                stream.flush()?;
            }
        }
    }
    Ok(())
}

/// One request: the answer's head and its body.
fn asked(server: &str, pin: &str, [token, method, path, body]: [&str; 4]) -> Done<(String, Vec<u8>)> {
    let mut stream = connect(server, pin, API)?;
    let head = format!(
        "{method} {path} HTTP/1.1\r\nHost: {server}\r\nAuthorization: Bearer {token}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );
    stream.write_all(head.as_bytes())?;
    stream.write_all(body.as_bytes())?;
    stream.flush()?;
    let mut answer = Vec::new();
    stream.read_to_end(&mut answer)?;
    let end = answer.windows(4).position(|w| w == b"\r\n\r\n").ok_or("the answer has no end of its head")?;
    let (head, body) = (String::from_utf8(answer[..end].to_vec())?, answer.split_off(end + 4));
    let body = if head.to_ascii_lowercase().contains("\r\ntransfer-encoding: chunked") { joined(&body)? } else { body };
    Ok((head, body))
}

/// The body that came in chunks. One without its last chunk was cut off.
fn joined(mut rest: &[u8]) -> Done<Vec<u8>> {
    let mut body = Vec::new();
    loop {
        let line = rest.windows(2).position(|w| w == b"\r\n").ok_or("the answer was cut off")?;
        let size = usize::from_str_radix(str::from_utf8(&rest[..line])?, 16)?;
        rest = &rest[line + 2..];
        body.extend(rest.get(..size).ok_or("the answer was cut off")?);
        rest = rest.get(size + 2..).ok_or("the answer was cut off")?;
        if size == 0 {
            return Ok(body);
        }
    }
}

fn call(server: &str, pin: &str, token: &str, method: &str, path: &str) -> Done<bool> {
    let mut body = String::new();
    if method != "GET" {
        io::stdin().read_to_string(&mut body)?;
    }
    let (head, body) = asked(server, pin, [token, method, path, &body])?;
    let mut out = io::stdout().lock();
    out.write_all(&body)?;
    out.write_all(b"\n")?;
    Ok(head.starts_with("HTTP/1.1 200 "))
}

fn calls(server: &str, pin: &str) -> Done<()> {
    for line in io::stdin().lock().lines() {
        let line: [String; 4] = serde_json::from_str(&line?)?;
        let (head, body) = asked(server, pin, line.each_ref().map(String::as_str))?;
        let status: u16 = head.split(' ').nth(1).ok_or("the answer has no status")?.parse()?;
        println!("{}", serde_json::to_string(&(status, head, body.into_iter().map(char::from).collect::<String>()))?);
    }
    Ok(())
}

fn silent(server: &str, pin: &str, sort: &str, count: &str) -> Done<()> {
    let (mut sockets, mut streams) = (Vec::new(), Vec::new());
    for _ in 0..count.parse::<u32>()? {
        match sort {
            "tcp" => sockets.push(dial(server)?),
            "node" => streams.push(connect(server, pin, LINK)?),
            "api" => streams.push(connect(server, pin, API)?),
            _ => return Err("tcp, node or api".into()),
        }
    }
    println!("open");
    io::stdout().flush()?;
    io::stdin().read_to_end(&mut Vec::new())?;
    Ok(())
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    let done = match args.as_slice() {
        ["node", join, key, how @ ..] => node(join, key, &how.iter().map(|h| (*h).to_owned()).collect::<Vec<_>>()).map(|()| true),
        ["bulk", server, pin, session, key] => bulk(server, pin, session, key).map(|()| true),
        ["call", server, pin, token, method, path] => call(server, pin, token, method, path),
        ["calls", server, pin] => calls(server, pin).map(|()| true),
        ["silent", server, pin, sort, count] => silent(server, pin, sort, count).map(|()| true),
        _ => Err("usage: ng-fakenode node JOIN KEY [HOW...] | bulk SERVER PIN SESSION KEY | call SERVER PIN TOKEN METHOD PATH | calls SERVER PIN | silent SERVER PIN SORT COUNT".into()),
    };
    match done {
        Ok(true) => ExitCode::SUCCESS,
        Ok(false) => ExitCode::FAILURE,
        Err(e) => {
            eprintln!("ng-fakenode: {e}");
            ExitCode::from(2)
        }
    }
}
