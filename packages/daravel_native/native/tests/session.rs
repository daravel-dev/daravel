//! The loop over real connections, driven as Dart drives it.
use std::io::{ErrorKind, Read, Write};
use std::net::{Shutdown, SocketAddr, TcpListener, TcpStream};
use std::time::{Duration, Instant};

use daravel_native::batch::{BACKLOG, SCRATCH, TURN};
use daravel_native::core::{BROKEN, Core};
use daravel_native::http::{End, Limits};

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
    /// Of a request.
    target: String,
}

struct Lab {
    core: Core,
    say: Vec<u8>,
    addr: SocketAddr,
    /// Of the buffer Dart gives.
    room: usize,
    /// Bytes that waited for Dart at the end of the last turn.
    held: usize,
    /// Connections that went with a core that failed.
    lost: u64,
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
        Lab { core, say: Vec::new(), addr: ([127, 0, 0, 1], port).into(), room: 1 << 20, held: 0, lost: 0 }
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
        // Whatever a test does: who was accepted is open, or has one end.
        let census = self.core.census();
        let is = self.core.open_connections() as u64 + census[1..].iter().sum::<u64>();
        assert_eq!(census[0], is + self.lost, "{census:?}");
        self.held = self.core.backlog() + n as usize;
        let (mut at, mut all) = (0, Vec::new());
        let u32_at = |i: usize| u32::from_le_bytes(to[i..i + 4].try_into().unwrap());
        while at < n as usize {
            let kind = u32_at(at);
            let mut target = String::new();
            let (number, bytes) = if kind == 1 {
                let head = u32_at(at + 20) + u32_at(at + 24);
                assert!(head > 0);
                let from = at + 56 + u32_at(at + 20) as usize;
                target = String::from_utf8(to[from..from + u32_at(at + 24) as usize].to_vec()).unwrap();
                let body = u32_at(at + 28) as usize;
                let mut p = at + 56 + head as usize;
                for _ in 0..u16::from_le_bytes(to[at + 18..at + 20].try_into().unwrap()) {
                    p += 8 + (u32_at(p) + u32_at(p + 4)) as usize;
                }
                (u32_at(at + 52), to[p..p + body].to_vec())
            } else {
                (u32_at(at + 16), to[at + 24..at + 24 + u32_at(at + 20) as usize].to_vec())
            };
            all.push(Said {
                kind,
                id: u64::from_le_bytes(to[at + 8..at + 16].try_into().unwrap()),
                number,
                bytes,
                target,
            });
            at += u32_at(at + 4) as usize;
        }
        assert_eq!(at, n as usize);
        all
    }

    fn until_open(&mut self, count: usize) {
        let end = Instant::now() + Duration::from_secs(5);
        while self.core.open_connections() != count {
            assert!(Instant::now() < end, "{} are open", self.core.open_connections());
            self.turn();
        }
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

    /// Turns until all have gone, or Dart ends the server, and how they ended:
    /// those ends that there were.
    fn ends(&mut self, forced: bool) -> Vec<(End, u64)> {
        if forced {
            self.say.extend(record(12, b""));
        }
        let end = Instant::now() + Duration::from_secs(5);
        self.turn();
        while self.core.open_connections() > 0 {
            assert!(Instant::now() < end, "{} stay", self.core.open_connections());
            self.turn();
        }
        use End::*;
        let all = [Answered, Refused, Idle, NeverUsed, Gone, Upgraded, Unread, Handling, Unwritten, Waiting];
        let census = self.core.census();
        assert_eq!(census.len(), all.len() + 1);
        all.into_iter().map(|e| (e, census[e as usize])).filter(|e| e.1 > 0).collect()
    }
}

/// Closes with a reset.
fn reset(c: TcpStream) {
    let c = socket2::Socket::from(c);
    c.set_linger(Some(Duration::ZERO)).unwrap();
}

#[test]
fn a_clean_stop_loses_nobody() {
    let mut lab = Lab::new();
    let (mut idle, mut busy, mut refused, unused) = (lab.client(), lab.client(), lab.client(), lab.client());
    idle.write_all(GET).unwrap();
    let a = lab.until(1);
    lab.say.extend(answer(a.id, 0, 1, b"a"));
    lab.read(&mut idle, |b| b.ends_with(b"a"));
    busy.write_all(GET).unwrap();
    let b = lab.until(1);
    refused.write_all(GET).unwrap();
    let c = lab.until(1);
    lab.say.extend(record(4, b""));
    lab.say.extend(answer(b.id, 0, 1, b"b"));
    lab.say.extend(answer(c.id, 8, 1, b"c"));
    for (c, last) in [(&mut busy, "b"), (&mut refused, "c")] {
        assert!(lab.rest(c).ends_with(last));
    }
    drop((busy, refused));
    let ends = lab.ends(false);
    assert_eq!(ends, [(End::Answered, 1), (End::Refused, 1), (End::Idle, 1), (End::NeverUsed, 1)]);
    drop((idle, unused));
}

#[test]
fn what_a_forced_end_cuts_off() {
    let mut lab = Lab::new();
    let (mut handling, mut writing, mut half, unused) = (lab.client(), lab.client(), lab.client(), lab.client());
    writing.write_all(GET).unwrap();
    let a = lab.until(1);
    lab.say.extend(answer(a.id, 2 | 4, 0, b""));
    handling.write_all(GET).unwrap();
    lab.until(1);
    half.write_all(b"GET / HT").unwrap();
    lab.until_open(4);
    // Nobody has read these: the core looks as it closes them.
    let (mut fresh, mut again) = (lab.client(), lab.client());
    again.write_all(GET).unwrap();
    let b = lab.until(1);
    lab.say.extend(answer(b.id, 0, 1, b"b"));
    lab.read(&mut again, |b| b.ends_with(b"b"));
    fresh.write_all(GET).unwrap();
    again.write_all(GET).unwrap();
    std::thread::sleep(Duration::from_millis(20));
    let ends = lab.ends(true);
    assert_eq!(ends, [(End::NeverUsed, 1), (End::Unread, 3), (End::Handling, 1), (End::Unwritten, 1)]);
    drop((handling, writing, half, unused));
}

#[test]
fn clients_that_leave_are_gone_but_for_who_was_being_answered() {
    // None of them is ended by the clock, however long the large answer takes.
    let long = Duration::from_secs(30);
    let mut lab = Lab::with(|l| (l.idle, l.head, l.body, l.stall) = (long, long, long, long));
    let (unused, mut idle, mut half, mut asked) = (lab.client(), lab.client(), lab.client(), lab.client());
    let mut writing = lab.client();
    idle.write_all(GET).unwrap();
    let a = lab.until(1);
    lab.say.extend(answer(a.id, 0, 1, b"a"));
    lab.read(&mut idle, |b| b.ends_with(b"a"));
    half.write_all(b"GET / HT").unwrap();
    writing.write_all(GET).unwrap();
    let b = lab.until(1);
    // More than the system takes.
    lab.say.extend(answer(b.id, 0, 64 << 20, &vec![b'b'; 64 << 20]));
    asked.write_all(GET).unwrap();
    lab.until(1);
    drop((unused, idle, half));
    reset(asked);
    reset(writing);
    assert_eq!(lab.ends(false), [(End::Gone, 4), (End::Unwritten, 1)]);
}

#[test]
fn an_answer_that_dart_gives_up() {
    let mut lab = Lab::new();
    for begins in [false, true] {
        let mut c = lab.client();
        c.write_all(GET).unwrap();
        let a = lab.until(1);
        if begins {
            lab.say.extend(answer(a.id, 2 | 4, 0, b""));
        }
        lab.say.extend(record(3, &a.id.to_le_bytes()));
        lab.rest(&mut c);
    }
    assert_eq!(lab.ends(false), [(End::Handling, 1), (End::Unwritten, 1)]);
}

#[test]
fn a_request_behind_an_answer_that_was_not_said_to_be_the_last_is_unread() {
    let mut lab = Lab::new();
    for (close, end) in [(0, End::Unread), (1, End::Answered)] {
        let mut c = lab.client();
        c.write_all(&[GET, GET].concat()).unwrap();
        let a = lab.until(1);
        let before = lab.core.census()[end as usize];
        // The answer goes out before the stop, and the next request stays.
        lab.say.extend(answer(a.id, close, 1, b"a"));
        if close == 0 {
            lab.say.extend(record(4, b""));
        }
        assert!(lab.rest(&mut c).ends_with('a'));
        drop(c);
        lab.ends(false);
        assert_eq!(lab.core.census()[end as usize], before + 1, "{end:?}");
        lab = Lab::new();
    }
}

/// As the one before, with the request still in the system when the server ends:
/// no turn comes that would read it.
#[test]
fn a_request_that_the_core_never_read_is_unread_behind_a_good_answer() {
    for (close, asks, end) in [(0, true, End::Unread), (1, true, End::Answered), (0, false, End::Answered)] {
        let mut lab = Lab::new();
        let mut c = lab.client();
        c.write_all(GET).unwrap();
        let a = lab.until(1);
        lab.say.extend(answer(a.id, 2 | 4 | close, 0, b""));
        lab.say.extend(record(4, b""));
        lab.turn();
        if asks {
            c.write_all(GET).unwrap();
            std::thread::sleep(Duration::from_millis(20));
        }
        lab.say.extend(numbered(2, a.id, 1, Some(b"a")));
        assert_eq!(lab.ends(true), [(end, 1)], "{close} {asks}");
        let got = lab.rest(&mut c);
        assert!(got.contains("\r\n\r\n1\r\na\r\n0\r\n\r\n"), "{got}");
        assert_eq!(got.contains("connection: close"), close == 1);
    }
}

/// Dart has room for one of two requests that the core has read.
#[test]
fn a_request_that_waited_for_dart_until_the_end_is_unread() {
    let mut lab = Lab::new();
    let (mut first, mut second) = (lab.client(), lab.client());
    lab.until_open(2);
    for c in [&mut first, &mut second] {
        c.write_all(GET).unwrap();
    }
    std::thread::sleep(Duration::from_millis(20));
    lab.room = 100;
    lab.until(1);
    assert!(lab.held > 100);
    assert_eq!(lab.ends(true), [(End::Unread, 1), (End::Handling, 1)]);
    // And with a stop that reads it, and the end at once.
    let mut lab = Lab::new();
    let mut c = lab.client();
    c.write_all(GET).unwrap();
    std::thread::sleep(Duration::from_millis(20));
    lab.say.extend(record(4, b""));
    assert_eq!(lab.ends(true), [(End::Unread, 1)]);
}

/// The bodies stop, and so does Dart: some of these requests end before it has
/// heard of them.
#[test]
fn a_body_that_stops_before_dart_has_its_request_is_unread() {
    let mut lab = Lab::with(|limits| limits.body = Duration::from_millis(100));
    let mut crowd: Vec<_> = (0..20).map(|_| lab.client()).collect();
    lab.until_open(20);
    for c in &mut crowd {
        c.write_all(b"POST / HTTP/1.1\r\nhost: a\r\ncontent-length: 5000\r\n\r\n").unwrap();
    }
    std::thread::sleep(Duration::from_millis(20));
    lab.room = 150;
    let end = Instant::now() + Duration::from_secs(5);
    let mut got = lab.turn().len() as u64;
    while lab.core.open_connections() > 0 {
        assert!(Instant::now() < end);
        std::thread::sleep(Duration::from_millis(300));
        got += lab.turn().iter().filter(|s| s.kind == 1).count() as u64;
    }
    assert!((1..20).contains(&got), "{got}");
    // One came in the turn that closed all.
    assert_eq!(lab.ends(false), [(End::Unread, 21 - got), (End::Handling, got - 1)]);
}

/// The core stops behind it, and does not know yet that nothing follows.
#[test]
fn a_request_as_long_as_a_read_has_none_behind_it() {
    for (behind, end) in [(&b""[..], End::Idle), (GET, End::Unread)] {
        let mut lab = Lab::with(|limits| limits.head_bytes = 2 * SCRATCH);
        let mut c = lab.client();
        let mut long = b"GET / HTTP/1.1\r\nhost: ".to_vec();
        long.resize(SCRATCH - 4, b'a');
        long.extend(b"\r\n\r\n");
        c.write_all(&[&long, behind].concat()).unwrap();
        std::thread::sleep(Duration::from_millis(50));
        let a = lab.until(1);
        assert!(lab.core.is_queued(a.id, false), "it is not the read that ends there");
        lab.say.extend(answer(a.id, 0, 1, b"a"));
        assert_eq!(lab.ends(true), [(end, 1)]);
    }
}

/// The same at a stop, which waits for nothing of it.
#[test]
fn a_client_that_had_all_before_the_stop_is_idle() {
    let mut lab = Lab::with(|limits| limits.head_bytes = 2 * SCRATCH);
    let mut c = lab.client();
    let mut long = b"GET / HTTP/1.1\r\nhost: ".to_vec();
    long.resize(SCRATCH - 4, b'a');
    long.extend(b"\r\n\r\n");
    c.write_all(&long).unwrap();
    std::thread::sleep(Duration::from_millis(50));
    let a = lab.until(1);
    assert!(lab.core.is_queued(a.id, false), "it is not the read that ends there");
    lab.say = [answer(a.id, 0, 1, b"a"), record(4, &[])].concat();
    lab.turn();
    assert_eq!(lab.core.open_connections(), 0);
    assert_eq!(lab.core.census()[End::Idle as usize], 1);
}

/// One that never asked and one whose request Dart has: both are gone, and
/// the core has not heard of it, for want of room or of a turn.
#[test]
fn a_stop_takes_in_who_waits_for_the_place_of_clients_that_left() {
    let mut lab = Lab::with(|l| (l.connections, l.inline) = (14, 100_000));
    let mut all: Vec<_> = (0..14).map(|_| lab.client()).collect();
    lab.until_open(14);
    all[13].write_all(GET).unwrap();
    lab.until(1);
    let mut waits: Vec<_> = (0..2).map(|_| lab.client()).collect();
    for c in &mut waits {
        c.write_all(b"GET /waits HTTP/1.1\r\nHost: a\r\n\r\n").unwrap();
    }
    let post = [&b"POST /much HTTP/1.1\r\nHost: a\r\nContent-Length: 60000\r\n\r\n"[..], &[b'x'; 60_000]].concat();
    reset(all.pop().unwrap());
    drop(all.pop().unwrap());
    all.iter_mut().for_each(|c| c.write_all(&post).unwrap());
    std::thread::sleep(Duration::from_millis(50));
    lab.say = record(4, &[]);
    let mut asked = Vec::new();
    for _ in 0..50 {
        for s in lab.turn().into_iter().filter(|s| s.kind == 1) {
            lab.say.extend(answer(s.id, 0, 2, b"ok"));
            asked.push(s.target);
        }
    }
    asked.sort();
    assert_eq!(asked, [&["/much"; 12][..], &["/waits"; 2]].concat());
    waits.iter_mut().for_each(|c| assert!(lab.rest(c).ends_with("ok")));
    drop(all);
    assert_eq!(lab.ends(false), [(End::Answered, 14), (End::Gone, 2)]);
}

/// The poll does not know the socket any more, as when the system takes no
/// more into it.
#[cfg(target_os = "linux")]
#[test]
fn an_upgrade_that_the_poll_refuses_is_none() {
    use std::os::fd::{AsRawFd, BorrowedFd};
    let mut lab = Lab::new();
    let mut c = lab.client();
    c.write_all(GET).unwrap();
    let a = lab.until(1);
    let from = c.local_addr().unwrap();
    let is_it = |fd: &i32| {
        // SAFETY: a number that is no socket, or none any more, is an error of
        // the call that asks for its peer.
        let fd = unsafe { BorrowedFd::borrow_raw(*fd) };
        socket2::SockRef::from(&fd).peer_addr().is_ok_and(|peer| peer.as_socket() == Some(from))
    };
    let fd = (3..4096).find(is_it).expect("the other end is in this process");
    // SAFETY: both are open, and taking one out reads no event.
    let out = unsafe { libc::epoll_ctl(lab.core.poll.as_raw_fd(), libc::EPOLL_CTL_DEL, fd, std::ptr::null_mut()) };
    assert_eq!(out, 0);
    lab.say.extend(record(
        13,
        &[&a.id.to_le_bytes()[..], &7u64.to_le_bytes(), &2u32.to_le_bytes(), &[0; 4], b"hi", &[0; 6]].concat(),
    ));
    let said = lab.until(6);
    assert!(said.id == 7 && said.number > 0, "{said:?}");
    assert_eq!(lab.ends(false), [(End::Unwritten, 1)]);
    assert_eq!(lab.rest(&mut c), "", "nobody told the client that it has a WebSocket");
}

#[test]
fn what_the_core_refuses_itself_is_answered() {
    let mut lab = Lab::new();
    let (mut bad, mut late, unused) = (lab.client(), lab.client(), lab.client());
    bad.write_all(b"GET / HTTP/1.1\r\nHost: a\r\nno field\r\n\r\n").unwrap();
    late.write_all(b"GET / HT").unwrap();
    assert!(lab.rest(&mut bad).starts_with("HTTP/1.1 400 "));
    assert!(lab.rest(&mut late).starts_with("HTTP/1.1 408 "));
    drop((bad, late));
    // The time of an idle one is over, too.
    assert_eq!(lab.ends(false), [(End::Answered, 2), (End::NeverUsed, 1)]);
    drop(unused);
}

#[test]
fn who_leaves_http_is_upgraded_and_a_core_that_failed_has_no_end_for_the_others() {
    let mut lab = Lab::new();
    let (mut c, _other) = (lab.client(), lab.client());
    c.write_all(GET).unwrap();
    let a = lab.until(1);
    lab.say.extend(record(13, &[&a.id.to_le_bytes()[..], &7u64.to_le_bytes(), &[0; 8]].concat()));
    lab.until_open(1);
    let before = lab.core.census();
    assert_eq!((before[0], before[End::Upgraded as usize]), (2, 1));
    lab.core.reset();
    assert_eq!((lab.core.census(), lab.core.open_connections()), (before, 0));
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
    lab.lost = 1;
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

/// The system tells the poll of each shutdown, also of one that ended before:
/// to say it again at that event would be a turn for nothing, without end.
#[test]
fn an_end_is_said_once() {
    let mut lab = Lab::new();
    let mut peer = opened(&mut lab);
    lab.say.extend(record(9, &9u64.to_le_bytes()));
    for _ in 0..5 {
        assert!(lab.turn().is_empty());
    }
    let mut events = mio::Events::with_capacity(8);
    lab.core.poll.poll(&mut events, Some(Duration::from_millis(20))).unwrap();
    assert_eq!(events.iter().count(), 0);
    // The other way is still open.
    assert_eq!(peer.read(&mut [0; 8]).unwrap(), 0);
    peer.write_all(b"still").unwrap();
    assert_eq!(lab.until(5).bytes, b"still");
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
    let (mut most, mut heard) = (0, 0);
    for _ in 0..200 {
        // Slower than the peer.
        std::thread::sleep(Duration::from_millis(1));
        heard += lab.turn().iter().filter(|s| s.kind == 5).count();
        most = most.max(lab.core.backlog());
    }
    assert!(most <= 640 << 10 && heard > 100, "{most} {heard}");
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

/// Dart may wait for a write to one that left HTTP, and read nothing meanwhile:
/// it hears that the write failed, whichever of the two it said first. No event
/// says so, for the one of the reset came while there was more to read than one
/// go takes. Without a write, all that the client had said comes before the end,
/// once Dart reads on.
#[test]
fn a_pause_hides_no_write_that_failed() {
    let write = record(6, &[&9u64.to_le_bytes()[..], &1u32.to_le_bytes(), &[0; 4], b"x"].concat());
    let (pause, reads_on) = (numbered(8, 9, 1, None), numbered(8, 9, 0, None));
    for says in [&[&write, &pause][..], &[&pause, &write], &[&pause]] {
        let mut lab = Lab::new();
        let mut c = lab.client();
        c.write_all(GET).unwrap();
        let request = lab.until(1).id;
        lab.say = record(13, &[&request.to_le_bytes()[..], &9u64.to_le_bytes(), &[0; 8]].concat());
        lab.turn();
        fill(&mut c);
        reset(c);
        std::thread::sleep(Duration::from_millis(20));
        assert!(lab.turn().iter().all(|s| s.kind == 5));
        assert!(lab.core.is_queued(9, true), "nothing is left to read");
        lab.say = says.iter().flat_map(|one| one.iter().copied()).collect();
        let is_read = says.len() == 1;
        if is_read {
            assert!((0..5).all(|_| lab.turn().is_empty()));
            lab.say = reads_on.clone();
        }
        let said: Vec<_> = (0..5).flat_map(|_| lab.turn()).collect();
        let (end, rest) = said.split_last().expect("nothing is told");
        assert_eq!((end.kind, end.id, end.number != 0), (6, 9, true));
        assert!(rest.iter().all(|s| s.kind == 5) && rest.is_empty() != is_read, "{} more", rest.len());
        assert_eq!(lab.core.sockets(true), 0);
    }
}

/// A read that comes back short ends the turn of a socket, unless the event said
/// that there is an end or an error behind it: no other event says so again.
#[test]
fn what_lies_behind_the_last_bytes_is_heard() {
    for resets in [false, true] {
        let mut lab = Lab::new();
        let mut peer = opened(&mut lab);
        let mut c = lab.client();
        lab.turn();
        peer.write_all(b"bye").unwrap();
        c.write_all(GET).unwrap();
        for s in [&peer, &c] {
            if resets {
                socket2::SockRef::from(s).set_linger(Some(Duration::ZERO)).unwrap();
            } else {
                s.shutdown(Shutdown::Write).unwrap();
            }
        }
        let keeps = (!resets).then_some((peer, c));
        std::thread::sleep(Duration::from_millis(20));
        // One turn has it all.
        let said = lab.turn();
        let of_peer: Vec<_> =
            said.iter().filter(|s| s.id == 9).map(|s| (s.kind, s.number != 0, &s.bytes[..])).collect();
        assert_eq!(of_peer, [(5, false, &b"bye"[..]), (6, resets, &b""[..])], "resets: {resets}");
        let asked: Vec<_> = said.iter().filter(|s| s.kind == 1).map(|s| s.id).collect();
        assert_eq!(asked.len(), 1);
        assert_eq!(said.iter().filter(|s| s.kind == 3).count(), resets as usize);
        // Who has ended asks nothing more, and the answer says so.
        if let Some((_peer, mut c)) = keeps {
            lab.say = answer(asked[0], 0, 1, b"1");
            let got = lab.rest(&mut c);
            assert!(got.ends_with("connection: close\r\n\r\n1"), "{got}");
        }
    }
}

/// A read ends at an urgent byte as well, and no event tells of what lies
/// behind it: that comes with the next bytes, and nothing is lost.
#[test]
#[cfg(all(target_os = "linux", not(miri)))]
fn a_read_that_ends_at_an_urgent_byte_loses_nothing() {
    let mut lab = Lab::new();
    let mut peer = opened(&mut lab);
    peer.write_all(b"with").unwrap();
    assert_eq!(socket2::SockRef::from(&peer).send_out_of_band(b"U").unwrap(), 1);
    peer.write_all(b"behind").unwrap();
    std::thread::sleep(Duration::from_millis(20));
    let mut got: Vec<u8> = (0..5).flat_map(|_| lab.turn()).flat_map(|s| s.bytes).collect();
    peer.write_all(b"!").unwrap();
    while !got.ends_with(b"!") {
        got.extend(lab.until(5).bytes);
    }
    assert_eq!(got, b"withbehind!");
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

/// The tests with a crowd, one by one: a process may have 1024 descriptors
/// only.
static CROWD: std::sync::Mutex<()> = std::sync::Mutex::new(());

#[test]
fn a_crowd_is_accepted_over_several_turns() {
    let _alone = CROWD.lock();
    let mut lab = Lab::with(|l| l.connections = 2000);
    let crowd: Vec<_> = (0..300).map(|_| lab.client()).collect();
    lab.turn();
    assert!(has_more(&lab));
    lab.turn();
    assert_eq!(lab.core.open_connections(), 300);
    drop(crowd);
}

/// Also when others connect while it accepts, which the poll tells of anew.
#[test]
fn a_turn_accepts_its_share_and_no_more() {
    let _alone = CROWD.lock();
    let mut lab = Lab::with(|l| l.connections = 2000);
    let _crowd: Vec<_> = (0..300).map(|_| lab.client()).collect();
    let (addr, (begun, begins)) = (lab.addr, std::sync::mpsc::channel());
    let others = std::thread::spawn(move || {
        let connect = |_| {
            let c = TcpStream::connect(addr).unwrap();
            begun.send(()).unwrap();
            c
        };
        (0..100).map(connect).collect::<Vec<_>>()
    });
    begins.recv().unwrap();
    lab.turn();
    assert_eq!(lab.core.open_connections(), 256);
    let _others = others.join().unwrap();
    lab.until_open(400);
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
            let n: usize = (0..8).map(|_| c.write(&vec![b'x'; 1 << 20]).unwrap_or_default()).sum();
            // Of one that Dart closed no more is read.
            sent += if kind == 1 { n.min(512 << 10) } else { n };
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
fn a_broken_body_waits_for_its_answer_as_long_as_a_body_may() {
    const POST: &[u8] = b"POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n";
    for late in [false, true] {
        // Late: nothing comes of the body, and its time ends it.
        let mut lab = Lab::with(|l| l.body = Duration::from_secs(1));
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
    /// Its number in the crowd, and in its targets.
    me: usize,
    sock: Option<TcpStream>,
    /// Where it is connected to, or refused.
    listener: Option<TcpListener>,
    /// What Dart calls it: a request, or a socket.
    id: u64,
    is_open: bool,
    /// Its side is closed.
    ended: bool,
    /// It left, whatever was still to come.
    gone: bool,
    paused: bool,
    /// What Dart wrote to a socket, and what of it arrived.
    due: usize,
    got: usize,
    /// Dart asked to be told when all of it is out, and waits so many turns.
    asked: Option<usize>,
    /// Dart ended its side.
    shut: bool,
    /// Bytes.
    sent: usize,
    /// Bytes, of those that were sent.
    heard: usize,
    /// Turns in which something of it waited and nothing was heard.
    waits: usize,
}

/// What a peer sends at a place, so that lost bytes and wrong order show.
fn pattern(at: usize, n: usize) -> Vec<u8> {
    (at..at + n).map(|i| (i % 251) as u8).collect()
}

/// How long each of the requests of one that sends them whole is.
const REQ: usize = 1000;

fn whole_requests(from: usize, n: usize) -> Vec<u8> {
    let head = format!("POST /{from} HTTP/1.1\r\nHost: a\r\nContent-Length: 2\r\nX: ");
    [head.as_bytes(), &vec![b'x'; REQ - head.len() - 6], b"\r\n\r\nok"].concat().repeat(n)
}

impl Peer {
    /// A new connection in place of the one it had.
    fn open(&mut self, lab: &mut Lab, next: &mut u64, refused: bool) {
        (self.is_open, self.ended, self.paused, self.gone) = (false, false, false, false);
        (self.due, self.got, self.asked, self.shut) = (0, 0, None, false);
        (self.sent, self.heard, self.waits) = (0, 0, 0);
        if self.kind == Kind::Own {
            *next += 1;
            self.id = *next;
            let l = TcpListener::bind("127.0.0.1:0").unwrap();
            lab.say.extend(connect(self.id, l.local_addr().unwrap(), 60_000));
            // Nobody listens there any more when the connect comes.
            self.listener = (!refused).then_some(l);
            self.sock = None;
            return;
        }
        // What still comes for the last one is not for this.
        self.id = 0;
        let mut c = lab.client();
        let me = self.me;
        match self.kind {
            Kind::Upload => write!(c, "POST /{me} HTTP/1.1\r\nHost: a\r\nContent-Length: 1000000000000\r\n\r\n"),
            Kind::Upgraded => write!(c, "GET /{me} HTTP/1.1\r\nHost: a\r\n\r\n"),
            _ => Ok(()),
        }
        .unwrap();
        c.set_nonblocking(true).unwrap();
        self.is_open = self.kind == Kind::Requests;
        self.sock = Some(c);
    }

    /// The next requests of one that sends them whole, now and then so many
    /// that one go does not read them all, and now and then the last ones.
    fn ask(&mut self, dice: &mut Dice, more: bool) {
        let cut = self.sent % REQ;
        let more = more && !self.ended && self.sent - self.heard < 3 * REQ && dice.roll(4) == 0;
        let n = if more { [1, 2, 3, 100][dice.roll(4)] } else { (cut > 0) as usize };
        if n > 0 {
            let b = whole_requests(self.me, n);
            self.sent += self.sock.as_mut().unwrap().write(&b[cut..]).unwrap_or_default();
        }
        if more && self.sent.is_multiple_of(REQ) && dice.roll(4) == 0 {
            self.sock.as_mut().unwrap().shutdown(Shutdown::Write).unwrap();
            self.ended = true;
        }
    }

    /// What Dart does to a socket between its reads.
    fn writes(&mut self, lab: &mut Lab, dice: &mut Dice) {
        if self.shut {
            return;
        }
        if dice.roll(12) == 0 {
            let b = pattern(self.due, [10, 100 << 10][dice.roll(2)]);
            self.due += b.len();
            let head = [&self.id.to_le_bytes()[..], &(b.len() as u32).to_le_bytes(), &[0; 4]].concat();
            lab.say.extend(record(6, &[head, b].concat()));
            if self.asked.is_none() && dice.roll(2) == 0 {
                lab.say.extend(record(10, &self.id.to_le_bytes()));
                self.asked = Some(0);
            }
            if dice.roll(5) == 0 {
                lab.say.extend(record(9, &self.id.to_le_bytes()));
                self.shut = true;
            }
        }
        if dice.roll(40) == 0 {
            // With something unread, that is a reset.
            if dice.roll(2) == 0 {
                self.sock.as_ref().unwrap().shutdown(Shutdown::Write).unwrap();
            }
            (self.sock, self.gone) = (None, true);
            // Who does not read hears nothing of a plain end.
            if std::mem::take(&mut self.paused) {
                lab.say.extend(numbered(8, self.id, 0, None));
            }
        }
    }

    /// Reads what Dart wrote to its socket.
    fn takes(&mut self, scrap: &mut [u8]) {
        let Some(sock) = &mut self.sock else { return };
        while let Ok(n) = sock.read(scrap) {
            if n == 0 {
                assert!(self.shut && self.got == self.due, "the end after {} of {}", self.got, self.due);
                break;
            }
            assert!(scrap[..n] == pattern(self.got, n), "other bytes");
            self.got += n;
        }
    }

    /// Reads its answers, and tells how much came and whether the end did.
    fn reads(&mut self, scrap: &mut [u8]) -> (usize, bool) {
        let mut got = 0;
        loop {
            match self.sock.as_mut().unwrap().read(scrap) {
                Ok(0) => return (got, true),
                Ok(n) => got += n,
                Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => return (got, false),
                Err(e) => panic!("{e}"),
            }
        }
    }

    /// Dart is done with it, in the middle of whatever it sends.
    fn close(&mut self, lab: &mut Lab) {
        let op = if self.kind == Kind::Upload { 3 } else { 7 };
        lab.say.extend(record(op, &self.id.to_le_bytes()));
    }
}

/// The invariant of reading: memory has a bound, and everybody who waits is
/// heard within a number of turns that only the peers of its lane set. Slots
/// change their owner all the time, so that nothing of one life may reach the
/// next.
fn crowd(seed: u64) {
    let mut dice = Dice(seed.wrapping_mul(0x9E37_79B9_7F4A_7C15));
    let mut lab = Lab::with(|l| {
        l.connections = 1000;
        l.idle = Duration::from_secs(60);
        l.head = Duration::from_secs(60);
        l.body = Duration::from_secs(60);
        l.stall = Duration::from_secs(60);
    });
    lab.room = 256 << 10;
    let (own, upgraded) = (1 + dice.roll(5), dice.roll(20));
    let http = dice.roll(40) + dice.roll(20);
    let mut next = 1000;
    let mut peers = Vec::new();
    for me in 0..own + upgraded + http {
        let kind = match me {
            n if n < own => Kind::Own,
            n if n < own + upgraded => Kind::Upgraded,
            _ if dice.roll(3) > 0 => Kind::Upload,
            _ => Kind::Requests,
        };
        let (sock, listener) = (None, None);
        let mut p = Peer {
            kind,
            me,
            sock,
            listener,
            id: 0,
            is_open: false,
            ended: false,
            gone: false,
            paused: false,
            due: 0,
            got: 0,
            asked: None,
            shut: false,
            sent: 0,
            heard: 0,
            waits: 0,
        };
        p.open(&mut lab, &mut next, false);
        peers.push(p);
    }
    let flood = pattern(0, 251 * 1024);
    let mut scrap = vec![0; 1 << 20];
    let mut gone = std::collections::HashSet::new();
    let mut turn = 0;
    loop {
        turn += 1;
        assert!(turn < 3000, "seed {seed}: it never ends");
        // After that, everything has to arrive.
        let more = turn <= 300;
        for p in peers.iter_mut().filter(|p| p.is_open && !p.gone) {
            if p.kind == Kind::Requests {
                p.ask(&mut dice, more);
                continue;
            }
            if p.kind != Kind::Upload && (p.paused || more) && dice.roll(10) == 0 {
                p.paused = !p.paused;
                lab.say.extend(numbered(8, p.id, p.paused as u32, None));
            }
            if !more {
                continue;
            }
            if dice.roll(15) == 0 {
                p.close(&mut lab);
                gone.insert((p.kind == Kind::Upload, p.id));
                p.open(&mut lab, &mut next, dice.roll(3) == 0);
                continue;
            }
            if p.kind != Kind::Upload {
                p.writes(&mut lab, &mut dice);
                if p.gone {
                    continue;
                }
            }
            // Much, a little, or nothing.
            let n = [200 << 10, 1 + dice.roll(5000), 0][dice.roll(3)];
            let from = p.sent % 251;
            p.sent += p.sock.as_mut().unwrap().write(&flood[from..from + n]).unwrap_or_default();
        }
        let heard: Vec<usize> = peers.iter().map(|p| p.heard).collect();
        for said in lab.turn() {
            let what = format!("seed {seed}, turn {turn}: {} of {} {:?}", said.kind, said.id, said.target);
            if said.kind == 1 {
                let p = &mut peers[said.target[1..].parse::<usize>().unwrap()];
                match p.kind {
                    Kind::Upload => {
                        (p.id, p.is_open) = (said.id, true);
                        lab.say.extend(numbered(11, said.id, 0, None));
                    }
                    Kind::Upgraded => {
                        next += 1;
                        (p.id, p.is_open) = (next, true);
                        let b = [&said.id.to_le_bytes()[..], &next.to_le_bytes(), &[0; 8]].concat();
                        lab.say.extend(record(13, &b));
                    }
                    _ => {
                        (p.heard, p.id) = (p.heard + REQ, said.id);
                        // Some answers wait for the client to read.
                        let body = &flood[..[2, 2, 2, flood.len()][dice.roll(4)]];
                        lab.say.extend(answer(said.id, 0, body.len() as u64, body));
                    }
                }
                continue;
            }
            let is_body = said.kind == 2;
            let Some(p) = peers.iter_mut().find(|p| p.id == said.id && (p.kind == Kind::Upload) == is_body) else {
                assert!(gone.contains(&(is_body, said.id)), "{what}: of whom?");
                continue;
            };
            match said.kind {
                // What a socket says first, whatever becomes of it.
                4 => {
                    assert!(!p.is_open, "{what}: again");
                    match &p.listener {
                        Some(l) if said.number == 0 => {
                            let c = l.accept().unwrap().0;
                            c.set_nonblocking(true).unwrap();
                            (p.sock, p.is_open) = (Some(c), true);
                        }
                        None if said.number != 0 => p.open(&mut lab, &mut next, false),
                        _ => panic!("{what}: {}", said.number),
                    }
                }
                2 | 5 => {
                    assert!(p.is_open, "{what}: before it is open");
                    assert!(said.bytes == pattern(p.heard, said.bytes.len()), "{what}: other bytes");
                    p.heard += said.bytes.len();
                    if is_body {
                        lab.say.extend(numbered(11, said.id, said.bytes.len() as u32, None));
                    }
                }
                7 => {
                    assert!(p.asked.take().is_some(), "{what}: nobody asked");
                    assert!(p.gone || p.got + (8 << 20) > p.due);
                }
                // Whether it ended or broke: Dart closes it.
                6 if p.gone => {
                    p.close(&mut lab);
                    gone.insert((false, p.id));
                    p.open(&mut lab, &mut next, false);
                }
                _ => panic!("{what}: {}", said.number),
            }
        }
        assert!(lab.held <= BACKLOG + 3 * SCRATCH, "seed {seed}, turn {turn}: {} bytes wait", lab.held);
        for (p, before) in peers.iter_mut().zip(heard) {
            let mut waits = !p.is_open || (p.gone || p.sent > before) && p.heard == before && !p.paused;
            if matches!(p.kind, Kind::Own | Kind::Upgraded) {
                p.takes(&mut scrap);
                if let Some(turns) = &mut p.asked {
                    *turns += 1;
                    assert!(*turns < 100, "seed {seed}, turn {turn}: {:?} is not told, {} of {}", p.kind, p.got, p.due);
                }
            }
            if p.kind == Kind::Requests {
                let (got, end) = p.reads(&mut scrap);
                let is_done = p.ended && p.heard == p.sent;
                waits = got == 0 && (is_done || p.heard == before && p.sent >= before + REQ);
                if end {
                    assert!(is_done, "seed {seed}, turn {turn}: the end after {} of {}", p.heard, p.sent);
                    p.open(&mut lab, &mut next, false);
                    continue;
                }
            }
            // Who is not in the queue waits for TCP, which may take its time;
            // whoever is forgotten there keeps this from ending.
            let is_socket = matches!(p.kind, Kind::Own | Kind::Upgraded);
            waits &= p.id != 0 && lab.core.is_queued(p.id, is_socket);
            p.waits = if waits { p.waits + 1 } else { 0 };
            let lane = match p.kind {
                // With those that Dart closed, whose peers send on.
                Kind::Own => own.max(lab.core.sockets(false)),
                Kind::Upgraded => upgraded.max(lab.core.sockets(true)),
                // With the heads of those that are to be upgraded.
                _ => http.max(lab.core.open_connections()),
            };
            // To open takes some turns more: accepted, read, handed over; and
            // the head of an upgrade waits in the lane of HTTP.
            let most = lane
                + 2
                + if p.is_open && p.kind != Kind::Requests {
                    0
                } else {
                    3 + if p.kind == Kind::Upgraded { http } else { 0 }
                };
            assert!(
                p.waits <= most,
                "seed {seed}, turn {turn}: {:?} waits {} turns, {lane} in its lane",
                p.kind,
                p.waits
            );
        }
        if turn > 300
            && peers.iter().all(|p| p.is_open && !p.gone && p.heard == p.sent && p.got == p.due && p.asked.is_none())
        {
            return;
        }
    }
}

#[test]
fn everybody_is_heard_and_nothing_grows() {
    // Another number runs more of them.
    let seeds = std::env::var("CROWDS").map_or(12, |n| n.parse().unwrap());
    (1..=seeds).for_each(crowd);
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

/// However much it still reads.
#[test]
fn a_socket_that_was_closed_has_an_end() {
    let mut lab = Lab::new();
    lab.core.closes_within(Duration::from_secs(2));
    let mut peer = opened(&mut lab);
    let all = 16 << 20;
    let b = [&9u64.to_le_bytes()[..], &(all as u32).to_le_bytes(), &[0; 4], &vec![b'x'; all]].concat();
    lab.say = [record(6, &b), record(7, &9u64.to_le_bytes())].concat();
    lab.turn();
    let began = Instant::now();
    let mut scratch = vec![0; 64 << 10];
    while lab.core.sockets(false) > 0 {
        assert!(began.elapsed() < Duration::from_secs(4), "it is still here");
        let _ = peer.read(&mut scratch);
        pause(&mut lab, Duration::from_millis(50));
    }
    assert!(began.elapsed() >= Duration::from_secs(2));
}

/// One that left HTTP too, and with nothing to send: the time for the client's
/// last word is a part of it.
#[test]
fn an_upgraded_connection_that_was_closed_has_the_same_end() {
    let mut lab = Lab::new();
    lab.core.closes_within(Duration::from_millis(100));
    let mut c = lab.client();
    c.write_all(b"GET / HTTP/1.1\r\nHost: a\r\n\r\n").unwrap();
    let id = lab.until(1).id;
    lab.say =
        [record(13, &[id.to_le_bytes(), 9u64.to_le_bytes(), [0; 8]].concat()), record(7, &9u64.to_le_bytes())].concat();
    lab.turn();
    assert_eq!(lab.core.sockets(true), 1, "the client has the time for a last word");
    let began = Instant::now();
    while lab.core.sockets(true) > 0 {
        assert!(began.elapsed() < Duration::from_secs(1), "it is still here");
        pause(&mut lab, Duration::from_millis(20));
    }
}

fn opened_of(lab: &mut Lab, l: &TcpListener) -> TcpStream {
    assert_eq!(lab.until(4).number, 0);
    let peer = l.accept().unwrap().0;
    peer.set_read_timeout(Some(Duration::from_millis(5))).unwrap();
    peer
}

#[test]
fn an_upgrade_makes_no_room_for_one_more() {
    let _alone = CROWD.lock();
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

#[test]
fn a_connect_is_the_first_that_a_socket_tells_of() {
    // The slot and the place in the queue of one that is closed as the next
    // one connects.
    for refused in [true, false] {
        let mut lab = Lab::new();
        lab.room = 100 << 10;
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        lab.say = connect(1, l.local_addr().unwrap(), 1000);
        let mut peer = opened_of(&mut lab, &l);
        peer.set_nonblocking(true).unwrap();
        let _ = peer.write(&vec![b'x'; 4 << 20]);
        std::thread::sleep(Duration::from_millis(20));
        lab.turn();
        assert!(has_more(&lab));
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        lab.say = [record(7, &1u64.to_le_bytes()), connect(2, l.local_addr().unwrap(), 1000)].concat();
        let l = (!refused).then_some(l);
        let mut said = Vec::new();
        while !said.iter().any(|s: &Said| s.id == 2) {
            said = lab.turn();
        }
        let first = said.iter().find(|s| s.id == 2).unwrap();
        assert_eq!((first.kind, first.number != 0), (4, refused));
        drop(l);
    }
}

#[test]
fn a_request_that_dart_has_not_got_at_the_stop_is_not_served() {
    let mut lab = Lab::new();
    let mut c = lab.client();
    c.write_all(&GET.repeat(2)).unwrap();
    let id = lab.until(1).id;
    lab.say = [answer(id, 0, 2, b"ok"), record(4, &[])].concat();
    let began = Instant::now();
    let mut said = lab.turn();
    let got = lab.rest(&mut c);
    said.extend(lab.turn());
    assert!(said.iter().all(|s| s.kind != 1), "{said:?}");
    // The first answer is whole, and then the end, at once.
    assert!(got.ends_with("\r\n\r\nok") && got.matches("200 OK").count() == 1, "{got:?}");
    assert!(began.elapsed() < Duration::from_secs(1));
}

#[test]
fn what_came_behind_a_long_answer_is_served_though_the_client_ended() {
    let mut lab = Lab::new();
    let mut c = lab.client();
    c.write_all(&GET.repeat(2)).unwrap();
    c.shutdown(Shutdown::Write).unwrap();
    let id = lab.until(1).id;
    // More than the socket takes at once: the event that empties it says too
    // that the client ended.
    let long = vec![b'x'; 8 << 20];
    lab.say = answer(id, 0, long.len() as u64, &long);
    let mut got = 0;
    let mut scrap = vec![0; 1 << 20];
    let end = Instant::now() + Duration::from_secs(5);
    let second = loop {
        assert!(Instant::now() < end, "it is not served, after {got} bytes");
        got += c.read(&mut scrap).unwrap_or_default();
        if let Some(s) = lab.turn().into_iter().find(|s| s.kind == 1) {
            break s.id;
        }
    };
    lab.say = answer(second, 0, 2, b"ok");
    assert!(lab.rest(&mut c).ends_with("\r\n\r\nok"));
}

#[test]
fn a_stop_takes_in_all_who_connected_before_it() {
    let _alone = CROWD.lock();
    let mut lab = Lab::with(|l| l.connections = 2000);
    let mut crowd: Vec<_> = (0..300).map(|_| lab.client()).collect();
    crowd.iter_mut().for_each(|c| c.write_all(GET).unwrap());
    lab.say = record(4, &[]);
    let mut served = 0;
    for _ in 0..100 {
        for s in lab.turn().iter().filter(|s| s.kind == 1) {
            served += 1;
            lab.say.extend(answer(s.id, 0, 2, b"ok"));
        }
    }
    assert_eq!(served, 300);
}

/// More of them than the system tells of at once, and a slow turn after the
/// stop: whose request was there at the stop is not cut for saying nothing.
#[test]
fn a_stop_reads_all_whom_it_takes_in() {
    let _alone = CROWD.lock();
    let mut lab = Lab::with(|l| l.connections = 2000);
    for _ in 0..600 {
        // Gone before its turn, so that it costs this process no descriptor.
        lab.client().write_all(GET).unwrap();
    }
    // As Dart says it between two turns: the core only takes.
    assert_ne!(lab.core.turn(&record(4, &[]), &mut [], Duration::ZERO), BROKEN);
    std::thread::sleep(Duration::from_millis(300));
    let mut served = 0;
    for _ in 0..20 {
        served += lab.turn().iter().filter(|s| s.kind == 1).count();
    }
    assert_eq!(served, 600);
}

/// A socket that sends so much that nobody else has room.
fn crowded(lab: &mut Lab) -> TcpStream {
    lab.room = 100 << 10;
    let l = TcpListener::bind("127.0.0.1:0").unwrap();
    lab.say.extend(connect(1, l.local_addr().unwrap(), 1000));
    let mut flood = opened_of(lab, &l);
    flood.set_nonblocking(true).unwrap();
    let _ = flood.write(&vec![b'x'; 4 << 20]);
    for _ in 0..100 {
        lab.turn();
        if lab.held >= BACKLOG {
            return flood;
        }
    }
    panic!("there is room");
}

#[test]
fn what_came_without_room_behind_a_request_is_served() {
    let mut lab = Lab::new();
    let mut c = lab.client();
    c.write_all(&GET.repeat(2)).unwrap();
    let first = lab.until(1).id;
    let _flood = crowded(&mut lab);
    c.write_all(GET).unwrap();
    std::thread::sleep(Duration::from_millis(20));
    lab.turn();
    lab.say.extend(answer(first, 0, 2, b"ok"));
    let mut served = 1;
    let end = Instant::now() + Duration::from_millis(800);
    while served < 3 && Instant::now() < end {
        for s in lab.turn().iter().filter(|s| s.kind == 1) {
            served += 1;
            lab.say.extend(answer(s.id, 0, 2, b"ok"));
        }
    }
    assert_eq!(served, 3);
}

#[test]
fn a_streamed_answer_goes_on_after_its_request_broke() {
    let mut lab = Lab::new();
    let mut c = lab.client();
    c.write_all(b"POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n").unwrap();
    let id = lab.until(1).id;
    lab.say = [answer(id, 2 | 4, 0, b""), numbered(11, id, 0, None)].concat();
    lab.turn();
    c.write_all(b"no size\r\n").unwrap();
    lab.until(2);
    // More than the socket takes at once, so that an event sends the rest.
    let long = vec![b'x'; 8 << 20];
    lab.say = numbered(2, id, 2, Some(&long));
    let mut got = lab.read(&mut c, |g| g.len() > long.len());
    lab.turn();
    lab.say = numbered(2, id, 1, Some(b"end"));
    got.push_str(&lab.rest(&mut c));
    assert!(got.ends_with("3\r\nend\r\n0\r\n\r\n"), "{}", got.len());
}

#[test]
fn a_reset_is_heard_though_the_socket_waited_its_turn() {
    let mut lab = Lab::new();
    let mut peer = opened(&mut lab);
    // It has something to read, and does not.
    lab.say = record(6, &[&9u64.to_le_bytes()[..], &3u32.to_le_bytes(), &0u32.to_le_bytes(), b"abc"].concat());
    let _flood = crowded(&mut lab);
    peer.write_all(b"last").unwrap();
    peer.shutdown(Shutdown::Write).unwrap();
    drop(peer);
    let mut said = Vec::new();
    for _ in 0..200 {
        said.extend(lab.turn().into_iter().filter(|s| s.id == 9));
    }
    assert_eq!(said.iter().map(|s| (s.kind, s.number != 0)).collect::<Vec<_>>(), [(5, false), (6, true)]);
}

/// To send takes the error of the system, and the read that has to wait for its
/// turn finds nothing but an end.
#[test]
fn a_reset_is_heard_though_bytes_waited_to_be_sent() {
    let mut lab = Lab::new();
    let mut peer = opened(&mut lab);
    // More than the buffers take.
    let b = [&9u64.to_le_bytes()[..], &(16u32 << 20).to_le_bytes(), &[0; 4], &vec![b'x'; 16 << 20]].concat();
    lab.say = record(6, &b);
    pause(&mut lab, Duration::from_millis(20));
    let _flood = crowded(&mut lab);
    peer.write_all(b"last").unwrap();
    // With bytes unread, which resets the connection.
    drop(peer);
    let mut said = Vec::new();
    for _ in 0..200 {
        said.extend(lab.turn().into_iter().filter(|s| s.id == 9 && s.kind == 6));
    }
    assert_eq!(said.iter().map(|s| s.number != 0).collect::<Vec<_>>(), [true]);
}

/// Nor may a client that sends on be read for as long as it likes.
#[test]
fn a_flood_after_the_close_is_cut_off() {
    // With all sent, and with bytes that the client does not take.
    for unsent in [0, 16 << 20] {
        let mut lab = Lab::new();
        let mut c = lab.client();
        c.write_all(GET).unwrap();
        let id = lab.until(1).id;
        lab.say = record(13, &[&id.to_le_bytes()[..], &5u64.to_le_bytes(), &[0; 8]].concat());
        lab.turn();
        let b = [&5u64.to_le_bytes()[..], &(unsent as u32).to_le_bytes(), &[0; 4], &vec![b'x'; unsent]].concat();
        lab.say = [record(6, &b), record(7, &5u64.to_le_bytes())].concat();
        c.set_nonblocking(true).unwrap();
        let (mut sent, began) = (0, Instant::now());
        while began.elapsed() < Duration::from_millis(1500) {
            lab.turn();
            match c.write(&[b'y'; 65536]) {
                Ok(n) => sent += n,
                Err(e) if e.kind() == ErrorKind::WouldBlock => {}
                Err(_) => break,
            }
        }
        // What the buffers of both systems hold, and little more.
        assert!(sent < 24 << 20, "{} MB with {unsent} unsent", sent >> 20);
        assert_eq!(unsent == 0, lab.core.sockets(true) == 0);
    }
}

/// The system says that there is room only once a good part of its buffer is
/// free, so the last bytes may go out when the time to close has run out.
#[test]
fn the_last_word_arrives_though_only_the_clock_sent_it() {
    // What the system takes for a peer that does not read.
    let l = TcpListener::bind("127.0.0.1:0").unwrap();
    let mut from = TcpStream::connect(l.local_addr().unwrap()).unwrap();
    let _to = l.accept().unwrap().0;
    from.set_nonblocking(true).unwrap();
    let (mut takes, mut full) = (0, 0);
    while full < 3 {
        // It makes more room for a while yet after it has taken no more once.
        match from.write(&[b'x'; 65536]) {
            Ok(n) => (takes, full) = (takes + n, 0),
            Err(_) => full += 1,
        }
        std::thread::sleep(Duration::from_millis(if full == 0 { 1 } else { 50 }));
    }
    let mut lab = Lab::new();
    let mut c = lab.client();
    c.write_all(GET).unwrap();
    let id = lab.until(1).id;
    lab.say = record(13, &[&id.to_le_bytes()[..], &5u64.to_le_bytes(), &[0; 8]].concat());
    lab.turn();
    // It may take a little more the next time.
    let all = takes + (32 << 10);
    let b = [&5u64.to_le_bytes()[..], &(all as u32).to_le_bytes(), &[0; 4], &vec![b'x'; all]].concat();
    lab.say = [record(6, &b), record(7, &5u64.to_le_bytes())].concat();
    pause(&mut lab, Duration::from_millis(9500));
    assert_eq!(lab.core.sockets(true), 1, "the system took all {all} of it, and nothing waits");
    let mut got = vec![0; 100 << 10];
    c.read_exact(&mut got).unwrap();
    pause(&mut lab, Duration::from_millis(1000));
    // Nobody reads this any more, and it must not cost the rest.
    let _ = c.write_all(b"still here");
    pause(&mut lab, Duration::from_millis(100));
    let mut n = got.len();
    loop {
        lab.turn();
        match c.read(&mut got) {
            Ok(0) => break,
            Ok(m) => n += m,
            Err(e) if matches!(e.kind(), ErrorKind::WouldBlock | ErrorKind::TimedOut) => {}
            Err(e) => panic!("{e} after {n} of {all}"),
        }
    }
    assert_eq!(n, all);
}

#[test]
fn a_reset_is_heard_while_the_end_of_this_side_waits() {
    let mut lab = Lab::new();
    let peer = opened(&mut lab);
    // More than the buffers take, and then the end.
    let b = [&9u64.to_le_bytes()[..], &(16u32 << 20).to_le_bytes(), &[0; 4], &vec![b'x'; 16 << 20]].concat();
    lab.say = [record(6, &b), record(9, &9u64.to_le_bytes()), record(10, &9u64.to_le_bytes())].concat();
    pause(&mut lab, Duration::from_millis(20));
    peer.shutdown(Shutdown::Write).unwrap();
    drop(peer);
    let end = Instant::now() + Duration::from_secs(1);
    while Instant::now() < end {
        if lab.turn().iter().any(|s| s.kind == 6 && s.number != 0) {
            return;
        }
    }
    panic!("nobody says that it broke");
}

#[test]
fn a_broken_request_has_as_long_as_a_body_without_a_send_timeout() {
    let mut lab = Lab::with(|l| l.stall = Duration::from_secs(1000));
    let mut c = lab.client();
    c.write_all(b"POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n").unwrap();
    lab.until(1);
    c.write_all(b"no size\r\n").unwrap();
    lab.until(2);
    let began = Instant::now();
    lab.until(3);
    assert!(began.elapsed() < Duration::from_secs(2));
    assert_eq!(lab.core.open_connections(), 0);
}

#[test]
fn a_stop_counts_what_was_upgraded_with_it() {
    let mut lab = Lab::with(|l| l.connections = 1);
    let mut c = lab.client();
    c.write_all(GET).unwrap();
    let id = lab.until(1).id;
    let mut second = lab.client();
    second.write_all(GET).unwrap();
    std::thread::sleep(Duration::from_millis(10));
    let b = [&id.to_le_bytes()[..], &5u64.to_le_bytes(), &[0; 8]].concat();
    lab.say = [record(13, &b), record(4, &[])].concat();
    let mut said = lab.turn();
    said.extend(lab.turn());
    assert!(said.iter().all(|s| s.kind != 1), "{said:?}");
}

#[test]
fn the_last_word_of_an_upgraded_connection_arrives_though_the_client_still_sends() {
    // Dart reads, reads for now no more, or for good.
    for how in [0, 1, 2] {
        let mut lab = Lab::new();
        let mut c = lab.client();
        c.write_all(GET).unwrap();
        let id = lab.until(1).id;
        lab.say = record(13, &[&id.to_le_bytes()[..], &5u64.to_le_bytes(), &[0; 8]].concat());
        lab.say.extend(numbered(8, 5, how, None));
        lab.turn();
        c.write_all(&vec![b'x'; 200 << 10]).unwrap();
        pause(&mut lab, Duration::from_millis(3));
        let bye = [&5u64.to_le_bytes()[..], &3u32.to_le_bytes(), &[0; 4], b"bye"].concat();
        lab.say = [record(6, &bye), record(7, &5u64.to_le_bytes())].concat();
        lab.turn();
        // It has not read that yet.
        for _ in 0..10 {
            c.write_all(&vec![b'x'; 20 << 10]).unwrap();
            pause(&mut lab, Duration::from_millis(3));
        }
        assert_eq!(lab.rest(&mut c), "bye");
        // And it is not kept for one that says nothing and stays.
        pause(&mut lab, Duration::from_millis(2500));
        assert_eq!(lab.core.sockets(true), 0);
    }
}

/// A client that sends all of its body before it reads gets the answer that
/// came before the body was taken, and is not cut off while it sends.
#[test]
fn an_answer_before_the_end_of_a_long_body_arrives() {
    let mut lab = Lab::with(|l| {
        l.body = Duration::from_secs(30);
        l.stall = Duration::from_secs(30);
    });
    let mut c = lab.client();
    const BODY: usize = 24 << 20;
    let client = std::thread::spawn(move || {
        c.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
        let start = Instant::now();
        write!(c, "POST /a HTTP/1.1\r\nhost: a\r\ncontent-length: {BODY}\r\n\r\n").unwrap();
        let sent = c.write_all(&vec![b'x'; BODY]).map_err(|e| e.kind());
        let mut got = Vec::new();
        let end = c.read_to_end(&mut got).map_err(|e| e.kind());
        (sent, end.map(|_| ()), String::from_utf8_lossy(&got).into_owned(), start.elapsed())
    });
    let id = lab.until(1).id;
    // Dart takes nothing: the window is full, and then the system's buffers.
    pause(&mut lab, Duration::from_millis(300));
    lab.say = answer(id, 0, 2, b"no");
    while !client.is_finished() {
        lab.turn();
    }
    let (sent, end, got, took) = client.join().unwrap();
    assert!(sent.is_ok() && end.is_ok() && got.ends_with("\r\n\r\nno"), "{sent:?} {end:?} {got:?} {took:?}");
}

#[test]
fn a_body_that_comes_leaves_the_answer_its_time() {
    let mut lab = Lab::with(|l| (l.body, l.stall) = (Duration::from_millis(500), Duration::from_secs(30)));
    let mut c = lab.client();
    c.write_all(b"POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 2000\r\n\r\nsome").unwrap();
    let id = lab.until(1).id;
    let body = vec![b'x'; 12 << 20];
    // More than the client takes now; once the system takes no more either,
    // it sends on.
    lab.say = [answer(id, 4, body.len() as u64 + 4, &body), numbered(11, id, 0, None)].concat();
    for _ in 0..3 {
        c.write_all(b"more").unwrap();
        pause(&mut lab, Duration::from_millis(1000));
    }
    assert_eq!(lab.core.open_connections(), 1);
    lab.say = numbered(2, id, 1, Some(b"last"));
    let got = lab.rest(&mut c);
    assert!(is_whole(&got[..got.len() - 4], body.len()) && got.ends_with("last"), "{}", got.len());
}

#[test]
fn a_client_that_takes_nothing_has_no_more_time_for_what_it_sends() {
    let mut lab = Lab::with(|l| (l.body, l.stall) = (Duration::from_secs(30), Duration::from_millis(1000)));
    let mut c = lab.client();
    c.write_all(b"POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 2000\r\n\r\nsome").unwrap();
    let id = lab.until(1).id;
    lab.say = [answer(id, 4, 13 << 20, &vec![b'x'; 12 << 20]), numbered(11, id, 0, None)].concat();
    let began = Instant::now();
    while lab.core.open_connections() > 0 {
        assert!(began.elapsed() < Duration::from_secs(4), "it stays as long as it sends");
        let _ = c.write_all(b"x");
        pause(&mut lab, Duration::from_millis(50));
    }
    assert!(began.elapsed() > Duration::from_millis(900));
}

#[test]
fn a_client_that_stops_its_body_half_way_gets_the_answer_that_began() {
    let mut lab = Lab::new();
    let mut c = lab.client();
    c.write_all(b"POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 2000\r\n\r\nsome").unwrap();
    let id = lab.until(1).id;
    lab.say = [answer(id, 2 | 4, 0, b""), numbered(2, id, 0, Some(b"first")), numbered(11, id, 0, None)].concat();
    lab.read(&mut c, |b| b.ends_with(b"first\r\n"));
    c.shutdown(Shutdown::Write).unwrap();
    // Dart hears that the rest never comes, not that the client left.
    let mut heard = lab.until(2);
    while heard.number == 0 {
        heard = lab.until(2);
    }
    assert_eq!((heard.id, heard.number), (id, 400));
    lab.say = numbered(2, id, 1, Some(b"last"));
    assert_eq!(lab.rest(&mut c), "4\r\nlast\r\n0\r\n\r\n");
    assert_eq!(lab.core.open_connections(), 0);
}

#[test]
fn a_stop_takes_in_who_waited_for_the_place_of_a_connection_that_left_http() {
    let mut lab = Lab::with(|l| l.connections = 1);
    let mut first = lab.client();
    first.write_all(GET).unwrap();
    let request = lab.until(1).id;
    lab.say = record(13, &[&request.to_le_bytes()[..], &7u64.to_le_bytes(), &[0; 8]].concat());
    lab.turn();
    let mut second = lab.client();
    second.write_all(GET).unwrap();
    pause(&mut lab, Duration::from_millis(50));
    assert_eq!(lab.core.open_connections(), 0, "one at a time");
    drop(first);
    // The turn that tells of it, and the stop at once.
    assert_eq!(lab.until(6).id, 7);
    lab.say = record(7, &7u64.to_le_bytes());
    lab.say.extend(record(4, &[]));
    let id = lab.until(1).id;
    lab.say = answer(id, 0, 2, b"ok");
    assert!(lab.rest(&mut second).ends_with("ok"));
}

/// The whole answer is with the system, and the client reads it only once its
/// body is out. It has as long as it sends, but not for ever.
#[test]
fn who_still_sends_its_body_reads_the_end_of_its_answer() {
    let mut lab = Lab::with(|l| (l.body, l.stall) = (Duration::from_secs(30), Duration::from_secs(30)));
    let mut c = lab.client();
    c.write_all(b"POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 100000\r\n\r\nsome").unwrap();
    let id = lab.until(1).id;
    let body = vec![b'x'; 1 << 20];
    lab.say = answer(id, 0, body.len() as u64, &body);
    for _ in 0..35 {
        c.write_all(b"more").unwrap();
        pause(&mut lab, Duration::from_millis(100));
    }
    let got = lab.rest(&mut c);
    assert!(is_whole(&got, body.len()), "{}", got.len());
    // One that says nothing more is gone soon.
    let mut c = lab.client();
    c.write_all(b"POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 100000\r\n\r\nsome").unwrap();
    let id = lab.until(1).id;
    lab.say = answer(id, 0, 2, b"ok");
    pause(&mut lab, Duration::from_millis(3500));
    assert_eq!(lab.core.open_connections(), 0);
}

/// It says that it sends no more, and reads on. Some of what it sent is not read
/// yet when both sides have ended: a connection that is closed with something
/// unread is reset, and the rest of the answer is lost with it.
#[test]
fn who_ends_behind_a_long_body_reads_the_end_of_its_answer() {
    // The body it announced, and one that it breaks off.
    for length in [3 << 20, 9 << 20] {
        let mut lab = Lab::with(|l| (l.body, l.stall) = (Duration::from_secs(30), Duration::from_secs(30)));
        // It takes little ahead: most of the answer waits in the system.
        let c = socket2::Socket::new(socket2::Domain::IPV4, socket2::Type::STREAM, None).unwrap();
        c.set_recv_buffer_size(16 << 10).unwrap();
        c.connect(&lab.addr.into()).unwrap();
        let mut c = TcpStream::from(c);
        c.set_read_timeout(Some(Duration::from_millis(5))).unwrap();
        write!(c, "POST / HTTP/1.1\r\nHost: a\r\nContent-Length: {length}\r\n\r\n").unwrap();
        let mut sends = c.try_clone().unwrap();
        let sender = std::thread::spawn(move || {
            // Once the answer has been read nobody takes the rest of it.
            sends.set_write_timeout(Some(Duration::from_secs(10))).unwrap();
            let (body, mut sent) = (vec![b'x'; 3 << 20], 0);
            while let Ok(n @ 1..) = sends.write(&body[sent..]) {
                sent += n;
            }
            let _ = sends.shutdown(Shutdown::Write);
            sent
        });
        // Dart does not read the body, and answers.
        let id = lab.until(1).id;
        pause(&mut lab, Duration::from_millis(200));
        let body = vec![b'y'; 1 << 20];
        lab.say = answer(id, 0, body.len() as u64, &body);
        pause(&mut lab, Duration::from_millis(500));
        let got = lab.rest(&mut c);
        // More than is taken of a body that nobody reads.
        let sent = sender.join().unwrap();
        assert!(sent > 1 << 20, "{sent}");
        assert!(is_whole(&got, body.len()), "of {length}: {} {:?}", got.len(), &got[got.len() - 30..]);
    }
}

/// It has sent on in time, and only the turn of the others came first.
#[test]
fn who_still_sends_is_not_cut_because_others_are_read_first() {
    const POST: &[u8] = b"POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 1000000\r\n\r\nsome";
    let mut lab = Lab::with(|l| l.body = Duration::from_secs(30));
    let mut c = lab.client();
    c.write_all(POST).unwrap();
    let id = lab.until(1).id;
    let mut others: Vec<_> = (0..12).map(|_| lab.client()).collect();
    for other in &mut others {
        other.write_all(POST).unwrap();
        lab.until(1);
    }
    lab.say = answer(id, 0, 2, b"ok");
    lab.turn();
    for other in &mut others {
        other.write_all(&[b'x'; 100_000]).unwrap();
    }
    c.write_all(b"more").unwrap();
    std::thread::sleep(Duration::from_millis(2200));
    lab.turn();
    assert_eq!(lab.core.open_connections(), 13);
    assert!(lab.rest(&mut c).ends_with("ok"));
}

#[test]
fn a_stop_does_not_wait_for_who_still_sends_its_body() {
    let mut lab = Lab::with(|l| l.body = Duration::from_secs(30));
    let mut c = lab.client();
    c.write_all(b"POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 100000\r\n\r\nsome").unwrap();
    let id = lab.until(1).id;
    // Answered before the stop, and after it.
    let mut late = lab.client();
    late.write_all(b"POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 100000\r\n\r\nsome").unwrap();
    let other = lab.until(1).id;
    lab.say = answer(id, 0, 2, b"ok");
    lab.turn();
    lab.say = [record(4, &[]), answer(other, 0, 2, b"ok")].concat();
    for _ in 0..25 {
        let _ = c.write_all(b"more");
        let _ = late.write_all(b"more");
        pause(&mut lab, Duration::from_millis(100));
    }
    assert_eq!(lab.core.open_connections(), 0);
}

#[test]
fn a_body_without_end_keeps_its_connection_for_the_time_of_a_body() {
    let mut lab = Lab::with(|l| l.body = Duration::from_secs(4));
    let mut c = lab.client();
    c.write_all(b"POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 9000000000000\r\n\r\nsome").unwrap();
    let id = lab.until(1).id;
    lab.say = answer(id, 0, 2, b"ok");
    let flood = flood(c);
    pause(&mut lab, Duration::from_millis(3000));
    assert_eq!(lab.core.open_connections(), 1);
    pause(&mut lab, Duration::from_millis(1500));
    assert_eq!(lab.core.open_connections(), 0);
    flood.join().unwrap();
}

/// All is said on the only connection there may be, and only the last word of
/// its client is missing, which may take 2 seconds: a stop does not wait for it.
#[test]
fn a_stop_takes_in_who_waits_while_the_last_connection_parts() {
    for leaves_http in [true, false] {
        let mut lab = Lab::with(|l| l.connections = 1);
        let mut first = lab.client();
        first
            .write_all(if leaves_http { GET } else { b"GET / HTTP/1.1\r\nhost: a\r\nconnection: close\r\n\r\n" })
            .unwrap();
        let request = lab.until(1).id;
        let mut second = lab.client();
        second.write_all(GET).unwrap();
        pause(&mut lab, Duration::from_millis(50));
        if leaves_http {
            lab.say = record(13, &[&request.to_le_bytes()[..], &7u64.to_le_bytes(), &[0; 8]].concat());
            lab.turn();
            lab.say = record(7, &7u64.to_le_bytes());
        } else {
            lab.say = answer(request, 0, 2, b"ok");
        }
        lab.turn();
        lab.say = record(4, &[]);
        let id = lab.until(1).id;
        lab.say = answer(id, 0, 2, b"ok");
        assert!(lab.rest(&mut second).ends_with("ok"), "leaves http: {leaves_http}");
        drop(first);
    }
}

/// The stop closes the idle connection itself, so its place is free.
#[test]
fn a_stop_takes_in_who_waits_behind_an_idle_connection() {
    let mut lab = Lab::with(|l| l.connections = 1);
    let mut first = lab.client();
    first.write_all(GET).unwrap();
    let id = lab.until(1).id;
    let mut second = lab.client();
    second.write_all(GET).unwrap();
    lab.say = answer(id, 0, 2, b"ok");
    lab.read(&mut first, |g| g.ends_with(b"ok"));
    assert_eq!(lab.core.open_connections(), 1);
    lab.say = record(4, &[]);
    let id = lab.until(1).id;
    lab.say = answer(id, 0, 2, b"ok");
    assert!(lab.rest(&mut second).ends_with("ok"));
}

/// So many requests come with the stop that there is no room to read the idle
/// ones: they are looked at all the same, and one that has asked again is not
/// idle.
#[test]
fn a_stop_takes_in_who_waits_though_there_is_no_room_to_read() {
    let mut lab = Lab::with(|l| (l.connections, l.inline) = (14, 100_000));
    let mut all: Vec<_> = (0..14).map(|_| lab.client()).collect();
    for c in &mut all {
        c.write_all(GET).unwrap();
        let id = lab.until(1).id;
        lab.say = answer(id, 0, 2, b"ok");
        lab.read(c, |g| g.ends_with(b"ok"));
    }
    assert_eq!(lab.core.open_connections(), 14);
    let mut waits = lab.client();
    waits.write_all(b"GET /waits HTTP/1.1\r\nHost: a\r\n\r\n").unwrap();
    let post = [&b"POST /much HTTP/1.1\r\nHost: a\r\nContent-Length: 60000\r\n\r\n"[..], &[b'x'; 60_000]].concat();
    all[..12].iter_mut().for_each(|c| c.write_all(&post).unwrap());
    all[13].write_all(b"GET /again HTTP/1.1\r\nHost: a\r\n\r\n").unwrap();
    std::thread::sleep(Duration::from_millis(50));
    lab.say = record(4, &[]);
    let mut asked = Vec::new();
    for _ in 0..50 {
        for s in lab.turn().into_iter().filter(|s| s.kind == 1) {
            lab.say.extend(answer(s.id, 0, 2, b"ok"));
            asked.push(s.target);
        }
    }
    asked.sort();
    assert_eq!(asked, [&["/again"][..], &["/much"; 12], &["/waits"]].concat());
    assert!(lab.rest(&mut waits).ends_with("ok"));
}

/// Its second request is not served, so its place is free as well.
#[test]
fn a_stop_takes_in_who_waits_behind_a_request_that_is_not_served() {
    let mut lab = Lab::with(|l| l.connections = 1);
    let mut first = lab.client();
    first.write_all(&[GET, GET].concat()).unwrap();
    let id = lab.until(1).id;
    let mut second = lab.client();
    second.write_all(b"GET /second HTTP/1.1\r\nHost: a\r\n\r\n").unwrap();
    pause(&mut lab, Duration::from_millis(20));
    lab.say = [answer(id, 0, 2, b"ok"), record(4, &[])].concat();
    let said = lab.until(1);
    assert_eq!(said.target, "/second");
    lab.say = answer(said.id, 0, 2, b"ok");
    assert!(lab.rest(&mut second).ends_with("ok"));
}

/// Its next request has come, though nobody has read it: it keeps its place.
#[test]
fn a_stop_does_not_give_away_the_place_of_a_request_that_just_came() {
    let mut lab = Lab::with(|l| l.connections = 1);
    let mut first = lab.client();
    first.write_all(GET).unwrap();
    let id = lab.until(1).id;
    let mut second = lab.client();
    second.write_all(b"GET /second HTTP/1.1\r\nHost: a\r\n\r\n").unwrap();
    lab.say = answer(id, 0, 2, b"ok");
    lab.read(&mut first, |g| g.ends_with(b"ok"));
    first.write_all(GET).unwrap();
    std::thread::sleep(Duration::from_millis(20));
    lab.say = record(4, &[]);
    let said = lab.until(1);
    assert_eq!((said.target.as_str(), lab.core.open_connections()), ("/", 1));
    lab.say = answer(said.id, 0, 2, b"ok");
    assert!(lab.rest(&mut first).ends_with("ok"));
}

/// Each turn hears Dart first, so what Dart adds takes the room that the
/// client made, and the event of the system finds nothing to do.
#[test]
fn a_client_that_reads_is_not_cut_while_dart_adds_to_its_answer() {
    let mut lab = Lab::with(|l| l.stall = Duration::from_secs(1));
    let mut c = lab.client();
    c.write_all(GET).unwrap();
    let id = lab.until(1).id;
    lab.say = answer(id, 4, 64 << 20, &vec![b'x'; 24 << 20]);
    lab.turn();
    let end = Instant::now() + Duration::from_secs(4);
    let mut b = vec![0; 400_000];
    while Instant::now() < end {
        std::thread::sleep(Duration::from_millis(100));
        assert!(c.read(&mut b).unwrap() > 0);
        // What the client made room for is known to the system by now.
        std::thread::sleep(Duration::from_millis(10));
        lab.say = numbered(2, id, 0, Some(b"more"));
        lab.turn();
        assert_eq!(lab.core.open_connections(), 1);
    }
}

// ---- sockets of this machine ----

/// With the error numbers of Linux, where Dart asks for them. Miri has no Unix
/// sockets.
#[cfg(all(target_os = "linux", not(miri)))]
mod local {
    use std::io::{Read, Write};
    use std::net::Shutdown;
    use std::os::unix::net::{UnixListener, UnixStream};
    use std::path::{Path, PathBuf};
    use std::time::{Duration, Instant};

    use super::{Lab, numbered, record};

    /// A directory of its own for each test, gone with it.
    struct Place(PathBuf);

    impl Place {
        fn new(name: &str) -> Place {
            let at = std::env::temp_dir().join(format!("dn-{}-{name}", std::process::id()));
            std::fs::create_dir(&at).unwrap();
            Place(at)
        }
        fn file(&self) -> PathBuf {
            self.0.join("s")
        }
    }

    impl Drop for Place {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    fn connect(id: u64, path: &Path) -> Vec<u8> {
        let path = path.as_os_str().as_encoded_bytes();
        let mut b = id.to_le_bytes().to_vec();
        b.extend_from_slice(&1000u32.to_le_bytes());
        b.extend_from_slice(&5432u16.to_le_bytes());
        b.extend_from_slice(&[path.len() as u8, 1]);
        b.extend_from_slice(path);
        record(5, &b)
    }

    fn write(id: u64, bytes: &[u8]) -> Vec<u8> {
        let mut b = id.to_le_bytes().to_vec();
        b.extend_from_slice(&(bytes.len() as u32).to_le_bytes());
        b.extend_from_slice(&0u32.to_le_bytes());
        b.extend_from_slice(bytes);
        record(6, &b)
    }

    fn opened(lab: &mut Lab, name: &str) -> (UnixStream, Place) {
        let place = Place::new(name);
        let l = UnixListener::bind(place.file()).unwrap();
        lab.say.extend(connect(9, &place.file()));
        let s = lab.turn();
        assert_eq!((s.len(), s[0].kind, s[0].id, s[0].number, s[0].bytes.len()), (1, 4, 9, 0, 0), "open at once");
        (l.accept().unwrap().0, place)
    }

    /// What is told until nothing is for a while: kind, number, bytes.
    fn all(lab: &mut Lab) -> Vec<(u32, u32, Vec<u8>)> {
        let mut said = Vec::new();
        let mut quiet = 0;
        while quiet < 10 {
            let now = lab.turn();
            quiet = if now.is_empty() { quiet + 1 } else { 0 };
            said.extend(now.into_iter().map(|s| (s.kind, s.number, s.bytes)));
        }
        said
    }

    #[test]
    fn bytes_go_both_ways_and_one_way_ends_at_a_time() {
        let mut lab = Lab::new();
        let (mut peer, _place) = opened(&mut lab, "ways");
        peer.write_all(b"hello").unwrap();
        assert_eq!(lab.until(5).bytes, b"hello");
        peer.shutdown(Shutdown::Write).unwrap();
        assert_eq!(all(&mut lab), [(6, 0, vec![])]);
        lab.say.extend(write(9, b"still"));
        lab.say.extend(record(9, &9u64.to_le_bytes()));
        lab.turn();
        let mut got = String::new();
        peer.read_to_string(&mut got).unwrap();
        assert_eq!(got, "still");
    }

    #[test]
    fn a_peer_that_closed_is_an_end_and_an_error_once_something_is_for_it() {
        let mut lab = Lab::new();
        let (mut peer, _place) = opened(&mut lab, "closed");
        peer.write_all(b"bye").unwrap();
        drop(peer);
        assert_eq!(all(&mut lab), [(5, 0, b"bye".to_vec()), (6, 0, vec![])]);
        lab.say.extend(write(9, b"x"));
        assert_eq!(all(&mut lab), [(6, 32, vec![])]);
        assert_eq!(lab.core.sockets(false), 0);
    }

    /// As a server says why it ends a session, while the next statement is on
    /// its way.
    #[test]
    fn the_last_words_of_a_peer_come_before_the_error() {
        let mut lab = Lab::new();
        let (mut peer, _place) = opened(&mut lab, "words");
        peer.write_all(b"shutting down").unwrap();
        drop(peer);
        lab.say.extend(write(9, b"select"));
        assert_eq!(all(&mut lab), [(5, 0, b"shutting down".to_vec()), (6, 32, vec![])]);
        // It had not read what it was sent before.
        let (mut peer, _place) = opened(&mut lab, "unread");
        lab.say.extend(write(9, b"select"));
        lab.turn();
        peer.write_all(b"shutting down").unwrap();
        drop(peer);
        assert_eq!(all(&mut lab), [(5, 0, b"shutting down".to_vec()), (6, 104, vec![])]);
        assert_eq!(lab.core.sockets(false), 0);
    }

    /// Dart takes nothing more at 256 KB until it hears the word it asked for:
    /// also when the peer has read, and the next write takes what waited along
    /// before the poll could tell of the room.
    #[test]
    fn a_write_that_takes_along_what_waited_says_so() {
        let mut lab = Lab::new();
        let (mut peer, _place) = opened(&mut lab, "along");
        peer.set_nonblocking(true).unwrap();
        lab.say.extend(write(9, &[1; 300_000]));
        lab.say.extend(record(10, &9u64.to_le_bytes()));
        assert_eq!(all(&mut lab), [], "not all of it fits");
        let mut got = 0;
        while let Ok(n) = peer.read(&mut [0; 65536]) {
            got += n;
        }
        assert!((100_000..300_000).contains(&got), "{got}");
        lab.say.extend(write(9, b"more"));
        assert_eq!(all(&mut lab), [(7, 0, vec![])]);
        while let Ok(n) = peer.read(&mut [0; 65536]) {
            got += n;
        }
        assert_eq!(got, 300_004);
        // Said once, and not again without a question.
        lab.say.extend(write(9, b"more"));
        assert_eq!(all(&mut lab), []);
    }

    /// The same for the end of this side, which waits for what is before it.
    #[test]
    fn the_end_of_this_side_goes_out_behind_what_waited() {
        let mut lab = Lab::new();
        let (mut peer, _place) = opened(&mut lab, "behind");
        lab.say.extend(write(9, &[1; 300_000]));
        lab.say.extend(record(9, &9u64.to_le_bytes()));
        lab.turn();
        let reader = std::thread::spawn(move || {
            let mut got = Vec::new();
            peer.read_to_end(&mut got).unwrap();
            (got.len(), peer)
        });
        let end = Instant::now() + Duration::from_secs(5);
        while !reader.is_finished() {
            assert!(Instant::now() < end, "the peer hears of no end");
            assert!(lab.turn().is_empty());
        }
        assert_eq!(reader.join().unwrap().0, 300_000);
    }

    /// A server says why it ends a session and closes, while Dart has more
    /// unread than it takes and something for it waits.
    #[test]
    fn a_pause_does_not_cost_the_last_words_of_a_peer() {
        let mut lab = Lab::new();
        for has_read in [true, false] {
            let (mut peer, _place) = opened(&mut lab, if has_read { "read" } else { "not" });
            peer.set_nonblocking(true).unwrap();
            lab.say.extend(numbered(8, 9, 1, None));
            lab.say.extend(write(9, &[1; 300_000]));
            lab.turn();
            // More than one read takes.
            let words: Vec<u8> = (0..150_000u32).map(|n| (n % 251) as u8).collect();
            peer.write_all(&words).unwrap();
            if has_read {
                while let Ok(n) = peer.read(&mut [0; 65536]) {
                    assert!(n > 0);
                }
            }
            drop(peer);
            let said = all(&mut lab);
            let (last, before) = said.split_last().unwrap();
            assert_eq!((last.0, last.1), (6, if has_read { 32 } else { 104 }));
            assert!(before.iter().all(|s| s.0 == 5));
            assert!(before.iter().flat_map(|s| &s.2).eq(&words), "{} records before the error", before.len());
            assert_eq!(lab.core.sockets(false), 0);
        }
    }

    /// Dart ends its reading while what a peer that is gone said last waits its
    /// turn: nothing comes any more that could say so.
    #[test]
    fn a_socket_that_reads_no_more_hears_that_the_peer_is_gone() {
        let mut lab = Lab::new();
        for has_read in [true, false] {
            let (mut peer, _place) = opened(&mut lab, if has_read { "deaf" } else { "deaf-not" });
            peer.set_nonblocking(true).unwrap();
            lab.say.extend(write(9, &[1; 300_000]));
            lab.turn();
            // More than one go takes.
            peer.write_all(&[2; 150_000]).unwrap();
            while has_read && peer.read(&mut [0; 65536]).is_ok() {}
            drop(peer);
            let first = lab.turn();
            assert!(first.iter().all(|s| s.kind == 5), "the end waits");
            lab.say.extend(numbered(8, 9, 2, None));
            let said = all(&mut lab);
            assert_eq!(said, [(6, if has_read { 32 } else { 104 }, vec![])]);
            assert_eq!(lab.core.sockets(false), 0);
        }
    }

    #[test]
    fn a_pause_does_not_hide_that_the_peer_left() {
        let mut lab = Lab::new();
        let (mut peer, _place) = opened(&mut lab, "pause");
        lab.say.extend(numbered(8, 9, 1, None));
        lab.turn();
        peer.write_all(b"wait").unwrap();
        drop(peer);
        assert_eq!(all(&mut lab), []);
        lab.say.extend(write(9, b"x"));
        assert_eq!(all(&mut lab), [(5, 0, b"wait".to_vec()), (6, 32, vec![])]);
        // And with nothing for it, all of it comes after the pause.
        let (mut peer, _place) = opened(&mut lab, "resume");
        lab.say.extend(numbered(8, 9, 1, None));
        lab.turn();
        peer.write_all(b"wait").unwrap();
        drop(peer);
        assert_eq!(all(&mut lab), []);
        lab.say.extend(numbered(8, 9, 0, None));
        assert_eq!(all(&mut lab), [(5, 0, b"wait".to_vec()), (6, 0, vec![])]);
    }

    /// The same as over TCP: [what_lies_behind_the_last_bytes_is_heard].
    #[test]
    fn an_end_behind_the_last_bytes_is_heard() {
        for closes in [false, true] {
            let mut lab = Lab::new();
            let (mut peer, _place) = opened(&mut lab, if closes { "behind-close" } else { "behind-end" });
            peer.write_all(b"bye").unwrap();
            peer.shutdown(Shutdown::Write).unwrap();
            let keeps = (!closes).then_some(peer);
            let said: Vec<_> = lab.turn().into_iter().map(|s| (s.kind, s.number, s.bytes)).collect();
            assert_eq!(said, [(5, 0, b"bye".to_vec()), (6, 0, vec![])]);
            drop(keeps);
        }
    }

    /// A read ends at a message with descriptors, and no event tells of what
    /// lies behind it. No server that Dart connects to sends any. Should one do
    /// so: nothing is lost, the rest comes with the next bytes or the end.
    #[test]
    fn a_read_that_ends_at_a_descriptor_loses_nothing() {
        use std::os::fd::AsRawFd;
        let mut lab = Lab::new();
        let (mut peer, _place) = opened(&mut lab, "descriptor");
        let mut control = [0u64; 8];
        // SAFETY: the pieces and the room for one descriptor live until the
        // call returns.
        let sent = unsafe {
            let mut piece = libc::iovec { iov_base: b"with".as_ptr() as *mut _, iov_len: 4 };
            let mut m: libc::msghdr = std::mem::zeroed();
            (m.msg_iov, m.msg_iovlen) = (&mut piece, 1);
            (m.msg_control, m.msg_controllen) = (control.as_mut_ptr().cast(), libc::CMSG_SPACE(4) as _);
            let c = libc::CMSG_FIRSTHDR(&m);
            ((*c).cmsg_level, (*c).cmsg_type) = (libc::SOL_SOCKET, libc::SCM_RIGHTS);
            (*c).cmsg_len = libc::CMSG_LEN(4) as _;
            libc::CMSG_DATA(c).cast::<i32>().write_unaligned(peer.as_raw_fd());
            libc::sendmsg(peer.as_raw_fd(), &m, 0)
        };
        assert_eq!(sent, 4);
        peer.write_all(b"behind").unwrap();
        let before: Vec<u8> = all(&mut lab).into_iter().flat_map(|s| s.2).collect();
        assert!(b"withbehind".starts_with(&before) && before.len() >= 4, "{before:?}");
        peer.write_all(b"!").unwrap();
        let after = all(&mut lab).into_iter().flat_map(|s| s.2);
        assert_eq!(before.into_iter().chain(after).collect::<Vec<_>>(), b"withbehind!");
    }

    #[test]
    fn a_connect_that_fails() {
        let mut lab = Lab::new();
        let place = Place::new("fails");
        let error = |lab: &mut Lab, path: &Path| {
            lab.say.extend(connect(1, path));
            let s = lab.turn();
            assert_eq!((s.len(), s[0].kind, s[0].id), (1, 4, 1));
            s[0].number
        };
        assert_eq!(error(&mut lab, &place.file()), 2, "nothing there");
        drop(UnixListener::bind(place.file()).unwrap());
        assert_eq!(error(&mut lab, &place.file()), 111, "nobody listens");
        assert_ne!(error(&mut lab, &place.0.join("x".repeat(120))), 0, "longer than the system takes");
        assert_eq!(lab.core.sockets(false), 0);
        assert!(lab.core.due().is_none());
    }

    #[test]
    fn a_full_queue_is_an_error_and_no_wait() {
        let mut lab = Lab::new();
        let place = Place::new("full");
        let s = socket2::Socket::new(socket2::Domain::UNIX, socket2::Type::STREAM, None).unwrap();
        s.bind(&socket2::SockAddr::unix(place.file()).unwrap()).unwrap();
        s.listen(1).unwrap();
        let mut numbers = Vec::new();
        for id in 1..=4 {
            lab.say.extend(connect(id, &place.file()));
            numbers.push(lab.turn()[0].number);
        }
        assert_eq!(numbers, [0, 0, 11, 11]);
        s.accept().unwrap();
        lab.say.extend(connect(5, &place.file()));
        assert_eq!(lab.turn()[0].number, 0);
    }

    /// Dart would be woken for each statement a second time.
    #[test]
    fn a_peer_that_reads_wakes_nobody() {
        let mut lab = Lab::new();
        let (mut peer, _place) = opened(&mut lab, "wakes");
        all(&mut lab);
        let mut events = mio::Events::with_capacity(8);
        for _ in 0..3 {
            lab.say.extend(write(9, b"select 1"));
            lab.turn();
            peer.read_exact(&mut [0; 8]).unwrap();
            lab.core.poll.poll(&mut events, Some(Duration::from_millis(5))).unwrap();
            assert_eq!(events.iter().count(), 0);
        }
    }

    #[test]
    fn what_did_not_fit_goes_out_as_the_peer_reads() {
        let mut lab = Lab::new();
        for closes in [false, true] {
            let (mut peer, _place) = opened(&mut lab, if closes { "closes" } else { "fits" });
            let bytes: Vec<u8> = (0..8_000_000u32).map(|n| (n % 251) as u8).collect();
            lab.say.extend(write(9, &bytes));
            lab.say.extend(record(if closes { 7 } else { 10 }, &9u64.to_le_bytes()));
            let reader = std::thread::spawn(move || {
                let mut got = vec![0; 8_000_000];
                peer.read_exact(&mut got).unwrap();
                (got, peer)
            });
            let mut said = Vec::new();
            while !reader.is_finished() {
                said.extend(lab.turn().into_iter().map(|s| s.kind));
            }
            let (got, mut peer) = reader.join().unwrap();
            assert!(got == bytes);
            said.extend(all(&mut lab).into_iter().map(|s| s.0));
            if closes {
                assert_eq!((said, peer.read(&mut [0]).unwrap()), (vec![], 0));
            } else {
                assert_eq!(said, [7], "all of it is with the system, said once");
                // Nothing waits any more: it is as quiet as before.
                lab.say.extend(write(9, b"x"));
                lab.turn();
                peer.read_exact(&mut [0]).unwrap();
                let mut events = mio::Events::with_capacity(8);
                lab.core.poll.poll(&mut events, Some(Duration::from_millis(5))).unwrap();
                assert_eq!(events.iter().count(), 0);
                lab.say.extend(record(7, &9u64.to_le_bytes()));
                lab.turn();
            }
            assert_eq!(lab.core.sockets(false), 0);
        }
    }

    #[test]
    fn a_closed_socket_does_not_wait_for_a_peer_that_left() {
        let mut lab = Lab::new();
        let (peer, _place) = opened(&mut lab, "left");
        lab.say.extend(write(9, &vec![1; 2_000_000]));
        lab.say.extend(record(7, &9u64.to_le_bytes()));
        lab.turn();
        assert_eq!(lab.core.sockets(false), 1);
        drop(peer);
        let start = Instant::now();
        while lab.core.sockets(false) > 0 {
            assert!(start.elapsed() < Duration::from_secs(2), "it waits for the end of its time");
            assert!(lab.turn().is_empty());
        }
    }
}

/// A turn that accepts somebody looks at the poll again: a request that lies
/// there comes with it, and of one that says nothing yet no event is left that
/// would wake Dart, though the poll tells of the room to write of each new
/// socket.
#[test]
#[cfg(target_os = "linux")]
fn who_connects_wakes_dart_once() {
    use std::os::fd::AsRawFd;

    let mut lab = Lab::new();
    let mut to = [0; 4096];
    let mut turn = |lab: &mut Lab| lab.core.turn(&[], &mut to, Duration::ZERO);
    let has_event = |lab: &Lab| {
        let mut p = libc::pollfd { fd: lab.core.poll.as_raw_fd(), events: libc::POLLIN, revents: 0 };
        unsafe { libc::poll(&mut p, 1, 0) > 0 }
    };
    let quiet = lab.client();
    assert!(has_event(&lab));
    assert_eq!(turn(&mut lab), 0);
    assert_eq!(lab.core.open_connections(), 1);
    assert!(!has_event(&lab));

    let mut asks = lab.client();
    asks.write_all(b"GET / HTTP/1.1\r\nHost: a\r\n\r\n").unwrap();
    assert!(turn(&mut lab) > 0);
    assert!(!has_event(&lab));
    drop(quiet);
}
