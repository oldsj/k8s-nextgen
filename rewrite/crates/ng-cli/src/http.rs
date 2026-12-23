//! One request over HTTP/1.1 and one answer of a bounded size, on a connection of its own.

use ng_crypto::{ClientStream, ClientTls, ConnectError};
use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::{TcpStream, ToSocketAddrs};
use std::time::Duration;

const HEAD: u64 = 32 << 10;
const BODY: u64 = 64 << 20;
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
    let wrong = |what: &str| {
        io::Error::new(
            io::ErrorKind::InvalidData,
            format!("the answer is not HTTP this tool reads: {what}"),
        )
    };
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
    let mut length = None;
    loop {
        let line = line()?;
        if line.is_empty() {
            break;
        }
        let (name, value) = line.split_once(':').ok_or_else(|| wrong("a header"))?;
        if name.eq_ignore_ascii_case("transfer-encoding") {
            return Err(wrong("a body with no length"));
        }
        if name.eq_ignore_ascii_case("content-length")
            && length
                .replace(
                    value
                        .trim()
                        .parse::<u64>()
                        .map_err(|_| wrong("its length"))?,
                )
                .is_some()
        {
            return Err(wrong("two lengths"));
        }
    }
    let length = length.ok_or_else(|| wrong("no length"))?;
    if length > BODY {
        return Err(wrong("it is larger than 64 MiB"));
    }
    let mut body = Vec::new();
    if stream.take(length).read_to_end(&mut body)? as u64 != length {
        return Err(io::ErrorKind::UnexpectedEof.into());
    }
    Ok((status, body))
}

#[cfg(test)]
mod tests {
    use super::answer;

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
            "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n0\r\n\r\n",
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
}
