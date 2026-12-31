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

use crate::batch::{Batch, Cx, Queue, ROUNDS, SCRATCH, TURN};
use crate::http::{CENSUS, Https, LISTENER, Limits};
use crate::pipe::Pipes;
use crate::wire::Reader;

/// How often deadlines are looked at.
const TICK: Duration = Duration::from_millis(250);

/// What [Core::turn] answers when it could not go on: everything that was on
/// the core is gone, and it is as new.
pub const BROKEN: i64 = i64::MIN;

/// The token of the [Waker] that ends the helper thread's wait.
///
/// [Waker]: mio::Waker
pub const WAKE: Token = Token(1);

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
    budget: usize,
    queue: Queue,
    ticked: Instant,
    now: Instant,
}

/// The core's fields as a [Cx], next to the others.
macro_rules! cx {
    ($s:ident) => {
        &mut Cx {
            registry: $s.poll.registry(),
            batch: &mut $s.batch,
            scratch: &mut $s.scratch,
            budget: &mut $s.budget,
            queue: &mut $s.queue,
            now: $s.now,
        }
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
            budget: TURN,
            queue: Queue::default(),
            ticked: now,
            now,
        })
    }

    pub fn listen(&mut self, addr: SocketAddr, shared: bool, limits: Limits) -> io::Result<u16> {
        self.http.listen(addr, shared, limits, cx!(self))
    }

    /// Whether another process listened on the port of [listen] before.
    ///
    /// [listen]: Core::listen
    pub fn beside(&self) -> bool {
        self.http.beside
    }

    pub fn open_connections(&self) -> usize {
        self.http.open()
    }

    /// What became of the connections so far ([Https::census]).
    pub fn census(&self) -> [u64; CENSUS] {
        self.http.census
    }

    /// Sockets that Dart closed and that are still here: for what is to go
    /// out, or for a last word that a reset would undo.
    pub fn closing(&self) -> usize {
        self.pipes.closing()
    }

    /// How long a socket that Dart closed may take in all, for the tests.
    pub fn closes_within(&mut self, time: Duration) {
        self.pipes.closing_time = Some(time);
    }

    /// Whether a socket (an odd token) or the connection of a request waits
    /// for its turn, for the tests.
    pub fn is_queued(&self, id: u64, is_socket: bool) -> bool {
        let token = if is_socket { self.pipes.token_of(id) } else { Some(Https::token_of(id)) };
        token.is_some_and(|t| self.queue.has(t))
    }

    /// How many sockets of clients, or connections that left HTTP, are here,
    /// with those that Dart closed.
    pub fn sockets(&self, upgraded: bool) -> usize {
        self.pipes.count(upgraded)
    }

    fn next_tick(&self) -> Instant {
        self.ticked + TICK
    }

    /// When there is something to do though nothing arrives: at once, for
    /// what a turn left, or when a deadline may have passed.
    pub fn due(&self) -> Option<Instant> {
        if self.is_behind() {
            return Some(self.now);
        }
        (self.http.ticks() || self.pipes.ticks()).then(|| self.next_tick())
    }

    /// Bytes that Dart has not taken.
    pub fn backlog(&self) -> usize {
        self.batch.left()
    }

    /// Takes the records in `from`, does the I/O, and copies what is ready
    /// into `to`. Waits up to `budget` when nothing is. [BROKEN] for records
    /// that make no sense. With no room in `to` it only takes.
    pub fn turn(&mut self, from: &[u8], to: &mut [u8], budget: Duration) -> i64 {
        self.now = Instant::now();
        self.budget = TURN;
        if self.submit(from).is_none() {
            self.reset();
            return BROKEN;
        }
        self.http.upgraded = self.pipes.adopted();
        (self.http.accepted, self.http.tries) = (false, 0);
        if !to.is_empty() {
            self.serve();
        }
        let mut wait = Duration::ZERO;
        let until = self.now + budget;
        let mut has_looked = false;
        loop {
            // Also while much waits for Dart: one busy socket must not keep
            // the others, and the deadlines, from their turn.
            if !to.is_empty() {
                self.poll_once(if self.batch.is_empty() { wait } else { Duration::ZERO });
                if self.now >= self.next_tick() {
                    self.ticked = self.now;
                    self.http.tick(cx!(self));
                    self.pipes.tick(cx!(self));
                }
            }
            if !self.batch.is_empty() {
                return self.batch.take(to);
            }
            // Who has just connected may have asked by now, and of each the
            // poll says once that there is room to write, which is no reason
            // to wake Dart. Once: others may connect without end.
            if self.http.accepted && !has_looked {
                has_looked = true;
                wait = Duration::ZERO;
                continue;
            }
            // Without a look at the clock where there is nothing to wait for.
            if budget.is_zero() || self.is_behind() {
                return 0;
            }
            self.now = Instant::now();
            if self.now >= until {
                return 0;
            }
            wait = until - self.now;
        }
    }

    /// Whether a turn left something to do that no event will tell of.
    fn is_behind(&self) -> bool {
        self.http.more || !self.queue.is_empty()
    }

    /// Reads on where reading stopped before a socket was empty: a go for
    /// each that waits, and again, as long as there is room.
    fn serve(&mut self) {
        for _ in 0..ROUNDS {
            // As nearly always.
            if self.queue.is_empty() {
                break;
            }
            let mut round = self.queue.round();
            loop {
                let cx = cx!(self);
                if !cx.has_room() {
                    break;
                }
                let Some(token) = cx.queue.pop(&mut round) else { break };
                if token % 2 == 0 {
                    self.http.serve(token, cx);
                } else {
                    self.pipes.serve(token, cx);
                }
            }
        }
        if self.http.more {
            self.http.accept(cx!(self));
        }
    }

    /// Drops all that is on the core, for a state that nothing can be said
    /// of. The poll stays: the helper thread waits on it.
    pub fn reset(&mut self) {
        self.http = self.http.anew();
        self.pipes = Pipes::default();
        self.batch = Batch::default();
        self.queue = Queue::default();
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
        self.http.upgraded = self.pipes.adopted();
        let mut arrived = false;
        for e in self.events.iter() {
            match e.token() {
                WAKE => {}
                LISTENER => arrived = true,
                Token(t) if t % 2 == 0 => self.http.event(t, e, cx!(self)),
                Token(t) => self.pipes.event(t, e, cx!(self)),
            }
        }
        // Behind all others: a kqueue tells of one socket in two events, and
        // the second must not meet another client in the slot that the first
        // has freed.
        if arrived {
            self.http.accept(cx!(self));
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
                3 => self.http.abort(of.u64()?, cx!(self)),
                4 => {
                    // One that left HTTP may have ended in the last turn: who
                    // waits for its place is taken in now or never.
                    self.http.upgraded = self.pipes.adopted();
                    self.http.parting = self.pipes.parting();
                    self.http.stop(cx!(self));
                }
                5 => self.pipes.connect(rec, cx!(self))?,
                6 => self.pipes.write(rec, cx!(self))?,
                7 => self.pipes.close(of.u64()?, cx!(self)),
                8 => {
                    let (id, paused) = (of.u64()?, of.u32()?);
                    self.pipes.pause(id, paused, cx!(self));
                }
                9 => self.pipes.shutdown(of.u64()?, &mut self.batch),
                10 => self.pipes.tell(of.u64()?, &mut self.batch),
                11 => {
                    let (id, n) = (of.u64()?, of.u32()?);
                    self.http.took(id, n as usize, cx!(self));
                }
                12 => self.http.end(cx!(self)),
                13 => {
                    self.pipes.adopt(rec, &mut self.http, cx!(self))?;
                    self.http.upgraded = self.pipes.adopted();
                }
                // What a fault of ours would do, for the tests of what
                // happens then. Only our own Dart code writes records.
                PANIC => panic!("asked for by a test"),
                _ => return None,
            }
        }
        Some(())
    }
}
