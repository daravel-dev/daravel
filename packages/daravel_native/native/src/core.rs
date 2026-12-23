//! The event loop of one isolate: its HTTP connections and the plain sockets
//! of its clients on one poll. It runs on the isolate's own thread, inside
//! [Core::turn]; nothing here knows of Dart.
//!
//! One turn takes everything Dart has to say (answers, bytes for a socket)
//! and gives back everything that is ready (requests, bytes from a socket),
//! so the crossing is paid once per batch.
use std::io::{self, ErrorKind};
use std::net::SocketAddr;
use std::time::{Duration, Instant};

use mio::{Events, Poll, Token};

use crate::batch::{Batch, Cx, SCRATCH};
use crate::http::{Https, LISTENER, Limits};
use crate::pipe::Pipes;
use crate::wire::Reader;

/// How often deadlines are looked at.
const TICK: Duration = Duration::from_millis(250);

/// What [Core::turn] answers when it could not go on: everything that was on
/// the core is gone, and it is as new.
pub const BROKEN: i64 = i64::MIN;

/// The record that panics.
pub const PANIC: u32 = 0xDEAD;

pub struct Core {
    pub poll: Poll,
    events: Events,
    /// Tokens 0 (the listener) and 2, 4, ...
    http: Https,
    /// Tokens 3, 5, ...
    pipes: Pipes,
    batch: Batch,
    scratch: Vec<u8>,
    ticked: Instant,
    now: Instant,
}

/// The core's fields as a [Cx], next to the others.
macro_rules! cx {
    ($s:ident) => {
        &mut Cx { registry: $s.poll.registry(), batch: &mut $s.batch, scratch: &mut $s.scratch, now: $s.now }
    };
}

impl Core {
    pub fn new() -> io::Result<Self> {
        let now = Instant::now();
        Ok(Core {
            poll: Poll::new()?,
            events: Events::with_capacity(512),
            http: Https::default(),
            pipes: Pipes::default(),
            batch: Batch::default(),
            scratch: vec![0; SCRATCH],
            ticked: now,
            now,
        })
    }

    pub fn listen(&mut self, addr: SocketAddr, shared: bool, limits: Limits) -> io::Result<u16> {
        self.http.listen(addr, shared, limits, cx!(self))
    }

    pub fn open_connections(&self) -> usize {
        self.http.open()
    }

    pub fn next_tick(&self) -> Instant {
        self.ticked + TICK
    }

    /// Whether a deadline can pass while nothing arrives.
    pub fn ticks(&self) -> bool {
        self.http.ticks() || self.pipes.ticks()
    }

    /// Takes the records in `from`, does the I/O, and copies what is ready
    /// into `to`. Waits up to `budget` when nothing is. [BROKEN] for records
    /// that make no sense.
    pub fn turn(&mut self, from: &[u8], to: &mut [u8], budget: Duration) -> i64 {
        self.now = Instant::now();
        if self.submit(from).is_none() {
            self.reset();
            return BROKEN;
        }
        if self.pipes.unread() {
            self.pipes.resume(cx!(self));
        }
        let mut wait = Duration::ZERO;
        let until = self.now + budget;
        loop {
            // What is ready goes to Dart first when it fills a batch.
            if self.batch.b.len() < to.len() {
                self.poll_once(if self.batch.is_empty() { wait } else { Duration::ZERO });
                if self.now >= self.next_tick() {
                    self.ticked = self.now;
                    self.http.tick(cx!(self));
                    self.pipes.tick(self.now, &mut self.batch);
                }
            }
            if !self.batch.is_empty() {
                return self.batch.take(to);
            }
            self.now = Instant::now();
            if self.now >= until {
                return 0;
            }
            wait = until - self.now;
        }
    }

    /// Drops all that is on the core, for a state that nothing can be said
    /// of. The poll stays: the helper thread waits on it.
    pub fn reset(&mut self) {
        self.http = self.http.anew();
        self.pipes = Pipes::default();
        self.batch = Batch::default();
        self.events = Events::with_capacity(512);
        self.scratch = vec![0; SCRATCH];
    }

    /// More of what `turn` could not copy.
    pub fn more(&mut self, to: &mut [u8]) -> i64 {
        self.batch.take(to)
    }

    fn poll_once(&mut self, wait: Duration) {
        if let Err(e) = self.poll.poll(&mut self.events, Some(wait))
            && e.kind() != ErrorKind::Interrupted
        {
            debug_assert!(false, "poll: {e}");
        }
        for e in self.events.iter() {
            match e.token() {
                LISTENER => self.http.accept(cx!(self)),
                Token(t) if t % 2 == 0 => self.http.event(t, e, cx!(self)),
                Token(t) => self.pipes.event(t, e, cx!(self)),
            }
        }
    }

    /// `None` for a record that is not whole: an error in our own Dart code,
    /// after which nothing else in the buffer can be trusted.
    fn submit(&mut self, from: &[u8]) -> Option<()> {
        let mut r = Reader::new(from);
        while r.left() > 0 {
            let (op, len) = (r.u32()?, r.u32()?);
            let rec = r.take((len as usize).checked_sub(8)?)?;
            let mut of = Reader::new(rec);
            match op {
                1 => self.http.answer(rec, cx!(self))?,
                2 => self.http.part(rec, cx!(self))?,
                3 => self.http.abort(of.u64()?, &mut self.batch),
                4 => self.http.stop(cx!(self)),
                5 => self.pipes.connect(rec, cx!(self))?,
                6 => self.pipes.write(rec)?,
                7 => self.pipes.close(of.u64()?, self.now),
                8 => {
                    let (id, paused) = (of.u64()?, of.u32()?);
                    self.pipes.pause(id, paused != 0, cx!(self));
                }
                9 => self.pipes.shutdown(of.u64()?, &mut self.batch),
                10 => self.pipes.tell(of.u64()?, &mut self.batch),
                11 => {
                    let (id, n) = (of.u64()?, of.u32()?);
                    self.http.took(id, n as usize, cx!(self));
                }
                12 => self.http.end(cx!(self)),
                13 => self.pipes.adopt(rec, &mut self.http, cx!(self))?,
                // What a fault of ours would do, for the tests of what
                // happens then. Only our own Dart code writes records.
                PANIC => panic!("asked for by a test"),
                _ => return None,
            }
        }
        Some(())
    }
}
