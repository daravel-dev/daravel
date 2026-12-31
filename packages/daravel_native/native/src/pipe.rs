//! Plain sockets for clients written in Dart, over TCP or on this machine:
//! bytes out, bytes in, on the core's poll. What the bytes mean is Dart's business.
use std::collections::HashMap;
use std::io::{self, ErrorKind, Read};
use std::net::{IpAddr, Shutdown, SocketAddr};
use std::time::{Duration, Instant};

use mio::net::TcpStream;
use mio::{Interest, Token};

use crate::batch::{Batch, Cx, Lane, Out, SCRATCH};
use crate::http::{End, Https};
use crate::local;
use crate::wire::Reader;

/// To Dart: a connect ended (u64 id, u32 error, u32 length, then u16 local
/// port and the local address, and nothing for a socket of this machine).
const OPENED: u32 = 4;
/// Bytes came.
const DATA: u32 = 5;
/// The end of what the peer sends (error 0; the other way stays open), or
/// the end of the socket (an error number of the system).
const ENDED: u32 = 6;
/// Everything written until [TELL] is with the system.
const WRITTEN: u32 = 7;

#[cfg(windows)]
const TIMED_OUT: u32 = 10060;
#[cfg(target_os = "macos")]
const TIMED_OUT: u32 = 60;
#[cfg(not(any(windows, target_os = "macos")))]
const TIMED_OUT: u32 = 110;

#[cfg(windows)]
const RESET: u32 = 10054;
#[cfg(target_os = "macos")]
const RESET: u32 = 54;
#[cfg(not(any(windows, target_os = "macos")))]
const RESET: u32 = 104;

/// Of Unix: the peer of a socket of this machine takes nothing any more.
const PIPE: u32 = 32;

/// How long the peer of a socket that Dart closed may take nothing of what
/// waits.
const LINGER: Duration = Duration::from_secs(10);

/// And in all, also for one that takes a byte now and then.
const CLOSING: Duration = Duration::from_secs(120);
/// How long a client whose connection was upgraded may send on once all is
/// said. What it sends is read and dropped: a socket that closes with bytes
/// unread answers with a reset, and then the last word (the CLOSE of a
/// WebSocket) may be lost.
const PARTING: Duration = Duration::from_secs(2);

/// And for so many bytes: what may have been on its way, not a flood.
const PARTED: usize = 512 << 10;

/// Has the system find out that the server of a client is gone, which nothing
/// says when its host or the network between has vanished: after half a minute
/// without a word it asks three times, ten seconds apart, and what was sent is
/// sent again for as long in all. The same as `ClientSockets.keepAlive` of
/// Daravel has it for the sockets of `dart:io`.
fn keep_alive(sock: &TcpStream) {
    const IDLE: Duration = Duration::from_secs(30);
    const BETWEEN: Duration = Duration::from_secs(10);
    const TIMES: u32 = 3;
    let sock = socket2::SockRef::from(sock);
    let times = socket2::TcpKeepalive::new().with_time(IDLE).with_interval(BETWEEN).with_retries(TIMES);
    let _ = sock.set_tcp_keepalive(&times);
    #[cfg(target_os = "linux")]
    let _ = sock.set_tcp_user_timeout(Some(IDLE + BETWEEN * TIMES));
}

#[derive(PartialEq)]
enum State {
    Connecting,
    Open,
    /// Dart hears nothing more; what it wrote is still to go out.
    Closing,
}

struct Pipe {
    sock: TcpStream,
    id: u64,
    out: Out,
    state: State,
    /// Of the connect, or of the closing.
    deadline: Instant,
    /// Dart reads nothing for now; what there is stays in the kernel.
    paused: bool,
    /// Dart reads nothing any more, and the peer is held back.
    deaf: bool,
    /// A pause ended reading, and no event will say that there is more.
    unread: bool,
    /// Came while it was HTTP, and Dart has not heard of it.
    ahead: Vec<u8>,
    /// The peer has said its last.
    ended: bool,
    /// Dart has said its last, and whether the peer was told.
    shut: bool,
    told: bool,
    /// The peer refused what came, or left without its end: an event said
    /// so, and no later one will.
    broken: bool,
    /// [PARTING] runs.
    parts: bool,
    /// Bytes that came since Dart closed it.
    late: usize,
    /// When [CLOSING] ends.
    last: Instant,
    tell: bool,
    /// It was a connection of HTTP.
    adopted: bool,
    /// It is one of this machine ([local]).
    local: bool,
    /// And the poll tells when there is room to write ([Pipe::watch]).
    watched: bool,
}

impl Pipe {
    fn lane(&self) -> Lane {
        if self.adopted { Lane::Upgraded } else { Lane::Client }
    }

    /// What is told of a peer that refused what came, when the system has no
    /// error for it any more: a write may have had it.
    fn refusal(&self) -> u32 {
        match &self.out.failed {
            Some(e) => code(e),
            None if self.local => PIPE,
            None => RESET,
        }
    }

    /// Asks the poll for room to write on a socket of this machine, while
    /// something waits for it: the system tells of room there each time the
    /// peer takes a message, which would wake Dart for each. To ask anew also
    /// brings back what the poll has told before: that the peer has left.
    ///
    /// Nothing would ever send what waits when the system refuses this: the
    /// socket is lost then.
    fn watch(&mut self, token: Token, cx: &mut Cx) -> io::Result<()> {
        let waits = !self.out.is_empty();
        if self.local && waits != self.watched {
            let how = if waits { Interest::READABLE | Interest::WRITABLE } else { Interest::READABLE };
            cx.registry.reregister(&mut self.sock, token, how)?;
            self.watched = waits;
        }
        Ok(())
    }

    /// Whether what the peer said last goes to Dart also while it pauses: it
    /// is gone, and the error that says so must not come before. A client
    /// that left HTTP has no such right. What the system holds of it would be
    /// ours, for as many as care to come and go. Of one that Dart connected to,
    /// it is no more than the system holds for one socket.
    fn has_last_words(&self) -> bool {
        self.broken && !self.adopted
    }

    /// Whether the peer may be sending still when Dart has said all, and has
    /// not sent too much.
    fn may_send_on(&self) -> bool {
        self.adopted && !self.ended && self.late <= PARTED
    }

    /// Sends what waits: whether the peer took any of it. If so, it has its
    /// time to close again.
    fn go_on(&mut self, now: Instant) -> bool {
        let moves = self.out.send(&mut self.sock, &[]);
        if moves && self.state == State::Closing {
            self.deadline = self.last.min(now + LINGER);
        }
        moves
    }
}

#[derive(Default)]
pub struct Pipes {
    list: Vec<Option<Pipe>>,
    by_id: HashMap<u64, usize>,
    adopted: usize,
    /// In place of [CLOSING], for the tests.
    pub closing_time: Option<Duration>,
}

impl Pipes {
    /// The tokens of these sockets are `2 * k + 3`.
    fn token(k: usize) -> Token {
        Token(2 * k + 3)
    }

    fn find(&mut self, id: u64) -> Option<(usize, &mut Pipe)> {
        let k = *self.by_id.get(&id)?;
        Some((k, self.list[k].as_mut()?))
    }

    fn drop(&mut self, k: usize, cx: &mut Cx) -> Option<Pipe> {
        let p = self.list.get_mut(k)?.take()?;
        cx.queue.remove(Self::token(k).0);
        self.by_id.remove(&p.id);
        self.adopted -= p.adopted as usize;
        Some(p)
    }

    fn slot(&mut self) -> usize {
        self.list.iter().position(Option::is_none).unwrap_or_else(|| {
            self.list.push(None);
            self.list.len() - 1
        })
    }

    /// A connection that was one of HTTP: u64 its request, u64 the id it
    /// has from now on, u32 length, u32 0, bytes to send.
    pub fn adopt(&mut self, rec: &[u8], http: &mut Https, cx: &mut Cx) -> Option<()> {
        let mut r = Reader::new(rec);
        let request = r.u64()?;
        let id = r.u64()?;
        let n = r.u32()? as usize;
        r.u32()?;
        let first = r.take(n)?;
        if self.by_id.contains_key(&id) {
            return None;
        }
        let Some((mut sock, mut out, ahead)) = http.detach(request, cx) else {
            cx.batch.told(ENDED, id, RESET, &[]);
            return Some(());
        };
        let k = self.slot();
        let both = Interest::READABLE | Interest::WRITABLE;
        if let Err(e) = cx.registry.reregister(&mut sock, Self::token(k), both) {
            // It has left HTTP and gets no word of that, nor any other answer.
            http.census[End::Unwritten as usize] += 1;
            cx.batch.told(ENDED, id, code(&e), &[]);
            return Some(());
        }
        http.census[End::Upgraded as usize] += 1;
        let _ = socket2::SockRef::from(&sock).set_keepalive(true);
        out.send(&mut sock, &[first]);
        // HTTP may have left something, or have seen the end. A write that
        // failed is told of there too.
        cx.queue.push(Lane::Upgraded, Self::token(k).0);
        let is_refused = out.failed.is_some();
        self.by_id.insert(id, k);
        self.adopted += 1;
        self.list[k] = Some(Pipe {
            sock,
            id,
            out,
            state: State::Open,
            deadline: cx.now,
            paused: false,
            deaf: false,
            unread: false,
            ahead,
            ended: false,
            shut: false,
            told: false,
            broken: is_refused,
            parts: false,
            late: 0,
            last: cx.now,
            tell: false,
            adopted: true,
            local: false,
            watched: false,
        });
        Some(())
    }

    /// u64 id, u32 milliseconds, u16 port, u8 length of the address, u8 what
    /// it is, the address: 0 of the Internet, 1 the path of a socket of this
    /// machine. That one is open at once, or failed.
    pub fn connect(&mut self, rec: &[u8], cx: &mut Cx) -> Option<()> {
        let mut r = Reader::new(rec);
        let id = r.u64()?;
        let ms = r.u32()?;
        let port = r.u16()?;
        let n = r.u8()? as usize;
        let local = r.u8()? == 1;
        let address = r.take(n)?;
        let ip: Option<IpAddr> = match n {
            _ if local => None,
            4 => Some(<[u8; 4]>::try_from(address).ok()?.into()),
            _ => Some(<[u8; 16]>::try_from(address).ok()?.into()),
        };
        if self.by_id.contains_key(&id) {
            return None;
        }
        let k = self.slot();
        let made = match ip {
            Some(ip) => TcpStream::connect(SocketAddr::new(ip, port)),
            None => local::connect(address),
        };
        let how = if local { Interest::READABLE } else { Interest::READABLE | Interest::WRITABLE };
        let made = made.and_then(|mut sock| {
            cx.registry.register(&mut sock, Self::token(k), how)?;
            Ok(sock)
        });
        match made {
            Ok(sock) => {
                if local {
                    cx.batch.told(OPENED, id, 0, &[]);
                }
                self.by_id.insert(id, k);
                self.list[k] = Some(Pipe {
                    sock,
                    id,
                    out: Out::default(),
                    state: if local { State::Open } else { State::Connecting },
                    deadline: cx.now + Duration::from_millis(ms as u64),
                    paused: false,
                    deaf: false,
                    unread: false,
                    ahead: Vec::new(),
                    ended: false,
                    shut: false,
                    told: false,
                    broken: false,
                    parts: false,
                    late: 0,
                    last: cx.now,
                    tell: false,
                    adopted: false,
                    local,
                    watched: false,
                });
            }
            Err(e) => cx.batch.told(OPENED, id, code(&e), &[]),
        }
        Some(())
    }

    /// Bytes for a socket; one that is gone has told Dart, or will.
    pub fn write(&mut self, rec: &[u8], cx: &mut Cx) -> Option<()> {
        let mut r = Reader::new(rec);
        let id = r.u64()?;
        let n = r.u32()? as usize;
        r.u32()?;
        let b = r.take(n)?;
        if let Some((k, p)) = self.find(id)
            && !p.shut
        {
            match p.state {
                State::Connecting => p.out.keep(b),
                _ => {
                    p.out.send(&mut p.sock, &[b]);
                    if p.out.failed.is_some() {
                        self.refused(k, cx);
                    } else if let Err(e) = p.watch(Self::token(k), cx) {
                        self.lost(k, ENDED, code(&e), cx);
                    } else {
                        // It may have taken along what waited before, and the
                        // poll does not tell of that any more.
                        Self::sent(p, cx.batch);
                    }
                }
            }
        }
        Some(())
    }

    /// The system takes nothing more for it, now or later. No event has to say
    /// so: the peer may have ended only what it reads, and send on. Dart hears
    /// of it behind what the peer has said so far, as of any that is broken,
    /// and of no more than [PARTED].
    fn refused(&mut self, k: usize, cx: &mut Cx) {
        let Some(p) = self.list.get_mut(k).and_then(Option::as_mut) else { return };
        p.broken = true;
        if p.state == State::Closing || p.deaf || p.ended || p.paused && p.adopted {
            let error = p.refusal();
            return self.lost(k, ENDED, error, cx);
        }
        p.paused = false;
        cx.queue.push(p.lane(), Self::token(k).0);
    }

    /// Says [WRITTEN] when nothing waits to be sent.
    pub fn tell(&mut self, id: u64, batch: &mut Batch) {
        if let Some((_, p)) = self.find(id) {
            p.tell = true;
            Self::sent(p, batch);
        }
    }

    /// Ends what this side sends, after what waits.
    pub fn shutdown(&mut self, id: u64, batch: &mut Batch) {
        if let Some((_, p)) = self.find(id) {
            p.shut = true;
            Self::sent(p, batch);
        }
    }

    fn sent(p: &mut Pipe, batch: &mut Batch) {
        if !p.out.is_empty() || p.state == State::Connecting {
            return;
        }
        if std::mem::take(&mut p.tell) {
            batch.told(WRITTEN, p.id, 0, &[]);
        }
        // Once: the poll tells of each time, and that would be the next one.
        if p.shut && !std::mem::replace(&mut p.told, true) {
            let _ = p.sock.shutdown(Shutdown::Write);
        }
    }

    /// Dart closed it and wants to hear nothing more. The peer still gets
    /// what was written.
    pub fn close(&mut self, id: u64, cx: &mut Cx) {
        let closing = self.closing_time.unwrap_or(CLOSING);
        let Some((k, p)) = self.find(id) else { return };
        if p.state != State::Open || p.out.failed.is_some() || p.out.is_empty() && !p.may_send_on() {
            self.drop(k, cx);
            return;
        }
        p.state = State::Closing;
        p.ahead = Vec::new();
        p.tell = false;
        p.last = cx.now + closing;
        p.deadline = p.last.min(cx.now + LINGER);
        (p.paused, p.deaf) = (false, false);
        if std::mem::take(&mut p.unread) {
            cx.queue.push(p.lane(), Self::token(k).0);
        }
        if p.out.is_empty() {
            self.part(k, cx);
        }
    }

    /// All is said on a socket that Dart closed.
    fn part(&mut self, k: usize, cx: &mut Cx) {
        let Some(p) = self.list.get_mut(k).and_then(Option::as_mut) else { return };
        if !p.may_send_on() {
            self.drop(k, cx);
        } else if !std::mem::replace(&mut p.parts, true) {
            let _ = p.sock.shutdown(Shutdown::Write);
            p.deadline = p.last.min(cx.now + PARTING);
        }
    }

    /// `how`: 0 reads, 1 leaves what comes in the kernel, 2 does so for good.
    pub fn pause(&mut self, id: u64, how: u32, cx: &mut Cx) {
        if let Some((k, p)) = self.find(id) {
            p.deaf |= how == 2;
            // What it said last waits its turn, and nobody wants it: its turn
            // was to tell of its end, and no event will. That a write to one
            // that left HTTP has failed waits for no pause to end, as in
            // [Pipes::refused]: Dart may pause until it hears of that write.
            if p.deaf && p.broken || how != 0 && p.adopted && p.out.failed.is_some() {
                let error = p.sock.take_error().ok().flatten();
                let refusal = p.refusal();
                return self.lost(k, ENDED, error.map_or(refusal, |e| code(&e)), cx);
            }
            p.paused = how != 0 && !p.has_last_words() || p.deaf;
            if !p.paused && std::mem::take(&mut p.unread) {
                cx.queue.push(p.lane(), Self::token(k).0);
            }
        }
    }

    pub fn event(&mut self, token: usize, e: &mio::event::Event, cx: &mut Cx) {
        let k = (token - 3) / 2;
        let Some(p) = self.list.get_mut(k).and_then(Option::as_mut) else { return };
        if p.state == State::Connecting {
            let ended = match p.sock.take_error() {
                Ok(Some(e)) | Err(e) => Err(e),
                Ok(None) => p.sock.peer_addr().map(|_| ()),
            };
            match ended {
                Ok(()) => {}
                // Not there yet.
                Err(e) if e.kind() == ErrorKind::NotConnected => return,
                Err(e) => return self.lost(k, OPENED, code(&e), cx),
            }
            let local_addr = match p.sock.local_addr() {
                Ok(a) => a,
                // Gone again already.
                Err(e) => return self.lost(k, OPENED, code(&e), cx),
            };
            p.state = State::Open;
            let _ = p.sock.set_nodelay(true);
            keep_alive(&p.sock);
            let mut local = Vec::with_capacity(18);
            local.extend_from_slice(&local_addr.port().to_le_bytes());
            match local_addr.ip() {
                IpAddr::V4(ip) => local.extend_from_slice(&ip.octets()),
                IpAddr::V6(ip) => local.extend_from_slice(&ip.octets()),
            }
            cx.batch.told(OPENED, p.id, 0, &local);
        }
        // A peer on this machine that closed is a plain end, until there is
        // something for it.
        let left = e.is_write_closed() && !(p.local && p.out.is_empty());
        let broken = e.is_error() || left;
        // Once both sides ended, that they left is what always comes, and no
        // error. To send takes the error of the system.
        p.broken |= e.is_error() || left && (!p.shut || !p.out.is_empty());
        p.paused &= !p.has_last_words() || p.deaf;
        if e.is_writable() && !self.writable(k, cx) {
            return;
        }
        if e.is_readable() || e.is_read_closed() || broken {
            self.readable(k, e.is_read_closed() || broken, cx);
        }
        // Nobody reads, so no read tells of the error; or the peer had closed
        // its side and then refused what came, and the read says no more than
        // the end again. A pause is no reason to say nothing: no event will.
        // One that waits its turn to be read hears of it at its end.
        if broken
            && let Some(p) = self.list.get_mut(k).and_then(Option::as_mut)
            && (p.deaf || p.ended || p.paused)
        {
            let error = p.sock.take_error().ok().flatten();
            if p.deaf || p.broken || error.is_some() {
                let refusal = p.refusal();
                self.lost(k, ENDED, error.map_or(refusal, |e| code(&e)), cx);
            }
        }
    }

    /// Sends what waits, for there may be room: whether the socket takes more.
    fn writable(&mut self, k: usize, cx: &mut Cx) -> bool {
        let Some(p) = self.list.get_mut(k).and_then(Option::as_mut) else { return false };
        p.go_on(cx.now);
        if p.out.failed.is_some() {
            self.refused(k, cx);
            return false;
        }
        if let Err(e) = p.watch(Self::token(k), cx) {
            self.lost(k, ENDED, code(&e), cx);
            return false;
        }
        Self::sent(p, cx.batch);
        if p.state == State::Closing && p.out.is_empty() {
            self.part(k, cx);
        }
        true
    }

    /// The turn of one that waited in the queue.
    pub fn serve(&mut self, token: usize, cx: &mut Cx) {
        self.readable((token - 3) / 2, true, cx);
    }

    /// One go. `closed`: the event said that the peer sends no more, which no
    /// later event will say again.
    fn readable(&mut self, k: usize, closed: bool, cx: &mut Cx) {
        let Some(p) = self.list.get_mut(k).and_then(Option::as_mut) else { return };
        if p.paused {
            p.unread = true;
            return;
        }
        let mut total = 0;
        loop {
            // A peer that reads no more may send on for as long as it likes.
            if p.out.failed.is_some() && p.late >= PARTED {
                let error = p.refusal();
                return self.lost(k, ENDED, error, cx);
            }
            if total >= SCRATCH || !cx.has_room() {
                cx.queue.push(p.lane(), Self::token(k).0);
                return;
            }
            if !p.ahead.is_empty() {
                let ahead = std::mem::take(&mut p.ahead);
                cx.batch.told(DATA, p.id, 0, &ahead);
                total += ahead.len();
                continue;
            }
            match p.sock.read(cx.scratch) {
                Ok(0) => {
                    if p.state == State::Closing {
                        // It may still read what waits, unless it refused it.
                        p.ended = true;
                        if p.out.is_empty() || p.local && p.broken {
                            self.drop(k, cx);
                        }
                    } else if let error = p.sock.take_error().ok().flatten()
                        && (p.broken || error.is_some())
                    {
                        // It ended, and then refused what came.
                        let refusal = p.refusal();
                        return self.lost(k, ENDED, error.map_or(refusal, |e| code(&e)), cx);
                    } else if !std::mem::replace(&mut p.ended, true) {
                        cx.batch.told(ENDED, p.id, 0, &[]);
                    }
                    return;
                }
                Ok(n) if p.state == State::Closing => {
                    total += n;
                    *cx.budget = cx.budget.saturating_sub(n);
                    p.late += n;
                    if p.late > PARTED {
                        // It may still read what waits.
                        p.paused = true;
                        if p.out.is_empty() {
                            self.drop(k, cx);
                        }
                        return;
                    }
                }
                Ok(n) => {
                    cx.batch.told(DATA, p.id, 0, &cx.scratch[..n]);
                    total += n;
                    if p.out.failed.is_some() {
                        p.late += n;
                    }
                    *cx.budget = cx.budget.saturating_sub(n);
                    // On Unix a short read means there is no more, and the
                    // next bytes raise a new event.
                    // (Two things end a read early, too: a message with
                    // descriptors, and an urgent byte of TCP. What lies
                    // behind them comes with the next bytes or the end.)
                    if cfg!(unix) && !closed && n < cx.scratch.len() {
                        return;
                    }
                }
                Err(e) if e.kind() == ErrorKind::Interrupted => {}
                Err(e) if e.kind() == ErrorKind::WouldBlock => {
                    if p.out.failed.is_some() {
                        let error = p.refusal();
                        self.lost(k, ENDED, error, cx);
                    }
                    return;
                }
                Err(e) => return self.lost(k, ENDED, code(&e), cx),
            }
        }
    }

    pub fn count(&self, adopted: bool) -> usize {
        self.list.iter().flatten().filter(|p| p.adopted == adopted).count()
    }

    pub fn closing(&self) -> usize {
        self.list.iter().flatten().filter(|p| p.state == State::Closing).count()
    }

    pub fn token_of(&self, id: u64) -> Option<usize> {
        self.by_id.get(&id).map(|k| Self::token(*k).0)
    }

    /// How many connections of HTTP are here now.
    pub fn adopted(&self) -> usize {
        self.adopted
    }

    /// Those of them on which all is said, and only the client's last word is
    /// still to come.
    pub fn parting(&self) -> usize {
        self.list.iter().flatten().filter(|p| p.adopted && p.parts).count()
    }

    fn lost(&mut self, k: usize, kind: u32, error: u32, cx: &mut Cx) {
        if let Some(p) = self.drop(k, cx)
            && p.state != State::Closing
        {
            cx.batch.told(kind, p.id, error, &[]);
        }
    }

    pub fn tick(&mut self, cx: &mut Cx) {
        for k in 0..self.list.len() {
            let Some(p) = self.list[k].as_mut() else { continue };
            if p.state == State::Open || p.deadline > cx.now {
                if p.out.is_untold {
                    self.writable(k, cx);
                }
                continue;
            }
            // An event tells of room only once a good part of the system's
            // buffer is free; a slow peer may have read a little.
            if p.state == State::Closing {
                let moves = p.go_on(cx.now);
                if p.out.failed.is_some() {
                    self.refused(k, cx);
                    continue;
                }
                if let Err(e) = p.watch(Self::token(k), cx) {
                    self.lost(k, ENDED, code(&e), cx);
                    continue;
                }
                if p.out.is_empty() && !p.parts {
                    self.part(k, cx);
                    continue;
                }
                if moves && !p.out.is_empty() && p.deadline > cx.now {
                    continue;
                }
            }
            self.lost(k, OPENED, TIMED_OUT, cx);
        }
    }

    /// Whether there is something to look at while nothing arrives: a deadline,
    /// or room that no event tells of.
    pub fn ticks(&self) -> bool {
        self.list.iter().flatten().any(|p| p.state != State::Open || p.out.is_untold)
    }
}

fn code(e: &io::Error) -> u32 {
    e.raw_os_error().map_or(5, |n| n.unsigned_abs().max(1))
}

#[cfg(test)]
#[cfg(all(target_os = "linux", not(miri)))] // Miri has no Unix sockets.
mod tests {
    use super::*;
    use crate::batch::Queue;

    /// A peer that reads no more, and sends on: no read ever says so. What it
    /// has said comes first.
    #[test]
    fn a_peer_that_only_reads_no_more_ends_who_writes_to_it() {
        use crate::core::Core;
        use std::io::Write;
        let record = |op: u32, rec: &[&[u8]]| {
            let rec = rec.concat();
            [&op.to_le_bytes()[..], &(rec.len() as u32 + 8).to_le_bytes(), &rec].concat()
        };
        let id = 9u64.to_le_bytes();
        let write = |n: usize| record(6, &[&id, &(n as u32).to_le_bytes(), &[0; 4], &vec![1; n]]);
        // Whether something waits as the peer ends, whether Dart pauses, and
        // what the peer has said.
        for (waits, pauses, said) in [
            (false, false, 0),
            (false, false, 3),
            (true, false, 0),
            (true, false, 3),
            (false, true, 3),
            (true, true, 3),
        ] {
            let place = std::env::temp_dir().join(format!("dn-{}-deaf", std::process::id()));
            let l = std::os::unix::net::UnixListener::bind(&place).unwrap();
            let path = place.as_os_str().as_encoded_bytes();
            let mut core = Core::new().unwrap();
            let mut heard = Vec::new();
            let mut turn = |say: &[u8]| {
                let mut to = vec![0; 1 << 20];
                let n = core.turn(say, &mut to, Duration::from_millis(2));
                let (mut at, u32_at) = (0, |i: usize| u32::from_le_bytes(to[i..i + 4].try_into().unwrap()));
                while at < n as usize {
                    heard.push((u32_at(at), u32_at(at + 16), u32_at(at + 20)));
                    at += u32_at(at + 4) as usize;
                }
                heard.clone()
            };
            turn(&record(5, &[&id, &[0; 4], &[0, 0, path.len() as u8, 1], path]));
            let (mut peer, _) = l.accept().unwrap();
            std::fs::remove_file(&place).unwrap();
            if waits {
                turn(&write(2_000_000));
            }
            if pauses {
                turn(&record(8, &[&id, &1u32.to_le_bytes()]));
            }
            peer.write_all(&vec![7; said]).unwrap();
            peer.shutdown(Shutdown::Read).unwrap();
            // As a driver that waits until all is sent.
            turn(&[write(1), record(10, &[&id])].concat());
            let end = Instant::now() + Duration::from_secs(2);
            while turn(&[]).iter().all(|(kind, ..)| *kind != ENDED) {
                assert!(Instant::now() < end, "it never ends: {waits}, {pauses}, {said}");
            }
            let mut all = vec![(OPENED, 0, 0)];
            if said > 0 {
                all.push((DATA, 0, said as u32));
            }
            all.push((ENDED, PIPE, 0));
            assert_eq!(turn(&[]), all, "{waits}, {pauses}, {said}");
            assert_eq!(core.sockets(false), 0);
        }
    }

    /// The same peer, and it never stops sending.
    #[test]
    fn a_peer_that_reads_no_more_and_sends_on_holds_nobody_up() {
        use std::io::Write;
        use std::os::unix::net::UnixListener;
        let place = std::env::temp_dir().join(format!("dn-{}-flood", std::process::id()));
        let l = UnixListener::bind(&place).unwrap();
        let path = place.as_os_str().as_encoded_bytes();
        let (mut poll, mut events) = (mio::Poll::new().unwrap(), mio::Events::with_capacity(8));
        let (mut pipes, mut batch, mut queue) = (Pipes::default(), Batch::default(), Queue::default());
        let registry = poll.registry().try_clone().unwrap();
        let id = 9u64.to_le_bytes();
        let rec = [&id[..], &1000u32.to_le_bytes(), &[0, 0, path.len() as u8, 1], path].concat();
        macro_rules! cx {
            () => {
                &mut Cx {
                    registry: &registry,
                    batch: &mut batch,
                    scratch: &mut vec![0; SCRATCH],
                    budget: &mut (4 * SCRATCH).clone(),
                    queue: &mut queue,
                    now: Instant::now(),
                }
            };
        }
        pipes.connect(&rec, cx!()).unwrap();
        let (peer, _) = l.accept().unwrap();
        std::fs::remove_file(&place).unwrap();
        peer.set_nonblocking(true).unwrap();
        poll.poll(&mut events, Some(Duration::from_secs(1))).unwrap();
        events.iter().for_each(|e| pipes.event(e.token().0, e, cx!()));
        // As much as the system takes, and again whenever something was read.
        let floods = || while (&peer).write(&[7; SCRATCH]).is_ok() {};
        floods();
        peer.shutdown(Shutdown::Read).unwrap();
        pipes.write(&[&id[..], &1u32.to_le_bytes(), &[0; 4], &[1]].concat(), cx!()).unwrap();
        let (mut to, mut heard, mut ends) = (vec![0; 1 << 20], 0, Vec::new());
        for turn in 0.. {
            let (mut at, n) = (0, batch.take(&mut to) as usize);
            while at < n {
                let u32_at = |i: usize| u32::from_le_bytes(to[i..i + 4].try_into().unwrap());
                match u32_at(at) {
                    DATA => heard += u32_at(at + 20) as usize,
                    ENDED => ends.push(u32_at(at + 16)),
                    _ => {}
                }
                at += u32_at(at + 4) as usize;
            }
            if pipes.count(false) == 0 {
                break;
            }
            assert!(turn < 100, "it goes on for ever, after {heard} bytes");
            floods();
            pipes.serve(Pipes::token(0).0, cx!());
        }
        assert_eq!(ends, [PIPE]);
        assert!((PARTED..PARTED + SCRATCH).contains(&heard), "{heard}");
    }

    /// The system had no room for what was written, which passes, and no event
    /// says when it has.
    #[test]
    fn what_the_system_had_no_room_for_goes_out_with_a_tick() {
        use std::os::unix::net::UnixListener;
        let place = std::env::temp_dir().join(format!("dn-{}-room", std::process::id()));
        let l = UnixListener::bind(&place).unwrap();
        let path = place.as_os_str().as_encoded_bytes();
        let poll = mio::Poll::new().unwrap();
        let (mut pipes, mut batch, mut queue) = (Pipes::default(), Batch::default(), Queue::default());
        let id = 9u64.to_le_bytes();
        let rec = [&id[..], &1000u32.to_le_bytes(), &[0, 0, path.len() as u8, 1], path].concat();
        let mut cx = Cx {
            registry: poll.registry(),
            batch: &mut batch,
            scratch: &mut vec![0; SCRATCH],
            budget: &mut SCRATCH.clone(),
            queue: &mut queue,
            now: Instant::now(),
        };
        pipes.connect(&rec, &mut cx).unwrap();
        let (mut peer, _) = l.accept().unwrap();
        peer.set_read_timeout(Some(Duration::from_secs(1))).unwrap();
        std::fs::remove_file(&place).unwrap();
        assert!(!pipes.ticks());
        // As a write leaves it.
        let p = pipes.list[0].as_mut().unwrap();
        p.out.keep(b"late");
        (p.out.is_untold, p.tell) = (true, true);
        assert!(pipes.ticks());
        pipes.tick(&mut cx);
        assert!(!pipes.ticks());
        let mut got = [0; 4];
        peer.read_exact(&mut got).unwrap();
        assert_eq!(&got, b"late");
        assert_eq!(cx.batch.waiting(WRITTEN).collect::<Vec<_>>(), [9]);
    }

    /// A server that vanished is noticed in a minute.
    #[test]
    fn a_connected_socket_asks_for_a_sign_of_life() {
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let (mut poll, mut events) = (mio::Poll::new().unwrap(), mio::Events::with_capacity(8));
        let (mut pipes, mut batch, mut queue) = (Pipes::default(), Batch::default(), Queue::default());
        let port = l.local_addr().unwrap().port().to_le_bytes();
        let rec = [&9u64.to_le_bytes()[..], &1000u32.to_le_bytes(), &port, &[4, 0, 127, 0, 0, 1]].concat();
        let registry = poll.registry().try_clone().unwrap();
        let mut cx = Cx {
            registry: &registry,
            batch: &mut batch,
            scratch: &mut vec![0; SCRATCH],
            budget: &mut SCRATCH.clone(),
            queue: &mut queue,
            now: Instant::now(),
        };
        pipes.connect(&rec, &mut cx).unwrap();
        poll.poll(&mut events, Some(Duration::from_secs(1))).unwrap();
        events.iter().for_each(|e| pipes.event(e.token().0, e, &mut cx));
        let p = pipes.list[0].as_ref().unwrap();
        assert!(p.state == State::Open);
        let sock = socket2::SockRef::from(&p.sock);
        let secs = Duration::from_secs;
        assert!(sock.keepalive().unwrap());
        assert_eq!(sock.tcp_keepalive_time().unwrap(), secs(30));
        assert_eq!(sock.tcp_keepalive_interval().unwrap(), secs(10));
        assert_eq!(sock.tcp_keepalive_retries().unwrap(), 3);
        assert_eq!(sock.tcp_user_timeout().unwrap(), Some(secs(60)));
    }

    /// What waits would never be sent, and Dart would never hear of it.
    #[test]
    fn a_poll_that_refuses_a_socket_loses_it() {
        let place = std::env::temp_dir().join(format!("dn-{}-refused", std::process::id()));
        let _l = std::os::unix::net::UnixListener::bind(&place).unwrap();
        // The second poll does not know the socket, and refuses to change it.
        let polls = [mio::Poll::new().unwrap(), mio::Poll::new().unwrap()];
        let (mut pipes, mut batch, mut queue) = (Pipes::default(), Batch::default(), Queue::default());
        let mut turn = |poll: usize, pipes: &mut Pipes, batch: &mut Batch, op: fn(&mut Pipes, &[u8], &mut Cx), rec| {
            let mut cx = Cx {
                registry: polls[poll].registry(),
                batch,
                scratch: &mut vec![0; SCRATCH],
                budget: &mut SCRATCH.clone(),
                queue: &mut queue,
                now: Instant::now(),
            };
            op(pipes, rec, &mut cx);
        };
        let path = place.as_os_str().as_encoded_bytes();
        let id = 9u64.to_le_bytes();
        let connect = [&id[..], &[0; 4], &[0, 0, path.len() as u8, 1], path].concat();
        turn(0, &mut pipes, &mut batch, |p, rec, cx| p.connect(rec, cx).unwrap(), &connect);
        std::fs::remove_file(&place).unwrap();
        assert_eq!(pipes.count(false), 1);
        let n = 2_000_000u32;
        let write = [&id[..], &n.to_le_bytes(), &[0; 4], &vec![1; n as usize]].concat();
        batch = Batch::default();
        turn(1, &mut pipes, &mut batch, |p, rec, cx| p.write(rec, cx).unwrap(), &write);
        assert_eq!(pipes.count(false), 0);
        assert_eq!((&batch.b[..4], &batch.b[8..16]), (&ENDED.to_le_bytes()[..], &id[..]));
        assert_ne!(batch.b[16..20], [0; 4], "an error");
    }
}
