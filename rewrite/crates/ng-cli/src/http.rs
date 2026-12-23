//! One request over HTTP/1.1 and one answer of a bounded size, on a connection of its own.

use ng_crypto::{ClientStream, ClientTls, ConnectError};
use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::{TcpStream, ToSocketAddrs};
use std::time::Duration;

const HEAD: u64 = 32 << 10;
const BODY: u64 = 64 << 20;
/// The most hexadecimal digits of a chunk's size: more than `BODY` needs.
const DIGITS: usize = 8;
const CONNECT: Duration = Duration::from_secs(10);

/// Why there is no answer.
pub enum Broken {
    /// Nothing was sent.
    Before(String),
    /// The request was sent, in part or whole, so it may have been acted on.
    After(String),
}

fn connect(server: &str, tls: &ClientTls, wait: Duration) -> Result<ClientStream, String> {
    let mut last = "the address names no machine".to_owned();
    for address in server
        .to_socket_addrs()
        .map_err(|e| format!("{server} is no address: {e}"))?
    {
        let connected = TcpStream::connect_timeout(&address, CONNECT).and_then(|s| {
            s.set_read_timeout(Some(CONNECT))?;
            s.set_write_timeout(Some(CONNECT))?;
            Ok(s)
        });
        let stream = connected
            .map_err(ConnectError::Io)
            .and_then(|s| ClientStream::connect(s, tls));
        match stream {
            Ok(stream) => {
                stream
                    .socket()
                    .set_read_timeout(Some(wait))
                    .map_err(|e| e.to_string())?;
                return Ok(stream);
            }
            Err(ConnectError::NotPinned(pin)) => {
                return Err(format!(
                    "the server at {server} is not the one the credential trusts, so the token was not sent; its authority is {pin}"
                ));
            }
            Err(e) => last = e.to_string(),
        }
    }
    Err(format!("no connection to {server}: {last}"))
}

/// Sends `head`, the request's lines without the last empty one, and `body`. `wait` is how long
/// the server may say nothing. Gives the status and the answer's body.
pub fn ask(
    server: &str,
    tls: &ClientTls,
    head: &str,
    body: &[u8],
    wait: Duration,
) -> Result<(u16, Vec<u8>), Broken> {
    let mut stream = connect(server, tls, wait).map_err(Broken::Before)?;
    let head = format!(
        "{head}Host: {server}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );
    let sent = stream
        .write_all(head.as_bytes())
        .and_then(|()| stream.write_all(body))
        .and_then(|()| stream.flush());
    // A server that refuses a request may answer before it has read all of it.
    match answer(&mut BufReader::new(stream)) {
        Ok(answer) => Ok(answer),
        Err(e) => Err(Broken::After(sent.err().unwrap_or(e).to_string())),
    }
}

fn answer(stream: &mut impl BufRead) -> io::Result<(u16, Vec<u8>)> {
    let mut head = stream.take(HEAD);
    let mut line = || {
        let mut line = String::new();
        head.read_line(&mut line)?;
        // An end here is a connection that was cut, or a head past its limit.
        line.strip_suffix("\r\n")
            .map(str::to_owned)
            .ok_or_else(|| io::Error::from(io::ErrorKind::UnexpectedEof))
    };
    let status = line()?
        .strip_prefix("HTTP/1.1 ")
        .and_then(|s| s.get(..3)?.parse().ok())
        .ok_or_else(|| wrong("its first line"))?;
    let (mut length, mut chunked) = (None, false);
    loop {
        let line = line()?;
        if line.is_empty() {
            break;
        }
        let (name, value) = line.split_once(':').ok_or_else(|| wrong("a header"))?;
        let value = value.trim();
        if name.eq_ignore_ascii_case("transfer-encoding") {
            if chunked || !value.eq_ignore_ascii_case("chunked") {
                return Err(wrong("a coding that is not chunks alone"));
            }
            chunked = true;
        }
        if name.eq_ignore_ascii_case("content-length")
            && length
                .replace(value.parse::<u64>().map_err(|_| wrong("its length"))?)
                .is_some()
        {
            return Err(wrong("two lengths"));
        }
    }
    let mut body = Vec::new();
    let read = match (length, chunked) {
        (Some(_), true) => return Err(wrong("chunks and a length")),
        (None, false) => return Err(wrong("no length")),
        (Some(length), false) if length > BODY => return Err(wrong(LARGER)),
        (Some(length), false) => exactly(stream, length, &mut body),
        (None, true) => chunks(stream, &mut body),
    };
    match read {
        Ok(()) => Ok((status, body)),
        Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => Err(io::Error::new(
            e.kind(),
            "the answer was cut off before its end",
        )),
        Err(e) => Err(e),
    }
}

const LARGER: &str = "it is larger than 64 MiB";

fn wrong(what: &str) -> io::Error {
    io::Error::new(
        io::ErrorKind::InvalidData,
        format!("the answer is not HTTP this tool reads: {what}"),
    )
}

fn exactly(stream: &mut impl BufRead, length: u64, body: &mut Vec<u8>) -> io::Result<()> {
    if stream.take(length).read_to_end(body)? as u64 != length {
        return Err(io::ErrorKind::UnexpectedEof.into());
    }
    Ok(())
}

/// A body in chunks, up to its last. An extension of a chunk and a header after the last one are
/// refused: the control plane sends neither.
fn chunks(stream: &mut impl BufRead, body: &mut Vec<u8>) -> io::Result<()> {
    loop {
        let mut line = Vec::new();
        let most = DIGITS as u64 + 2;
        stream.take(most).read_until(b'\n', &mut line)?;
        let digits = match line.strip_suffix(b"\r\n") {
            Some(digits) => digits,
            None if line.ends_with(b"\n") || line.len() as u64 == most => {
                return Err(wrong("a chunk's size"));
            }
            None => return Err(io::ErrorKind::UnexpectedEof.into()),
        };
        // `from_str_radix` alone would take a sign.
        let size = str::from_utf8(digits)
            .ok()
            .filter(|d| d.bytes().all(|b| b.is_ascii_hexdigit()))
            .and_then(|d| u64::from_str_radix(d, 16).ok())
            .ok_or_else(|| wrong("a chunk's size"))?;
        if body.len() as u64 + size > BODY {
            return Err(wrong(LARGER));
        }
        exactly(stream, size, body)?;
        let mut end = [0; 2];
        stream.read_exact(&mut end)?;
        if end != *b"\r\n" {
            return Err(wrong("a chunk's end"));
        }
        if size == 0 {
            return Ok(());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{BODY, answer};
    use std::io::{BufReader, Read};

    #[test]
    fn an_answer_is_whole_and_bounded() {
        let read = |s: &str| answer(&mut s.as_bytes()).ok();
        assert_eq!(
            read("HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\n{}"),
            Some((200, b"{}".to_vec()))
        );
        for bad in [
            "",
            "HTTP/1.1 200 OK\r\ncontent-length: 3\r\n\r\n{}",
            "HTTP/1.1 200 OK\r\ncontent-length: 99999999999\r\n\r\n{}",
            "HTTP/1.1 200 OK\r\n\r\n{}",
            "HTTP/1.1 200 OK\r\ncontent-length: 1\r\ncontent-length: 2\r\n\r\n{}",
            "HTTP/2 200\r\ncontent-length: 2\r\n\r\n{}",
        ] {
            assert_eq!(read(bad), None, "{bad:?}");
        }
        assert_eq!(
            read(&format!(
                "HTTP/1.1 200 OK\r\nx: {}\r\ncontent-length: 0\r\n\r\n",
                "y".repeat(40_000)
            )),
            None
        );
    }
    #[test]
    fn an_answer_in_chunks_is_whole_and_bounded() {
        let head = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n";
        let said = |s: String| answer(&mut s.as_bytes()).map_err(|e| e.to_string());
        let read = |body: &str| said(format!("{head}\r\n{body}"));
        assert_eq!(read("0\r\n\r\n"), Ok((200, Vec::new())));
        assert_eq!(
            read("2\r\n[1\r\n00B\r\n,2,3,4,5,6]\r\n0\r\n\r\n"),
            Ok((200, b"[1,2,3,4,5,6]".to_vec()))
        );
        for cut in [
            "",
            "2",
            "2\r\n",
            "2\r\n{",
            "2\r\n{}",
            "2\r\n{}\r\n",
            "2\r\n{}\r\n0",
            "2\r\n{}\r\n0\r\n",
        ] {
            let e = read(cut).expect_err(cut);
            assert!(e.contains("cut off"), "{cut:?}: {e}");
        }
        for (what, bad) in [
            ("size", "\r\n{}\r\n0\r\n\r\n"),
            ("size", "+2\r\n{}\r\n0\r\n\r\n"),
            ("size", "0x2\r\n{}\r\n0\r\n\r\n"),
            ("size", "2 \r\n{}\r\n0\r\n\r\n"),
            ("size", "2\n{}\r\n0\r\n\r\n"),
            ("size", "000000002\r\n{}\r\n0\r\n\r\n"),
            // An extension, a chunk longer than it says, and a header after the last.
            ("size", "2;a=b\r\n{}\r\n0\r\n\r\n"),
            ("end", "1\r\n{}\r\n0\r\n\r\n"),
            ("end", "2\r\n{}\r\n0\r\nx: y\r\n\r\n"),
            ("64 MiB", "4000001\r\n"),
            ("64 MiB", "2\r\n{}\r\n3ffffff\r\n"),
        ] {
            let e = read(bad).expect_err(bad);
            assert!(e.contains(what), "{bad:?}: {e}");
        }
        for more in [
            "Content-Length: 2\r\n",
            "Transfer-Encoding: chunked\r\n",
            "Transfer-Encoding: gzip\r\n",
        ] {
            let e = said(format!("{head}{more}\r\n2\r\n{{}}\r\n0\r\n\r\n")).expect_err(more);
            assert!(e.contains("HTTP this tool reads"), "{more:?}: {e}");
        }
        for coding in ["gzip", "gzip, chunked", "chunked, chunked", "identity", ""] {
            let e = said(format!(
                "HTTP/1.1 200 OK\r\nTransfer-Encoding: {coding}\r\n\r\n0\r\n\r\n"
            ))
            .expect_err(coding);
            assert!(e.contains("a coding"), "{coding:?}: {e}");
        }
    }

    /// A peer that sends small chunks for ever is stopped at the bound of the whole.
    #[test]
    fn chunks_without_end_are_bounded() {
        let mib = [b"100000\r\n".as_slice(), &vec![b'x'; 1 << 20], b"\r\n"].concat();
        let (mut given, mut at) = (0, 0);
        let endless = std::iter::from_fn(|| {
            given += 1;
            at = (at + 1) % mib.len();
            Some(mib[(at + mib.len() - 1) % mib.len()])
        });
        let mut body = Endless(endless);
        let head = b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n".as_slice();
        let e = answer(&mut BufReader::new(head.chain(&mut body))).expect_err("no end");
        assert!(e.to_string().contains("64 MiB"), "{e}");
        assert!(given < BODY + (2 << 20), "{given} bytes were read");
    }

    struct Endless<I>(I);

    impl<I: Iterator<Item = u8>> Read for Endless<I> {
        fn read(&mut self, to: &mut [u8]) -> std::io::Result<usize> {
            Ok(to
                .iter_mut()
                .zip(&mut self.0)
                .map(|(to, b)| *to = b)
                .count())
        }
    }
}
