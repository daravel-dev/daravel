//! Plain sockets for the clients written in Dart (databases): bytes out,
//! bytes in, on the core's poll. What the bytes mean is Dart's business.
use std::collections::HashMap;
use std::io::{ErrorKind, Read};
use std::net::{IpAddr, SocketAddr};
use std::time::{Duration, Instant};

use mio::net::TcpStream;
use mio::{Interest, Registry, Token};

use crate::core::{Batch, SCRATCH, put32, put64, send};
use crate::wire::Reader;

/// Records for Dart: a connect ended (u64 id, u32 error, u16 local port),
/// bytes came (u64 id, u32 length, u32 0, bytes), and the end (u64 id, u32
/// error; 0 when the peer closed). Errors are the system's numbers.
const OPENED: u32 = 4;
const DATA: u32 = 5;
const CLOSED: u32 = 6;

const TIMED_OUT: u32 = if cfg!(target_os = "macos") { 60 } else { 110 };

struct Pipe {
    sock: TcpStream,
    id: u64,
    out: Vec<u8>,
    sent: usize,
    /// Until when the connect may take.
    connecting: Option<Instant>,
    /// Dart reads nothing for now; what there is stays in the kernel.
    paused: bool,
    unread: bool,
}

#[derive(Default)]
pub(crate) struct Pipes {
    list: Vec<Option<Pipe>>,
    by_id: HashMap<u64, usize>,
    scratch: Vec<u8>,
}

impl Pipes {
    /// The tokens of these sockets are `3 * k + 4`.
    pub fn token(k: usize) -> Token {
        Token(3 * k + 4)
    }

    /// u64 id, u32 milliseconds, u16 port, u8 length of the address, u8 0,
    /// the address.
    pub fn connect(&mut self, rec: &[u8], registry: &Registry, batch: &mut Batch, now: Instant) -> Option<()> {
        let mut r = Reader::new(rec);
        let id = r.u64()?;
        let ms = r.u32()?;
        let port = r.u16()?;
        let n = r.u8()? as usize;
        r.u8()?;
        let ip: IpAddr = match r.take(n)? {
            b if n == 4 => <[u8; 4]>::try_from(b).ok()?.into(),
            b => <[u8; 16]>::try_from(b).ok()?.into(),
        };
        if self.by_id.contains_key(&id) {
            return None;
        }
        let k = self.list.iter().position(Option::is_none).unwrap_or_else(|| {
            self.list.push(None);
            self.list.len() - 1
        });
        let made = TcpStream::connect(SocketAddr::new(ip, port)).and_then(|mut sock| {
            registry.register(&mut sock, Self::token(k), Interest::READABLE | Interest::WRITABLE)?;
            Ok(sock)
        });
        match made {
            Ok(sock) => {
                self.by_id.insert(id, k);
                self.list[k] = Some(Pipe {
                    sock,
                    id,
                    out: Vec::new(),
                    sent: 0,
                    connecting: Some(now + Duration::from_millis(ms as u64)),
                    paused: false,
                    unread: false,
                });
            }
            Err(e) => told(batch, OPENED, id, code(&e)),
        }
        Some(())
    }

    /// Bytes for a socket; one that is gone has told Dart, or will.
    pub fn write(&mut self, rec: &[u8]) -> Option<()> {
        let mut r = Reader::new(rec);
        let id = r.u64()?;
        let n = r.u32()? as usize;
        r.u32()?;
        let b = r.take(n)?;
        if let Some(p) = self.by_id.get(&id).and_then(|k| self.list[*k].as_mut()) {
            if p.connecting.is_some() {
                p.out.extend_from_slice(b);
            } else {
                send(&mut p.sock, &mut p.out, &mut p.sent, &[b]);
            }
        }
        Some(())
    }

    /// Dart closed it and wants to hear nothing more.
    pub fn close(&mut self, id: u64) {
        if let Some(k) = self.by_id.remove(&id) {
            self.list[k] = None;
        }
    }

    pub fn pause(&mut self, id: u64, paused: bool, batch: &mut Batch) {
        let Some(&k) = self.by_id.get(&id) else { return };
        if let Some(p) = self.list[k].as_mut() {
            p.paused = paused;
            if !paused && std::mem::take(&mut p.unread) {
                self.readable(k, true, batch);
            }
        }
    }

    pub fn event(&mut self, k: usize, e: &mio::event::Event, batch: &mut Batch) {
        let Some(p) = self.list.get_mut(k).and_then(Option::as_mut) else { return };
        if p.connecting.is_some() {
            let failed = match p.sock.take_error() {
                Ok(Some(e)) => Some(code(&e)),
                Err(e) => Some(code(&e)),
                Ok(None) => match p.sock.peer_addr() {
                    Ok(_) => None,
                    // Not there yet.
                    Err(e) if e.kind() == ErrorKind::NotConnected && !e_is_end(&e) => return,
                    Err(e) => Some(code(&e)),
                },
            };
            if let Some(error) = failed {
                return self.lost(k, OPENED, error, batch);
            }
            p.connecting = None;
            let _ = p.sock.set_nodelay(true);
            let port = p.sock.local_addr().map_or(0, |a| a.port());
            let at = batch.begin(OPENED, 24);
            put64(&mut batch.b, at + 8, p.id);
            batch.b[at + 20..at + 22].copy_from_slice(&port.to_le_bytes());
            batch.end(at);
        }
        if e.is_writable() {
            send(&mut p.sock, &mut p.out, &mut p.sent, &[]);
        }
        if e.is_readable() || e.is_read_closed() || e.is_error() {
            self.readable(k, e.is_read_closed() || e.is_error(), batch);
        }
    }

    fn readable(&mut self, k: usize, closed: bool, batch: &mut Batch) {
        let Some(p) = self.list.get_mut(k).and_then(Option::as_mut) else { return };
        if p.paused {
            p.unread = true;
            return;
        }
        let mut total = 0;
        self.scratch.resize(SCRATCH, 0);
        loop {
            match p.sock.read(&mut self.scratch) {
                Ok(0) => return self.lost(k, CLOSED, 0, batch),
                Ok(n) => {
                    let at = batch.begin(DATA, 24);
                    put64(&mut batch.b, at + 8, p.id);
                    put32(&mut batch.b, at + 16, n as u32);
                    batch.b.extend_from_slice(&self.scratch[..n]);
                    batch.end(at);
                    total += n;
                    // One read that did not fill the room saw all there was.
                    if cfg!(unix) && !closed && n < SCRATCH {
                        return;
                    }
                    // A large result goes over in parts, others in between.
                    if total >= 16 * SCRATCH {
                        p.unread = true;
                        return;
                    }
                }
                Err(e) if e.kind() == ErrorKind::Interrupted => {}
                Err(e) if e.kind() == ErrorKind::WouldBlock => return,
                Err(e) => return self.lost(k, CLOSED, code(&e), batch),
            }
        }
    }

    /// Goes on with what [readable] left.
    pub fn resume(&mut self, batch: &mut Batch) {
        for k in 0..self.list.len() {
            if let Some(p) = self.list[k].as_mut()
                && !p.paused
                && std::mem::take(&mut p.unread)
            {
                self.readable(k, true, batch);
            }
        }
    }

    fn lost(&mut self, k: usize, kind: u32, error: u32, batch: &mut Batch) {
        if let Some(p) = self.list[k].take() {
            self.by_id.remove(&p.id);
            told(batch, kind, p.id, error);
        }
    }

    pub fn tick(&mut self, now: Instant, batch: &mut Batch) {
        for k in 0..self.list.len() {
            if self.list[k].as_ref().is_some_and(|p| p.connecting.is_some_and(|d| d <= now)) {
                self.lost(k, OPENED, TIMED_OUT, batch);
            }
        }
    }

    /// Whether a deadline can pass while nothing arrives.
    pub fn ticks(&self) -> bool {
        self.list.iter().flatten().any(|p| p.connecting.is_some())
    }

    pub fn unread(&self) -> bool {
        self.list.iter().flatten().any(|p| p.unread && !p.paused)
    }
}

fn e_is_end(e: &std::io::Error) -> bool {
    e.raw_os_error() == Some(22)
}

fn code(e: &std::io::Error) -> u32 {
    e.raw_os_error().map_or(5, |n| n.unsigned_abs().max(1))
}

fn told(batch: &mut Batch, kind: u32, id: u64, error: u32) {
    let at = batch.begin(kind, 24);
    put64(&mut batch.b, at + 8, id);
    put32(&mut batch.b, at + 16, error);
    batch.end(at);
}
