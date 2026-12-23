//! The head of an HTTP/1.1 request, judged before the HTTP library sees a byte of it.
//!
//! Two programs that read one request in two ways are how a second request is smuggled past a
//! gateway. So a head has one form here, the plain one of RFC 9112, and everything else is
//! refused: what goes on to `hyper`, and from there written anew to an application, cannot be
//! read in another way. HTTP/2 has no such head; its library frames it.

use super::names;

/// The most bytes of a head: the request line and the headers, with their line ends.
pub const MAX_HEAD: usize = 64 << 10;
/// The most header lines.
pub const MAX_LINES: usize = 100;
/// The most bytes of a path with its query.
pub const MAX_TARGET: usize = 16 << 10;
/// The most bytes of a request's body.
pub const MAX_BODY: u64 = 16 << 30;

/// Where the bytes after a head belong.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum After {
    /// To the next request: this one has no body.
    Next,
    /// So many to this request's body, then to the next request.
    Body(u64),
    /// All to this request, until the connection closes. It has a body in chunks, whose end
    /// only the library finds, or asks to leave HTTP. No request may follow on the connection.
    All,
}

/// Why a request is refused, each with its status.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u16)]
pub enum Refused {
    Form = 400,
    Slow = 408,
    Body = 413,
    Target = 414,
    Head = 431,
    Coding = 501,
    Version = 505,
}

/// Whether a head ends in what has arrived.
#[derive(Debug, PartialEq, Eq)]
pub enum End {
    /// After so many bytes.
    At(usize),
    NotYet,
    /// It cannot: a line ends as none may, or there is no first one.
    Never,
}

/// Looks for the end from byte `from`, up to which an earlier look found none.
pub fn end(bytes: &[u8], from: usize) -> End {
    let mut at = from;
    while let Some(n) = bytes[at..].iter().position(|b| *b == b'\n') {
        let lf = at + n;
        if lf < 2 || bytes[lf - 1] != b'\r' {
            return End::Never;
        }
        if bytes[..=lf].ends_with(b"\r\n\r\n") {
            return End::At(lf + 1);
        }
        at = lf + 1;
    }
    End::NotYet
}

/// Judges a head that `end` found the end of, its last empty line included.
pub fn judge(head: &[u8]) -> Result<After, Refused> {
    // Every line with its own end, so that a CR left in one is seen.
    let text = head.strip_suffix(b"\r\n").ok_or(Refused::Form)?;
    let mut lines = text.split_inclusive(|b| *b == b'\n').map(|l| l.strip_suffix(b"\r\n").unwrap_or(l));
    request_line(lines.next().unwrap_or_default())?;

    let (mut hosts, mut chunked, mut length, mut upgrade) = (0, false, None, false);
    for (n, line) in lines.enumerate() {
        if n == MAX_LINES {
            return Err(Refused::Head);
        }
        let colon = line.iter().position(|b| *b == b':').ok_or(Refused::Form)?;
        // A name of token characters only: no space before the colon, and no line that goes on
        // from the one before.
        let (name, value) = (&line[..colon], &line[colon + 1..]);
        if name.is_empty() || !name.iter().all(|b| token(*b)) || !value.iter().all(|b| text_byte(*b)) {
            return Err(Refused::Form);
        }
        let value = value.trim_ascii();
        if std::str::from_utf8(name).is_ok_and(names::looks_like_framing) {
            return Err(Refused::Form);
        }
        let is = |known: &str| name.eq_ignore_ascii_case(known.as_bytes());
        if is("host") {
            hosts += 1;
        } else if is("content-length") {
            let digits =
                std::str::from_utf8(value).ok().filter(|v| (1..=19).contains(&v.len()) && v.bytes().all(|b| b.is_ascii_digit()));
            if length.replace(digits.and_then(|v| v.parse().ok()).ok_or(Refused::Form)?).is_some() {
                return Err(Refused::Form);
            }
        } else if is("transfer-encoding") {
            if chunked {
                return Err(Refused::Form);
            }
            if !value.eq_ignore_ascii_case(b"chunked") {
                return Err(Refused::Coding);
            }
            chunked = true;
        } else if is("upgrade") {
            upgrade = true;
        }
    }
    match (hosts, chunked, length) {
        (1, false, None | Some(0)) => Ok(if upgrade { After::All } else { After::Next }),
        (1, false, Some(n)) if n > MAX_BODY => Err(Refused::Body),
        (1, false, Some(n)) if !upgrade => Ok(After::Body(n)),
        (1, true, None) if !upgrade => Ok(After::All),
        // No host or two; two lengths; a body on a request that leaves HTTP.
        _ => Err(Refused::Form),
    }
}

/// `METHOD /path HTTP/1.1`, with one space each. So no whole address, no `*` and no `CONNECT`.
fn request_line(line: &[u8]) -> Result<(), Refused> {
    let mut parts = line.split(|b| *b == b' ');
    let (Some(method), Some(target), Some(version), None) = (parts.next(), parts.next(), parts.next(), parts.next()) else {
        return Err(Refused::Form);
    };
    if method.is_empty() || !method.iter().all(|b| token(*b)) {
        return Err(Refused::Form);
    }
    if version != b"HTTP/1.1" {
        return Err(if version.starts_with(b"HTTP/") { Refused::Version } else { Refused::Form });
    }
    path(target)
}

/// What a request may ask for: a path of this host, with its query. No fragment: a client keeps
/// it to itself, and the library would drop it unsaid.
pub fn path(target: &[u8]) -> Result<(), Refused> {
    if target.len() > MAX_TARGET {
        return Err(Refused::Target);
    }
    if !target.starts_with(b"/") || !target.iter().all(|b| (0x21..=0x7e).contains(b) && *b != b'#') {
        return Err(Refused::Form);
    }
    Ok(())
}

/// RFC 9110's `tchar`.
fn token(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b"!#$%&'*+-.^_`|~".contains(&b)
}

/// What a value holds: no control character but the tab, so no lone CR and no NUL.
fn text_byte(b: u8) -> bool {
    b == b'\t' || (b >= 0x20 && b != 0x7f)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn whole(head: &str) -> Result<After, Refused> {
        match end(head.as_bytes(), 0) {
            End::At(n) if n == head.len() => judge(head.as_bytes()),
            End::At(n) => panic!("ended after {n} of {}", head.len()),
            End::NotYet => panic!("no end: {head:?}"),
            End::Never => Err(Refused::Form),
        }
    }

    /// A head of these header lines.
    fn with(lines: &str) -> Result<After, Refused> {
        whole(&format!("POST /a?b=c HTTP/1.1\r\n{lines}\r\n"))
    }

    #[test]
    fn plain_requests_pass_and_say_where_they_end() {
        assert_eq!(with("Host: a\r\n"), Ok(After::Next));
        assert_eq!(with("host:a\r\nContent-Length: 0\r\nX: caf\u{e9}\ta b\r\nEmpty:\r\n"), Ok(After::Next));
        assert_eq!(with("Host: a\r\ncontent-length:  12 \r\n"), Ok(After::Body(12)));
        assert_eq!(with("Host: a\r\nTransfer-Encoding: Chunked\r\n"), Ok(After::All));
        assert_eq!(with("Host: a\r\nUpgrade: websocket\r\n"), Ok(After::All));
    }

    #[test]
    fn a_request_with_two_readings_is_refused() {
        for lines in [
            // Its length twice, or in two ways, or not a number.
            "Host: a\r\nContent-Length: 3\r\nTransfer-Encoding: chunked\r\n",
            "Host: a\r\nTransfer-Encoding: chunked\r\nContent-Length: 3\r\n",
            "Host: a\r\nContent-Length: 3\r\nContent-Length: 5\r\n",
            "Host: a\r\nContent-Length: 3\r\nContent-Length: 3\r\n",
            "Host: a\r\nContent-Length: 3, 3\r\n",
            "Host: a\r\nContent-Length: +3\r\n",
            "Host: a\r\nContent-Length: 0x3\r\n",
            "Host: a\r\nContent-Length: -1\r\n",
            "Host: a\r\nContent-Length:\r\n",
            "Host: a\r\nContent-Length: 99999999999999999999\r\n",
            "Host: a\r\nTransfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n",
            // No host, or two.
            "",
            "Host: a\r\nHost: b\r\n",
            "Host: a\r\nHost: a\r\n",
            // A name or a line that is not one.
            "Host: a\r\nTransfer-Encoding : chunked\r\n",
            "Host: a\r\n Transfer-Encoding: chunked\r\n",
            "Host: a\r\nX: 1\r\n\tmore\r\n",
            "Host: a\r\nno colon\r\n",
            "Host: a\r\n: x\r\n",
            "Host: a\r\nX\u{b}: 1\r\n",
            "Host: a\r\nContent_Length: 3\r\n",
            "Host: a\r\nTransfer.Encoding: chunked\r\n",
            // A byte some reader ends a line or a value at.
            "Host: a\r\nX: 1\rContent-Length: 3\r\n",
            "Host: a\r\nX: 1\r\r\n",
            "Host: a\r\nX: 1\0\r\n",
            "Host: a\nX: 1\r\n",
            // A body on a request that leaves HTTP.
            "Host: a\r\nUpgrade: websocket\r\nContent-Length: 3\r\n",
            "Host: a\r\nUpgrade: websocket\r\nTransfer-Encoding: chunked\r\n",
        ] {
            assert_eq!(with(lines), Err(Refused::Form), "{lines:?}");
        }
        for coding in ["gzip, chunked", "chunked, identity", "identity", "chunked;x", "\"chunked\"", ""] {
            assert_eq!(with(&format!("Host: a\r\nTransfer-Encoding: {coding}\r\n")), Err(Refused::Coding), "{coding:?}");
        }
        for line in [
            "GET http://a/ HTTP/1.1",
            "GET a/ HTTP/1.1",
            "OPTIONS * HTTP/1.1",
            "CONNECT a:443 HTTP/1.1",
            "GET  / HTTP/1.1",
            "GET / HTTP/1.1 ",
            "GET /a b HTTP/1.1",
            "GET /a#b HTTP/1.1",
            "GET /\u{e9} HTTP/1.1",
            "GET /",
            " GET / HTTP/1.1",
            "G(T / HTTP/1.1",
            "GET / http/1.1",
            "",
        ] {
            assert_eq!(whole(&format!("{line}\r\nHost: a\r\n\r\n")), Err(Refused::Form), "{line:?}");
        }
        for version in ["HTTP/1.0", "HTTP/2.0", "HTTP/1.10", "HTTP/0.9"] {
            assert_eq!(whole(&format!("GET / {version}\r\nHost: a\r\n\r\n")), Err(Refused::Version));
        }
    }

    #[test]
    fn the_bounds_are_where_they_say() {
        let lines = |n: usize| "X: 1\r\n".repeat(n - 1) + "Host: a\r\n";
        assert_eq!(with(&lines(MAX_LINES)), Ok(After::Next));
        assert_eq!(with(&lines(MAX_LINES + 1)), Err(Refused::Head));
        let target = |n: usize| whole(&format!("GET /{} HTTP/1.1\r\nHost: a\r\n\r\n", "a".repeat(n - 1)));
        assert_eq!(target(MAX_TARGET), Ok(After::Next));
        assert_eq!(target(MAX_TARGET + 1), Err(Refused::Target));
        assert_eq!(with(&format!("Host: a\r\nContent-Length: {MAX_BODY}\r\n")), Ok(After::Body(MAX_BODY)));
        assert_eq!(with(&format!("Host: a\r\nContent-Length: {}\r\n", MAX_BODY + 1)), Err(Refused::Body));
    }

    #[test]
    fn an_end_is_found_wherever_the_bytes_were_cut() {
        let head = b"GET / HTTP/1.1\r\nHost: a\r\n\r\n";
        for cut in 0..head.len() {
            assert_eq!(end(&head[..cut], 0), End::NotYet, "{cut}");
            assert_eq!(end(head, cut), End::At(head.len()), "{cut}");
        }
        assert_eq!(end(b"\r\nGET / HTTP/1.1\r\n", 0), End::Never);
        assert_eq!(end(b"GET / HTTP/1.1\n", 0), End::Never);
    }
}
