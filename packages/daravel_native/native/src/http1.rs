//! HTTP/1.1 requests, without a socket: where a request head ends, what it
//! says about its body, and the chunked coding. Strict where two readers of
//! the same bytes could disagree on where a request ends.
use std::mem::MaybeUninit;
use std::ops::Range;

pub const CONTINUE: &[u8] = b"HTTP/1.1 100 Continue\r\n\r\n";
/// Fields that need no memory of their own to be read.
pub const USUAL_FIELDS: usize = 64;
/// The longest line of a chunk size, with its extensions.
const MAX_CHUNK_LINE: usize = 1024;

/// Fields of which only the last one counts, as with `dart:io`: an
/// application reads the same value whatever serves it. `Connection` comes
/// word by word for the same reason, so that the limits count them alike.
const LAST: [&[u8]; 4] = [b"content-type", b"date", b"expires", b"if-modified-since"];

/// The most bytes of one chunk.
const MAX_CHUNK: u64 = 0x7FFF_FFFF;

#[derive(Debug, PartialEq, Clone, Copy)]
pub enum Framing {
    None,
    Length(u64),
    Chunked,
}

impl Framing {
    /// Whether the body is known to be longer than `n`.
    pub fn is_longer_than(&self, n: u64) -> bool {
        matches!(self, Framing::Length(l) if *l > n)
    }
}

/// Where the name and the value of each field are.
pub type Fields = Vec<(Range<usize>, Range<usize>)>;

#[derive(Debug)]
pub struct Head {
    /// The bytes of the head, the empty line included.
    pub len: usize,
    pub method: Range<usize>,
    pub target: Range<usize>,
    pub headers: Fields,
    pub minor: u8,
    pub framing: Framing,
    pub keep_alive: bool,
    pub expect_continue: bool,
}

/// Where the head that starts at 0 ends, looking from `from` on (what is
/// before was looked at already), so a head that comes byte by byte is not
/// read again from its start each time.
///
/// `Err` when it begins with an empty line, or a line ends without its CR: a
/// proxy that takes only CR LF for the end would see one field where another
/// reader sees two, or one request for two.
pub fn head_end(b: &[u8], from: usize) -> Result<Option<usize>, u16> {
    if matches!(b.first(), Some(b'\r' | b'\n')) {
        return Err(400);
    }
    for n in memchr::memchr_iter(b'\n', &b[from..]) {
        let line = &b[..from + n];
        if !line.ends_with(b"\r") {
            return Err(400);
        }
        if line.ends_with(b"\r\n\r") {
            return Ok(Some(line.len() + 1));
        }
    }
    Ok(None)
}

fn range(b: &[u8], part: &[u8]) -> Range<usize> {
    let s = part.as_ptr() as usize - b.as_ptr() as usize;
    s..s + part.len()
}

fn is_token(list: &[u8], word: &[u8]) -> bool {
    list.split(|c| *c == b',').any(|t| t.trim_ascii().eq_ignore_ascii_case(word))
}

/// The number of a `Content-Length`: digits only, at most 16, so `+5` and
/// `5, 5` are refused.
fn content_length(v: &[u8]) -> Option<u64> {
    if v.is_empty() || v.len() > 16 || !v.iter().all(u8::is_ascii_digit) {
        return None;
    }
    Some(v.iter().fold(0, |a, c| a * 10 + (c - b'0') as u64))
}

/// Whether `target` is a path, or a URL of the host the request names: a
/// proxy may go by the one, and the application by the other (RFC 9112,
/// 3.2.2).
fn names_no_other_host(method: &str, target: &[u8], host: Option<&[u8]>) -> bool {
    let end = |b: &[u8]| b.iter().position(|c| b"/?#".contains(c)).unwrap_or(b.len());
    let Some(colon) = target[..end(target)].iter().position(|c| *c == b':') else {
        return true;
    };
    let (scheme, rest) = (&target[..colon], &target[colon + 1..]);
    let Some(rest) = rest.strip_prefix(b"//") else {
        // The authority alone.
        return method == "CONNECT";
    };
    let authority = &rest[..end(rest)];
    (scheme.eq_ignore_ascii_case(b"http") || scheme.eq_ignore_ascii_case(b"https"))
        && !authority.is_empty()
        && !authority.contains(&b'@')
        && host.is_some_and(|host| host.trim_ascii().eq_ignore_ascii_case(authority))
}

/// Reads the head in `b`, which holds a whole one ([head_end]), with at most
/// `fields` fields. An `Err` is the status to refuse the request with.
pub fn head(b: &[u8], fields: usize) -> Result<Head, u16> {
    head_in(b, fields, Fields::new())
}

/// As [head], with room for its fields: what is in it goes.
pub fn head_in(b: &[u8], fields: usize, mut headers: Fields) -> Result<Head, u16> {
    let mut store = [const { MaybeUninit::uninit() }; USUAL_FIELDS];
    let mut more = Vec::new();
    let mut req = httparse::Request::new(&mut []);
    let mut read = req.parse_with_uninit_headers(b, &mut store[..fields.min(USUAL_FIELDS)]);
    if fields > USUAL_FIELDS && matches!(read, Err(httparse::Error::TooManyHeaders)) {
        // Read anew, with room for as many as there are lines.
        more.resize(memchr::memchr_iter(b'\n', b).count().min(fields), httparse::EMPTY_HEADER);
        req = httparse::Request::new(&mut more);
        read = req.parse(b);
    }
    let len = match read {
        Ok(httparse::Status::Complete(n)) => n,
        Err(httparse::Error::TooManyHeaders) => return Err(431),
        _ => return Err(400),
    };
    let (Some(method), Some(target), Some(minor)) = (req.method, req.path, req.version) else {
        return Err(400);
    };
    let mut length = None;
    let (mut coded, mut chunked) = (false, false);
    let mut close = false;
    let mut keep = false;
    let mut expect = false;
    let mut host = None;
    headers.clear();
    headers.reserve(req.headers.len());
    // Where the fields of [LAST] are.
    let mut only = [usize::MAX; LAST.len()];
    for h in req.headers.iter() {
        let (n, v) = (h.name.as_bytes(), h.value);
        match n.len() {
            4 if n.eq_ignore_ascii_case(b"host") => {
                if host.replace(v).is_some() {
                    return Err(400);
                }
            }
            6 if n.eq_ignore_ascii_case(b"expect") => {
                expect = v.trim_ascii().eq_ignore_ascii_case(b"100-continue");
            }
            10 if n.eq_ignore_ascii_case(b"connection") => {
                close |= is_token(v, b"close");
                keep |= is_token(v, b"keep-alive");
                if v.is_empty() || v.contains(&b',') {
                    let mut rest = v;
                    while !rest.is_empty() {
                        if headers.len() >= fields {
                            return Err(431);
                        }
                        // As dart:io: an empty element belongs to the next.
                        let end = rest[1..].iter().position(|c| *c == b',').map_or(rest.len(), |i| i + 1);
                        headers.push((range(b, n), range(b, rest[..end].trim_ascii_end())));
                        rest = rest.get(end + 1..).unwrap_or_default().trim_ascii_start();
                    }
                    continue;
                }
            }
            14 if n.eq_ignore_ascii_case(b"content-length") => {
                // Once: two lines are refused.
                if length.is_some() {
                    return Err(400);
                }
                length = Some(content_length(v).ok_or(400u16)?);
            }
            17 if n.eq_ignore_ascii_case(b"transfer-encoding") => {
                coded = true;
                for coding in v.split(|c| *c == b',').map(<[u8]>::trim_ascii) {
                    // Nothing comes after the chunks (RFC 9112, 6.1). A
                    // coding before them is the application's to undo.
                    if chunked || coding.is_empty() {
                        return Err(400);
                    }
                    chunked = coding.eq_ignore_ascii_case(b"chunked");
                }
            }
            4 | 7 | 12 | 17 => {
                if let Some(i) = LAST.iter().position(|name| n.eq_ignore_ascii_case(name)) {
                    if let Some(before) = headers.get_mut(only[i]) {
                        before.1 = range(b, v);
                        continue;
                    }
                    only[i] = headers.len();
                }
            }
            _ => {}
        }
        headers.push((range(b, n), range(b, v)));
    }
    // Lines behind the words of Connection.
    // Whoever writes them down has 16 bits for their number.
    if headers.len() > fields.min(u16::MAX as usize) {
        return Err(431);
    }
    // One reader would take the length, another the chunks.
    if coded != chunked || chunked && (length.is_some() || minor == 0) || (host.is_none() && minor == 1) {
        return Err(400);
    }
    if !names_no_other_host(method, target.as_bytes(), host) {
        return Err(400);
    }
    let framing = match length {
        _ if chunked => Framing::Chunked,
        None | Some(0) => Framing::None,
        Some(n) => Framing::Length(n),
    };
    Ok(Head {
        len,
        method: range(b, method.as_bytes()),
        target: range(b, target.as_bytes()),
        headers,
        minor,
        framing,
        keep_alive: !close && (minor == 1 || keep),
        expect_continue: expect && minor == 1,
    })
}

/// The chunked coding, fed with whatever arrives. A trailer is refused, as
/// `dart:io` does: nobody here would read it.
#[derive(Debug, Default)]
pub struct Chunked {
    at: Part,
    line: usize,
}

#[derive(Debug, Default)]
enum Part {
    #[default]
    Start,
    Size(u64),
    Extension(u64),
    SizeLf(u64),
    Data(u64),
    DataCr,
    DataLf,
    EndCr,
    EndLf,
    Done,
}

impl Chunked {
    /// Reads `b`, adding the data to `out`: how many bytes were used and
    /// whether the body is complete. `out` never grows by more than `b` has.
    pub fn feed(&mut self, b: &[u8], out: &mut Vec<u8>) -> Result<(usize, bool), u16> {
        let mut i = 0;
        while i < b.len() {
            let c = b[i];
            self.at = match std::mem::take(&mut self.at) {
                Part::Done => {
                    self.at = Part::Done;
                    return Ok((i, true));
                }
                Part::Data(left) => {
                    let n = left.min((b.len() - i) as u64) as usize;
                    out.extend_from_slice(&b[i..i + n]);
                    i += n;
                    self.at = if left == n as u64 { Part::DataCr } else { Part::Data(left - n as u64) };
                    continue;
                }
                Part::Start => {
                    self.line = 1;
                    Part::Size(digit(c).ok_or(400u16)?)
                }
                Part::Size(n) => {
                    self.line += 1;
                    match c {
                        b'\r' => Part::SizeLf(n),
                        b';' => Part::Extension(n),
                        _ if self.line > MAX_CHUNK_LINE => return Err(400),
                        // The longest that `dart:io` takes.
                        _ if n > MAX_CHUNK >> 4 => return Err(400),
                        _ => Part::Size(n << 4 | digit(c).ok_or(400u16)?),
                    }
                }
                Part::Extension(n) => {
                    self.line += 1;
                    match c {
                        b'\r' => Part::SizeLf(n),
                        b'\t' | b' '..=b'~' | 0x80.. if self.line <= MAX_CHUNK_LINE => Part::Extension(n),
                        _ => return Err(400),
                    }
                }
                Part::SizeLf(n) if c == b'\n' => {
                    if n == 0 {
                        Part::EndCr
                    } else {
                        Part::Data(n)
                    }
                }
                Part::DataCr if c == b'\r' => Part::DataLf,
                Part::DataLf if c == b'\n' => Part::Start,
                Part::EndCr if c == b'\r' => Part::EndLf,
                Part::EndLf if c == b'\n' => Part::Done,
                _ => return Err(400),
            };
            i += 1;
        }
        Ok((i, matches!(self.at, Part::Done)))
    }
}

fn digit(c: u8) -> Option<u64> {
    (c as char).to_digit(16).map(u64::from)
}

pub fn reason(status: u16) -> &'static str {
    match status {
        100 => "Continue",
        101 => "Switching Protocols",
        200 => "OK",
        201 => "Created",
        202 => "Accepted",
        203 => "Non-Authoritative Information",
        204 => "No Content",
        205 => "Reset Content",
        206 => "Partial Content",
        300 => "Multiple Choices",
        301 => "Moved Permanently",
        302 => "Found",
        303 => "See Other",
        304 => "Not Modified",
        305 => "Use Proxy",
        307 => "Temporary Redirect",
        308 => "Permanent Redirect",
        400 => "Bad Request",
        401 => "Unauthorized",
        402 => "Payment Required",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        406 => "Not Acceptable",
        407 => "Proxy Authentication Required",
        408 => "Request Timeout",
        409 => "Conflict",
        410 => "Gone",
        411 => "Length Required",
        412 => "Precondition Failed",
        413 => "Payload Too Large",
        414 => "URI Too Long",
        415 => "Unsupported Media Type",
        416 => "Range Not Satisfiable",
        417 => "Expectation Failed",
        418 => "I'm a teapot",
        419 => "Page Expired",
        421 => "Misdirected Request",
        422 => "Unprocessable Content",
        423 => "Locked",
        424 => "Failed Dependency",
        425 => "Too Early",
        426 => "Upgrade Required",
        428 => "Precondition Required",
        429 => "Too Many Requests",
        431 => "Request Header Fields Too Large",
        451 => "Unavailable For Legal Reasons",
        500 => "Internal Server Error",
        501 => "Not Implemented",
        502 => "Bad Gateway",
        503 => "Service Unavailable",
        504 => "Gateway Timeout",
        505 => "HTTP Version Not Supported",
        507 => "Insufficient Storage",
        508 => "Loop Detected",
        511 => "Network Authentication Required",
        _ => "Status",
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_chunk_size_is_digits_and_short() {
        let read = |b: &[u8]| Chunked::default().feed(b, &mut Vec::new()).map(|(n, _)| n);
        for bad in ["5 5\r\n", "5 \r\n", "5\t;a\r\n", "+5\r\n", "0x5\r\n", "5\n"] {
            assert_eq!(read(bad.as_bytes()), Err(400), "{bad:?}");
        }
        assert!(read(b"7fffffff\r\nhello").is_ok());
        assert_eq!(read(b"80000000\r\nhello"), Err(400));
        let zeros = |n: usize| format!("{}5\r\nhello\r\n", "0".repeat(n));
        assert!(read(zeros(MAX_CHUNK_LINE - 1).as_bytes()).is_ok());
        assert_eq!(read(zeros(MAX_CHUNK_LINE).as_bytes()), Err(400));
    }

    #[test]
    fn fields_that_come_twice_and_words_of_connection() {
        let b = b"GET / HTTP/1.1\r\nHost: a\r\nDate: 1\r\nContent-Type: a\r\nX: 1\r\nConnection: keep-alive , ,\tFoo,\r\nConnection:\r\ncontent-type: b\r\nDATE: 2\r\nX: 2\r\nIf-Modified-Since: 1\r\nExpires: 1\r\nexpires: 2\r\nIf-Modified-Since: 2\r\n\r\n";
        let text = |r: &Range<usize>| std::str::from_utf8(&b[r.clone()]).unwrap().to_owned();
        let h = head(b, 100).unwrap();
        let got: Vec<_> = h.headers.iter().map(|(n, v)| format!("{}={}", text(n), text(v))).collect();
        assert_eq!(
            got,
            [
                "Host=a",
                "Date=2",
                "Content-Type=b",
                "X=1",
                "Connection=keep-alive",
                "Connection=,\tFoo",
                "X=2",
                "If-Modified-Since=2",
                "Expires=2"
            ]
        );
        // They count, one by one.
        let of = |n: usize| format!("GET / HTTP/1.1\r\nHost: a\r\nConnection: {}\r\n\r\n", vec!["a"; n].join(","));
        assert_eq!(head(of(9).as_bytes(), 10).unwrap().headers.len(), 10);
        assert_eq!(head(of(10).as_bytes(), 10).unwrap_err(), 431);
        // Minutes under Miri, which has seen the same lines above.
        if !cfg!(miri) {
            assert_eq!(head(of(100_000).as_bytes(), 65_535).unwrap_err(), 431);
        }
        // With those behind them.
        let and = |n: usize| of(5).replace("\r\n\r\n", &format!("\r\n{}\r\n", "a: b\r\n".repeat(n)));
        assert_eq!(head(and(4).as_bytes(), 10).unwrap().headers.len(), 10);
        assert_eq!(head(and(5).as_bytes(), 10).unwrap_err(), 431);
    }

    #[test]
    fn many_fields() {
        let of = |n: usize| format!("GET / HTTP/1.1\nhost: a\n{}\n", "a: b\n".repeat(n - 1)).replace('\n', "\r\n");
        for n in [1, 62, 63, 64, 65, 100] {
            assert_eq!(head(of(n).as_bytes(), 100).unwrap().headers.len(), n);
        }
        assert_eq!(head(of(101).as_bytes(), 100).unwrap_err(), 431);
        assert_eq!(head(of(20).as_bytes(), 20).unwrap().headers.len(), 20);
        assert_eq!(head(of(21).as_bytes(), 20).unwrap_err(), 431);
    }

    fn req(s: &str) -> Result<Head, u16> {
        let b = s.replace('\n', "\r\n");
        assert_eq!(head_end(b.as_bytes(), 0), Ok(Some(b.len())));
        head(b.as_bytes(), 100)
    }

    #[test]
    fn a_target_names_the_host_or_none() {
        let of = |method: &str, target: &str, host: &str| {
            req(&format!("{method} {target} HTTP/1.1\nhost: {host}\n\n")).map(|_| ())
        };
        for (method, target) in [
            ("GET", "/"),
            ("GET", "//evil/x"),
            ("GET", "/a:b@c"),
            ("GET", "/?u=http://evil/"),
            ("GET", "http://a.example"),
            ("GET", "HTTP://A.example/x?y"),
            ("GET", "https://a.example?x"),
            ("OPTIONS", "*"),
            ("CONNECT", "evil:443"),
        ] {
            assert_eq!(of(method, target, "a.example"), Ok(()), "{target}");
        }
        assert_eq!(of("GET", "http://a:8000/", "a:8000"), Ok(()));
        for target in [
            "http://evil/",
            "http://a.example.evil/",
            "http://a.example:80/",
            "http://a.example@evil/",
            "http://user@a.example/",
            "http://user:word@a.example/",
            "http:///x",
            "http:/x",
            "http:x",
            "ftp://a.example/",
            "file:///etc/passwd",
            "javascript:x",
            "://a.example/",
        ] {
            for method in ["GET", "POST"] {
                assert_eq!(of(method, target, "a.example"), Err(400), "{target}");
            }
        }
        assert_eq!(of("CONNECT", "http://evil/", "a.example"), Err(400));
        assert_eq!(of("GET", "http://a@b/", "a@b"), Err(400));
        assert_eq!(of("GET", "http:///", ""), Err(400));
        // Nothing says that it is the same.
        assert_eq!(req("GET http://a/ HTTP/1.0\n\n").map(|_| ()), Err(400));
        assert_eq!(req("GET / HTTP/1.0\n\n").map(|_| ()), Ok(()));
    }

    #[test]
    fn framing_two_readers_could_disagree_on_is_refused() {
        for h in [
            "content-length: 5\ntransfer-encoding: chunked",
            "content-length: 5\ncontent-length: 5",
            "content-length: +5",
            "content-length: 5, 5",
            "content-length: 0x5",
            "content-length: ",
            "content-length: 99999999999999999",
            "transfer-encoding: gzip",
            "transfer-encoding: chunked, gzip",
            "transfer-encoding: chunked, chunked",
            "transfer-encoding: chunked,",
            "transfer-encoding: chunked\ntransfer-encoding: chunked",
            "transfer-encoding: xchunked",
            "content-length : 5",
            "x: 1\n folded",
            "host: b",
        ] {
            assert_eq!(req(&format!("POST / HTTP/1.1\nhost: a\n{h}\n\n")).unwrap_err(), 400, "{h}");
        }
        assert_eq!(req("POST / HTTP/1.0\ntransfer-encoding: chunked\n\n").unwrap_err(), 400);
        assert_eq!(req("GET / HTTP/1.1\n\n").unwrap_err(), 400);
        for h in ["Chunked", "gzip, chunked", "gzip\ntransfer-encoding: chunked"] {
            let head = req(&format!("POST / HTTP/1.1\nhost: a\ntransfer-encoding: {h}\n\n")).unwrap();
            assert!(matches!(head.framing, Framing::Chunked), "{h}");
        }
    }

    #[test]
    fn a_line_ends_with_both_bytes() {
        for bad in [
            "GET / HTTP/1.1\nhost: a\r\n\r\n",
            "GET / HTTP/1.1\r\nhost: a\nx: y\r\n\r\n",
            "GET / HTTP/1.1\r\nhost: a\r\n\n",
            "GET / HTTP/1.1\r\nhost: a\n\r\n",
            "GET / HTTP/1.1\r\nhost: a\n\n",
            "\r\nGET / HTTP/1.1\r\nhost: a\r\n\r\n",
            "\nGET",
            "\r",
        ] {
            assert_eq!(head_end(bad.as_bytes(), 0), Err(400), "{bad:?}");
        }
        for bad in ["GET / HTTP/1.1\r\nhost: a\rx: y\r\n\r\n", "GET /\r HTTP/1.1\r\nhost: a\r\n\r\n"] {
            assert_eq!(head(bad.as_bytes(), 100).unwrap_err(), 400, "{bad:?}");
        }
    }

    #[test]
    fn a_head_is_found_whatever_way_it_is_cut() {
        let b = b"GET /a?b HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\nrest";
        for cut in 0..b.len() - 4 {
            assert_eq!(head_end(&b[..cut], 0), Ok(None));
            assert_eq!(head_end(b, cut), Ok(Some(b.len() - 4)), "{cut}");
        }
        let h = head(b, 100).unwrap();
        assert_eq!(&b[h.target.clone()], b"/a?b");
        assert!(!h.keep_alive);
    }

    #[test]
    fn chunks_are_read_whatever_way_they_are_cut() {
        let b = b"5;x=y\r\nhello\r\n1\r\n!\r\n0\r\n\r\nNEXT";
        for cut in 0..b.len() {
            let (mut c, mut out) = (Chunked::default(), Vec::new());
            let (n, done) = c.feed(&b[..cut], &mut out).unwrap();
            let (m, end) = if done { (0, true) } else { c.feed(&b[n..], &mut out).unwrap() };
            assert!(end && out == b"hello!" && &b[n + m..] == b"NEXT", "{cut}");
        }
        for bad in [
            "x\r\n",
            "5\nhello",
            "5\r\nhelloX",
            "-1\r\n",
            "fffffffffffffffff\r\n",
            "\r\n",
            "0\r\n\n",
            "0\r\nx: y\r\n",
            "0\r\n \r\n",
            "5;\0",
            "5;\x7f",
            "5;a\n",
        ] {
            assert!(Chunked::default().feed(bad.as_bytes(), &mut Vec::new()).is_err(), "{bad:?}");
        }
    }
}

/// Run with `cargo kani`.
#[cfg(kani)]
mod proofs {
    use super::*;

    /// Any state that [Chunked] can be in: what each step below shows to
    /// hold after it, if it held before.
    fn any() -> Chunked {
        let n: u64 = kani::any();
        let c = Chunked {
            at: match kani::any() {
                0u8 => Part::Start,
                1 => Part::Size(n),
                2 => Part::Extension(n),
                3 => Part::SizeLf(n),
                4 => Part::Data(n),
                5 => Part::DataCr,
                6 => Part::DataLf,
                7 => Part::EndCr,
                8 => Part::EndLf,
                _ => Part::Done,
            },
            line: kani::any(),
        };
        kani::assume(holds(&c));
        c
    }

    fn holds(c: &Chunked) -> bool {
        match c.at {
            Part::Size(n) => n <= MAX_CHUNK && (1..=MAX_CHUNK_LINE).contains(&c.line),
            // The `;` itself may be one more, and nothing after it is.
            Part::Extension(n) => n <= MAX_CHUNK && (1..=MAX_CHUNK_LINE + 1).contains(&c.line),
            Part::SizeLf(n) => n <= MAX_CHUNK,
            Part::Data(n) => (1..=MAX_CHUNK).contains(&n),
            _ => true,
        }
    }

    /// The states and the numbers in them, to compare.
    fn state(c: &Chunked) -> (u8, u64) {
        match c.at {
            Part::Start => (0, 0),
            Part::Size(n) => (1, n),
            Part::Extension(n) => (2, n),
            Part::SizeLf(n) => (3, n),
            Part::Data(n) => (4, n),
            Part::DataCr => (5, 0),
            Part::DataLf => (6, 0),
            Part::EndCr => (7, 0),
            Part::EndLf => (8, 0),
            Part::Done => (9, 0),
        }
    }

    /// The grammar of RFC 9112, 7.1, one byte at a time and without a
    /// trailer, written once more in the plainest way: the next state, or
    /// `None` for a byte that has no place there.
    fn plain((at, n): (u8, u64), line: usize, c: u8) -> Option<(u8, u64)> {
        let hex = match c {
            b'0'..=b'9' => Some(c - b'0'),
            b'a'..=b'f' => Some(c - b'a' + 10),
            b'A'..=b'F' => Some(c - b'A' + 10),
            _ => None,
        };
        let is_short = line < MAX_CHUNK_LINE;
        Some(match (at, c) {
            (0, _) => (1, hex? as u64),
            (1 | 2, b'\r') => (3, n),
            (1, b';') => (2, n),
            (1, _) => {
                let size = n as u128 * 16 + hex? as u128;
                if !is_short || size > MAX_CHUNK as u128 {
                    return None;
                }
                (1, size as u64)
            }
            (2, _) if is_short && (c == b'\t' || c >= b' ' && c != 0x7f) => (2, n),
            (3, b'\n') if n == 0 => (7, 0),
            (3, b'\n') => (4, n),
            (4, _) if n == 1 => (5, 0),
            (4, _) => (4, n - 1),
            (5, b'\r') => (6, 0),
            (6, b'\n') => (0, 0),
            (7, b'\r') => (8, 0),
            (8, b'\n') => (9, 0),
            _ => return None,
        })
    }

    /// By induction for a body of any length that comes byte by byte: from
    /// any state, any byte gives what the plain grammar says, nothing
    /// overflows, and the state is again one of these.
    #[kani::proof]
    #[kani::unwind(3)]
    fn a_step_of_the_chunks_is_that_of_the_grammar() {
        let mut c = any();
        let (before, line, b) = (state(&c), c.line, kani::any::<u8>());
        let mut out = Vec::with_capacity(1);
        let got = c.feed(&[b], &mut out);
        if before.0 == 9 {
            assert!(got == Ok((0, true)) && state(&c) == before && out.is_empty());
            return;
        }
        let next = plain(before, line, b);
        assert!(got == next.map(|(at, _)| (1, at == 9)).ok_or(400));
        // A size line that is too long ends the body, whatever it says.
        if let Some(next) = next {
            assert!(state(&c) == next && holds(&c));
        }
        assert!(out.len() == (before.0 == 4) as usize && out.iter().all(|c| *c == b));
        kani::cover!(before == (1, MAX_CHUNK >> 4) && next.is_some());
        kani::cover!(before.0 == 2 && next.is_none());
    }

    /// Any field of up to 17 bytes: what is refused is what has another form,
    /// and the number is the one its digits say, reckoned with room to spare.
    #[kani::proof]
    #[kani::unwind(19)]
    fn a_content_length_is_its_digits() {
        let all: [u8; 17] = kani::any();
        let v = &all[..kani::any_where(|n| *n <= 17)];
        let mut plain = Some(0u128);
        for c in v {
            plain = match (plain, c) {
                (Some(n), b'0'..=b'9') => Some(n * 10 + (*c as u128 - 48)),
                _ => None,
            };
        }
        let want = plain.filter(|_| (1..=16).contains(&v.len()));
        let got = content_length(v);
        assert!(got.map(u128::from) == want);
        kani::cover!(got == Some(9_999_999_999_999_999));
    }
}
