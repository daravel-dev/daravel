//! The system the core runs on, as small as it can be and still behave: the
//! sockets of one thread in memory, an edge-triggered poll, and a clock that
//! goes only when it is told to.
//!
//! What Linux does and this keeps: an event says all that a socket is ready
//! for now, once for each time something changes; a write that did not fit
//! wakes when there is room; what came before a reset can still be read, then
//! the error comes once, then the end.
//!
//! With `KQUEUE=1` the poll tells as that of macOS does: of what there is to
//! read and of the room to write in an event each, and others come between.
use std::cell::RefCell;
use std::collections::{BTreeMap, VecDeque};

#[derive(Clone, Copy, PartialEq, Hash, Debug)]
pub enum Stage {
    Connecting,
    Refused,
    Up,
}

#[derive(Hash)]
pub struct Sock {
    pub stage: Stage,
    /// What the peer sent and the core has not read.
    pub inbox: VecDeque<u8>,
    pub fin: bool,
    pub reset: bool,
    /// Whether the core was told of the reset.
    error_told: bool,
    /// What the peer's side still takes.
    pub room: usize,
    /// A write did not fit.
    full: bool,
    pub shut: bool,
    token: Option<usize>,
    /// The poll tells of room to write as well.
    watched: bool,
    /// One of this machine: its peer ends both ways at once, and the system
    /// refuses what is written then.
    pub local: bool,
    /// How many bytes the core wrote that the peer has not looked at.
    pub written: usize,
}

/// What a client was told: an answer, without its `x`, and how many those are.
#[derive(Default, Hash)]
pub struct Told {
    text: Vec<u8>,
    x: usize,
}

impl Told {
    /// Whether its lines say that this is the last.
    pub fn is_last(&self) -> bool {
        self.text.windows(17).any(|w| w == b"connection: close")
    }
    /// Whether it is all there, by its own lines.
    pub fn is_whole(&self) -> bool {
        let Some(head) = self.text.windows(4).position(|w| w == b"\r\n\r\n") else { return false };
        let (lines, body) = self.text.split_at(head + 4);
        let lines = std::str::from_utf8(lines).unwrap();
        match lines.split("content-length: ").nth(1) {
            Some(n) => n.split("\r\n").next().unwrap().parse() == Ok(body.len() + self.x),
            None => body.ends_with(b"\r\n0\r\n\r\n"),
        }
    }
}

#[derive(Default)]
pub struct World {
    pub socks: BTreeMap<u32, Sock>,
    next: u32,
    /// Who connects next is refused, at once: no.
    pub waiting: VecDeque<u32>,
    listener: Option<usize>,
    listener_ready: bool,
    /// How many `x` the core wrote to each: only bodies of answers have any.
    /// It stays when the socket is gone.
    pub got: BTreeMap<u32, usize>,
    /// When the core ended its side of each. It stays, too.
    pub shut: BTreeMap<u32, u64>,
    /// The last answer that the core wrote to each. It stays, too.
    pub told: BTreeMap<u32, Told>,
    /// How many clients the system gave to the core.
    pub accepted: u64,
    /// The poll takes no socket the next time it is asked to, and whom that met.
    pub fails: bool,
    pub failed: Vec<u32>,
    /// The next call that reads is interrupted.
    pub interrupts: bool,
    /// For one step, whoever is accepted has just left, others keep coming, and
    /// each look is interrupted. How often that was, and at whom nobody could
    /// look, and how much there was to be seen.
    pub storms: bool,
    pub in_vain: usize,
    /// How often all that waits for Dart was looked through in one step.
    pub searches: usize,
    pub unseen: Vec<(u32, usize)>,
    /// Those with an event, in the order they got it.
    pub ready: VecDeque<u32>,
    pub now: u64,
}

thread_local!(static WORLD: RefCell<World> = RefCell::default());

pub fn with<T>(f: impl FnOnce(&mut World) -> T) -> T {
    WORLD.with(|w| f(&mut w.borrow_mut()))
}

/// `ENOSPC`: the user has as many watches as the system allows.
pub const NO_ROOM: i32 = 28;
/// What a peer's reads make room for.
pub const ROOM: usize = 200;

/// A call that fails so often in one step is tried for ever.
pub const FOR_EVER: usize = 1000;
/// What an accept of a storm takes, in milliseconds.
const SLOW: u64 = 300;

impl World {
    /// Whether a call fails in a storm. The last one does not, so that there is
    /// an end to it.
    fn fails_in_storm(&mut self) -> bool {
        let fails = self.storms && self.in_vain < FOR_EVER;
        self.in_vain += fails as usize;
        fails
    }
    fn add(&mut self, stage: Stage) -> u32 {
        self.next += 1;
        let sock = Sock {
            stage,
            inbox: VecDeque::new(),
            fin: false,
            reset: false,
            error_told: false,
            room: ROOM,
            full: false,
            shut: false,
            token: None,
            watched: false,
            local: false,
            written: 0,
        };
        self.socks.insert(self.next, sock);
        self.next
    }
    fn wake(&mut self, id: u32) {
        if self.socks.get(&id).is_some_and(|s| s.token.is_some()) && !self.ready.contains(&id) {
            self.ready.push_back(id);
        }
    }
    /// A client connects to the core.
    pub fn arrives(&mut self) -> u32 {
        let id = self.add(Stage::Up);
        self.waiting.push_back(id);
        self.listener_ready = self.listener.is_some();
        id
    }
    /// The last socket the core opened.
    pub fn last(&self) -> u32 {
        self.next
    }
    pub fn answers(&mut self, id: u32, stage: Stage) {
        if let Some(s) = self.socks.get_mut(&id) {
            s.stage = stage;
            s.reset = stage == Stage::Refused;
            self.wake(id);
        }
    }
    pub fn sends(&mut self, id: u32, b: &[u8]) {
        if let Some(s) = self.socks.get_mut(&id) {
            s.inbox.extend(b);
            self.wake(id);
        }
    }
    pub fn ends(&mut self, id: u32, reset: bool) {
        if let Some(s) = self.socks.get_mut(&id) {
            s.reset |= reset;
            s.fin |= !reset;
            self.wake(id);
        }
    }
    pub fn reads(&mut self, id: u32) {
        if let Some(s) = self.socks.get_mut(&id) {
            s.room = ROOM;
            s.written = 0;
            if std::mem::take(&mut s.full) {
                self.wake(id);
            }
        }
    }
    /// Whether the helper thread would find the poll ready.
    pub fn is_ready(&self) -> bool {
        self.listener_ready || !self.ready.is_empty()
    }
}

pub mod time {
    use std::ops::{Add, Sub};
    pub use std::time::Duration;

    #[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Debug)]
    pub struct Instant(pub Duration);

    impl Instant {
        pub fn now() -> Self {
            Instant(Duration::from_millis(super::with(|w| w.now)))
        }
    }
    impl Add<Duration> for Instant {
        type Output = Instant;
        fn add(self, d: Duration) -> Instant {
            Instant(self.0 + d)
        }
    }
    impl Sub for Instant {
        type Output = Duration;
        fn sub(self, o: Instant) -> Duration {
            self.0 - o.0
        }
    }
}

pub mod mio {
    use std::io;
    use std::ops::BitOr;

    #[derive(Clone, Copy, PartialEq, Eq, Debug)]
    pub struct Token(pub usize);

    #[derive(Clone, Copy)]
    pub struct Interest(u8);
    impl Interest {
        pub const READABLE: Interest = Interest(1);
        pub const WRITABLE: Interest = Interest(2);
    }
    impl BitOr for Interest {
        type Output = Interest;
        fn bitor(self, o: Interest) -> Interest {
            Interest(self.0 | o.0)
        }
    }

    pub trait Source {
        fn token(&mut self, token: Option<usize>, watched: bool);
        fn id(&self) -> u32;
    }

    pub struct Registry(());
    impl Registry {
        pub fn register(&self, s: &mut impl Source, token: Token, i: Interest) -> io::Result<()> {
            if super::with(|w| std::mem::take(&mut w.fails)) {
                super::with(|w| w.failed.push(s.id()));
                return Err(io::Error::from_raw_os_error(super::NO_ROOM));
            }
            s.token(Some(token.0), i.0 & 2 != 0);
            Ok(())
        }
        pub fn reregister(&self, s: &mut impl Source, token: Token, i: Interest) -> io::Result<()> {
            self.register(s, token, i)
        }
        pub fn deregister(&self, s: &mut impl Source) -> io::Result<()> {
            s.token(None, false);
            Ok(())
        }
    }

    pub mod event {
        use super::Token;

        /// As mio reads the bits of epoll, or the filter and flags of kqueue.
        #[derive(Default)]
        pub struct Event {
            pub token: usize,
            pub input: bool,
            pub output: bool,
            pub error: bool,
            pub read_closed: bool,
            pub write_closed: bool,
        }
        impl Event {
            pub fn token(&self) -> Token {
                Token(self.token)
            }
            pub fn is_readable(&self) -> bool {
                self.input
            }
            pub fn is_writable(&self) -> bool {
                self.output
            }
            pub fn is_error(&self) -> bool {
                self.error
            }
            pub fn is_read_closed(&self) -> bool {
                self.read_closed
            }
            pub fn is_write_closed(&self) -> bool {
                self.write_closed
            }
        }
    }

    pub struct Events(Vec<event::Event>);
    impl Events {
        pub fn with_capacity(_: usize) -> Self {
            Events(Vec::new())
        }
        pub fn iter(&self) -> std::slice::Iter<'_, event::Event> {
            self.0.iter()
        }
    }

    pub struct Poll(Registry);
    impl Poll {
        pub fn new() -> io::Result<Poll> {
            Ok(Poll(Registry(())))
        }
        pub fn registry(&self) -> &Registry {
            &self.0
        }
        /// Never waits: the time that a turn may wait is 0 in the model.
        pub fn poll(&mut self, events: &mut Events, _: Option<super::time::Duration>) -> io::Result<()> {
            events.0.clear();
            super::with(|w| {
                let mut listener = None;
                if std::mem::take(&mut w.listener_ready)
                    && let Some(token) = w.listener
                    && !w.waiting.is_empty()
                {
                    listener = Some(event::Event { token, input: true, ..Default::default() });
                }
                let kqueue = std::env::var_os("KQUEUE").is_some();
                if !kqueue {
                    events.0.extend(listener.take());
                }
                let mut rooms = Vec::new();
                for id in std::mem::take(&mut w.ready) {
                    let Some(s) = w.socks.get(&id) else { continue };
                    let Some(token) = s.token else { continue };
                    let input = !s.inbox.is_empty() || s.fin || s.reset;
                    let output = s.watched && (s.reset || s.stage == super::Stage::Up && s.room > 0);
                    let error = s.reset && !s.error_told;
                    if kqueue {
                        let all = event::Event { token, error, ..Default::default() };
                        if input {
                            events.0.push(event::Event { input, read_closed: s.fin || s.reset, ..all });
                        }
                        if output {
                            let write_closed = s.reset || s.shut || s.local && s.fin;
                            rooms.push(event::Event { token, output, error, write_closed, ..Default::default() });
                        }
                        continue;
                    }
                    let hup = s.reset || s.fin && (s.shut || s.local);
                    if input || output || hup {
                        events.0.push(event::Event {
                            token,
                            input,
                            output,
                            error,
                            read_closed: hup || input && s.fin,
                            write_closed: hup || output && error || error && !input,
                        });
                    }
                }
                events.0.extend(listener);
                events.0.extend(rooms);
            });
            Ok(())
        }
    }

    pub mod net {
        use super::super::{Sock, Stage, Told, World, with};
        use std::io::{self, ErrorKind, IoSlice, Read, Write};
        use std::net::{Shutdown, SocketAddr};

        fn interrupted() -> io::Result<()> {
            match with(|w| std::mem::take(&mut w.interrupts)) {
                true => Err(ErrorKind::Interrupted.into()),
                false => Ok(()),
            }
        }

        pub struct TcpStream(pub u32);

        impl TcpStream {
            pub fn connect(_: SocketAddr) -> io::Result<TcpStream> {
                Ok(TcpStream(with(|w| w.add(Stage::Connecting))))
            }
            fn on<T>(&self, f: impl FnOnce(&mut Sock) -> T) -> T {
                with(|w| f(w.socks.get_mut(&self.0).expect("a socket of the core is there until it drops it")))
            }
            pub fn set_nodelay(&self, _: bool) -> io::Result<()> {
                Ok(())
            }
            pub fn peer_addr(&self) -> io::Result<SocketAddr> {
                match self.on(|s| s.stage) {
                    Stage::Up => Ok(([127, 0, 0, 1], 1).into()),
                    _ => Err(ErrorKind::NotConnected.into()),
                }
            }
            pub fn local_addr(&self) -> io::Result<SocketAddr> {
                Ok(([127, 0, 0, 1], 2).into())
            }
            pub fn take_error(&self) -> io::Result<Option<io::Error>> {
                Ok(self.on(|s| {
                    let is_new = s.reset && !std::mem::replace(&mut s.error_told, s.reset);
                    is_new.then(|| io::Error::from_raw_os_error(if s.stage == Stage::Refused { 111 } else { 104 }))
                }))
            }
            pub fn peek(&self, to: &mut [u8]) -> io::Result<usize> {
                interrupted()?;
                if with(|w| w.fails_in_storm()) {
                    with(|w| w.unseen.push((self.0, w.socks[&self.0].inbox.len())));
                    return Err(ErrorKind::Interrupted.into());
                }
                if self.on(|s| s.inbox.is_empty())
                    && let Some(e) = self.take_error()?
                {
                    return Err(e);
                }
                match self.on(|s| (s.inbox.len().min(to.len()), s.fin || s.reset)) {
                    (0, false) => Err(ErrorKind::WouldBlock.into()),
                    (n, _) => Ok(n),
                }
            }
            pub fn shutdown(&self, how: Shutdown) -> io::Result<()> {
                assert_eq!(how, Shutdown::Write);
                self.on(|s| s.shut = true);
                // Linux wakes the poll here, whatever is left to read. The
                // core lives by that: a connection that closes with bytes
                // unread is read on because of this event.
                with(|w| {
                    w.shut.entry(self.0).or_insert(w.now);
                    w.wake(self.0);
                });
                Ok(())
            }
        }

        impl Read for TcpStream {
            fn read(&mut self, to: &mut [u8]) -> io::Result<usize> {
                assert!(!to.is_empty(), "a read into nothing");
                interrupted()?;
                if self.on(|s| s.inbox.is_empty())
                    && let Some(e) = self.take_error()?
                {
                    return Err(e);
                }
                self.on(|s| {
                    let n = s.inbox.len().min(to.len());
                    for (to, b) in to.iter_mut().zip(s.inbox.drain(..n)) {
                        *to = b;
                    }
                    match n {
                        0 if s.fin || s.reset => Ok(0),
                        0 => Err(ErrorKind::WouldBlock.into()),
                        n => Ok(n),
                    }
                })
            }
        }

        impl Write for TcpStream {
            fn write(&mut self, b: &[u8]) -> io::Result<usize> {
                let (n, id) = (self.takes(b)?, self.0);
                let x = b[..n].iter().filter(|b| **b == b'x').count();
                with(|w| {
                    *w.got.entry(id).or_default() += x;
                    let told = w.told.entry(id).or_default();
                    if b.starts_with(b"HTTP/") {
                        *told = Told::default();
                    }
                    told.text.extend(b[..n].iter().filter(|b| **b != b'x'));
                    told.x += x;
                });
                Ok(n)
            }
            fn write_vectored(&mut self, parts: &[IoSlice<'_>]) -> io::Result<usize> {
                let all: Vec<u8> = parts.iter().flat_map(|p| p.iter().copied()).collect();
                self.write(&all)
            }
            fn flush(&mut self) -> io::Result<()> {
                Ok(())
            }
        }

        impl TcpStream {
            fn takes(&self, b: &[u8]) -> io::Result<usize> {
                self.on(|s| {
                    if s.shut || s.reset || s.local && s.fin {
                        return Err(io::Error::from_raw_os_error(32));
                    }
                    let n = if s.stage == Stage::Up { s.room.min(b.len()) } else { 0 };
                    s.full |= n < b.len();
                    s.room -= n;
                    s.written += n;
                    if n == 0 { Err(ErrorKind::WouldBlock.into()) } else { Ok(n) }
                })
            }
        }

        impl Drop for TcpStream {
            fn drop(&mut self) {
                with(|w| {
                    w.socks.remove(&self.0);
                    w.ready.retain(|id| *id != self.0);
                });
            }
        }

        impl super::Source for TcpStream {
            fn token(&mut self, token: Option<usize>, watched: bool) {
                with(|w| {
                    if let Some(s) = w.socks.get_mut(&self.0) {
                        (s.token, s.watched) = (token, watched);
                    }
                    // What it is ready for already is an event, too.
                    if w.socks.get(&self.0).is_some_and(|s| s.stage != Stage::Connecting) {
                        w.wake(self.0);
                    }
                });
            }
            fn id(&self) -> u32 {
                self.0
            }
        }

        pub struct TcpListener(pub ());

        impl TcpListener {
            pub fn accept(&self) -> io::Result<(TcpStream, SocketAddr)> {
                if with(|w| w.fails_in_storm()) {
                    with(|w| w.now += super::super::SLOW);
                    return Err(ErrorKind::ConnectionAborted.into());
                }
                match with(|w: &mut World| w.waiting.pop_front()) {
                    Some(id) => {
                        with(|w| w.accepted += 1);
                        Ok((TcpStream(id), ([127, 0, 0, 1], 1).into()))
                    }
                    None => Err(ErrorKind::WouldBlock.into()),
                }
            }
            pub fn local_addr(&self) -> io::Result<SocketAddr> {
                Ok(([127, 0, 0, 1], 80).into())
            }
        }
        impl super::Source for TcpListener {
            fn token(&mut self, token: Option<usize>, _: bool) {
                with(|w| {
                    w.listener = token;
                    w.listener_ready = token.is_some() && !w.waiting.is_empty();
                });
            }
            fn id(&self) -> u32 {
                0
            }
        }
    }
}

pub mod socket2 {
    pub struct SockRef;
    impl SockRef {
        pub fn from(_: &super::mio::net::TcpStream) -> SockRef {
            SockRef
        }
        pub fn set_keepalive(&self, _: bool) -> std::io::Result<()> {
            Ok(())
        }
        pub fn set_tcp_keepalive(&self, _: &TcpKeepalive) -> std::io::Result<()> {
            Ok(())
        }
        pub fn set_tcp_user_timeout(&self, _: Option<std::time::Duration>) -> std::io::Result<()> {
            Ok(())
        }
    }

    pub struct TcpKeepalive;
    impl TcpKeepalive {
        #[allow(clippy::new_without_default)]
        pub fn new() -> Self {
            TcpKeepalive
        }
        pub fn with_time(self, _: std::time::Duration) -> Self {
            self
        }
        pub fn with_interval(self, _: std::time::Duration) -> Self {
            self
        }
        pub fn with_retries(self, _: u32) -> Self {
            self
        }
    }
}

/// In the place of `listener.rs`.
pub mod listener {
    use std::{io, net::SocketAddr};

    pub const BACKLOG: i32 = 8;
    pub struct Lease;
    pub fn bind(_: SocketAddr, _: bool) -> io::Result<(super::mio::net::TcpListener, Lease, bool)> {
        Ok((super::mio::net::TcpListener(()), Lease, false))
    }
}

/// In the place of `local.rs`.
pub mod local {
    use super::{Stage, mio::net::TcpStream, with};
    use std::io;

    /// The path says whether a server is there.
    pub fn connect(path: &[u8]) -> io::Result<TcpStream> {
        if path != b"/there" {
            return Err(io::Error::from_raw_os_error(2));
        }
        Ok(TcpStream(with(|w| {
            let id = w.add(Stage::Up);
            w.socks.get_mut(&id).unwrap().local = true;
            id
        })))
    }
}

/// A world as new, for the next order of events.
pub fn anew() {
    WORLD.with(|w| *w.borrow_mut() = World::default());
}
