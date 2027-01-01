//! The HTTP/1.1 connections of one isolate: requests to Dart, answers back,
//! either of them whole or in parts.
use std::collections::HashSet;
use std::io::{self, ErrorKind, Read};
use std::net::{IpAddr, Shutdown, SocketAddr};
use std::time::{Duration, Instant};

use mio::net::{TcpListener, TcpStream};
use mio::{Interest, Token};

use crate::batch::{Batch, Cx, JOINED, Lane, Out, SCRATCH};
use crate::http1::{self, Chunked, Framing};
use crate::listener::{self, BACKLOG, Lease};
use crate::wire::Reader;

/// To Dart: a request ([request]).
const REQUEST: u32 = 1;
/// The next part of a request body that streams: number 0, 1 when it is the
/// last, or the status for a body that is malformed.
const BODY: u32 = 2;
/// The client of a request left.
const GONE: u32 = 3;
/// Every part of the answer so far is with the system.
const FLUSHED: u32 = 8;

pub const LISTENER: Token = Token(0);
/// Bytes a client may send ahead of its answer before it is not read.
const MAX_AHEAD: usize = 64 * 1024;
/// Bytes of a streamed body that Dart has not taken yet.
const WINDOW: usize = 256 * 1024;
/// How long a connection that is being closed may take to read the end.
const LINGER: Duration = Duration::from_secs(2);

pub struct Limits {
    /// The largest request head, and its most fields: what bounds memory.
    /// The engine's own limits are below and answer with a body.
    pub head_bytes: usize,
    pub head_fields: usize,
    /// The largest body that is waited for, to go to Dart whole with its
    /// request. One of any length does that came whole with its head.
    pub inline: u64,
    pub idle: Duration,
    /// From the first byte of a head to its end.
    pub head: Duration,
    /// For the whole of a body collected here, and for each wait of one
    /// that streams.
    pub body: Duration,
    pub connections: usize,
    /// How long a client may take nothing of its answer.
    pub stall: Duration,
}

enum Decoder {
    Length(u64),
    Chunks(Chunked),
}

impl Decoder {
    /// Reads `b`, adding what is body to `to`: the bytes used and whether
    /// it is complete.
    fn feed(&mut self, b: &[u8], to: &mut Vec<u8>) -> Result<(usize, bool), u16> {
        match self {
            Decoder::Length(left) => {
                let n = (*left).min(b.len() as u64) as usize;
                to.extend_from_slice(&b[..n]);
                *left -= n as u64;
                Ok((n, *left == 0))
            }
            Decoder::Chunks(c) => c.feed(b, to),
        }
    }
}

struct Collected {
    head: Vec<u8>,
    parsed: http1::Head,
    body: Vec<u8>,
}

enum Rx {
    /// Between requests or inside a head: what came of it, and how much of
    /// it was searched for its end.
    Head(Vec<u8>, usize),
    /// A body of which some came with its head. What of it is there after
    /// one read goes to Dart with the request, the rest as it comes.
    Collect(Box<Collected>, Decoder),
    /// Dart has the request; its body goes over as it comes. The bytes Dart
    /// has not taken.
    Stream(Decoder, usize),
    /// Dart has the whole request; what the client sent ahead.
    Busy(Vec<u8>),
    /// Everything is thrown away until the client closes.
    Closing,
}

/// The part of an answer that is still to come.
#[derive(Clone, Copy, PartialEq)]
enum Tx {
    None,
    Chunks,
    /// As it is: with a declared length, or until the connection closes.
    Plain,
}

/// How a connection ended: where it is in [Https::census], which is the order
/// that Dart reads. More may come behind these, none between.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum End {
    /// Its last request has an answer, whatever the status, and the system all
    /// of that.
    Answered = 1,
    /// The same, with an answer by which the server sent the request away.
    Refused,
    /// Closed here between two requests.
    Idle,
    /// Closed here, and the client had sent nothing.
    NeverUsed,
    /// Closed by the client, with no answer under way.
    Gone,
    /// It left HTTP.
    Upgraded,
    /// Closed here with a request that Dart never got, or a part of one.
    Unread,
    /// Closed here while Dart worked on its request.
    Handling,
    /// Closed in the middle of an answer, by whom ever.
    Unwritten,
    /// Closed here before anybody could read it.
    Waiting,
}

/// The first number is that of the connections accepted.
const ACCEPTED: usize = 0;
pub const CENSUS: usize = End::Waiting as usize + 1;

struct Conn {
    sock: TcpStream,
    peer: SocketAddr,
    rx: Rx,
    tx: Tx,
    /// Of the request that Dart works on; 0 when there is none.
    id: u64,
    keep_alive: bool,
    http10: bool,
    out: Out,
    /// Reading stopped before the socket was empty.
    unread: bool,
    /// Dart waits for [FLUSHED].
    tell: bool,
    /// The client waits for `100 Continue`, which Dart's first read sends.
    expects: bool,
    /// Whether a request ever came.
    served: bool,
    /// The client sends no more. What it sent before is still answered.
    ended: bool,
    /// It is being closed with a part of its body still to come, and has time
    /// for that.
    sends: bool,
    /// Whether the last answer sent its request away.
    refused: bool,
    /// How it ends once all is said.
    end: End,
    /// For what is waited for from the client.
    deadline: Instant,
    /// For the client to take some of what waits in `out`; then the last that
    /// `deadline` may become while it [sends](Conn::sends).
    stall: Instant,
}

pub struct Https {
    listener: Option<(TcpListener, Lease)>,
    /// Whether another process listened on the port before.
    pub beside: bool,
    limits: Limits,
    list: Vec<Option<Conn>>,
    free: Vec<usize>,
    open: usize,
    /// Whether the last accept ended because nobody waited.
    accepting: bool,
    draining: bool,
    next_id: u64,
    /// Connections that left HTTP and are open ([Pipes::adopted]).
    ///
    /// [Pipes::adopted]: crate::pipe::Pipes::adopted
    pub upgraded: usize,
    /// Those of them, and of ours, that hold no place while we stop.
    pub parting: usize,
    /// More clients may wait than one turn accepts.
    pub more: bool,
    /// Somebody was accepted in this turn.
    pub accepted: bool,
    /// The calls of this turn that accept a connection ([ACCEPTS]).
    pub tries: usize,
    /// How many connections were accepted, and how those ended that are not
    /// open any more ([End]). They only grow: who asks subtracts what they were
    /// before.
    pub census: [u64; CENSUS],
    /// Room for the fields of the next head.
    fields: http1::Fields,
    /// Room for the next answer: its head, and all of a short one.
    text: Vec<u8>,
}

/// The most calls that accept a connection in a turn.
const ACCEPTS: usize = 256;
/// The bits of a request's id that say which connection it is on. The rest
/// count requests, so a number comes again after 2^40 of them.
const SLOT: u32 = 24;

impl Conn {
    /// The body of the request Dart works on makes no sense, or stopped: the
    /// connection ends with the answer, and has until `end` for it.
    fn broken(&mut self, end: Instant) {
        self.keep_alive = false;
        self.rx = Rx::Closing;
        self.deadline = end;
    }

    /// Whether all is said and sent, and only the client's last word is waited
    /// for: our side has ended.
    fn is_said(&self) -> bool {
        matches!(self.rx, Rx::Closing) && self.id == 0 && self.out.is_empty()
    }

    /// Whether its client has something to be read or has left, taking nothing.
    /// A look that is interrupted again and again says only that.
    fn looks(&self) -> io::Result<usize> {
        for _ in 0..3 {
            match self.sock.peek(&mut [0]) {
                Err(e) if e.kind() == ErrorKind::Interrupted => {}
                is => return is,
            }
        }
        Err(ErrorKind::Interrupted.into())
    }

    /// How a stop ends it at once: its client was reset, or has left with
    /// nothing owed to it, or was served and has not asked again. This looks
    /// and takes nothing: there may have been no room to read it.
    fn is_over(&self) -> Option<End> {
        // Nobody reads an answer, and no read has come to it yet.
        if matches!(self.sock.take_error(), Ok(Some(_))) {
            return Some(self.ends(true));
        }
        let is_empty = match &self.rx {
            _ if self.id != 0 || !self.out.is_empty() => return None,
            Rx::Head(b, _) => b.is_empty(),
            // What came behind an answer is not served any more.
            Rx::Busy(ahead) if ahead.is_empty() => true,
            Rx::Collect(..) => false,
            _ => return None,
        };
        match self.looks() {
            Ok(1..) => None,
            Ok(0) => Some(End::Gone),
            Err(e) => match e.kind() {
                ErrorKind::WouldBlock => (is_empty && self.served).then_some(End::Idle),
                ErrorKind::Interrupted => None,
                _ => Some(End::Gone),
            },
        }
    }

    /// How it ends when it is closed as it is: by the client that `left`, or
    /// by us.
    fn ends(&self, left: bool) -> End {
        if self.is_said() {
            // A client that was not told that this was its last answer may have
            // asked again, and nobody has looked since.
            let asks = self.keep_alive && matches!(self.looks(), Ok(1..));
            return if asks { End::Unread } else { self.end };
        }
        if self.tx != Tx::None || self.id == 0 && !self.out.is_empty() {
            return End::Unwritten;
        }
        if left {
            return End::Gone;
        }
        if self.id != 0 {
            return End::Handling;
        }
        // Behind an answer the core may have stopped before it knew whether
        // more is there.
        if !matches!(&self.rx, Rx::Head(b, _) | Rx::Busy(b) if b.is_empty()) {
            return End::Unread;
        }
        // Nothing of a request was read. Something may lie there all the same:
        // nobody else looks before it is closed.
        match self.looks() {
            Ok(1..) => End::Unread,
            Ok(0) => End::Gone,
            Err(e) if !matches!(e.kind(), ErrorKind::WouldBlock | ErrorKind::Interrupted) => End::Gone,
            _ if self.served => End::Idle,
            _ => End::NeverUsed,
        }
    }
}

impl Https {
    /// An empty one that goes on with the numbers of this: Dart may still
    /// answer a request from before, and that must meet no other request. The
    /// connections that are lost with this were accepted and have no end.
    pub fn anew(&self) -> Self {
        Https { next_id: self.next_id, census: self.census, ..Https::default() }
    }
}

impl Default for Https {
    fn default() -> Self {
        let none = Duration::ZERO;
        Https {
            listener: None,
            beside: false,
            limits: Limits {
                head_bytes: 0,
                head_fields: 0,
                inline: 0,
                idle: none,
                head: none,
                body: none,
                stall: none,
                connections: 0,
            },
            list: Vec::new(),
            free: Vec::new(),
            open: 0,
            accepting: true,
            draining: false,
            next_id: 0,
            upgraded: 0,
            parting: 0,
            more: false,
            accepted: false,
            tries: 0,
            census: [0; CENSUS],
            fields: http1::Fields::new(),
            text: Vec::new(),
        }
    }
}

/// How long a server that stops waits for the first byte of a client that
/// connected just before.
const FIRST: Duration = Duration::from_millis(250);
/// How long it goes on to take in those who wait: the connections that it has
/// wait meanwhile.
const TAKES: Duration = Duration::from_secs(1);

impl Https {
    /// The tokens of these sockets are `2 * k + 2`.
    fn token(k: usize) -> Token {
        Token(2 * k + 2)
    }

    pub fn listen(&mut self, addr: SocketAddr, shared: bool, limits: Limits, cx: &mut Cx) -> io::Result<u16> {
        let (mut l, lease, beside) = listener::bind(addr, shared)?;
        cx.registry.register(&mut l, LISTENER, Interest::READABLE)?;
        let port = l.local_addr()?.port();
        self.listener = Some((l, lease));
        self.beside = beside;
        self.limits = limits;
        self.draining = false;
        Ok(port)
    }

    pub fn open(&self) -> usize {
        self.open
    }

    /// Whether a deadline can pass while nothing arrives.
    pub fn ticks(&self) -> bool {
        self.open > 0 || !self.accepting
    }

    pub fn accept(&mut self, cx: &mut Cx) {
        self.more = false;
        while let Some((l, _)) = &self.listener {
            // Also of those that give nobody: they may come without end.
            if self.tries == ACCEPTS {
                self.more = true;
                return;
            }
            self.tries += 1;
            if self.open + self.upgraded - self.parting >= self.limits.connections {
                self.accepting = false;
                return;
            }
            self.accepting = true;
            match l.accept() {
                Ok((mut sock, peer)) => {
                    self.census[ACCEPTED] += 1;
                    let _ = sock.set_nodelay(true);
                    let k = self.free.pop().unwrap_or_else(|| {
                        self.list.push(None);
                        self.list.len() - 1
                    });
                    let both = Interest::READABLE | Interest::WRITABLE;
                    if k >> SLOT != 0 || cx.registry.register(&mut sock, Self::token(k), both).is_err() {
                        // Its client is sent away with this.
                        self.census[End::Waiting as usize] += 1;
                        self.free.push(k);
                        if self.draining {
                            // No tick comes for those behind it: a stop takes
                            // in whom it can, and has a number for the others.
                            continue;
                        }
                        self.accepting = false;
                        return;
                    }
                    self.open += 1;
                    self.accepted = true;
                    self.list[k] = Some(Conn {
                        sock,
                        peer,
                        rx: Rx::Head(Vec::new(), 0),
                        tx: Tx::None,
                        id: 0,
                        keep_alive: true,
                        http10: false,
                        out: Out::default(),
                        unread: false,
                        tell: false,
                        expects: false,
                        served: false,
                        ended: false,
                        sends: false,
                        refused: false,
                        end: End::Answered,
                        deadline: cx.now + self.limits.idle,
                        stall: cx.now,
                    });
                }
                // One that left before its turn is no reason to stop.
                Err(e) if matches!(e.kind(), ErrorKind::Interrupted | ErrorKind::ConnectionAborted) => {}
                // Nobody waits, or no descriptor is left: the next tick
                // tries again.
                Err(e) => {
                    self.accepting = e.kind() == ErrorKind::WouldBlock;
                    return;
                }
            }
        }
    }

    pub fn event(&mut self, token: usize, e: &mio::event::Event, cx: &mut Cx) {
        let k = (token - 2) / 2;
        // A kqueue says so of our own side, too, once it has ended behind the
        // last answer. The client still sends, or reads that answer.
        let is_ours = !e.is_read_closed() && self.conn(k).is_some_and(|c| c.is_said());
        if e.is_writable() {
            self.write(k, cx);
        }
        // Both sides are closed, or the peer reset it. A read does not always
        // say so once the peer closed its side.
        let broken = e.is_error() || e.is_write_closed() && !is_ours;
        if e.is_readable() || e.is_read_closed() || broken {
            self.read(k, e.is_read_closed() || broken, cx);
        }
        // Who closed its side may still read what the system has of the last
        // answer. To close with something unread would reset the connection
        // and lose that: its turn reads on first, to the end.
        let reads_on = !e.is_error() && self.conn(k).is_some_and(|c| c.unread && c.is_said());
        if broken && !reads_on {
            self.left(k, cx);
        }
    }

    pub fn token_of(id: u64) -> usize {
        Self::token((id & ((1 << SLOT) - 1)) as usize).0
    }

    fn conn(&mut self, k: usize) -> Option<&mut Conn> {
        self.list.get_mut(k)?.as_mut()
    }

    fn find(&mut self, id: u64) -> Option<(usize, &mut Conn)> {
        let k = (id & ((1 << SLOT) - 1)) as usize;
        let c = self.conn(k)?;
        (id != 0 && c.id == id).then_some((k, c))
    }

    /// Closes it, for the client does not wait for more, or for a reason of
    /// ours.
    fn drop(&mut self, k: usize, cx: &mut Cx) {
        self.close(k, false, cx);
    }

    /// Closes it: the client has left.
    fn left(&mut self, k: usize, cx: &mut Cx) {
        self.close(k, true, cx);
    }

    fn close(&mut self, k: usize, left: bool, cx: &mut Cx) {
        if let Some(end) = self.conn(k).map(|c| c.ends(left)) {
            self.close_as(k, end, cx);
        }
    }

    /// Dart hears that the client of its request is gone.
    fn close_as(&mut self, k: usize, end: End, cx: &mut Cx) {
        if let Some(c) = self.list.get_mut(k).and_then(Option::take) {
            self.census[end as usize] += 1;
            cx.queue.remove(Self::token(k).0);
            if c.id != 0 {
                cx.batch.told(GONE, c.id, 0, &[]);
            }
            self.free.push(k);
            self.open -= 1;
        }
    }

    // ---- answers ----

    /// u64 id, u16 status, u16 flags (1 close, 2 no length, 4 parts follow, 8
    /// the request is sent away: [End::Refused]), u32 length of the lines, u64
    /// content length, u32 length of the body, u32 0, the lines, the body: none
    /// where parts follow.
    pub fn answer(&mut self, rec: &[u8], cx: &mut Cx) -> Option<()> {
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
        let (no_length, parts) = (flags & 2 != 0, flags & 4 != 0);
        let (draining, stall) = (self.draining, self.limits.stall);
        let mut text = std::mem::take(&mut self.text);
        // The client may be gone.
        let Some((k, c)) = self.find(id) else {
            self.text = text;
            return Some(());
        };
        if c.tx != Tx::None {
            return None;
        }
        c.refused = flags & 8 != 0;
        // The rest of a body that Dart did not read is not worth waiting
        // for; and without chunks, only the end tells where a body ends.
        let endless = parts && no_length && c.http10;
        let last = match &c.rx {
            Rx::Busy(ahead) => c.ended && ahead.is_empty(),
            _ => true,
        };
        if flags & 1 != 0 || draining || endless || last {
            c.keep_alive = false;
        }
        text.clear();
        if status == 200 {
            text.extend_from_slice(b"HTTP/1.1 200 OK\r\n");
        } else {
            text.extend_from_slice(b"HTTP/1.1 ");
            text.extend_from_slice(&digits(status.min(999) as u64).1[17..20]);
            text.extend_from_slice(b" ");
            text.extend_from_slice(http1::reason(status).as_bytes());
            text.extend_from_slice(b"\r\n");
        }
        if !no_length {
            text.extend_from_slice(b"content-length: ");
            let (at, d) = digits(length);
            text.extend_from_slice(&d[at..]);
            text.extend_from_slice(b"\r\n");
        } else if parts && !endless {
            text.extend_from_slice(b"transfer-encoding: chunked\r\n");
        }
        if !c.keep_alive {
            text.extend_from_slice(b"connection: close\r\n");
        } else if c.http10 {
            text.extend_from_slice(b"connection: keep-alive\r\n");
        }
        if text.len() + lines.len() + 2 + body.len() <= JOINED {
            // One piece from the start: [Out::send] would make one of them.
            text.extend_from_slice(lines);
            text.extend_from_slice(b"\r\n");
            text.extend_from_slice(body);
            c.out.send(&mut c.sock, &[&text]);
        } else {
            c.out.send(&mut c.sock, &[&text, lines, b"\r\n", body]);
        }
        c.stall = cx.now + stall;
        self.text = text;
        if !parts {
            self.answered(k, cx);
        } else if let Some(c) = self.conn(k) {
            c.tx = if no_length && !endless { Tx::Chunks } else { Tx::Plain };
        }
        Some(())
    }

    /// u64 id, u32 flags (1 the last part, 2 say [FLUSHED]), u32 length, the
    /// bytes.
    pub fn part(&mut self, rec: &[u8], cx: &mut Cx) -> Option<()> {
        let mut r = Reader::new(rec);
        let id = r.u64()?;
        let flags = r.u32()?;
        let n = r.u32()? as usize;
        let b = r.take(n)?;
        let stall = self.limits.stall;
        let Some((k, c)) = self.find(id) else { return Some(()) };
        let last = flags & 1 != 0;
        let was_empty = c.out.is_empty();
        let moves = match c.tx {
            Tx::None => return None,
            Tx::Plain => c.out.send(&mut c.sock, &[b]),
            Tx::Chunks => {
                let (at, size) = hex(n);
                let end: &[u8] = if last { b"0\r\n\r\n" } else { b"" };
                if n == 0 {
                    c.out.send(&mut c.sock, &[end])
                } else {
                    c.out.send(&mut c.sock, &[&size[at..], b, b"\r\n", end])
                }
            }
        };
        // This may take the room that the client made, and then no event finds
        // that it reads.
        if moves || was_empty {
            c.stall = cx.now + stall;
        }
        if last {
            c.tx = Tx::None;
            self.answered(k, cx);
        } else if flags & 2 != 0 {
            if c.out.is_empty() {
                cx.batch.told(FLUSHED, id, 0, &[]);
            } else {
                c.tell = true;
            }
        }
        Some(())
    }

    /// The whole answer is written, or waits to be.
    fn answered(&mut self, k: usize, cx: &mut Cx) {
        let Some(c) = self.conn(k) else { return };
        c.id = 0;
        c.tell = false;
        c.end = if c.refused { End::Refused } else { End::Answered };
        if !c.keep_alive {
            self.linger(k, cx.now);
        } else if c.out.is_empty() {
            self.next_request(k, cx);
        }
    }

    /// The answer is out: what the client sent ahead has its turn. While an
    /// answer waits for the client to read, its next request waits too.
    fn next_request(&mut self, k: usize, cx: &mut Cx) {
        if self.draining {
            // The answer began before the stop, and could not say so.
            return self.linger(k, cx.now);
        }
        let idle = self.limits.idle;
        let Some(c) = self.conn(k) else { return };
        let Rx::Busy(ahead) = &c.rx else { return };
        c.deadline = cx.now + idle;
        if !ahead.is_empty() || c.unread {
            cx.queue.push(Lane::Http, Self::token(k).0);
        } else if c.ended {
            // With its answer.
            self.left(k, cx);
        } else {
            c.rx = Rx::Head(Vec::new(), 0);
        }
    }

    /// Whether its last answer is out, and what came behind that request has
    /// not had its turn.
    fn waits(&self, k: usize) -> bool {
        matches!(&self.list[k], Some(Conn { rx: Rx::Busy(_), id: 0, out, .. }) if out.is_empty())
    }

    /// The turn of one that waited in the queue.
    pub fn serve(&mut self, token: usize, cx: &mut Cx) {
        let k = (token - 2) / 2;
        if !self.waits(k) {
            return self.read(k, true, cx);
        }
        let Some(c) = self.conn(k) else { return };
        let Rx::Busy(ahead) = std::mem::replace(&mut c.rx, Rx::Head(Vec::new(), 0)) else { return };
        let unread = c.unread;
        self.data(k, &ahead, cx);
        if unread {
            self.read(k, true, cx);
        } else if let Some(c) = self.conn(k)
            && c.ended
            && !matches!(c.rx, Rx::Busy(_) | Rx::Closing)
        {
            // The rest of that request never comes.
            self.left(k, cx);
        }
    }

    /// Gives away the connection of request `id`, whose answer Dart writes
    /// itself: the socket, what waits to be sent, and what the client sent
    /// after its request. What became of it is for the caller to count.
    pub fn detach(&mut self, id: u64, cx: &mut Cx) -> Option<(TcpStream, Out, Vec<u8>)> {
        let (k, c) = self.find(id)?;
        if c.tx != Tx::None || !matches!(c.rx, Rx::Busy(_)) {
            return None;
        }
        let c = self.list[k].take()?;
        cx.queue.remove(Self::token(k).0);
        self.free.push(k);
        self.open -= 1;
        let Rx::Busy(ahead) = c.rx else { return None };
        Some((c.sock, c.out, ahead))
    }

    pub fn abort(&mut self, id: u64, cx: &mut Cx) {
        if let Some((k, c)) = self.find(id) {
            let end = c.ends(false);
            // Dart knows.
            c.id = 0;
            self.close_as(k, end, cx);
        }
    }

    /// Dart took `n` bytes of a body that streams; 0 when it begins to read.
    pub fn took(&mut self, id: u64, n: usize, cx: &mut Cx) {
        let (body, stall) = (self.limits.body, self.limits.stall);
        if let Some((k, c)) = self.find(id)
            && let Rx::Stream(_, waiting) = &mut c.rx
        {
            if std::mem::take(&mut c.expects) && c.tx == Tx::None {
                c.out.send(&mut c.sock, &[http1::CONTINUE]);
                c.stall = cx.now + stall;
                c.deadline = cx.now + body;
            }
            let full = *waiting >= WINDOW;
            *waiting = waiting.saturating_sub(n);
            if full && *waiting < WINDOW {
                c.deadline = cx.now + body;
                if std::mem::take(&mut c.unread) {
                    cx.queue.push(Lane::Http, Self::token(k).0);
                }
            }
        }
    }

    /// No new connections; idle ones close, busy ones after their answer.
    pub fn stop(&mut self, cx: &mut Cx) {
        self.draining = true;
        for k in 0..self.list.len() {
            if self.between(k) {
                // What it sent may wait to be read.
                self.read(k, true, cx);
            }
            if let Some(end) = self.conn(k).and_then(|c| c.is_over()) {
                self.close_as(k, end, cx);
            } else if self.waits(k) {
                // Its next request came behind the one that is answered, and
                // Dart has not got it: as with `dart:io`, it is not served.
                self.linger(k, cx.now);
            } else if let Some(c) = self.conn(k) {
                // Nobody waits for the rest of a body that was answered.
                c.sends = false;
            }
        }
        // Who connected before this has a right to an answer; those who come
        // meanwhile do not hold it up. No place is held by a connection that
        // has only its client's last word to come.
        self.parting += self.list.iter().flatten().filter(|c| c.is_said()).count();
        let end = Instant::now() + TAKES;
        for _ in 0..=BACKLOG as usize / ACCEPTS {
            self.tries = 0;
            self.accept(cx);
            if !self.more || Instant::now() >= end {
                break;
            }
        }
        self.more = false;
        self.parting = 0;
        self.accepting = true;
        if let Some((mut l, _lease)) = self.listener.take() {
            let _ = cx.registry.deregister(&mut l);
            drop(l); // Before the lease.
        }
        for k in 0..self.list.len() {
            if self.between(k) {
                // Of those just taken in. The poll may come to them only when
                // their time is over: it tells of so many at once.
                self.read(k, true, cx);
            }
            // It has just connected, or sent half a head: the rest is on the
            // way, or never comes.
            if let Some(c) = self.conn(k)
                && matches!(c.rx, Rx::Head(..))
            {
                c.deadline = c.deadline.min(cx.now + FIRST);
            }
        }
    }

    /// Drops every connection, answered or not.
    pub fn end(&mut self, cx: &mut Cx) {
        if let Some((mut l, _lease)) = self.listener.take() {
            let _ = cx.registry.deregister(&mut l);
            drop(l); // Before the lease.
        }
        self.accepting = true;
        self.more = false;
        // Those whose request still waits for Dart, which never gets it now.
        for id in cx.batch.waiting(REQUEST).collect::<Vec<_>>() {
            if let Some((k, _)) = self.find(id) {
                self.close_as(k, End::Unread, cx);
            }
        }
        for k in 0..self.list.len() {
            self.drop(k, cx);
        }
        // Nor does Dart hear what they still said: the next server might take
        // it for its own.
        cx.batch.forget(&[REQUEST, BODY, GONE, FLUSHED]);
    }

    /// Whether the client owes the first byte of a request.
    fn between(&self, k: usize) -> bool {
        matches!(&self.list[k], Some(Conn { rx: Rx::Head(b, _), .. }) if b.is_empty())
    }

    /// Closes after what waits was sent: the client reads the answer before
    /// it sees the end. One that still sends its body has longer, up to the
    /// time for a body: a reset would take the end of the answer with it.
    fn linger(&mut self, k: usize, now: Instant) {
        let (body, stall) = (self.limits.body, self.limits.stall);
        // A stop does not wait for the rest of a body.
        let sends = !self.draining && matches!(&self.list[k], Some(Conn { rx: Rx::Stream(..), .. }));
        if let Some(c) = self.conn(k) {
            c.sends = sends;
            if matches!(&c.rx, Rx::Busy(ahead) if c.keep_alive && !ahead.is_empty()) {
                c.end = End::Unread;
            }
            c.rx = Rx::Closing;
            if c.out.is_empty() {
                let _ = c.sock.shutdown(Shutdown::Write);
                (c.deadline, c.stall) = (now + LINGER, now + body.max(LINGER));
            } else {
                // As long as the client reads on.
                c.stall = now + stall;
            }
        }
    }

    fn refuse(&mut self, k: usize, status: u16, cx: &mut Cx) {
        let Some(c) = self.conn(k) else { return };
        let body = format!("{{\"message\":\"{}\"}}", http1::reason(status));
        let head = format!(
            "HTTP/1.1 {status} {}\r\ncontent-type: application/json; charset=utf-8\r\ncache-control: no-store\r\nconnection: close\r\ncontent-length: {}\r\n\r\n",
            http1::reason(status),
            body.len()
        );
        c.out.send(&mut c.sock, &[head.as_bytes(), body.as_bytes()]);
        (c.keep_alive, c.end) = (false, End::Answered);
        self.linger(k, cx.now);
    }

    fn write(&mut self, k: usize, cx: &mut Cx) {
        let (body, stall) = (self.limits.body, self.limits.stall);
        let Some(c) = self.conn(k) else { return };
        if c.out.is_empty() {
            return;
        }
        if c.out.send(&mut c.sock, &[]) {
            c.stall = cx.now + stall;
        }
        if c.out.is_empty() {
            if std::mem::take(&mut c.tell) {
                cx.batch.told(FLUSHED, c.id, 0, &[]);
            }
            match c.rx {
                // Its request broke, and the answer goes on.
                Rx::Closing if c.id != 0 => {}
                Rx::Closing => {
                    let _ = c.sock.shutdown(Shutdown::Write);
                    (c.deadline, c.stall) = (cx.now + LINGER, cx.now + body.max(LINGER));
                }
                Rx::Busy(_) if c.id == 0 => self.next_request(k, cx),
                _ => {}
            }
        }
    }

    // ---- requests ----

    /// One go. `closed`: the event said that the peer sends no more, which no
    /// later event will say again.
    fn read(&mut self, k: usize, closed: bool, cx: &mut Cx) {
        let mut scratch = std::mem::take(cx.scratch);
        let mut total = 0;
        let body = self.limits.body;
        if let Some(c) = self.conn(k) {
            c.unread = false;
        }
        while let Some(c) = self.conn(k) {
            let full = match &c.rx {
                Rx::Busy(ahead) => ahead.len() >= MAX_AHEAD,
                Rx::Stream(_, waiting) => *waiting >= WINDOW,
                _ => false,
            };
            if full {
                c.unread = true;
                break;
            }
            if total >= SCRATCH || !cx.has_room() {
                // Its turn may find it with another request.
                c.unread = true;
                cx.queue.push(Lane::Http, Self::token(k).0);
                break;
            }
            match c.sock.read(&mut scratch) {
                Ok(0) => {
                    // It may wait for its answer with its side closed, or
                    // for the turn of what it sent before.
                    let is_owed = c.id != 0 || !c.out.is_empty();
                    if match &c.rx {
                        Rx::Busy(ahead) => is_owed || !ahead.is_empty(),
                        Rx::Closing => is_owed,
                        _ => false,
                    } {
                        c.ended = true;
                    } else if matches!(c.rx, Rx::Stream(..)) && c.tx != Tx::None {
                        // The rest of its body never comes, and it still
                        // reads the answer that began.
                        c.ended = true;
                        cx.batch.told(BODY, c.id, 400, &[]);
                        c.broken(cx.now + body);
                    } else {
                        self.left(k, cx);
                    }
                    break;
                }
                Ok(n) => {
                    total += n;
                    *cx.budget = cx.budget.saturating_sub(n);
                    self.data(k, &scratch[..n], cx);
                    // On Unix a short read means there is no more, and the
                    // next bytes raise a new event. (pipe.rs names what else
                    // ends a read early.)
                    if cfg!(unix) && !closed && n < scratch.len() {
                        break;
                    }
                }
                Err(e) if e.kind() == ErrorKind::Interrupted => {}
                Err(e) if e.kind() == ErrorKind::WouldBlock => break,
                Err(_) => {
                    self.left(k, cx);
                    break;
                }
            }
        }
        *cx.scratch = scratch;
    }

    fn new_id(&mut self, k: usize) -> u64 {
        self.next_id = ((self.next_id + 1) & (u64::MAX >> SLOT)).max(1);
        self.next_id << SLOT | k as u64
    }

    /// Bytes of a client, in whatever state its connection is.
    fn data(&mut self, k: usize, mut data: &[u8], cx: &mut Cx) {
        while !data.is_empty() {
            let limits = &self.limits;
            let Some(c) = self.list.get_mut(k).and_then(Option::as_mut) else { return };
            match &mut c.rx {
                Rx::Closing => {
                    if c.sends && c.id == 0 && c.out.is_empty() {
                        c.deadline = c.stall.min(cx.now + LINGER);
                    }
                    if c.keep_alive && c.id == 0 {
                        // Its last answer did not say that it was that.
                        c.end = End::Unread;
                    }
                    return;
                }
                Rx::Busy(ahead) => {
                    ahead.extend_from_slice(data);
                    return;
                }
                Rx::Head(have, searched) => {
                    let came = data;
                    let before = have.len();
                    if before == 0 {
                        c.deadline = cx.now + if self.draining { FIRST.min(limits.head) } else { limits.head };
                    }
                    let whole: &[u8] = if before == 0 {
                        data
                    } else {
                        have.extend_from_slice(data);
                        have
                    };
                    let end = match http1::head_end(whole, *searched) {
                        Ok(end) => end,
                        Err(status) => return self.refuse(k, status, cx),
                    };
                    if end.unwrap_or(whole.len()) > limits.head_bytes {
                        return self.refuse(k, 431, cx);
                    }
                    let Some(end) = end else {
                        *searched = whole.len();
                        if before == 0 {
                            *have = data.to_vec();
                        }
                        return;
                    };
                    let room = std::mem::take(&mut self.fields);
                    let mut parsed = match http1::head_in(&whole[..end], limits.head_fields, room) {
                        // The parser and the search agree on the end, or it
                        // is not a request.
                        Ok(h) if h.len == end => h,
                        Ok(_) => return self.refuse(k, 400, cx),
                        Err(status) => return self.refuse(k, status, cx),
                    };
                    c.keep_alive = parsed.keep_alive;
                    c.http10 = parsed.minor == 0;
                    data = &data[end - before..];
                    let decoder = match parsed.framing {
                        Framing::None => None,
                        Framing::Length(n) => Some(Decoder::Length(n)),
                        Framing::Chunked => Some(Decoder::Chunks(Chunked::default())),
                    };
                    if decoder.is_some() {
                        c.deadline = cx.now + limits.body;
                    }
                    // Mostly all of it came at once, and nothing is copied.
                    let kept = std::mem::take(have);
                    let head = if before == 0 { &came[..end] } else { &kept[..end] };
                    match decoder {
                        Some(decoder) if !data.is_empty() && !parsed.framing.is_longer_than(limits.inline) => {
                            let head = head.to_vec();
                            c.rx = Rx::Collect(Box::new(Collected { head, parsed, body: Vec::new() }), decoder);
                        }
                        rest => {
                            self.hand_over(k, head, &parsed, &[], rest, cx);
                            if parsed.headers.capacity() <= http1::USUAL_FIELDS {
                                self.fields = std::mem::take(&mut parsed.headers);
                            }
                        }
                    }
                }
                Rx::Collect(all, decoder) => match decoder.feed(data, &mut all.body) {
                    Err(status) => return self.refuse(k, status, cx),
                    Ok((n, done)) => {
                        data = &data[n..];
                        if done {
                            self.collected(k, true, cx);
                        }
                    }
                },
                Rx::Stream(decoder, waiting) => {
                    let mut body = Vec::with_capacity(data.len());
                    c.deadline = cx.now + limits.body;
                    match decoder.feed(data, &mut body) {
                        Err(status) => {
                            cx.batch.told(BODY, c.id, status as u32, &[]);
                            c.broken(cx.now + limits.body);
                            return;
                        }
                        Ok((n, done)) => {
                            data = &data[n..];
                            *waiting += body.len();
                            if done || !body.is_empty() {
                                cx.batch.told(BODY, c.id, done as u32, &body);
                            }
                            if done {
                                c.rx = Rx::Busy(Vec::new());
                            }
                        }
                    }
                }
            }
        }
        // Dart does not wait for the rest: the route, its limits and its
        // timeout begin with the head.
        self.collected(k, false, cx);
    }

    fn collected(&mut self, k: usize, done: bool, cx: &mut Cx) {
        let Some(c) = self.conn(k) else { return };
        if !matches!(c.rx, Rx::Collect(..)) {
            return;
        }
        if let Rx::Collect(all, decoder) = std::mem::replace(&mut c.rx, Rx::Closing) {
            let Collected { head, parsed, body } = *all;
            self.hand_over(k, &head, &parsed, &body, (!done).then_some(decoder), cx);
        }
    }

    /// Gives a request to Dart: whole, or with what follows in `rest`.
    fn hand_over(&mut self, k: usize, head: &[u8], h: &http1::Head, body: &[u8], rest: Option<Decoder>, cx: &mut Cx) {
        let id = self.new_id(k);
        let Some(c) = self.conn(k) else { return };
        c.id = id;
        c.served = true;
        request(cx.batch, id, &c.peer, head, h, if rest.is_some() { &[] } else { body }, rest.is_some());
        c.rx = match rest {
            None => Rx::Busy(Vec::new()),
            Some(decoder) => {
                c.expects = h.expect_continue;
                if !body.is_empty() {
                    cx.batch.told(BODY, id, 0, body);
                }
                Rx::Stream(decoder, body.len())
            }
        };
    }

    // ---- time ----

    pub fn tick(&mut self, cx: &mut Cx) {
        let (now, body) = (cx.now, self.limits.body);
        let is_stuck = |c: &Option<Conn>| c.as_ref().is_some_and(|c| !c.out.is_empty() && now >= c.stall);
        let is_untold = |c: &Option<Conn>| c.as_ref().is_some_and(|c| c.out.is_untold);
        // The requests that Dart has not taken: looked for once, for as many as
        // may end here. None is added meanwhile.
        let mut waiting: Option<HashSet<u64>> = None;
        for k in 0..self.list.len() {
            if is_stuck(&self.list[k]) || is_untold(&self.list[k]) {
                // An event tells of room only once a good part of the
                // system's buffer is free; a slow client may have read a
                // little.
                self.write(k, cx);
                if is_stuck(&self.list[k]) {
                    // The client does not read its answer.
                    self.drop(k, cx);
                }
            }
            let Some(c) = self.list[k].as_mut() else { continue };
            if cx.now < c.deadline {
                continue;
            }
            match &c.rx {
                // It waits for us, not we for it.
                rx if cx.queue.has(Self::token(k).0) && (!matches!(rx, Rx::Closing) || c.sends && cx.now < c.stall) => {
                }
                Rx::Stream(_, waiting) => {
                    // A client that waits for our `100` owes nothing.
                    if *waiting < WINDOW && !c.expects {
                        // Whether that matters is Dart's to say.
                        cx.batch.told(BODY, c.id, 408, &[]);
                        c.broken(cx.now + body);
                    }
                }
                // What is to go out has a time of its own.
                _ if !c.out.is_empty() => {}
                // Its body broke, and Dart, which was told, says nothing.
                Rx::Closing if c.id != 0 && c.tx == Tx::None => {
                    // If it was: it may take so little that it has not come to
                    // the request itself.
                    let waits = waiting.get_or_insert_with(|| cx.batch.waiting(REQUEST).collect()).contains(&c.id);
                    self.close_as(k, if waits { End::Unread } else { End::Handling }, cx);
                }
                // A request Dart works on has Dart's own timeout.
                Rx::Busy(_) | Rx::Closing if c.id != 0 => {}
                Rx::Head(b, _) if !b.is_empty() && !self.draining => self.refuse(k, 408, cx),
                _ => self.drop(k, cx),
            }
        }
        if !self.accepting {
            self.accept(cx);
        }
    }
}

/// A request for Dart: u64 id, u8 minor version, u8 whether the address is
/// IPv6, u16 fields, u32 length of the method, of the target and of the body,
/// u32 port, 16 bytes address, u32 flags (1 the body follows in parts), then
/// method, target, the fields (u32 and u32 length, name, value) and the body.
fn request(batch: &mut Batch, id: u64, peer: &SocketAddr, raw: &[u8], h: &http1::Head, body: &[u8], streams: bool) {
    let at = batch.begin(REQUEST, 56);
    batch.put64(at + 8, id);
    batch.b[at + 16] = h.minor;
    batch.b[at + 17] = peer.is_ipv6() as u8;
    batch.put16(at + 18, h.headers.len() as u16);
    batch.put32(at + 20, h.method.len() as u32);
    batch.put32(at + 24, h.target.len() as u32);
    batch.put32(at + 28, body.len() as u32);
    batch.put32(at + 32, peer.port() as u32);
    match peer.ip() {
        IpAddr::V4(ip) => batch.b[at + 36..at + 40].copy_from_slice(&ip.octets()),
        IpAddr::V6(ip) => batch.b[at + 36..at + 52].copy_from_slice(&ip.octets()),
    }
    batch.put32(at + 52, streams as u32);
    let b = &mut batch.b;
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

/// The size line of a chunk, at the end of the array from the index given.
fn hex(mut n: usize) -> (usize, [u8; 18]) {
    let mut d = [0; 18];
    d[16] = b'\r';
    d[17] = b'\n';
    let mut at = 16;
    loop {
        at -= 1;
        d[at] = b"0123456789abcdef"[n & 15];
        n >>= 4;
        if n == 0 {
            return (at, d);
        }
    }
}

#[cfg(test)]
#[cfg(not(miri))] // Miri has no sockets.
mod tests {
    use super::*;
    use crate::batch::Queue;

    /// The system had no room for an answer, which passes, and no event says
    /// when it has. The client may take its time as before.
    #[test]
    fn an_answer_that_the_system_had_no_room_for_goes_out_with_a_tick() {
        let mut poll = mio::Poll::new().unwrap();
        let registry = poll.registry().try_clone().unwrap();
        let (mut http, mut batch, mut queue) = (Https::default(), Batch::default(), Queue::default());
        let mut cx = Cx {
            registry: &registry,
            batch: &mut batch,
            scratch: &mut vec![0; SCRATCH],
            budget: &mut SCRATCH.clone(),
            queue: &mut queue,
            now: Instant::now(),
        };
        let long = Duration::from_secs(60);
        let limits = Limits { idle: long, stall: long, connections: 1, ..Https::default().limits };
        let port = http.listen(([127, 0, 0, 1], 0).into(), false, limits, &mut cx).unwrap();
        let mut client = std::net::TcpStream::connect(("127.0.0.1", port)).unwrap();
        poll.poll(&mut mio::Events::with_capacity(8), Some(Duration::from_secs(1))).unwrap();
        http.accept(&mut cx);
        // As a write leaves it.
        let c = http.list[0].as_mut().unwrap();
        c.out.keep(b"late");
        (c.out.is_untold, c.stall) = (true, cx.now + long);
        http.tick(&mut cx);
        assert_eq!(http.open(), 1);
        let mut got = [0; 4];
        client.set_read_timeout(Some(Duration::from_secs(1))).unwrap();
        client.read_exact(&mut got).unwrap();
        assert_eq!(&got, b"late");
    }
}
