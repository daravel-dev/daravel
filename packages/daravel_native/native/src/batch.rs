//! What goes over to Dart in one crossing, and the bytes every connection
//! waits to send.
use std::collections::hash_map::Entry;
use std::collections::{HashMap, VecDeque};
use std::io::{Error, ErrorKind, IoSlice, Write};
use std::time::Instant;

use mio::Registry;

/// What the parts of the loop share during a turn.
pub struct Cx<'a> {
    pub registry: &'a Registry,
    pub batch: &'a mut Batch,
    /// A buffer of [SCRATCH] bytes to read into.
    pub scratch: &'a mut Vec<u8>,
    /// What may still be read in this turn, by all together.
    pub budget: &'a mut usize,
    pub queue: &'a mut Queue,
    pub now: Instant,
}

impl Cx<'_> {
    /// Whether any socket may be read: the one condition for all of them.
    pub fn has_room(&self) -> bool {
        *self.budget > 0 && self.batch.left() < BACKLOG
    }
}

/// The kinds of connection, which take turns, so that no number of one keeps
/// another waiting.
#[derive(Clone, Copy)]
pub enum Lane {
    Http,
    /// Sockets that Dart opened: databases, Redis.
    Client,
    /// Connections that left HTTP: WebSockets.
    Upgraded,
}

/// The connections with something to read that no event will tell of, by
/// their tokens: each once, in the order they came.
///
/// A place belongs to one life of a slot. Who leaves the slot leaves the
/// queue ([Queue::remove]); what it leaves behind in the lane has an old
/// number, and is passed over.
#[derive(Default)]
pub struct Queue {
    lanes: [VecDeque<(usize, u64)>; 3],
    /// Who waits, and the number of its place.
    within: HashMap<usize, u64>,
    places: u64,
    /// The lane that is served next.
    next: usize,
}

impl Queue {
    pub fn push(&mut self, lane: Lane, token: usize) {
        if let Entry::Vacant(place) = self.within.entry(token) {
            self.places += 1;
            place.insert(self.places);
            let lane = &mut self.lanes[lane as usize];
            lane.push_back((token, self.places));
            // While nobody is served, those who left would add up.
            if lane.len() > 2 * self.within.len() + 64 {
                lane.retain(|(token, place)| self.within.get(token) == Some(place));
            }
        }
    }
    pub fn remove(&mut self, token: usize) {
        if !self.within.is_empty() {
            self.within.remove(&token);
        }
    }
    pub fn has(&self, token: usize) -> bool {
        self.within.contains_key(&token)
    }
    pub fn is_empty(&self) -> bool {
        self.within.is_empty()
    }
    /// How many places each lane has: a round serves so many of it.
    pub fn round(&self) -> [usize; 3] {
        [0, 1, 2].map(|lane| self.lanes[lane].len())
    }
    /// The next one of `round`.
    pub fn pop(&mut self, round: &mut [usize; 3]) -> Option<usize> {
        loop {
            let lane = (0..3).map(|i| (self.next + i) % 3).find(|lane| round[*lane] > 0)?;
            let Some((token, place)) = self.lanes[lane].pop_front() else {
                round[lane] = 0;
                continue;
            };
            round[lane] -= 1;
            if self.within.get(&token) == Some(&place) {
                self.within.remove(&token);
                self.next = (lane + 1) % 3;
                return Some(token);
            }
        }
    }
}

/// What one connection is read for at a go, before the others have theirs.
pub const SCRATCH: usize = 64 * 1024;
/// How often a turn goes through the [Queue].
pub const ROUNDS: usize = 4;
/// What all connections together may be read for in a turn.
pub const TURN: usize = 32 * SCRATCH;
/// Above this much for Dart, no socket is read further.
pub const BACKLOG: usize = 8 * SCRATCH;

/// The records that wait for Dart, each a multiple of 8 bytes long and
/// starting with its kind and its length.
#[derive(Default)]
pub struct Batch {
    pub b: Vec<u8>,
    ends: VecDeque<usize>,
    taken: usize,
}

impl Batch {
    pub fn is_empty(&self) -> bool {
        self.ends.is_empty()
    }
    /// Bytes that Dart has not taken.
    pub fn left(&self) -> usize {
        self.b.len() - self.taken
    }
    pub fn begin(&mut self, kind: u32, head: usize) -> usize {
        let at = self.b.len();
        self.b.resize(at + head, 0);
        self.put32(at, kind);
        at
    }
    pub fn put16(&mut self, at: usize, v: u16) {
        self.b[at..at + 2].copy_from_slice(&v.to_le_bytes());
    }
    pub fn put32(&mut self, at: usize, v: u32) {
        self.b[at..at + 4].copy_from_slice(&v.to_le_bytes());
    }
    pub fn put64(&mut self, at: usize, v: u64) {
        self.b[at..at + 8].copy_from_slice(&v.to_le_bytes());
    }
    pub fn end(&mut self, at: usize) {
        self.b.resize(self.b.len().next_multiple_of(8), 0);
        self.put32(at + 4, (self.b.len() - at) as u32);
        self.ends.push_back(self.b.len());
    }
    /// A record of the kind, an id, a number, and `bytes` after their length.
    pub fn told(&mut self, kind: u32, id: u64, number: u32, bytes: &[u8]) {
        let at = self.begin(kind, 24);
        self.put64(at + 8, id);
        self.put32(at + 16, number);
        self.put32(at + 20, bytes.len() as u32);
        self.b.extend_from_slice(bytes);
        self.end(at);
    }
    /// Whose records of this kind wait for Dart: the ids they begin with.
    pub fn waiting(&self, kind: u32) -> impl Iterator<Item = u64> {
        let from = std::iter::once(self.taken).chain(self.ends.iter().copied());
        let is_it = move |at: &usize| self.b[*at..].starts_with(&kind.to_le_bytes());
        let id = |at: usize| u64::from_le_bytes(std::array::from_fn(|i| self.b[at + 8 + i]));
        from.take(self.ends.len()).filter(is_it).map(id)
    }
    /// Takes back the records of these kinds.
    pub fn forget(&mut self, kinds: &[u32]) {
        let old = std::mem::take(self);
        let mut from = old.taken;
        for end in old.ends {
            let record = &old.b[from..end];
            if !kinds.iter().any(|kind| record.starts_with(&kind.to_le_bytes())) {
                self.b.extend_from_slice(record);
                self.ends.push_back(self.b.len());
            }
            from = end;
        }
    }
    /// Copies the whole records that fit in `to`: how many bytes, or minus
    /// the size of the first when not even that one fits.
    pub fn take(&mut self, to: &mut [u8]) -> i64 {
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
        } else if self.taken >= BACKLOG {
            self.b.drain(..self.taken);
            self.ends.iter_mut().for_each(|end| *end -= self.taken);
            self.taken = 0;
        }
        n as i64
    }
}

/// The most room an [Out] keeps once it is empty: there is one for each
/// connection.
const KEPT: usize = 16 * 1024;

/// Parts that are no more than this together are put into one: a single piece
/// goes out by `send`, which costs the system less than `writev`. That comes
/// to the socket by way of the files.
pub const JOINED: usize = 2048;

/// Bytes the socket has not taken yet.
#[derive(Default)]
pub struct Out {
    b: Vec<u8>,
    sent: usize,
    /// Why the socket takes nothing any more, whenever it is asked.
    pub failed: Option<Error>,
    /// The system had no room for what waits, though the socket may have: no
    /// event tells when it goes on, so a tick has to ask again.
    pub is_untold: bool,
}

/// `ENOBUFS`: the system has no room at the moment.
#[cfg(windows)]
const NO_ROOM: i32 = 10055;
#[cfg(target_os = "macos")]
const NO_ROOM: i32 = 55;
#[cfg(not(any(windows, target_os = "macos")))]
const NO_ROOM: i32 = 105;

/// Whether a write that failed so may go well later.
fn is_passing(e: &Error) -> bool {
    e.raw_os_error() == Some(NO_ROOM) || matches!(e.kind(), ErrorKind::WouldBlock | ErrorKind::OutOfMemory)
}

impl Out {
    pub fn is_empty(&self) -> bool {
        self.sent == self.b.len()
    }
    pub fn left(&self) -> usize {
        self.b.len() - self.sent
    }
    pub fn keep(&mut self, b: &[u8]) {
        self.b.extend_from_slice(b);
    }

    /// Keeps the first error after which no write goes well.
    fn note(&mut self, is: std::io::Result<usize>) {
        if let Err(e) = is {
            if is_passing(&e) {
                self.is_untold = e.kind() != ErrorKind::WouldBlock;
            } else if self.failed.is_none() {
                self.failed = Some(e);
            }
        }
    }

    /// Writes what waits and then `parts` (at most 6); keeps what the socket
    /// does not take. Whether it took any. One that never takes more has
    /// [failed](Out::failed). There is no `SIGPIPE`: Dart ignores that for the
    /// whole process.
    pub fn send(&mut self, sock: &mut impl Write, parts: &[&[u8]]) -> bool {
        let mut moves = false;
        self.is_untold = false;
        while self.sent < self.b.len() {
            match sock.write(&self.b[self.sent..]) {
                Ok(n) if n > 0 => (self.sent, moves) = (self.sent + n, true),
                Err(e) if e.kind() == ErrorKind::Interrupted => {}
                is => {
                    self.note(is);
                    // Room for what comes, once half of it is sent.
                    if self.sent > self.b.len() / 2 {
                        self.b.drain(..self.sent);
                        self.sent = 0;
                    }
                    parts.iter().for_each(|p| self.b.extend_from_slice(p));
                    return moves;
                }
            }
        }
        self.b.clear();
        self.sent = 0;
        // One large answer is no reason to hold its size for an idle peer.
        if self.b.capacity() > KEPT {
            self.b = Vec::new();
        }
        let total: usize = parts.iter().map(|p| p.len()).sum();
        if parts.len() > 1 && total <= JOINED {
            let mut joined = [0; JOINED];
            let mut n = 0;
            for p in parts {
                joined[n..n + p.len()].copy_from_slice(p);
                n += p.len();
            }
            return self.send(sock, &[&joined[..n]]) || moves;
        }
        let mut done = 0;
        while done < total {
            let taken = if let [p] = parts {
                sock.write(&p[done..])
            } else {
                let mut skip = done;
                let mut io = [IoSlice::new(&[]); 6];
                let mut n = 0;
                for p in parts.iter().take(io.len()) {
                    let from = skip.min(p.len());
                    skip -= from;
                    if from < p.len() {
                        io[n] = IoSlice::new(&p[from..]);
                        n += 1;
                    }
                }
                sock.write_vectored(&io[..n])
            };
            match taken {
                Ok(w) if w > 0 => done += w,
                Err(e) if e.kind() == ErrorKind::Interrupted => {}
                is => {
                    self.note(is);
                    break;
                }
            }
        }
        moves |= done > 0;
        for p in parts {
            let from = done.min(p.len());
            done -= from;
            self.b.extend_from_slice(&p[from..]);
        }
        moves
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A socket that takes so many bytes a call; at the end of `rooms`
    /// it is full, and `usize::MAX` is an interrupted call.
    #[derive(Default)]
    struct Takes {
        rooms: Vec<usize>,
        got: Vec<u8>,
        single: usize,
        many: usize,
    }

    impl Write for Takes {
        fn write(&mut self, b: &[u8]) -> std::io::Result<usize> {
            assert!(!b.is_empty(), "a write of nothing");
            self.single += 1;
            match self.rooms.pop() {
                None => Err(ErrorKind::WouldBlock.into()),
                Some(usize::MAX) => Err(ErrorKind::Interrupted.into()),
                Some(n) => {
                    self.got.extend_from_slice(&b[..n.min(b.len())]);
                    Ok(n.min(b.len()))
                }
            }
        }
        fn write_vectored(&mut self, parts: &[IoSlice<'_>]) -> std::io::Result<usize> {
            self.many += 1;
            self.write(&parts.iter().flat_map(|p| p.to_vec()).collect::<Vec<_>>())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }

    /// Whatever the socket takes at a time, what is sent and what waits are the
    /// bytes in their order, once; and small parts are one plain write.
    #[test]
    fn parts_go_out_in_order_however_little_the_socket_takes() {
        let bytes: Vec<u8> = (0..3 * JOINED).map(|i| (i % 251) as u8).collect();
        let sizes: &[&[usize]] = &[
            &[5],
            &[JOINED + 1],
            &[3, 0, 2, 4],
            &[0, 7],
            &[JOINED - 1, 1],
            &[1, JOINED],
            &[9, 2, 2, JOINED, 7],
            &[0, 0],
            &[],
        ];
        for sizes in sizes {
            let mut at = 0;
            let parts: Vec<&[u8]> = sizes.iter().map(|n| (&bytes[at..at + n], at += n).0).collect();
            let all = &bytes[..at];
            let rooms = [1, 4, 6, 11, JOINED - 1, JOINED, 2 * JOINED];
            // Miri is slow: there three of them, and one number of goes.
            let step = if cfg!(miri) { 3 } else { 1 };
            for room in rooms.into_iter().step_by(step) {
                for goes in (0..4).skip(step - 1).step_by(step) {
                    for waits in [0, 3] {
                        let mut out = Out::default();
                        out.keep(&bytes[bytes.len() - waits..]);
                        let mut rooms = vec![room; goes];
                        rooms.push(usize::MAX);
                        let mut sock = Takes { rooms, ..Default::default() };
                        let moves = out.send(&mut sock, &parts);
                        assert_eq!(moves, !sock.got.is_empty());
                        let is_joined = all.len() <= JOINED || parts.len() == 1;
                        assert!(sock.many == 0 || !is_joined, "{sizes:?}");
                        let mut whole = std::mem::take(&mut sock.got);
                        assert_eq!(out.left(), waits + all.len() - whole.len());
                        whole.extend_from_slice(&out.b[out.sent..]);
                        assert_eq!(whole, [&bytes[bytes.len() - waits..], all].concat(), "{sizes:?} by {room}");
                    }
                }
            }
        }
        let mut sock = Takes { rooms: vec![JOINED], ..Default::default() };
        assert!(Out::default().send(&mut sock, &[b"head", b"", b"body"]));
        assert_eq!((sock.single, sock.many, &sock.got[..]), (1, 0, &b"headbody"[..]));
    }

    /// A write that may go well later says nothing; any other is the end.
    #[test]
    fn a_write_that_never_goes_well_is_told_from_one_that_waits() {
        type Fault = fn() -> Error;
        struct Fails(Fault);
        impl Write for Fails {
            fn write(&mut self, _: &[u8]) -> std::io::Result<usize> {
                Err(self.0())
            }
            fn flush(&mut self) -> std::io::Result<()> {
                Ok(())
            }
        }
        // Whether it is the end, and whether nobody will say when it goes on.
        let all: [(Fault, bool, bool); 6] = [
            (|| ErrorKind::WouldBlock.into(), false, false),
            (|| ErrorKind::OutOfMemory.into(), false, true),
            (|| Error::from_raw_os_error(NO_ROOM), false, true),
            (|| ErrorKind::BrokenPipe.into(), true, false),
            (|| ErrorKind::ConnectionReset.into(), true, false),
            (|| ErrorKind::TimedOut.into(), true, false),
        ];
        for (error, is_end, is_untold) in all {
            // With nothing before it, and behind something that waits.
            for waits in [&b""[..], b"abc"] {
                let mut out = Out::default();
                out.keep(waits);
                assert!(!out.send(&mut Fails(error), &[b"de"]));
                assert_eq!((out.failed.is_some(), out.left()), (is_end, waits.len() + 2), "{:?}", error());
                assert_eq!(out.is_untold, is_untold, "{:?}", error());
                if !is_end {
                    assert!(out.send(&mut Takes { rooms: vec![9], ..Default::default() }, &[]));
                    assert!(!out.is_untold && out.is_empty());
                }
            }
        }
    }

    #[test]
    fn whole_records_only() {
        let mut b = Batch::default();
        b.told(1, 7, 0, b"abc");
        b.told(2, 8, 0, b"");
        let mut small = [0; 16];
        assert_eq!(b.take(&mut small), -32);
        let mut one = [0; 40];
        assert_eq!(b.take(&mut one), 32);
        assert_eq!(&one[24..27], b"abc");
        assert_eq!(b.take(&mut one), 24);
        assert_eq!(b.take(&mut one), 0);
        assert!(b.is_empty());
    }

    /// Three records of any lengths, and any room at each crossing: they come
    /// whole, once and in their order, and the bytes left are what
    /// [Batch::left] says. Once behind so much that the batch makes room.
    #[test]
    fn records_come_whole_whatever_the_room() {
        const TEXTS: [usize; 4] = [0, 1, 8, 16];
        // The sizes of records and one byte less, to that of all three.
        let rooms: Vec<usize> = (0..=15).flat_map(|n| [(8 * n as usize).saturating_sub(1), 8 * n as usize]).collect();
        let of =
            |i: usize, all: &[usize]| [all[i % all.len()], all[i / all.len() % all.len()], all[i / all.len().pow(2)]];
        for first in [0, if cfg!(miri) { 0 } else { BACKLOG }] {
            for i in 0..if cfg!(miri) { 2 } else { TEXTS.len().pow(3) } {
                let texts = of(i, &TEXTS);
                let mut whole = Batch::default();
                whole.told(9, 0, 0, &vec![0; first]);
                texts.iter().enumerate().for_each(|(k, n)| whole.told(k as u32, 0, 0, &[7; 16][..*n]));
                let mut lead = vec![0; first + 24];
                for rooms in
                    (0..rooms.len().pow(3)).step_by(if first > 0 || cfg!(miri) { 97 } else { 1 }).map(|i| of(i, &rooms))
                {
                    let mut b = Batch { b: whole.b.clone(), ends: whole.ends.clone(), taken: 0 };
                    assert_eq!(b.take(&mut lead), first as i64 + 24);
                    let mut next = 0;
                    for room in rooms {
                        let mut to = [0; 120];
                        let n = b.take(&mut to[..room]);
                        let (mut at, from) = (0, next);
                        while let Some(size) = texts.get(next).map(|n| (24 + n).next_multiple_of(8))
                            && at + size <= room
                        {
                            assert_eq!(to[at..at + 8], [next as u32, size as u32].map(u32::to_le_bytes).concat());
                            at += size;
                            next += 1;
                        }
                        let left = texts[next..].iter().map(|n| (24 + n).next_multiple_of(8));
                        let too_small = next == from && next < 3;
                        assert_eq!(n, if too_small { -(left.clone().next().unwrap() as i64) } else { at as i64 });
                        assert_eq!((b.left(), b.is_empty()), (left.sum(), next == 3));
                    }
                }
            }
        }
    }

    #[test]
    fn a_queue_that_nobody_serves_does_not_grow() {
        let mut q = Queue::default();
        // One waits all the time, others come and go.
        q.push(Lane::Client, 3);
        // Miri takes its time.
        for i in 0..if cfg!(miri) { 3_000 } else { 100_000 } {
            let token = 5 + 2 * (i % 100);
            q.push(Lane::Upgraded, token);
            q.push(Lane::Http, token - 1);
            q.remove(token);
            q.remove(token - 1);
        }
        assert!(q.lanes.iter().all(|lane| lane.len() < 1000), "{:?}", q.round());
        q.push(Lane::Http, 2);
        let mut round = q.round();
        let all: Vec<_> = std::iter::from_fn(|| q.pop(&mut round)).collect();
        assert_eq!((all.len(), q.is_empty()), (2, true));
    }
}
