//! The loop over real connections, driven as Dart drives it.
use std::io::{ErrorKind, Read, Write};
use std::net::{Shutdown, SocketAddr, TcpListener, TcpStream};
use std::time::{Duration, Instant};

use daravel_native::batch::{BACKLOG, SCRATCH, TURN};
use daravel_native::core::{BROKEN, Core};
use daravel_native::http::Limits;

fn record(op: u32, body: &[u8]) -> Vec<u8> {
    let mut r = op.to_le_bytes().to_vec();
    r.extend_from_slice(&(body.len() as u32 + 8).to_le_bytes());
    r.extend_from_slice(body);
    r
}

fn answer(id: u64, flags: u16, length: u64, body: &[u8]) -> Vec<u8> {
    let mut b = id.to_le_bytes().to_vec();
    b.extend_from_slice(&200u16.to_le_bytes());
    b.extend_from_slice(&flags.to_le_bytes());
    b.extend_from_slice(&0u32.to_le_bytes());
    b.extend_from_slice(&length.to_le_bytes());
    b.extend_from_slice(&(body.len() as u32).to_le_bytes());
    b.extend_from_slice(&0u32.to_le_bytes());
    b.extend_from_slice(body);
    record(1, &b)
}

fn numbered(op: u32, id: u64, number: u32, bytes: Option<&[u8]>) -> Vec<u8> {
    let mut b = id.to_le_bytes().to_vec();
    b.extend_from_slice(&number.to_le_bytes());
    if let Some(bytes) = bytes {
        b.extend_from_slice(&(bytes.len() as u32).to_le_bytes());
        b.extend_from_slice(bytes);
    }
    record(op, &b)
}

#[derive(Debug, Clone)]
struct Said {
    kind: u32,
    id: u64,
    number: u32,
    bytes: Vec<u8>,
}

struct Lab {
    core: Core,
    say: Vec<u8>,
    addr: SocketAddr,
    /// Of the buffer Dart gives.
    room: usize,
    /// Bytes that waited for Dart at the end of the last turn.
    held: usize,
}

impl Lab {
    fn new() -> Lab {
        Lab::with(|_| {})
    }

    fn with(change: impl Fn(&mut Limits)) -> Lab {
        let mut core = Core::new().unwrap();
        let s = Duration::from_secs;
        let mut limits = Limits {
            head_bytes: 4096,
            head_fields: 20,
            inline: 1000,
            idle: s(1),
            head: Duration::from_millis(500),
            body: Duration::from_millis(500),
            connections: 100,
            stall: s(1),
        };
        change(&mut limits);
        let port = core.listen(([127, 0, 0, 1], 0).into(), false, limits).unwrap();
        Lab { core, say: Vec::new(), addr: ([127, 0, 0, 1], port).into(), room: 1 << 20, held: 0 }
    }

    fn client(&self) -> TcpStream {
        let c = TcpStream::connect(self.addr).unwrap();
        c.set_read_timeout(Some(Duration::from_millis(5))).unwrap();
        c
    }

    fn turn(&mut self) -> Vec<Said> {
        let mut to = vec![0; self.room];
        let n = self.core.turn(&std::mem::take(&mut self.say), &mut to, Duration::from_millis(2));
        assert_ne!(n, BROKEN);
        assert!(n >= 0);
        self.held = self.core.backlog() + n as usize;
        let (mut at, mut all) = (0, Vec::new());
        let u32_at = |i: usize| u32::from_le_bytes(to[i..i + 4].try_into().unwrap());
        while at < n as usize {
            let kind = u32_at(at);
            let (number, bytes) = if kind == 1 {
                let head = u32_at(at + 20) + u32_at(at + 24);
                assert!(head > 0);
                let body = u32_at(at + 28) as usize;
                let mut p = at + 56 + head as usize;
                for _ in 0..u16::from_le_bytes(to[at + 18..at + 20].try_into().unwrap()) {
                    p += 8 + (u32_at(p) + u32_at(p + 4)) as usize;
                }
                (u32_at(at + 52), to[p..p + body].to_vec())
            } else {
                (u32_at(at + 16), to[at + 24..at + 24 + u32_at(at + 20) as usize].to_vec())
            };
            all.push(Said { kind, id: u64::from_le_bytes(to[at + 8..at + 16].try_into().unwrap()), number, bytes });
            at += u32_at(at + 4) as usize;
        }
        assert_eq!(at, n as usize);
        all
    }

    /// Turns until something of `kind` comes.
    fn until(&mut self, kind: u32) -> Said {
        let end = Instant::now() + Duration::from_secs(5);
        let mut seen = Vec::new();
        while Instant::now() < end {
            seen.extend(self.turn());
            if let Some(s) = seen.iter().find(|s| s.kind == kind) {
                return s.clone();
            }
        }
        panic!("no {kind}, but {seen:?}");
    }

    fn read(&mut self, c: &mut TcpStream, whole: impl Fn(&[u8]) -> bool) -> String {
        let end = Instant::now() + Duration::from_secs(5);
        let mut got = Vec::new();
        let mut b = [0; 65536];
        while !whole(&got) && Instant::now() < end {
            self.turn();
            match c.read(&mut b) {
                Ok(0) => break,
                Ok(n) => got.extend_from_slice(&b[..n]),
                Err(e) if matches!(e.kind(), ErrorKind::WouldBlock | ErrorKind::TimedOut) => {}
                Err(e) => {
                    got.extend_from_slice(format!("<{:?}>", e.kind()).as_bytes());
                    break;
                }
            }
        }
        String::from_utf8_lossy(&got).into_owned()
    }

    fn rest(&mut self, c: &mut TcpStream) -> String {
        self.read(c, |_| false)
    }
}

#[test]
fn an_answer_in_parts_and_the_next_request() {
    let mut lab = Lab::new();
    let mut c = lab.client();
    c.write_all(b"GET /a HTTP/1.1\r\nHost: a\r\n\r\nGET /b HTTP/1.1\r\nHost: a\r\n\r\n").unwrap();
    let a = lab.until(1);
    lab.say.extend(answer(a.id, 2 | 4, 0, b""));
    lab.say.extend(numbered(2, a.id, 0, Some(b"hello")));
    lab.say.extend(numbered(2, a.id, 1, Some(b"0123456789abcdef")));
    let b = lab.until(1);
    assert_ne!(a.id, b.id);
    lab.say.extend(answer(b.id, 1, 2, b"ok"));
    assert_eq!(
        lab.rest(&mut c),
        "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n5\r\nhello\r\n10\r\n0123456789abcdef\r\n0\r\n\r\n\
         HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: close\r\n\r\nok"
    );
}

#[test]
fn http_1_0_gets_no_chunks() {
    let mut lab = Lab::new();
    let mut c = lab.client();
    c.write_all(b"GET / HTTP/1.0\r\nConnection: keep-alive\r\n\r\n").unwrap();
    let a = lab.until(1);
    lab.say.extend(answer(a.id, 2 | 4, 0, b""));
    lab.say.extend(numbered(2, a.id, 1, Some(b"hello")));
    assert_eq!(lab.rest(&mut c), "HTTP/1.1 200 OK\r\nconnection: close\r\n\r\nhello");
}

#[test]
fn a_long_body_goes_over_in_parts_and_waits_for_dart() {
    let mut lab = Lab::new();
    let c = lab.client();
    let size = 3_000_000;
    let mut w = c.try_clone().unwrap();
    w.write_all(format!("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: {size}\r\n\r\n").as_bytes()).unwrap();
    let a = lab.until(1);
    assert_eq!((a.number, a.bytes.len()), (1, 0));
    let sender = std::thread::spawn(move || {
        w.write_all(&vec![b'x'; size]).unwrap();
        w.write_all(b"GET /next HTTP/1.1\r\nHost: a\r\n\r\n").unwrap();
    });
    // Not taken: it stops at the window and at one read more.
    let mut got = 0;
    for _ in 0..100 {
        got += lab.turn().iter().map(|s| s.bytes.len()).sum::<usize>();
    }
    assert!((256 * 1024..=320 * 1024).contains(&got), "{got}");
    lab.say.extend(numbered(11, a.id, got as u32, None));
    let mut last = false;
    while !last {
        for s in lab.turn() {
            assert_eq!((s.kind, s.id), (2, a.id));
            got += s.bytes.len();
            last = s.number == 1;
            lab.say.extend(numbered(11, a.id, s.bytes.len() as u32, None));
        }
    }
    assert_eq!(got, size);
    lab.say.extend(answer(a.id, 0, 0, b""));
    assert_ne!(lab.until(1).id, a.id);
    sender.join().unwrap();
}

#[test]
fn chunks_that_stop_making_sense() {
    let mut lab = Lab::new();
    let mut c = lab.client();
    c.write_all(b"POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n").unwrap();
    let a = lab.until(1);
    assert_eq!(a.number, 1);
    c.write_all(b"nonsense").unwrap();
    assert_eq!(lab.until(2).number, 400);
    lab.say.extend(answer(a.id, 0, 2, b"no"));
    assert_eq!(lab.rest(&mut c), "HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: close\r\n\r\nno");
}

#[test]
fn an_expected_continue_comes_when_dart_reads() {
    let mut lab = Lab::new();
    let mut c = lab.client();
    c.write_all(b"POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 5000\r\nExpect: 100-continue\r\n\r\n").unwrap();
    let a = lab.until(1);
    assert_eq!(c.read(&mut [0; 10]).unwrap_err().kind(), ErrorKind::WouldBlock);
    lab.say.extend(numbered(11, a.id, 0, None));
    assert_eq!(lab.read(&mut c, |b| b.ends_with(b"\r\n\r\n")), "HTTP/1.1 100 Continue\r\n\r\n");
}

#[test]
fn deadlines() {
    let mut lab = Lab::new();
    let (mut idle, mut head, mut body) = (lab.client(), lab.client(), lab.client());
    head.write_all(b"GET / HT").unwrap();
    body.write_all(b"POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\n\r\nab").unwrap();
    let mut said = Vec::new();
    let begin = Instant::now();
    while begin.elapsed() < Duration::from_millis(1600) {
        said.extend(lab.turn());
    }
    assert!(said.iter().any(|s| s.kind == 2 && s.number == 408), "{said:?}");
    assert_eq!(lab.rest(&mut idle), "");
    assert!(lab.rest(&mut head).starts_with("HTTP/1.1 408 "));
}

#[test]
fn a_short_body_comes_with_its_request_or_after_it() {
    let mut lab = Lab::new();
    let mut c = lab.client();
    c.write_all(b"POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 3\r\n\r\nabc").unwrap();
    let a = lab.until(1);
    assert_eq!((a.number, &a.bytes[..]), (0, &b"abc"[..]));
    lab.say.extend(answer(a.id, 0, 0, b""));
    c.write_all(b"POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 3\r\n\r\n").unwrap();
    let b = lab.until(1);
    assert_eq!((b.number, b.bytes.len()), (1, 0));
    c.write_all(b"abc").unwrap();
    let rest = lab.until(2);
    assert_eq!((rest.id, rest.number, &rest.bytes[..]), (b.id, 1, &b"abc"[..]));
}

#[test]
fn a_client_that_closed_and_does_not_read() {
    let mut lab = Lab::new();
    let mut c = lab.client();
    c.write_all(b"GET / HTTP/1.1\r\nHost: a\r\n\r\n").unwrap();
    let a = lab.until(1);
    drop(c);
    // It could have closed one side only: the first part goes out, and is
    // refused.
    assert!(lab.turn().is_empty());
    lab.say.extend(answer(a.id, 2 | 4, 0, b""));
    lab.say.extend(numbered(2, a.id, 0, Some(b"hello")));
    assert_eq!(lab.until(3).id, a.id);
}

#[test]
fn a_drain_waits_for_the_first_request_of_who_just_came() {
    let mut lab = Lab::new();
    let mut c = lab.client();
    lab.say.extend(record(4, b""));
    lab.turn();
    c.write_all(b"GET / HTTP/1.1\r\nHost: a\r\n\r\n").unwrap();
    let a = lab.until(1);
    lab.say.extend(answer(a.id, 0, 1, b"a"));
    assert!(lab.rest(&mut c).ends_with("connection: close\r\n\r\na"));
}

#[test]
fn a_drain_answers_who_is_there() {
    let mut lab = Lab::new();
    let (mut busy, mut idle, mut late) = (lab.client(), lab.client(), lab.client());
    busy.write_all(b"GET /busy HTTP/1.1\r\nHost: a\r\n\r\n").unwrap();
    let a = lab.until(1);
    late.write_all(b"GET /late HTTP/1.1\r\nHost: a\r\n\r\n").unwrap();
    std::thread::sleep(Duration::from_millis(20));
    lab.say.extend(record(4, b""));
    let b = lab.until(1);
    assert!(TcpStream::connect(lab.addr).is_err());
    assert_eq!(lab.rest(&mut idle), "");
    lab.say.extend(answer(a.id, 0, 1, b"a"));
    lab.say.extend(answer(b.id, 0, 1, b"b"));
    assert!(lab.rest(&mut busy).ends_with("connection: close\r\n\r\na"));
    assert!(lab.rest(&mut late).ends_with("connection: close\r\n\r\nb"));
}

#[test]
fn a_client_that_leaves() {
    let mut lab = Lab::new();
    let mut c = lab.client();
    c.write_all(b"POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 5000\r\n\r\nab").unwrap();
    let a = lab.until(1);
    drop(c);
    assert_eq!(lab.until(3).id, a.id);
    // Dart did not know yet.
    lab.say.extend(answer(a.id, 0, 1, b"a"));
    lab.say.extend(numbered(2, a.id, 1, Some(b"x")));
    lab.turn();
    assert_eq!(lab.core.open_connections(), 0);
}

#[test]
fn a_reset_core_is_as_new() {
    let mut lab = Lab::new();
    let mut c = lab.client();
    c.write_all(b"GET / HTTP/1.1\r\nHost: a\r\n\r\n").unwrap();
    lab.until(1);
    // A record that is cut short.
    let n = lab.core.turn(&[1, 0, 0, 0, 99, 0, 0, 0, 1], &mut [0; 100], Duration::ZERO);
    assert_eq!((n, lab.core.open_connections()), (BROKEN, 0));
    assert!(matches!(c.read(&mut [0; 10]), Ok(0) | Err(_)));
    assert!(TcpStream::connect(lab.addr).is_err());
    assert!(lab.turn().is_empty());
}

// ---- plain sockets ----

fn connect(id: u64, to: SocketAddr, ms: u32) -> Vec<u8> {
    let mut b = id.to_le_bytes().to_vec();
    b.extend_from_slice(&ms.to_le_bytes());
    b.extend_from_slice(&to.port().to_le_bytes());
    b.extend_from_slice(&[4, 0]);
    b.extend_from_slice(match &to {
        SocketAddr::V4(a) => a.ip().octets().to_vec().leak(),
        SocketAddr::V6(_) => panic!(),
    });
    record(5, &b)
}

fn opened(lab: &mut Lab) -> TcpStream {
    let l = TcpListener::bind("127.0.0.1:0").unwrap();
    lab.say.extend(connect(9, l.local_addr().unwrap(), 1000));
    let s = lab.until(4);
    assert_eq!((s.id, s.number, s.bytes.len()), (9, 0, 6));
    l.accept().unwrap().0
}

#[test]
fn a_socket_ends_one_way_at_a_time() {
    let mut lab = Lab::new();
    let mut peer = opened(&mut lab);
    peer.write_all(b"hello").unwrap();
    assert_eq!(lab.until(5).bytes, b"hello");
    peer.shutdown(Shutdown::Write).unwrap();
    let s = lab.until(6);
    assert_eq!((s.id, s.number), (9, 0));
    let mut write = 9u64.to_le_bytes().to_vec();
    write.extend_from_slice(&5u32.to_le_bytes());
    write.extend_from_slice(&0u32.to_le_bytes());
    write.extend_from_slice(b"still");
    lab.say.extend(record(6, &write));
    lab.say.extend(record(9, &9u64.to_le_bytes()));
    lab.turn();
    let mut got = String::new();
    peer.read_to_string(&mut got).unwrap();
    assert_eq!(got, "still");
}

#[test]
fn what_was_written_arrives_after_a_close() {
    let mut lab = Lab::new();
    let mut peer = opened(&mut lab);
    let size = 8_000_000u32;
    let mut write = 9u64.to_le_bytes().to_vec();
    write.extend_from_slice(&size.to_le_bytes());
    write.extend_from_slice(&0u32.to_le_bytes());
    write.resize(16 + size as usize, 7);
    lab.say.extend(record(6, &write));
    lab.say.extend(record(7, &9u64.to_le_bytes()));
    let reader = std::thread::spawn(move || {
        let mut got = Vec::new();
        peer.read_to_end(&mut got).unwrap();
        got.len()
    });
    while !reader.is_finished() {
        assert!(lab.turn().is_empty());
    }
    assert_eq!(reader.join().unwrap(), size as usize);
}

#[test]
fn a_paused_socket_leaves_the_rest_to_the_kernel() {
    let mut lab = Lab::new();
    let mut peer = opened(&mut lab);
    lab.say.extend(numbered(8, 9, 1, None));
    lab.turn();
    peer.write_all(b"wait").unwrap();
    std::thread::sleep(Duration::from_millis(20));
    for _ in 0..10 {
        assert!(lab.turn().is_empty());
    }
    lab.say.extend(numbered(8, 9, 0, None));
    assert_eq!(lab.until(5).bytes, b"wait");
}

#[test]
fn a_connect_that_fails() {
    let mut lab = Lab::new();
    let l = TcpListener::bind("127.0.0.1:0").unwrap();
    let to = l.local_addr().unwrap();
    drop(l);
    lab.say.extend(connect(1, to, 1000));
    assert_ne!(lab.until(4).number, 0);
}

#[test]
fn a_connection_leaves_http() {
    let mut lab = Lab::new();
    let mut c = lab.client();
    c.write_all(b"GET /ws HTTP/1.1\r\nHost: a\r\nUpgrade: x\r\n\r\nahead").unwrap();
    let a = lab.until(1);
    let detach = |request: u64, id: u64, bytes: &[u8]| {
        let mut b = request.to_le_bytes().to_vec();
        b.extend_from_slice(&id.to_le_bytes());
        b.extend_from_slice(&(bytes.len() as u32).to_le_bytes());
        b.extend_from_slice(&0u32.to_le_bytes());
        b.extend_from_slice(bytes);
        record(13, &b)
    };
    lab.say.extend(detach(a.id, 7, b"switched"));
    let ahead = lab.until(5);
    assert_eq!((ahead.id, &ahead.bytes[..]), (7, &b"ahead"[..]));
    assert_eq!(lab.read(&mut c, |b| b.len() == 8), "switched");
    assert_eq!(lab.core.open_connections(), 0);
    c.write_all(b"more").unwrap();
    assert_eq!(lab.until(5).bytes, b"more");
    drop(c);
    assert_eq!(lab.until(6).id, 7);
    // Of a request that is gone: the new socket has ended.
    lab.say.extend(detach(a.id, 8, b"x"));
    let gone = lab.until(6);
    assert_eq!((gone.id, gone.number != 0), (8, true));
}

const GET: &[u8] = b"GET / HTTP/1.1\r\nHost: a\r\n\r\n";

fn pause(lab: &mut Lab, time: Duration) {
    let end = Instant::now() + time;
    while Instant::now() < end {
        lab.turn();
    }
}

fn is_whole(got: &str, body: usize) -> bool {
    got.find("\r\n\r\n").is_some_and(|at| got.len() - at - 4 == body)
}

#[test]
fn a_last_answer_waits_for_a_client_that_pauses() {
    let mut lab = Lab::with(|l| l.stall = Duration::from_secs(30));
    let mut c = lab.client();
    c.write_all(GET).unwrap();
    let id = lab.until(1).id;
    let body = vec![b'x'; 12 << 20];
    lab.say = answer(id, 1, body.len() as u64, &body);
    pause(&mut lab, Duration::from_millis(3000));
    let got = lab.rest(&mut c);
    assert!(is_whole(&got, body.len()), "{}", got.len());
}

#[test]
fn a_client_that_reads_slowly_is_not_idle() {
    for flags in [0, 1] {
        let mut lab = Lab::new();
        let mut c = lab.client();
        c.write_all(GET).unwrap();
        let id = lab.until(1).id;
        let body = vec![b'x'; 12 << 20];
        lab.say = answer(id, flags, body.len() as u64, &body);
        let mut got = Vec::new();
        let mut b = vec![0; 150_000];
        // Far less in all than an event of the system waits for.
        for _ in 0..12 {
            pause(&mut lab, Duration::from_millis(250));
            let n = c.read(&mut b).unwrap();
            got.extend_from_slice(&b[..n]);
        }
        let head = String::from_utf8_lossy(&got).into_owned();
        let more = lab.read(&mut c, |g| g.len() + head.len() > body.len() + 100);
        assert!(is_whole(&(head + &more), body.len()), "{}", more.len());
    }
}

#[test]
fn a_client_that_takes_nothing_is_dropped() {
    let mut lab = Lab::with(|l| l.idle = Duration::from_secs(30));
    let mut c = lab.client();
    c.write_all(GET).unwrap();
    let id = lab.until(1).id;
    let body = vec![b'x'; 12 << 20];
    lab.say = answer(id, 0, body.len() as u64, &body);
    pause(&mut lab, Duration::from_millis(800));
    assert_eq!(lab.core.open_connections(), 1);
    pause(&mut lab, Duration::from_millis(1700));
    assert_eq!(lab.core.open_connections(), 0);
}

#[test]
fn an_answer_that_began_before_the_stop_ends_its_connection() {
    let mut lab = Lab::with(|l| l.idle = Duration::from_secs(30));
    let mut c = lab.client();
    c.write_all(GET).unwrap();
    let id = lab.until(1).id;
    lab.say = answer(id, 4, 4, b"ab");
    lab.read(&mut c, |g| g.ends_with(b"ab"));
    lab.say = record(4, &[]);
    lab.turn();
    lab.say = numbered(2, id, 1, Some(b"cd"));
    let start = Instant::now();
    assert_eq!(lab.rest(&mut c), "cd");
    assert!(start.elapsed() < Duration::from_secs(1));
    drop(c);
    pause(&mut lab, Duration::from_millis(50));
    assert_eq!(lab.core.open_connections(), 0);
}

#[test]
fn half_a_head_does_not_hold_up_a_stop() {
    let long = Duration::from_secs(30);
    let mut lab = Lab::with(|l| (l.idle, l.head) = (long, long));
    let mut half = lab.client();
    half.write_all(b"GET / HT").unwrap();
    let mut slow = lab.client();
    slow.write_all(b"GET / HT").unwrap();
    pause(&mut lab, Duration::from_millis(50));
    lab.say = record(4, &[]);
    lab.turn();
    slow.write_all(b"TP/1.1\r\nHost: a\r\n\r\n").unwrap();
    let id = lab.until(1).id;
    lab.say = answer(id, 0, 2, b"ok");
    assert!(lab.rest(&mut slow).ends_with("connection: close\r\n\r\nok"));
    let start = Instant::now();
    assert_eq!(lab.rest(&mut half), "");
    assert!(start.elapsed() < Duration::from_secs(1));
}

#[test]
fn a_client_that_ended_gets_all_its_answers() {
    let mut lab = Lab::new();
    let mut c = lab.client();
    c.write_all(&[GET, GET].concat()).unwrap();
    c.shutdown(Shutdown::Write).unwrap();
    let first = lab.until(1).id;
    pause(&mut lab, Duration::from_millis(20));
    lab.say = answer(first, 0, 1, b"1");
    let second = lab.until(1).id;
    assert_ne!(first, second);
    lab.say = answer(second, 0, 1, b"2");
    let got = lab.rest(&mut c);
    assert!(got.contains("\r\n\r\n1HTTP/1.1"), "{got}");
    assert!(got.ends_with("connection: close\r\n\r\n2"), "{got}");
}

#[test]
fn a_request_that_the_end_cut_off_is_none() {
    for rest in ["GET / HT", "POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\n\r\nabc"] {
        let mut lab = Lab::with(|l| l.idle = Duration::from_secs(30));
        let mut c = lab.client();
        c.write_all(&[GET, rest.as_bytes()].concat()).unwrap();
        c.shutdown(Shutdown::Write).unwrap();
        let first = lab.until(1).id;
        pause(&mut lab, Duration::from_millis(20));
        lab.say = answer(first, 0, 1, b"1");
        let start = Instant::now();
        assert!(lab.rest(&mut c).ends_with("\r\n\r\n1"));
        assert!(start.elapsed() < Duration::from_secs(1));
        assert_eq!(lab.core.open_connections(), 0);
    }
}

#[test]
fn a_client_that_waits_for_continue_owes_nothing() {
    let mut lab = Lab::new();
    let mut c = lab.client();
    c.write_all(b"POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\nExpect: 100-continue\r\n\r\n").unwrap();
    let id = lab.until(1).id;
    let end = Instant::now() + Duration::from_millis(1200);
    while Instant::now() < end {
        assert!(lab.turn().is_empty());
    }
    // From here on it does.
    lab.say = numbered(11, id, 0, None);
    let end = lab.until(2);
    assert_eq!((end.id, end.number), (id, 408));
}

/// Writes as fast as it can until the other side has enough.
fn flood(mut to: TcpStream) -> std::thread::JoinHandle<()> {
    std::thread::spawn(move || {
        to.set_read_timeout(None).unwrap();
        let b = vec![b'x'; 1 << 20];
        while to.write_all(&b).is_ok() {}
    })
}

/// Time for one more client to be served, in turns as Dart takes them.
fn serves(lab: &mut Lab) -> Duration {
    let start = Instant::now();
    let mut c = lab.client();
    c.write_all(GET).unwrap();
    let id = lab.until(1).id;
    lab.say = answer(id, 1, 2, b"ok");
    let got = lab.read(&mut c, |g| g.ends_with(b"ok"));
    assert!(got.ends_with("ok"));
    start.elapsed()
}

/// Fills the buffers of the system, while the loop rests.
fn fill(to: &mut TcpStream) {
    to.set_nonblocking(true).unwrap();
    let b = vec![b'x'; 1 << 20];
    let mut n = 0;
    for _ in 0..100 {
        n += to.write(&b).unwrap_or_default();
        std::thread::sleep(Duration::from_millis(1));
    }
    assert!(n > 1 << 20, "{n}");
    to.set_nonblocking(false).unwrap();
}

/// Whether the last turn left something for the next, which is due at once.
fn has_more(lab: &Lab) -> bool {
    lab.core.due().is_some_and(|due| due <= Instant::now())
}

#[test]
fn a_turn_reads_a_share_of_what_nobody_wants() {
    let mut lab = Lab::new();
    let mut c = lab.client();
    c.write_all(b"no request\r\n\r\n").unwrap();
    lab.read(&mut c, |g| g.ends_with(b"}"));
    fill(&mut c);
    assert!(lab.turn().is_empty());
    assert!(has_more(&lab));
    lab.rest(&mut c);

    let mut peer = opened(&mut lab);
    let mut b = [&9u64.to_le_bytes()[..], &(16u32 << 20).to_le_bytes(), &[0; 4]].concat();
    b.resize(b.len() + (16 << 20), b'x');
    lab.say = [record(6, &b), record(7, &9u64.to_le_bytes())].concat();
    lab.turn();
    fill(&mut peer);
    assert!(lab.turn().is_empty());
    assert!(has_more(&lab));
}

#[test]
fn a_client_that_floods_a_closing_connection_stops_nobody() {
    let mut lab = Lab::new();
    let floods: Vec<_> = (0..4)
        .map(|_| {
            let mut c = lab.client();
            c.write_all(b"no request\r\n\r\n").unwrap();
            flood(c)
        })
        .collect();
    pause(&mut lab, Duration::from_millis(100));
    for _ in 0..5 {
        let time = serves(&mut lab);
        assert!(time < Duration::from_millis(500), "{time:?}");
    }
    // Nor does a flood keep its connection beyond the linger time.
    pause(&mut lab, Duration::from_millis(2500));
    assert_eq!(lab.core.open_connections(), 0);
    floods.into_iter().for_each(|f| f.join().unwrap());
}

#[test]
fn a_peer_that_floods_a_closing_socket_stops_nobody() {
    let mut lab = Lab::new();
    let peer = opened(&mut lab);
    // More than the system takes, for a peer that never reads.
    let mut b = 9u64.to_le_bytes().to_vec();
    b.extend_from_slice(&(16u32 << 20).to_le_bytes());
    b.extend_from_slice(&0u32.to_le_bytes());
    b.resize(b.len() + (16 << 20), b'x');
    lab.say = record(6, &b);
    lab.turn();
    lab.say = record(7, &9u64.to_le_bytes());
    lab.turn();
    let stop = peer.try_clone().unwrap();
    let flood = flood(peer);
    pause(&mut lab, Duration::from_millis(50));
    for _ in 0..5 {
        let time = serves(&mut lab);
        assert!(time < Duration::from_millis(500), "{time:?}");
    }
    let _ = stop.shutdown(Shutdown::Both);
    flood.join().unwrap();
}

#[test]
fn a_fast_sender_leaves_the_others_their_turn_and_waits_for_dart() {
    let mut lab = Lab::new();
    lab.room = 256 << 10;
    let peer = opened(&mut lab);
    let stop = peer.try_clone().unwrap();
    let flood = flood(peer);
    let mut most = 0;
    for _ in 0..200 {
        // Slower than the peer.
        std::thread::sleep(Duration::from_millis(1));
        assert!(lab.turn().iter().any(|s| s.kind == 5));
        most = most.max(lab.core.backlog());
    }
    assert!(most <= 640 << 10, "{most}");
    for _ in 0..5 {
        let time = serves(&mut lab);
        assert!(time < Duration::from_millis(500), "{time:?}");
    }
    let _ = stop.shutdown(Shutdown::Both);
    flood.join().unwrap();
}

#[test]
fn a_reset_is_heard_while_reading_rests() {
    let mut lab = Lab::new();
    let mut peer = opened(&mut lab);
    lab.say = numbered(8, 9, 1, None);
    lab.turn();
    peer.write_all(b"unread").unwrap();
    lab.say = record(6, &[&9u64.to_le_bytes()[..], &3u32.to_le_bytes(), &0u32.to_le_bytes(), b"abc"].concat());
    pause(&mut lab, Duration::from_millis(50));
    // It leaves with bytes unread, which resets the connection.
    drop(peer);
    let end = lab.until(6);
    assert_eq!(end.id, 9);
    assert_ne!(end.number, 0);
}

#[test]
fn an_upgraded_connection_counts() {
    let mut lab = Lab::with(|l| l.connections = 1);
    let mut c = lab.client();
    c.write_all(GET).unwrap();
    let id = lab.until(1).id;
    let mut b = id.to_le_bytes().to_vec();
    b.extend_from_slice(&5u64.to_le_bytes());
    b.extend_from_slice(&[0; 8]);
    lab.say = record(13, &b);
    lab.turn();
    let mut second = lab.client();
    second.write_all(GET).unwrap();
    let end = Instant::now() + Duration::from_millis(600);
    while Instant::now() < end {
        assert!(lab.turn().iter().all(|s| s.kind != 1));
    }
    lab.say = record(7, &5u64.to_le_bytes());
    lab.until(1);
}

#[test]
fn a_crowd_is_accepted_over_several_turns() {
    let mut lab = Lab::with(|l| l.connections = 2000);
    let crowd: Vec<_> = (0..400).map(|_| lab.client()).collect();
    lab.turn();
    assert!(has_more(&lab));
    lab.turn();
    assert_eq!(lab.core.open_connections(), 400);
    drop(crowd);
}

/// Turns until one more client is heard, while everybody else has much more
/// than a turn reads.
fn turns_for_one_more(lab: &mut Lab) -> usize {
    let mut c = lab.client();
    c.write_all(GET).unwrap();
    std::thread::sleep(Duration::from_millis(20));
    for turn in 1..1000 {
        if lab.turn().iter().any(|s| s.kind == 1) {
            assert!(has_more(lab), "nobody had more");
            return turn;
        }
    }
    panic!("never");
}

#[test]
fn a_crowd_of_floods_leaves_everybody_a_turn() {
    // Of clients that close, and of sockets that Dart closed or reads.
    for kind in 0..3 {
        let mut lab = Lab::new();
        lab.room = 256 << 10;
        let mut crowd = Vec::new();
        for i in 0..24 {
            if kind == 0 {
                let mut c = lab.client();
                c.write_all(b"no request\r\n\r\n").unwrap();
                crowd.push(c);
                continue;
            }
            let l = TcpListener::bind("127.0.0.1:0").unwrap();
            lab.say = connect(100 + i, l.local_addr().unwrap(), 1000);
            lab.until(4);
            crowd.push(l.accept().unwrap().0);
            if kind == 1 {
                let mut b = [&(100 + i).to_le_bytes()[..], &(8u32 << 20).to_le_bytes(), &[0; 4]].concat();
                b.resize(b.len() + (8 << 20), b'x');
                lab.say = [record(6, &b), record(7, &(100 + i).to_le_bytes())].concat();
                lab.turn();
            }
        }
        pause(&mut lab, Duration::from_millis(50));
        let mut sent = 0;
        for c in &mut crowd {
            c.set_nonblocking(true).unwrap();
            for _ in 0..8 {
                sent += c.write(&vec![b'x'; 1 << 20]).unwrap_or_default();
            }
        }
        let mut turns = turns_for_one_more(&mut lab);
        assert!(turns <= 6, "kind {kind}: {turns}");
        // Nor does one turn read more than its limit, and one read.
        while has_more(&lab) {
            lab.turn();
            turns += 1;
        }
        assert!(turns * (TURN + SCRATCH) >= sent, "kind {kind}: {turns} turns for {sent}");
    }
}

/// An answer whose last part comes when the system takes no more: the state
/// in which only the limit on the client itself counts.
fn last_part_waits(lab: &mut Lab, c: &mut TcpStream) -> usize {
    c.write_all(GET).unwrap();
    let id = lab.until(1).id;
    let body = vec![b'x'; 12 << 20];
    lab.say = answer(id, 4 | 1, body.len() as u64 + 3, &body);
    pause(lab, Duration::from_millis(500));
    lab.say = numbered(2, id, 1, Some(b"end"));
    lab.turn();
    body.len() + 3
}

#[test]
fn a_last_part_waits_as_long_as_the_client_may() {
    let mut lab = Lab::with(|l| l.stall = Duration::from_secs(4));
    let mut c = lab.client();
    let length = last_part_waits(&mut lab, &mut c);
    // Longer than the time to close of a connection with nothing to send.
    pause(&mut lab, Duration::from_millis(3000));
    let got = lab.rest(&mut c);
    assert!(is_whole(&got, length) && got.ends_with("end"), "{}", got.len());
}

#[test]
fn a_client_that_takes_nothing_of_a_last_part_is_cut_at_its_limit() {
    let mut lab = Lab::with(|l| (l.stall, l.idle) = (Duration::from_secs(4), Duration::from_secs(30)));
    let mut c = lab.client();
    last_part_waits(&mut lab, &mut c);
    pause(&mut lab, Duration::from_millis(3300));
    assert_eq!(lab.core.open_connections(), 1);
    pause(&mut lab, Duration::from_millis(1500));
    assert_eq!(lab.core.open_connections(), 0);
}

#[test]
fn a_broken_body_waits_for_its_answer_as_long_as_a_client_may() {
    const POST: &[u8] = b"POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n";
    for late in [false, true] {
        // Late: nothing comes of the body, and its time (500 ms) ends it.
        let mut lab = Lab::new();
        let mut c = lab.client();
        c.write_all(POST).unwrap();
        let id = lab.until(1).id;
        lab.say = numbered(11, id, 0, None);
        if !late {
            c.write_all(b"no size\r\n").unwrap();
        }
        assert_eq!(lab.until(2).number, if late { 408 } else { 400 });
        let began = Instant::now();
        assert_eq!(lab.until(3).id, id);
        assert!(began.elapsed() > Duration::from_millis(900), "{:?}", began.elapsed());
        assert_eq!(lab.core.open_connections(), 0);
    }
    // An answer that began is not cut by it.
    let mut lab = Lab::new();
    let mut c = lab.client();
    c.write_all(POST).unwrap();
    let id = lab.until(1).id;
    lab.say = [answer(id, 2 | 4, 0, b""), numbered(11, id, 0, None)].concat();
    lab.turn();
    c.write_all(b"no size\r\n").unwrap();
    lab.until(2);
    pause(&mut lab, Duration::from_millis(1500));
    lab.say = numbered(2, id, 1, Some(b"end"));
    assert!(lab.rest(&mut c).ends_with("3\r\nend\r\n0\r\n\r\n"));
}

/// Numbers without a pattern, the same in every run.
struct Dice(u64);

impl Dice {
    fn roll(&mut self, sides: usize) -> usize {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        (self.0 % sides as u64) as usize
    }
}

#[derive(Clone, Copy, PartialEq, Debug)]
enum Kind {
    Upload,
    Requests,
    Own,
    Upgraded,
}

/// One end that Dart hears of: it sends without waiting for anybody.
struct Peer {
    kind: Kind,
    sock: TcpStream,
    sent: usize,
    heard: usize,
    /// Turns in which something of it waited and nothing was heard.
    waits: usize,
}

/// What a peer sends at a place, so that lost bytes and wrong order show.
fn pattern(at: usize, n: usize) -> Vec<u8> {
    (at..at + n).map(|i| (i % 251) as u8).collect()
}

fn whole_request(from: usize) -> Vec<u8> {
    format!("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 3\r\n\r\n{from:03}").into_bytes()
}

/// The invariant of reading: memory has a bound, and everybody who waits is
/// heard within a number of turns that only the peers of its lane set.
fn crowd(seed: u64) {
    let mut dice = Dice(seed * 0x9E37_79B9_7F4A_7C15);
    let mut lab = Lab::with(|l| {
        l.connections = 1000;
        l.idle = Duration::from_secs(60);
        l.head = Duration::from_secs(60);
        l.body = Duration::from_secs(60);
        l.stall = Duration::from_secs(60);
    });
    lab.room = 256 << 10;
    let mut peers: Vec<Peer> = Vec::new();
    let mut who = std::collections::HashMap::new();
    let mut add = |kind, sock: TcpStream, id: Option<u64>| {
        sock.set_nonblocking(true).unwrap();
        if let Some(id) = id {
            who.insert((kind == Kind::Upload, id), peers.len());
        }
        peers.push(Peer { kind, sock, sent: 0, heard: 0, waits: 0 });
    };
    for _ in 0..dice.roll(40) {
        let mut c = lab.client();
        c.write_all(b"POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 1000000000000\r\n\r\n").unwrap();
        let id = lab.until(1).id;
        lab.say = numbered(11, id, 0, None);
        add(Kind::Upload, c, Some(id));
    }
    let own = 1 + dice.roll(5);
    for i in 0..own as u64 {
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        lab.say.extend(connect(1000 + i, l.local_addr().unwrap(), 1000));
        lab.until(4);
        add(Kind::Own, l.accept().unwrap().0, Some(1000 + i));
    }
    for i in 0..dice.roll(20) as u64 {
        let mut c = lab.client();
        c.write_all(b"GET / HTTP/1.1\r\nHost: a\r\n\r\n").unwrap();
        let request = lab.until(1).id;
        let b = [&request.to_le_bytes()[..], &(2000 + i).to_le_bytes(), &[0; 8]].concat();
        lab.say = record(13, &b);
        lab.turn();
        add(Kind::Upgraded, c, Some(2000 + i));
    }
    for _ in 0..dice.roll(20) {
        let c = lab.client();
        add(Kind::Requests, c, None);
    }
    let http = peers.iter().filter(|p| matches!(p.kind, Kind::Upload | Kind::Requests)).count();
    let upgraded = peers.iter().filter(|p| p.kind == Kind::Upgraded).count();
    let flood = pattern(0, 251 * 1024);
    let mut turn = 0;
    loop {
        turn += 1;
        assert!(turn < 3000, "seed {seed}: it never ends");
        for (i, p) in peers.iter_mut().enumerate() {
            if turn > 300 {
                break; // Now everything has to arrive.
            }
            if p.kind == Kind::Requests {
                // Some with the next ones right behind.
                if p.sent == p.heard && dice.roll(4) == 0 {
                    let n = 1 + dice.roll(3);
                    p.sock.write_all(&whole_request(i).repeat(n)).unwrap();
                    p.sent += n;
                }
                continue;
            }
            // Much, a little, or nothing.
            let n = [200 << 10, 1 + dice.roll(5000), 0][dice.roll(3)];
            let from = p.sent % 251;
            p.sent += p.sock.write(&flood[from..from + n]).unwrap_or_default();
        }
        let heard: Vec<usize> = peers.iter().map(|p| p.heard).collect();
        for said in lab.turn() {
            match said.kind {
                1 => {
                    let from: usize = std::str::from_utf8(&said.bytes).unwrap().parse().unwrap();
                    peers[from].heard += 1;
                    lab.say.extend(answer(said.id, 0, 2, b"ok"));
                }
                2 | 5 => {
                    let p = &mut peers[who[&(said.kind == 2, said.id)]];
                    assert!(said.bytes == pattern(p.heard, said.bytes.len()), "seed {seed}: {:?}", p.kind);
                    p.heard += said.bytes.len();
                    if said.kind == 2 {
                        lab.say.extend(numbered(11, said.id, said.bytes.len() as u32, None));
                    }
                }
                other => panic!("seed {seed}: {other}"),
            }
        }
        assert!(lab.held <= BACKLOG + 3 * SCRATCH, "seed {seed}, turn {turn}: {} bytes wait", lab.held);
        let mut scrap = [0; 4096];
        for (p, before) in peers.iter_mut().zip(heard) {
            if p.kind == Kind::Requests {
                let _ = p.sock.read(&mut scrap);
            }
            p.waits = if p.sent > before && p.heard == before { p.waits + 1 } else { 0 };
            let lane = match p.kind {
                Kind::Own => own,
                Kind::Upgraded => upgraded,
                _ => http,
            };
            assert!(p.waits <= lane + 2, "seed {seed}, turn {turn}: {:?} waits, {lane} in its lane", p.kind);
        }
        if turn > 300 && peers.iter().all(|p| p.heard == p.sent) {
            return;
        }
    }
}

#[test]
fn everybody_is_heard_and_nothing_grows() {
    (1..=12).for_each(crowd);
}

#[test]
fn a_socket_that_was_closed_sends_on_while_the_peer_reads() {
    // Longer than a peer that takes nothing has.
    let mut lab = Lab::new();
    let l = TcpListener::bind("127.0.0.1:0").unwrap();
    lab.say = connect(7, l.local_addr().unwrap(), 1000);
    let mut peer = opened_of(&mut lab, &l);
    let all = 16 << 20;
    let mut b = [&7u64.to_le_bytes()[..], &(all as u32).to_le_bytes(), &[0; 4]].concat();
    b.resize(b.len() + all, b'x');
    lab.say = [record(6, &b), record(7, &7u64.to_le_bytes())].concat();
    lab.turn();
    let (began, mut got) = (Instant::now(), 0);
    let mut scratch = vec![0; 64 << 10];
    while began.elapsed() < Duration::from_secs(12) {
        got += peer.read(&mut scratch).unwrap();
        pause(&mut lab, Duration::from_millis(100));
    }
    assert!(got < all, "too fast to say anything");
    loop {
        lab.turn();
        match peer.read(&mut scratch) {
            Ok(0) => break,
            Ok(n) => got += n,
            Err(e) if matches!(e.kind(), ErrorKind::WouldBlock | ErrorKind::TimedOut) => {}
            Err(e) => panic!("after {got}: {e}"),
        }
    }
    assert_eq!(got, all);
}

fn opened_of(lab: &mut Lab, l: &TcpListener) -> TcpStream {
    assert_eq!(lab.until(4).number, 0);
    let peer = l.accept().unwrap().0;
    peer.set_read_timeout(Some(Duration::from_millis(5))).unwrap();
    peer
}

#[test]
fn an_upgrade_makes_no_room_for_one_more() {
    let mut lab = Lab::with(|l| l.connections = 300);
    let mut first = lab.client();
    first.write_all(GET).unwrap();
    let request = lab.until(1).id;
    let _crowd: Vec<_> = (0..400).map(|_| lab.client()).collect();
    lab.turn();
    assert!(has_more(&lab), "a turn accepted them all");
    lab.say = record(13, &[&request.to_le_bytes()[..], &7u64.to_le_bytes(), &[0; 8]].concat());
    lab.turn();
    assert_eq!(lab.core.open_connections(), 299);
}

#[test]
fn what_a_server_that_ended_had_to_say_is_not_said() {
    let mut lab = Lab::new();
    let mut crowd: Vec<_> = (0..20).map(|_| lab.client()).collect();
    pause(&mut lab, Duration::from_millis(50));
    for c in &mut crowd {
        c.write_all(GET).unwrap();
    }
    std::thread::sleep(Duration::from_millis(20));
    let l = TcpListener::bind("127.0.0.1:0").unwrap();
    lab.say = connect(7, l.local_addr().unwrap(), 1000);
    lab.room = 200; // Of the batch, Dart takes only the first.
    let first: Vec<_> = lab.turn().iter().map(|s| s.kind).collect();
    assert!(lab.held > 1000 && first.contains(&1), "{} {first:?}", lab.held);
    lab.room = 1 << 20;
    lab.say = record(12, &[]);
    let said: Vec<_> = (0..5).flat_map(|_| lab.turn()).map(|s| s.kind).collect();
    // The socket of a client is no part of the server.
    assert!(said.iter().all(|kind| *kind == 4), "{said:?}");
    assert_eq!(first.iter().chain(&said).filter(|kind| **kind == 4).count(), 1);
}
