//! The event loop of one isolate: the listener, the HTTP connections and the
//! database connections on one poll. It runs on the isolate's own thread,
//! inside [Core::turn]; nothing here knows of Dart.
//!
//! One turn takes everything Dart has to say (answers, statements) and gives
//! back everything that is ready (requests, results), so the crossing is
//! paid once per batch.
use std::collections::{HashMap, HashSet, VecDeque};
use std::io::{self, ErrorKind, IoSlice, Read, Write};
use std::net::SocketAddr;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, Weak};
use std::time::{Duration, Instant};

use mio::net::{TcpListener, TcpStream};
use mio::{Events, Interest, Poll, Token, Waker};

use crate::http1::{self, Chunked, Framing};
use crate::pipe::Pipes;
use crate::rows::{DbError, Event, Outcome, Rows};
use crate::wire::Reader;
use crate::{mysql, postgres};

const LISTENER: Token = Token(0);
const WAKER: Token = Token(1);
pub(crate) const SCRATCH: usize = 64 * 1024;
/// How often deadlines are looked at.
const TICK: Duration = Duration::from_millis(250);
/// Bytes a client may send ahead of its answer before it is not read.
const MAX_AHEAD: usize = 64 * 1024;
/// How long a connection that is being closed may take to read the end.
const LINGER: Duration = Duration::from_secs(2);
/// Statements prepared per MySQL connection.
const MAX_STATEMENTS: usize = 256;

/// What [Core::turn] answers when the core cannot go on.
pub const BROKEN: i64 = i64::MIN;

pub struct HttpLimits {
    pub max_body: u64,
    pub idle: Duration,
    /// From the first byte of a head to its end.
    pub head: Duration,
    /// For the whole body.
    pub body: Duration,
    pub max_connections: usize,
}

// ---- records to Dart ----

pub(crate) fn put32(b: &mut [u8], at: usize, v: u32) {
    b[at..at + 4].copy_from_slice(&v.to_le_bytes());
}
pub(crate) fn put64(b: &mut [u8], at: usize, v: u64) {
    b[at..at + 8].copy_from_slice(&v.to_le_bytes());
}

/// The records that wait for Dart, each a multiple of 8 bytes long and
/// starting with its kind and its length.
#[derive(Default)]
pub(crate) struct Batch {
    pub b: Vec<u8>,
    ends: VecDeque<usize>,
    taken: usize,
}

impl Batch {
    fn is_empty(&self) -> bool {
        self.ends.is_empty()
    }
    pub fn begin(&mut self, kind: u32, head: usize) -> usize {
        let at = self.b.len();
        self.b.resize(at + head, 0);
        put32(&mut self.b, at, kind);
        at
    }
    pub fn end(&mut self, at: usize) {
        self.b.resize(self.b.len().next_multiple_of(8), 0);
        let n = (self.b.len() - at) as u32;
        put32(&mut self.b, at + 4, n);
        self.ends.push_back(self.b.len());
    }
    /// Copies the whole records that fit in `to`: how many bytes, or minus
    /// the size of the first when not even that one fits.
    fn take(&mut self, to: &mut [u8]) -> i64 {
        let mut n = 0;
        while let Some(end) = self.ends.front() {
            let len = end - self.taken;
            if len > to.len() {
                if n == 0 {
                    return -(len as i64);
                }
                break;
            }
            n = len;
            self.ends.pop_front();
        }
        to[..n].copy_from_slice(&self.b[self.taken..self.taken + n]);
        self.taken += n;
        if self.ends.is_empty() {
            self.taken = 0;
            self.b.clear();
            if self.b.capacity() > 1 << 20 {
                self.b = Vec::new();
            }
        }
        n as i64
    }
}

// ---- HTTP connections ----

struct Meta {
    head: Vec<u8>,
    parsed: http1::Head,
}

enum Rx {
    /// Between requests or inside a head: what came of it, and how much of
    /// it was searched for its end.
    Head(Vec<u8>, usize),
    Length(Meta, u64, Vec<u8>),
    Chunks(Meta, Chunked, Vec<u8>),
    /// Dart has the request `id`; what the client sent ahead.
    Busy(Vec<u8>),
    /// Everything is thrown away until the client closes.
    Closing,
}

struct Http {
    sock: TcpStream,
    peer: SocketAddr,
    rx: Rx,
    id: u64,
    keep_alive: bool,
    http10: bool,
    out: Vec<u8>,
    sent: usize,
    /// The socket had more when reading stopped.
    unread: bool,
    deadline: Instant,
}

// ---- database connections ----

#[derive(Clone, Copy, PartialEq)]
pub enum Kind {
    MySql,
    Postgres { cached: bool },
}

pub struct Pool {
    pub kind: Kind,
    pub addr: SocketAddr,
    pub user: String,
    pub password: String,
    pub database: String,
    /// Connections of the whole process.
    pub max: usize,
    /// Statements that may wait on one connection.
    pub depth: usize,
    pub nonce: String,
    shared: Mutex<Lent>,
    /// Cores that want a connection and got none.
    hungry: AtomicUsize,
    /// Logins begun, for their nonces.
    logins: AtomicUsize,
}

#[derive(Default)]
struct Lent {
    open: usize,
    idle: Vec<Db>,
    waiting: VecDeque<(u64, Weak<Waker>)>,
    /// Cores that hold connections, to share fairly.
    holders: usize,
}

impl Pool {
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        kind: Kind,
        addr: SocketAddr,
        user: String,
        password: String,
        database: String,
        max: usize,
        depth: usize,
        nonce: String,
    ) -> Self {
        Pool {
            kind,
            addr,
            user,
            password,
            database,
            max: max.max(1),
            depth: depth.max(1),
            nonce,
            shared: Mutex::default(),
            hungry: AtomicUsize::new(0),
            logins: AtomicUsize::new(0),
        }
    }
    fn lent(&self) -> std::sync::MutexGuard<'_, Lent> {
        // Nothing panics while it is held; a poisoned lock is still whole.
        self.shared.lock().unwrap_or_else(|e| e.into_inner())
    }
}

enum Wire {
    My(mysql::Session),
    Pg(postgres::Session),
}

struct Query {
    id: u64,
    sql: Vec<u8>,
    count: usize,
    params: Vec<u8>,
    deadline: Instant,
}

enum Stmt {
    Preparing,
    Ready(u32),
}

struct Db {
    sock: TcpStream,
    wire: Wire,
    inbuf: Vec<u8>,
    out: Vec<u8>,
    sent: usize,
    /// Not encoded yet: waits for the login or for a prepare.
    queue: VecDeque<Query>,
    /// Sent and not answered: the ids in order and their deadlines.
    flying: VecDeque<(u64, Instant)>,
    stmts: HashMap<Vec<u8>, (u64, Stmt)>,
    slots: HashMap<u64, Vec<u8>>,
    next_slot: u64,
    /// To be given back to the pool: takes no new statement.
    leaving: bool,
    opened: Instant,
}

/// Bit of a tag that names a prepare, not a statement of Dart's.
const SLOT: u64 = 1 << 63;

impl Db {
    fn load(&self) -> usize {
        self.queue.len() + self.flying.len()
    }

    fn ready(&self) -> bool {
        match &self.wire {
            Wire::My(s) => s.is_ready(),
            Wire::Pg(s) => s.is_ready(),
        }
    }

    /// Encodes what may go now.
    fn encode(&mut self, batch: &mut Batch, tables: &mut Tables) {
        if !self.ready() {
            return;
        }
        while let Some(q) = self.queue.front() {
            let done = match &mut self.wire {
                Wire::Pg(s) => s.query(q.id, &q.sql, q.count, &q.params, &mut self.out),
                Wire::My(s) if q.count == 0 => s.query(q.id, &q.sql, &mut self.out),
                Wire::My(s) => match self.stmts.get(&q.sql) {
                    Some((_, Stmt::Ready(id))) => s.execute(q.id, *id, q.count, &q.params, &mut self.out),
                    Some((_, Stmt::Preparing)) => return,
                    None => {
                        if self.stmts.len() >= MAX_STATEMENTS {
                            // Rare: start over rather than keep an order.
                            for (_, (_, st)) in self.stmts.drain() {
                                if let Stmt::Ready(id) = st {
                                    mysql::Session::close_statement(id, &mut self.out);
                                }
                            }
                            self.slots.clear();
                        }
                        self.next_slot += 1;
                        let slot = SLOT | self.next_slot;
                        let sql = q.sql.clone();
                        match s.prepare(slot, &sql, &mut self.out) {
                            Ok(()) => {
                                self.slots.insert(slot, sql.clone());
                                self.stmts.insert(sql, (slot, Stmt::Preparing));
                                return;
                            }
                            Err(e) => Err(e),
                        }
                    }
                },
            };
            let Some(q) = self.queue.pop_front() else { return };
            match done {
                Ok(()) => self.flying.push_back((q.id, q.deadline)),
                Err(e) => result(batch, tables, q.id, Err(e)),
            }
        }
    }

    /// The ids of everything Dart still waits for here.
    fn all(&mut self) -> Vec<u64> {
        let mut v: Vec<u64> = self.flying.drain(..).map(|f| f.0).collect();
        v.extend(self.queue.drain(..).map(|q| q.id));
        v
    }
}

// ---- results ----

/// The column tables Dart knows, by their definitions.
#[derive(Default)]
pub struct Tables {
    known: HashMap<Vec<u8>, u32>,
    next: u32,
}

fn result(batch: &mut Batch, tables: &mut Tables, id: u64, outcome: Outcome) {
    let at = batch.begin(2, 56);
    let b = &mut batch.b;
    put64(b, at + 8, id);
    match outcome {
        Ok(r) => rows_record(b, at, tables, r),
        Err(e) => {
            put32(b, at + 16, if e.server { 1 } else { 2 });
            put64(b, at + 24, e.code as u64);
            put32(b, at + 48, 5);
            put32(b, at + 52, e.message.len() as u32);
            b.extend_from_slice(&e.message);
            b.extend_from_slice(&e.sqlstate);
        }
    }
    batch.end(at);
}

fn rows_record(b: &mut Vec<u8>, at: usize, tables: &mut Tables, r: Rows) {
    let mut fresh = false;
    let table = if r.cols == 0 {
        0
    } else if let Some(t) = tables.known.get(&r.defs) {
        *t
    } else {
        // Statements with ever new columns must not grow it for ever; Dart
        // forgets with it, since the numbers go on.
        if tables.known.len() >= 4096 {
            tables.known.clear();
        }
        tables.next = tables.next.wrapping_add(1).max(1);
        tables.known.insert(r.defs.clone(), tables.next);
        fresh = true;
        tables.next
    };
    let defs: &[u8] = if fresh { &r.defs } else { &[] };
    put32(b, at + 20, table);
    put64(b, at + 24, r.affected);
    put64(b, at + 32, r.insert_id);
    put32(b, at + 40, r.rows);
    put32(b, at + 44, r.cols);
    put32(b, at + 48, defs.len() as u32);
    put32(b, at + 52, r.bytes.len() as u32);
    b.reserve(4 * r.cells.len() + r.bytes.len() + defs.len() + 8);
    b.extend(r.cells.iter().flat_map(|c| c.to_le_bytes()));
    b.extend_from_slice(&r.bytes);
    b.extend_from_slice(defs);
}

// ---- the loop ----

pub struct Core {
    pub poll: Poll,
    events: Events,
    pub waker: Arc<Waker>,
    listener: Option<TcpListener>,
    limits: HttpLimits,
    /// HTTP connections at the tokens 2, 5, ..., database ones at 3, 6, ...,
    /// plain sockets at 4, 7, ...
    http: Vec<Option<Http>>,
    http_free: Vec<usize>,
    http_open: usize,
    accepting: bool,
    db: Vec<Option<Db>>,
    pipes: Pipes,
    pool: Option<Arc<Pool>>,
    queue: VecDeque<Query>,
    asked: bool,
    dirty: HashSet<usize>,
    batch: Batch,
    tables: Tables,
    scratch: Vec<u8>,
    next_id: u32,
    pub ticked: Instant,
    now: Instant,
    core_id: u64,
    draining: bool,
}

static CORES: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);

impl Core {
    pub fn new() -> io::Result<Self> {
        let poll = Poll::new()?;
        let waker = Arc::new(Waker::new(poll.registry(), WAKER)?);
        let now = Instant::now();
        Ok(Core {
            poll,
            events: Events::with_capacity(512),
            waker,
            listener: None,
            limits: HttpLimits { max_body: 0, idle: TICK, head: TICK, body: TICK, max_connections: 0 },
            http: Vec::new(),
            http_free: Vec::new(),
            http_open: 0,
            accepting: true,
            db: Vec::new(),
            pipes: Pipes::default(),
            pool: None,
            queue: VecDeque::new(),
            asked: false,
            dirty: HashSet::new(),
            batch: Batch::default(),
            tables: Tables::default(),
            scratch: vec![0; SCRATCH],
            next_id: 0,
            ticked: now,
            now,
            core_id: CORES.fetch_add(1, Ordering::Relaxed),
            draining: false,
        })
    }

    pub fn listen(&mut self, addr: SocketAddr, shared: bool, limits: HttpLimits) -> io::Result<u16> {
        use socket2::{Domain, Protocol, Socket, Type};
        let s = Socket::new(Domain::for_address(addr), Type::STREAM, Some(Protocol::TCP))?;
        #[cfg(unix)]
        {
            s.set_reuse_address(true)?;
            if shared {
                s.set_reuse_port(true)?;
            }
        }
        #[cfg(not(unix))]
        let _ = shared;
        s.set_nonblocking(true)?;
        s.bind(&addr.into())?;
        s.listen(1024)?;
        let mut l = TcpListener::from_std(s.into());
        self.poll.registry().register(&mut l, LISTENER, Interest::READABLE)?;
        let port = l.local_addr()?.port();
        self.listener = Some(l);
        self.limits = limits;
        Ok(port)
    }

    pub fn use_pool(&mut self, pool: Arc<Pool>) {
        self.pool = Some(pool);
    }

    pub fn next_tick(&self) -> Instant {
        self.ticked + TICK
    }

    /// Whether a deadline can pass while nothing arrives.
    pub fn ticks(&self) -> bool {
        self.pipes.ticks()
            || self.http_open > 0
            || !self.accepting
            || !self.queue.is_empty()
            || self.db.iter().flatten().any(|c| c.load() > 0 || !c.ready())
    }

    /// Takes the records in `from`, does the I/O, and copies what is ready
    /// into `to`. Waits up to `budget` when nothing is. [BROKEN] for records
    /// that make no sense.
    pub fn turn(&mut self, from: &[u8], to: &mut [u8], budget: Duration) -> i64 {
        self.now = Instant::now();
        if self.submit(from).is_none() {
            return BROKEN;
        }
        self.route();
        self.flush();
        if self.pipes.unread() {
            self.pipes.resume(&mut self.batch);
        }
        let mut wait = Duration::ZERO;
        let until = self.now + budget;
        loop {
            // What is ready goes to Dart first when it fills a batch.
            if self.batch.b.len() < to.len() {
                self.poll_once(wait);
                if self.now >= self.next_tick() {
                    self.tick();
                }
                self.route();
                self.flush();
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

    /// More of what `turn` could not copy.
    pub fn more(&mut self, to: &mut [u8]) -> i64 {
        self.batch.take(to)
    }

    fn poll_once(&mut self, wait: Duration) {
        let mut events = std::mem::replace(&mut self.events, Events::with_capacity(0));
        if let Err(e) = self.poll.poll(&mut events, Some(wait))
            && e.kind() != ErrorKind::Interrupted
        {
            debug_assert!(false, "poll: {e}");
        }
        for e in events.iter() {
            match e.token() {
                LISTENER => self.accept(),
                WAKER => self.asked = false,
                Token(t) if t % 3 == 1 => self.pipes.event((t - 4) / 3, e, &mut self.batch),
                Token(t) if t % 3 == 2 => {
                    let k = (t - 2) / 3;
                    if e.is_writable() {
                        self.http_write(k);
                    }
                    if e.is_readable() || e.is_read_closed() || e.is_error() {
                        self.http_read(k, e.is_read_closed() || e.is_error());
                    }
                }
                Token(t) => {
                    let k = t / 3 - 1;
                    if e.is_writable() {
                        self.db_write(k);
                    }
                    if e.is_readable() || e.is_read_closed() || e.is_error() {
                        self.db_read(k, e.is_read_closed() || e.is_error());
                    }
                }
            }
        }
        self.events = events;
    }

    // ---- what Dart says ----

    /// `None` for a record that is not whole: an error in our own Dart code,
    /// after which nothing else in the buffer can be trusted.
    fn submit(&mut self, from: &[u8]) -> Option<()> {
        let mut r = Reader::new(from);
        while r.left() > 0 {
            let (op, len) = (r.u32()?, r.u32()?);
            let rec = r.take((len as usize).checked_sub(8)?)?;
            match op {
                1 => self.answer(rec),
                2 => self.query(rec),
                3 => Reader::new(rec).u64().map(|id| self.abort(id)),
                4 => {
                    self.stop();
                    Some(())
                }
                5 => self.pipes.connect(rec, self.poll.registry(), &mut self.batch, self.now),
                6 => self.pipes.write(rec),
                7 => Reader::new(rec).u64().map(|id| self.pipes.close(id)),
                8 => {
                    let mut r = Reader::new(rec);
                    let (id, paused) = (r.u64()?, r.u32()?);
                    self.pipes.pause(id, paused != 0, &mut self.batch);
                    Some(())
                }
                _ => None,
            }?;
        }
        Some(())
    }

    fn query(&mut self, rec: &[u8]) -> Option<()> {
        let mut r = Reader::new(rec);
        let id = r.u64()?;
        let sql = r.u32()? as usize;
        let count = r.u32()? as usize;
        let params = r.u32()? as usize;
        let ms = r.u32()?;
        let sql = r.take(sql)?.to_vec();
        let params = r.take(params)?.to_vec();
        self.queue.push_back(Query {
            id: id & !SLOT,
            sql,
            count,
            params,
            deadline: self.now + Duration::from_millis(ms as u64),
        });
        Some(())
    }

    fn find(&mut self, id: u64) -> Option<usize> {
        let k = (id & 0xffff_ffff) as usize;
        let c = self.http.get(k)?.as_ref()?;
        (c.id == id).then_some(k)
    }

    fn answer(&mut self, rec: &[u8]) -> Option<()> {
        let mut r = Reader::new(rec);
        let id = r.u64()?;
        let status = r.u16()?;
        let flags = r.u16()?;
        let head_len = r.u32()? as usize;
        let length = r.u64()?;
        let body_len = r.u32()? as usize;
        r.u32()?;
        let lines = r.take(head_len)?;
        let body = r.take(body_len)?;
        // The client may be gone.
        let Some(k) = self.find(id) else { return Some(()) };
        let c = self.http[k].as_mut()?;
        c.id = 0;
        let close = flags & 1 != 0 || !c.keep_alive || self.draining;
        let mut head = [0u8; 512];
        let mut n = 0;
        let mut w = |s: &[u8]| {
            head[n..n + s.len()].copy_from_slice(s);
            n += s.len();
        };
        w(b"HTTP/1.1 ");
        w(&digits(status as u64).1[17..20]);
        w(b" ");
        w(http1::reason(status).as_bytes());
        w(b"\r\n");
        if flags & 2 == 0 {
            w(b"content-length: ");
            let (at, d) = digits(length);
            w(&d[at..]);
            w(b"\r\n");
        }
        if close {
            w(b"connection: close\r\n");
        } else if c.http10 {
            w(b"connection: keep-alive\r\n");
        }
        let parts = [&head[..n], lines, b"\r\n", body];
        send(&mut c.sock, &mut c.out, &mut c.sent, &parts);
        c.deadline = self.now + self.limits.idle;
        if close {
            self.linger(k);
        } else if c.sent == c.out.len() {
            self.next_request(k);
        }
        Some(())
    }

    /// The answer is out: reads on with what the client sent ahead. While
    /// an answer waits for the client to read, its next request waits too.
    fn next_request(&mut self, k: usize) {
        let Some(c) = self.http.get_mut(k).and_then(Option::as_mut) else { return };
        let ahead = match std::mem::replace(&mut c.rx, Rx::Head(Vec::new(), 0)) {
            Rx::Busy(ahead) => ahead,
            other => {
                c.rx = other;
                return;
            }
        };
        let unread = std::mem::take(&mut c.unread);
        if !ahead.is_empty() {
            self.http_data(k, &ahead);
        }
        if unread {
            self.http_read(k, true);
        }
    }

    fn abort(&mut self, id: u64) {
        if let Some(k) = self.find(id) {
            self.http_drop(k);
        }
    }

    /// No new connections; idle ones close, busy ones after their answer.
    fn stop(&mut self) {
        self.draining = true;
        if let Some(mut l) = self.listener.take() {
            let _ = self.poll.registry().deregister(&mut l);
        }
        for k in 0..self.http.len() {
            if let Some(Http { rx: Rx::Head(b, _), .. }) = &self.http[k]
                && b.is_empty()
            {
                self.http_drop(k);
            }
        }
    }

    pub fn open_connections(&self) -> usize {
        self.http_open
    }

    // ---- HTTP ----

    fn accept(&mut self) {
        while let Some(l) = &self.listener {
            if self.http_open >= self.limits.max_connections {
                self.accepting = false;
                return;
            }
            self.accepting = true;
            match l.accept() {
                Ok((mut sock, peer)) => {
                    let _ = sock.set_nodelay(true);
                    let k = self.http_free.pop().unwrap_or_else(|| {
                        self.http.push(None);
                        self.http.len() - 1
                    });
                    let token = Token(3 * k + 2);
                    let both = Interest::READABLE | Interest::WRITABLE;
                    if self.poll.registry().register(&mut sock, token, both).is_err() {
                        self.http_free.push(k);
                        continue;
                    }
                    self.http_open += 1;
                    self.http[k] = Some(Http {
                        sock,
                        peer,
                        rx: Rx::Head(Vec::new(), 0),
                        id: 0,
                        keep_alive: true,
                        http10: false,
                        out: Vec::new(),
                        sent: 0,
                        unread: false,
                        deadline: self.now + self.limits.idle,
                    });
                }
                Err(e) if e.kind() == ErrorKind::Interrupted => {}
                // Nobody waits, or no descriptor is left: the next tick
                // tries again.
                Err(e) => {
                    self.accepting = e.kind() == ErrorKind::WouldBlock;
                    return;
                }
            }
        }
    }

    fn http_drop(&mut self, k: usize) {
        if let Some(mut c) = self.http.get_mut(k).and_then(Option::take) {
            let _ = self.poll.registry().deregister(&mut c.sock);
            if c.id != 0 {
                let at = self.batch.begin(3, 16);
                put64(&mut self.batch.b, at + 8, c.id);
                self.batch.end(at);
            }
            self.http_free.push(k);
            self.http_open -= 1;
        }
    }

    /// Closes after what waits was sent: the client reads the answer before
    /// it sees the end.
    fn linger(&mut self, k: usize) {
        if let Some(c) = self.http.get_mut(k).and_then(Option::as_mut) {
            c.rx = Rx::Closing;
            c.deadline = self.now + LINGER;
            if c.sent == c.out.len() {
                let _ = c.sock.shutdown(std::net::Shutdown::Write);
            }
        }
    }

    fn refuse(&mut self, k: usize, status: u16) {
        let Some(c) = self.http.get_mut(k).and_then(Option::as_mut) else { return };
        let body = format!("{{\"message\":\"{}\"}}", http1::reason(status));
        let head = format!(
            "HTTP/1.1 {status} {}\r\ncontent-type: application/json; charset=utf-8\r\ncache-control: no-store\r\nconnection: close\r\ncontent-length: {}\r\n\r\n",
            http1::reason(status),
            body.len()
        );
        send(&mut c.sock, &mut c.out, &mut c.sent, &[head.as_bytes(), body.as_bytes()]);
        self.linger(k);
    }

    fn http_write(&mut self, k: usize) {
        let Some(c) = self.http.get_mut(k).and_then(Option::as_mut) else { return };
        if c.sent == c.out.len() {
            return;
        }
        let before = c.out.len() - c.sent;
        send(&mut c.sock, &mut c.out, &mut c.sent, &[]);
        if c.out.len() - c.sent < before {
            c.deadline = self.now + self.limits.idle;
        }
        if c.sent == c.out.len() {
            match c.rx {
                Rx::Closing => {
                    let _ = c.sock.shutdown(std::net::Shutdown::Write);
                }
                Rx::Busy(_) if c.id == 0 => self.next_request(k),
                _ => {}
            }
        }
    }

    /// Reads what there is. `closed`: the event said that the peer sends no
    /// more, which no later event will say again.
    fn http_read(&mut self, k: usize, closed: bool) {
        let mut scratch = std::mem::take(&mut self.scratch);
        while let Some(c) = self.http.get_mut(k).and_then(Option::as_mut) {
            if let Rx::Busy(ahead) = &c.rx
                && ahead.len() >= MAX_AHEAD
            {
                c.unread = true;
                break;
            }
            match c.sock.read(&mut scratch) {
                Ok(0) => {
                    // It may wait for its answer with its side closed.
                    if c.id != 0 || c.sent < c.out.len() {
                        c.keep_alive = false;
                    } else {
                        self.http_drop(k);
                    }
                    break;
                }
                Ok(n) => {
                    self.http_data(k, &scratch[..n]);
                    // On Unix a short read means there is no more, and the
                    // next bytes raise a new event.
                    if cfg!(unix) && !closed && n < scratch.len() {
                        break;
                    }
                }
                Err(e) if e.kind() == ErrorKind::Interrupted => {}
                Err(e) if e.kind() == ErrorKind::WouldBlock => break,
                Err(_) => {
                    self.http_drop(k);
                    break;
                }
            }
        }
        self.scratch = scratch;
    }

    /// Bytes of a client, in whatever state its connection is.
    fn http_data(&mut self, k: usize, mut data: &[u8]) {
        while !data.is_empty() {
            let limits = &self.limits;
            let Some(c) = self.http.get_mut(k).and_then(Option::as_mut) else { return };
            match &mut c.rx {
                Rx::Closing => return,
                Rx::Busy(ahead) => {
                    ahead.extend_from_slice(data);
                    return;
                }
                Rx::Head(have, searched) => {
                    // An empty line before a request (RFC 9112, 2.2).
                    if have.is_empty() && matches!(data[0], b'\r' | b'\n') {
                        data = &data[1..];
                        continue;
                    }
                    let before = have.len();
                    if before == 0 {
                        c.deadline = self.now + limits.head;
                    }
                    let whole: &[u8] = if before == 0 {
                        data
                    } else {
                        have.extend_from_slice(data);
                        have
                    };
                    let end = http1::head_end(whole, *searched);
                    if end.unwrap_or(whole.len()) > http1::MAX_HEAD {
                        return self.refuse(k, 431);
                    }
                    let Some(end) = end else {
                        *searched = whole.len();
                        if before == 0 {
                            *have = data.to_vec();
                        }
                        return;
                    };
                    let parsed = match http1::head(&whole[..end]) {
                        // The parser and the search agree on the end, or it
                        // is not a request.
                        Ok(h) if h.len == end => h,
                        Ok(_) => return self.refuse(k, 400),
                        Err(status) => return self.refuse(k, status),
                    };
                    c.keep_alive = parsed.keep_alive;
                    c.http10 = parsed.minor == 0;
                    let used = end - before;
                    if let Framing::Length(n) = parsed.framing
                        && n > limits.max_body
                    {
                        return self.refuse(k, 413);
                    }
                    if parsed.framing == Framing::None {
                        self.next_id = self.next_id.wrapping_add(1).max(1);
                        c.id = (self.next_id as u64) << 32 | k as u64;
                        request(&mut self.batch, c.id, &c.peer, &whole[..end], &parsed, &[]);
                        c.rx = Rx::Busy(Vec::new());
                    } else {
                        if parsed.expect_continue {
                            send(&mut c.sock, &mut c.out, &mut c.sent, &[b"HTTP/1.1 100 Continue\r\n\r\n"]);
                        }
                        c.deadline = self.now + limits.body;
                        let framing = parsed.framing;
                        let meta = Meta { head: whole[..end].to_vec(), parsed };
                        c.rx = match framing {
                            // Memory for what comes, not for what is said.
                            Framing::Length(n) => Rx::Length(meta, n, Vec::with_capacity(n.min(16 * 1024) as usize)),
                            _ => Rx::Chunks(meta, Chunked::default(), Vec::new()),
                        };
                    }
                    data = &data[used..];
                }
                Rx::Length(_, left, body) => {
                    let n = (*left).min(data.len() as u64) as usize;
                    body.extend_from_slice(&data[..n]);
                    *left -= n as u64;
                    data = &data[n..];
                    if *left == 0 {
                        self.with_body(k);
                    }
                }
                Rx::Chunks(_, chunked, body) => match chunked.feed(data, body, limits.max_body) {
                    Err(status) => return self.refuse(k, status),
                    Ok((n, done)) => {
                        data = &data[n..];
                        if done {
                            self.with_body(k);
                        }
                    }
                },
            }
        }
    }

    fn with_body(&mut self, k: usize) {
        let Some(c) = self.http.get_mut(k).and_then(Option::as_mut) else { return };
        if let Rx::Length(meta, _, body) | Rx::Chunks(meta, _, body) =
            std::mem::replace(&mut c.rx, Rx::Busy(Vec::new()))
        {
            self.next_id = self.next_id.wrapping_add(1).max(1);
            c.id = (self.next_id as u64) << 32 | k as u64;
            request(&mut self.batch, c.id, &c.peer, &meta.head, &meta.parsed, &body);
        }
    }

    // ---- databases ----

    /// Gives the statements that wait to connections.
    fn route(&mut self) {
        let Some(pool) = self.pool.clone() else { return };
        while !self.queue.is_empty() {
            let mut best: Option<(usize, usize)> = None;
            for (k, c) in self.db.iter().enumerate() {
                if let Some(c) = c
                    && !c.leaving
                    && best.is_none_or(|(_, l)| c.load() < l)
                {
                    best = Some((k, c.load()));
                }
            }
            let k = match best {
                Some((k, 0)) => k,
                _ => match self.borrow(&pool) {
                    Ok(Some(k)) => k,
                    Ok(None) => match best {
                        Some((k, load)) if load < pool.depth => k,
                        _ => return,
                    },
                    Err(e) => {
                        let Some(q) = self.queue.pop_front() else { return };
                        result(
                            &mut self.batch,
                            &mut self.tables,
                            q.id,
                            Err(DbError::client(format!("no connection: {e}"))),
                        );
                        continue;
                    }
                },
            };
            let Some(q) = self.queue.pop_front() else { return };
            if let Some(c) = self.db[k].as_mut() {
                c.queue.push_back(q);
                self.dirty.insert(k);
            }
        }
    }

    /// One more connection of the pool: one that nobody uses, or a new one.
    fn borrow(&mut self, pool: &Arc<Pool>) -> io::Result<Option<usize>> {
        let holds = self.db.iter().flatten().count();
        let mut lent = pool.lent();
        let mut kept = None;
        while let Some(mut db) = lent.idle.pop() {
            // One the server closed, or that has something nobody asked
            // for, is not lent again.
            let mut one = [0];
            if db.sock.read(&mut one).is_err_and(|e| e.kind() == ErrorKind::WouldBlock) {
                kept = Some(db);
                break;
            }
            lent.open -= 1;
        }
        let db = if let Some(db) = kept {
            db
        } else if lent.open < pool.max {
            let sock = TcpStream::connect(pool.addr)?;
            lent.open += 1;
            let mut out = Vec::new();
            let wire = match pool.kind {
                Kind::MySql => Wire::My(mysql::Session::new(mysql::Login {
                    user: pool.user.clone(),
                    password: pool.password.clone(),
                    database: pool.database.clone(),
                })),
                Kind::Postgres { cached } => {
                    // Never the same twice.
                    let nonce = format!("{}{}", pool.nonce, pool.logins.fetch_add(1, Ordering::Relaxed));
                    let s = postgres::Session::new(
                        postgres::Login {
                            user: pool.user.clone(),
                            password: pool.password.clone(),
                            database: pool.database.clone(),
                            nonce,
                        },
                        cached,
                    );
                    out = s.startup();
                    Wire::Pg(s)
                }
            };
            Db {
                sock,
                wire,
                inbuf: Vec::new(),
                out,
                sent: 0,
                queue: VecDeque::new(),
                flying: VecDeque::new(),
                stmts: HashMap::new(),
                slots: HashMap::new(),
                next_slot: 0,
                leaving: false,
                opened: self.now,
            }
        } else {
            // All lent. A core that has none, or less than its share, asks.
            if !self.asked && holds < pool.max.div_ceil(lent.holders.max(1)) && lent.holders > (holds > 0) as usize {
                self.asked = true;
                lent.waiting.push_back((self.core_id, Arc::downgrade(&self.waker)));
                pool.hungry.fetch_add(1, Ordering::Release);
            }
            return Ok(None);
        };
        if holds == 0 {
            lent.holders += 1;
        }
        drop(lent);
        let k = self.db.iter().position(Option::is_none).unwrap_or_else(|| {
            self.db.push(None);
            self.db.len() - 1
        });
        let mut db = db;
        db.leaving = false;
        let _ = db.sock.set_nodelay(true);
        self.poll.registry().register(&mut db.sock, Token(3 * k + 3), Interest::READABLE | Interest::WRITABLE)?;
        self.db[k] = Some(db);
        Ok(Some(k))
    }

    /// Gives connections back while another core waits for one.
    fn share(&mut self) {
        let Some(pool) = self.pool.clone() else { return };
        if pool.hungry.load(Ordering::Acquire) == 0 {
            return;
        }
        let holds = self.db.iter().flatten().count();
        let fair = {
            let lent = pool.lent();
            (pool.max / (lent.holders + 1).max(1)).max(1)
        };
        if holds <= fair {
            return;
        }
        if !self.db.iter().flatten().any(|c| c.leaving)
            && let Some(c) = self.db.iter_mut().flatten().min_by_key(|c| c.load())
        {
            c.leaving = true;
        }
        for k in 0..self.db.len() {
            if self.db[k].as_ref().is_some_and(|c| c.leaving && c.load() == 0 && c.ready() && c.sent == c.out.len())
                && let Some(mut c) = self.db[k].take()
            {
                let _ = self.poll.registry().deregister(&mut c.sock);
                let mut lent = pool.lent();
                lent.idle.push(c);
                if holds == 1 {
                    lent.holders -= 1;
                }
                while let Some((_, w)) = lent.waiting.pop_front() {
                    pool.hungry.fetch_sub(1, Ordering::Release);
                    if let Some(w) = w.upgrade() {
                        let _ = w.wake();
                        break;
                    }
                }
                return;
            }
        }
    }

    fn flush(&mut self) {
        if self.dirty.is_empty() {
            return;
        }
        let dirty: Vec<usize> = self.dirty.drain().collect();
        for k in dirty {
            if let Some(c) = self.db[k].as_mut() {
                c.encode(&mut self.batch, &mut self.tables);
            }
            self.db_write(k);
        }
    }

    fn db_write(&mut self, k: usize) {
        let Some(c) = self.db.get_mut(k).and_then(Option::as_mut) else { return };
        if c.sent < c.out.len() {
            send(&mut c.sock, &mut c.out, &mut c.sent, &[]);
        }
    }

    fn db_read(&mut self, k: usize, closed: bool) {
        let mut scratch = std::mem::take(&mut self.scratch);
        let mut lost = None;
        while let Some(c) = self.db.get_mut(k).and_then(Option::as_mut) {
            let n = match c.sock.read(&mut scratch) {
                Ok(0) => {
                    lost = Some(DbError::client("the server closed the connection"));
                    break;
                }
                Ok(n) => n,
                Err(e) if e.kind() == ErrorKind::Interrupted => continue,
                Err(e) if e.kind() == ErrorKind::WouldBlock => break,
                Err(e) => {
                    lost = Some(DbError::client(format!("the connection failed: {e}")));
                    break;
                }
            };
            if let Err(e) = Self::db_data(c, &scratch[..n], &mut self.batch, &mut self.tables) {
                lost = Some(e);
                break;
            }
            if cfg!(unix) && !closed && n < scratch.len() {
                break;
            }
        }
        self.scratch = scratch;
        if let Some(e) = lost {
            self.db_drop(k, e);
        } else {
            self.dirty.insert(k);
            self.share();
        }
    }

    fn db_data(c: &mut Db, data: &[u8], batch: &mut Batch, tables: &mut Tables) -> Result<(), DbError> {
        let mut ev = Vec::new();
        let mut feed = |b: &[u8], wire: &mut Wire| match wire {
            Wire::My(s) => s.feed(b, &mut ev),
            Wire::Pg(s) => s.feed(b, &mut ev),
        };
        // Whole answers are read where they lie; only a cut one is kept.
        let read = if c.inbuf.is_empty() {
            feed(data, &mut c.wire).map(|n| c.inbuf.extend_from_slice(&data[n..]))
        } else {
            c.inbuf.extend_from_slice(data);
            feed(&c.inbuf, &mut c.wire).map(|n| {
                c.inbuf.drain(..n);
            })
        };
        if c.inbuf.is_empty() && c.inbuf.capacity() > SCRATCH {
            c.inbuf = Vec::new();
        }
        for e in ev {
            match e {
                Event::Send(b) => c.out.extend_from_slice(&b),
                Event::Ready => {}
                Event::Prepared { slot, id } => match c.slots.remove(&slot).and_then(|sql| c.stmts.get_mut(&sql)) {
                    Some(st) if st.0 == slot => st.1 = Stmt::Ready(id),
                    _ => mysql::Session::close_statement(id, &mut c.out),
                },
                Event::Done { tag, outcome } if tag & SLOT != 0 => {
                    // The prepare failed: so does the statement behind it.
                    if let Some(sql) = c.slots.remove(&tag) {
                        c.stmts.remove(&sql);
                    }
                    if let (Err(e), Some(q)) = (outcome, c.queue.pop_front()) {
                        result(batch, tables, q.id, Err(e));
                    }
                }
                Event::Done { tag, outcome } => {
                    c.flying.pop_front();
                    result(batch, tables, tag, outcome);
                }
            }
        }
        read
    }

    fn db_drop(&mut self, k: usize, why: DbError) {
        let Some(mut c) = self.db.get_mut(k).and_then(Option::take) else { return };
        let _ = self.poll.registry().deregister(&mut c.sock);
        if let Some(pool) = &self.pool {
            let mut lent = pool.lent();
            lent.open -= 1;
            if self.db.iter().flatten().next().is_none() {
                lent.holders -= 1;
            }
        }
        for id in c.all() {
            let e =
                DbError { code: why.code, sqlstate: why.sqlstate, message: why.message.clone(), server: why.server };
            result(&mut self.batch, &mut self.tables, id, Err(e));
        }
    }

    // ---- time ----

    fn tick(&mut self) {
        self.ticked = self.now;
        let now = self.now;
        for k in 0..self.http.len() {
            let Some(c) = &self.http[k] else { continue };
            // A request Dart works on has Dart's own timeout.
            if now < c.deadline || matches!(c.rx, Rx::Busy(_)) && c.sent == c.out.len() {
                continue;
            }
            match &c.rx {
                Rx::Head(b, _) if !b.is_empty() && c.sent == c.out.len() => self.refuse(k, 408),
                Rx::Length(..) | Rx::Chunks(..) => self.refuse(k, 408),
                _ => self.http_drop(k),
            }
        }
        for k in 0..self.db.len() {
            let Some(c) = &self.db[k] else { continue };
            // An answer that does not come leaves the connection unusable;
            // so does a login that takes too long.
            let late = c.flying.iter().any(|f| f.1 <= now) || (!c.ready() && c.opened + Duration::from_secs(10) <= now);
            if late {
                self.db_drop(k, DbError::client("no answer in time"));
            }
        }
        while let Some(at) = self.queue.iter().position(|q| q.deadline <= now) {
            if let Some(q) = self.queue.remove(at) {
                result(&mut self.batch, &mut self.tables, q.id, Err(DbError::client("no free connection in time")));
            }
        }
        if !self.accepting {
            self.accept();
        }
        self.pipes.tick(now, &mut self.batch);
        self.share();
    }
}

fn request(batch: &mut Batch, id: u64, peer: &SocketAddr, raw: &[u8], h: &http1::Head, body: &[u8]) {
    let at = batch.begin(1, 56);
    let b = &mut batch.b;
    put64(b, at + 8, id);
    b[at + 16] = h.minor;
    b[at + 17] = peer.is_ipv6() as u8;
    b[at + 18..at + 20].copy_from_slice(&(h.headers.len() as u16).to_le_bytes());
    put32(b, at + 20, h.method.len() as u32);
    put32(b, at + 24, h.target.len() as u32);
    put32(b, at + 28, body.len() as u32);
    put32(b, at + 32, peer.port() as u32);
    match peer.ip() {
        std::net::IpAddr::V4(ip) => b[at + 36..at + 40].copy_from_slice(&ip.octets()),
        std::net::IpAddr::V6(ip) => b[at + 36..at + 52].copy_from_slice(&ip.octets()),
    }
    b.extend_from_slice(&raw[h.method.clone()]);
    b.extend_from_slice(&raw[h.target.clone()]);
    for (n, v) in &h.headers {
        b.extend_from_slice(&(n.len() as u32).to_le_bytes());
        b.extend_from_slice(&(v.len() as u32).to_le_bytes());
        b.extend_from_slice(&raw[n.clone()]);
        b.extend_from_slice(&raw[v.clone()]);
    }
    b.extend_from_slice(body);
    batch.end(at);
}

/// The digits of `v`, at the end of the array from the index given.
fn digits(mut v: u64) -> (usize, [u8; 20]) {
    let mut d = [b'0'; 20];
    let mut at = 20;
    loop {
        at -= 1;
        d[at] = b'0' + (v % 10) as u8;
        v /= 10;
        if v == 0 {
            return (at, d);
        }
    }
}

/// Writes what waits in `out` and then `parts`; keeps what the socket does
/// not take. A socket that fails is found by its next read.
pub(crate) fn send(sock: &mut TcpStream, out: &mut Vec<u8>, sent: &mut usize, parts: &[&[u8]]) {
    while *sent < out.len() {
        match sock.write(&out[*sent..]) {
            Ok(n) if n > 0 => *sent += n,
            Err(e) if e.kind() == ErrorKind::Interrupted => {}
            _ => {
                parts.iter().for_each(|p| out.extend_from_slice(p));
                return;
            }
        }
    }
    out.clear();
    *sent = 0;
    if out.capacity() > 1 << 20 {
        *out = Vec::new();
    }
    let total: usize = parts.iter().map(|p| p.len()).sum();
    let mut done = 0;
    while done < total {
        let mut skip = done;
        let mut io = [IoSlice::new(&[]); 4];
        let mut n = 0;
        for p in parts {
            let from = skip.min(p.len());
            skip -= from;
            if from < p.len() {
                io[n] = IoSlice::new(&p[from..]);
                n += 1;
            }
        }
        match sock.write_vectored(&io[..n]) {
            Ok(w) if w > 0 => done += w,
            Err(e) if e.kind() == ErrorKind::Interrupted => {}
            _ => break,
        }
    }
    for p in parts {
        let from = done.min(p.len());
        done -= from;
        out.extend_from_slice(&p[from..]);
    }
}
