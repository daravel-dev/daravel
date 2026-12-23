//! What goes over to Dart in one crossing, and the bytes every connection
//! waits to send.
use std::collections::VecDeque;
use std::io::{ErrorKind, IoSlice, Write};
use std::time::Instant;

use mio::Registry;
use mio::net::TcpStream;

/// What the parts of the loop share during a turn.
pub struct Cx<'a> {
    pub registry: &'a Registry,
    pub batch: &'a mut Batch,
    /// A buffer of [SCRATCH] bytes to read into.
    pub scratch: &'a mut Vec<u8>,
    /// What may still be read in this turn, by all together.
    pub budget: &'a mut usize,
    pub now: Instant,
}

pub const SCRATCH: usize = 64 * 1024;
/// What one connection may be read for in a turn before the others have
/// theirs, whatever becomes of the bytes.
pub const SHARE: usize = 4 * SCRATCH;
/// What all connections together may be read for in a turn.
pub const TURN: usize = 32 * SCRATCH;
/// Above this much for Dart, sockets are read no further.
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

/// Bytes the socket has not taken yet.
#[derive(Default)]
pub struct Out {
    b: Vec<u8>,
    sent: usize,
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

    /// Writes what waits and then `parts` (at most 6); keeps what the socket
    /// does not take. A socket that fails is found by its next read.
    pub fn send(&mut self, sock: &mut TcpStream, parts: &[&[u8]]) {
        while self.sent < self.b.len() {
            match sock.write(&self.b[self.sent..]) {
                Ok(n) if n > 0 => self.sent += n,
                Err(e) if e.kind() == ErrorKind::Interrupted => {}
                _ => {
                    // Room for what comes, once half of it is sent.
                    if self.sent > self.b.len() / 2 {
                        self.b.drain(..self.sent);
                        self.sent = 0;
                    }
                    parts.iter().for_each(|p| self.b.extend_from_slice(p));
                    return;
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
        let mut done = 0;
        while done < total {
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
            match sock.write_vectored(&io[..n]) {
                Ok(w) if w > 0 => done += w,
                Err(e) if e.kind() == ErrorKind::Interrupted => {}
                _ => break,
            }
        }
        for p in parts {
            let from = done.min(p.len());
            done -= from;
            self.b.extend_from_slice(&p[from..]);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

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
}
