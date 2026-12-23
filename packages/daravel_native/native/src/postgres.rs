//! The PostgreSQL client protocol, without a socket: bytes in, [Event]s out.
//!
//! Every statement is one exchange: Parse, Bind, Describe, Execute, Sync. By
//! default under the unnamed statement, as the Dart driver does, which is
//! what PgBouncer in transaction mode needs; `cached` keeps named statements
//! per connection instead.
//!
//! Not here yet: TLS, channel binding, md5, COPY, notices, LISTEN.
use std::collections::{HashMap, VecDeque};

use base64::Engine;
use base64::engine::general_purpose::STANDARD as B64;
use hmac::{Hmac, Mac};
use sha2::{Digest, Sha256};

use crate::rows::{DbError, Event, Rows};
use crate::wire::{Param, Reader, param};

/// The largest message that is taken.
const MAX_MESSAGE: usize = 1 << 30;
/// The most rounds of the password hash a server may ask for: it is work
/// the isolate waits for. PostgreSQL's default is 4096.
const MAX_ITERATIONS: u32 = 100_000;
/// Named statements kept per connection.
const MAX_STATEMENTS: usize = 256;

pub struct Login {
    pub user: String,
    pub password: String,
    pub database: String,
    pub nonce: String,
}

enum Phase {
    Start,
    /// The client's first message without its header, and the nonce.
    Sasl(String),
    /// The signature the server has to prove it knows the password with.
    Verify(Vec<u8>),
    Verified,
    Ready,
}

struct Known {
    name: u32,
    cols: u32,
    defs: Vec<u8>,
}

struct Reply {
    tag: u64,
    rows: Rows,
    failed: Option<DbError>,
    /// The text to remember the columns under.
    learn: Option<(Vec<u8>, u32)>,
}

pub struct Session {
    login: Login,
    phase: Phase,
    replies: VecDeque<Reply>,
    cached: bool,
    known: HashMap<Vec<u8>, Known>,
    next: u32,
}

fn message(out: &mut Vec<u8>, ty: u8, body: impl FnOnce(&mut Vec<u8>)) {
    out.push(ty);
    let at = out.len();
    out.extend_from_slice(&[0; 4]);
    body(out);
    let n = (out.len() - at) as u32;
    out[at..at + 4].copy_from_slice(&n.to_be_bytes());
}

fn mac(key: &[u8], data: &[u8]) -> [u8; 32] {
    let mut m = <Hmac<Sha256> as Mac>::new_from_slice(key).expect("HMAC takes a key of any length");
    m.update(data);
    m.finalize().into_bytes().into()
}

fn error(p: &[u8]) -> DbError {
    let mut e = DbError { code: 0, sqlstate: *b"XX000", message: Vec::new(), server: true };
    let mut r = Reader::new(p);
    while let Some(field) = r.u8().filter(|f| *f != 0) {
        let Some(v) = r.cstr() else { break };
        match field {
            b'C' if v.len() == 5 => e.sqlstate.copy_from_slice(v),
            b'M' => e.message = v.to_vec(),
            _ => {}
        }
    }
    e
}

impl Session {
    pub fn new(login: Login, cached: bool) -> Self {
        Session { login, phase: Phase::Start, replies: VecDeque::new(), cached, known: HashMap::new(), next: 0 }
    }

    /// The first bytes the client sends.
    pub fn startup(&self) -> Vec<u8> {
        let mut v = vec![0, 0, 0, 0, 0, 3, 0, 0];
        for s in
            ["user", &self.login.user, "database", &self.login.database, "client_encoding", "UTF8", "TimeZone", "UTC"]
        {
            v.extend_from_slice(s.as_bytes());
            v.push(0);
        }
        v.push(0);
        let n = (v.len() as u32).to_be_bytes();
        v[..4].copy_from_slice(&n);
        v
    }

    pub fn is_ready(&self) -> bool {
        matches!(self.phase, Phase::Ready)
    }

    pub fn waiting(&mut self) -> impl Iterator<Item = u64> + '_ {
        self.replies.drain(..).map(|r| r.tag)
    }

    pub fn query(
        &mut self,
        tag: u64,
        sql: &[u8],
        count: usize,
        params: &[u8],
        out: &mut Vec<u8>,
    ) -> Result<(), DbError> {
        if sql.contains(&0) {
            return Err(DbError::client("the statement holds a NUL byte"));
        }
        if count > 65535 {
            return Err(DbError::client("more than 65535 parameters"));
        }
        let start = out.len();
        let mut rows = Rows::default();
        let mut learn = None;
        let mut name = String::new();
        let mut describe = true;
        let known = if self.cached { self.known.get(sql) } else { None };
        if let Some(k) = known {
            name = format!("d{}", k.name);
            rows.cols = k.cols;
            rows.defs.clone_from(&k.defs);
            describe = false;
        } else {
            if self.cached && self.known.len() < MAX_STATEMENTS {
                self.next += 1;
                name = format!("d{}", self.next);
                learn = Some((sql.to_vec(), self.next));
            }
            message(out, b'P', |v| {
                v.extend_from_slice(name.as_bytes());
                v.push(0);
                v.extend_from_slice(sql);
                v.extend_from_slice(&[0, 0, 0]);
            });
        }
        let mut ok = true;
        message(out, b'B', |v| {
            v.push(0);
            v.extend_from_slice(name.as_bytes());
            v.push(0);
            v.extend_from_slice(&[0, 0]);
            v.extend_from_slice(&(count as u16).to_be_bytes());
            let mut r = Reader::new(params);
            for _ in 0..count {
                let text;
                let b: &[u8] = match param(&mut r) {
                    None => {
                        ok = false;
                        return;
                    }
                    Some(Param::Null) => {
                        v.extend_from_slice(&(-1i32).to_be_bytes());
                        continue;
                    }
                    Some(Param::Int(i)) => {
                        text = i.to_string();
                        text.as_bytes()
                    }
                    Some(Param::Double(d)) => {
                        text = d.to_string();
                        text.as_bytes()
                    }
                    // Text format; bytes are to be written as `\x..` by Dart.
                    Some(Param::Text(b) | Param::Bytes(b)) => b,
                };
                v.extend_from_slice(&(b.len() as u32).to_be_bytes());
                v.extend_from_slice(b);
            }
            v.extend_from_slice(&[0, 1, 0, 1]);
        });
        if !ok || out.len() - start > MAX_MESSAGE {
            out.truncate(start);
            return Err(DbError::client("a broken or too large parameter record"));
        }
        if describe {
            out.extend_from_slice(&[b'D', 0, 0, 0, 6, b'P', 0]);
        }
        out.extend_from_slice(&[b'E', 0, 0, 0, 9, 0, 0, 0, 0, 0, b'S', 0, 0, 0, 4]);
        self.replies.push_back(Reply { tag, rows, failed: None, learn });
        Ok(())
    }

    pub fn feed(&mut self, b: &[u8], ev: &mut Vec<Event>) -> Result<usize, DbError> {
        let mut at = 0;
        while let Some(h) = b.get(at..at + 5) {
            let len = u32::from_be_bytes([h[1], h[2], h[3], h[4]]) as usize;
            if !(4..=MAX_MESSAGE).contains(&len) {
                return Err(DbError::client("the server sent a broken message"));
            }
            let Some(p) = b.get(at + 5..at + 1 + len) else { break };
            self.message(h[0], p, ev)?;
            at += 1 + len;
        }
        Ok(at)
    }

    fn message(&mut self, ty: u8, p: &[u8], ev: &mut Vec<Event>) -> Result<(), DbError> {
        let broken = || DbError::client("the server sent a broken message");
        // Parameter status, notice, notification: nobody asks for them yet.
        if matches!(ty, b'S' | b'N' | b'A') {
            return Ok(());
        }
        if !self.is_ready() {
            return self.login(ty, p, ev);
        }
        let Some(r) = self.replies.front_mut() else {
            return Err(if ty == b'E' { error(p) } else { broken() });
        };
        match ty {
            b'D' => {
                let rows = &mut r.rows;
                let base = rows.room(p.len()).map_err(DbError::client)?;
                data_row(p, base, rows).ok_or_else(broken)?;
                rows.bytes.extend_from_slice(p);
                rows.rows += 1;
            }
            b'T' => {
                // Once and before the rows, whose cells count on it.
                if r.rows.rows > 0 {
                    return Err(broken());
                }
                r.rows.defs.clear();
                r.rows.cols = columns(p, &mut r.rows.defs).ok_or_else(broken)?;
            }
            b'C' => {
                let tag = Reader::new(p).cstr().ok_or_else(broken)?;
                let n = tag.rsplit(|c| *c == b' ').next().unwrap_or_default();
                r.rows.affected = std::str::from_utf8(n).ok().and_then(|n| n.parse().ok()).unwrap_or(0);
            }
            b'E' => r.failed = Some(error(p)),
            b'Z' => {
                if let Some(r) = self.replies.pop_front() {
                    if r.failed.is_none()
                        && let Some((sql, name)) = r.learn
                    {
                        let k = Known { name, cols: r.rows.cols, defs: r.rows.defs.clone() };
                        self.known.insert(sql, k);
                    }
                    let outcome = r.failed.map_or(Ok(r.rows), Err);
                    ev.push(Event::Done { tag: r.tag, outcome });
                }
            }
            // Parse, bind and close complete, no data, empty query.
            b'1' | b'2' | b'3' | b'n' | b'I' => {}
            _ => return Err(broken()),
        }
        Ok(())
    }

    fn login(&mut self, ty: u8, p: &[u8], ev: &mut Vec<Event>) -> Result<(), DbError> {
        let broken = || DbError::client("the server sent a broken message");
        match ty {
            b'E' => return Err(error(p)),
            b'K' => return Ok(()),
            b'Z' if matches!(self.phase, Phase::Verified) => {
                self.phase = Phase::Ready;
                ev.push(Event::Ready);
                return Ok(());
            }
            b'R' => {}
            _ => return Err(broken()),
        }
        let mut r = Reader::new(p);
        match (r.be_u32().ok_or_else(broken)?, &self.phase) {
            (0, Phase::Start | Phase::Verified) => self.phase = Phase::Verified,
            (10, Phase::Start) => {
                if !r.rest().split(|c| *c == 0).any(|m| m == b"SCRAM-SHA-256") {
                    return Err(DbError::client("the server offers no login method this client has"));
                }
                let first = format!("n=,r={}", self.login.nonce);
                let mut v = Vec::new();
                message(&mut v, b'p', |v| {
                    v.extend_from_slice(b"SCRAM-SHA-256\0");
                    v.extend_from_slice(&(first.len() as u32 + 3).to_be_bytes());
                    v.extend_from_slice(b"n,,");
                    v.extend_from_slice(first.as_bytes());
                });
                self.phase = Phase::Sasl(first);
                ev.push(Event::Send(v));
            }
            (11, Phase::Sasl(first)) => {
                let server = std::str::from_utf8(r.rest()).map_err(|_| broken())?;
                let field = |k: &str| server.split(',').find_map(|f| f.strip_prefix(k));
                let nonce = field("r=").ok_or_else(broken)?;
                let salt = B64.decode(field("s=").ok_or_else(broken)?).map_err(|_| broken())?;
                let rounds: u32 = field("i=").and_then(|i| i.parse().ok()).ok_or_else(broken)?;
                if !nonce.starts_with(&self.login.nonce)
                    || nonce.len() == self.login.nonce.len()
                    || !(1..=MAX_ITERATIONS).contains(&rounds)
                {
                    return Err(broken());
                }
                let pw = self.login.password.as_bytes();
                let mut u = mac(pw, &[&salt[..], &[0, 0, 0, 1]].concat());
                let mut salted = u;
                for _ in 1..rounds {
                    u = mac(pw, &u);
                    salted.iter_mut().zip(u).for_each(|(a, b)| *a ^= b);
                }
                let last = format!("c=biws,r={nonce}");
                let auth = format!("{first},{server},{last}");
                let key = mac(&salted, b"Client Key");
                let sig = mac(&Sha256::digest(key), auth.as_bytes());
                let proof: Vec<u8> = key.iter().zip(sig).map(|(a, b)| a ^ b).collect();
                let expected = mac(&mac(&salted, b"Server Key"), auth.as_bytes()).to_vec();
                let mut v = Vec::new();
                message(&mut v, b'p', |v| {
                    v.extend_from_slice(format!("{last},p={}", B64.encode(proof)).as_bytes());
                });
                self.phase = Phase::Verify(expected);
                ev.push(Event::Send(v));
            }
            (12, Phase::Verify(expected)) => {
                let said = r.rest().strip_prefix(b"v=").and_then(|v| B64.decode(v).ok());
                if said.as_ref() != Some(expected) {
                    return Err(DbError::client("the server does not know the password"));
                }
                self.phase = Phase::Verified;
            }
            (3 | 5, _) => {
                return Err(DbError::client("the server asks for a password without SCRAM"));
            }
            _ => return Err(broken()),
        }
        Ok(())
    }
}

fn data_row(p: &[u8], base: i32, rows: &mut Rows) -> Option<()> {
    let mut r = Reader::new(p);
    if r.be_u16()? as u32 != rows.cols {
        return None;
    }
    for _ in 0..rows.cols {
        let n = r.be_u32()?;
        if n == u32::MAX {
            rows.null();
            continue;
        }
        let s = r.at;
        r.take(n as usize)?;
        rows.cell(base + s as i32, base + r.at as i32);
    }
    (r.left() == 0).then_some(())
}

fn columns(p: &[u8], defs: &mut Vec<u8>) -> Option<u32> {
    let mut r = Reader::new(p);
    let n = r.be_u16()?;
    defs.push(2);
    for _ in 0..n {
        let name = r.cstr()?;
        r.be_u32()?;
        r.be_u16()?;
        let oid = r.be_u32()?;
        r.be_u16()?;
        let modifier = r.be_u32()?;
        r.be_u16()?;
        defs.extend_from_slice(&u16::try_from(name.len()).ok()?.to_le_bytes());
        defs.extend_from_slice(name);
        defs.extend_from_slice(&oid.to_le_bytes());
        defs.extend_from_slice(&modifier.to_le_bytes());
    }
    Some(n as u32)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn m(ty: u8, p: &[u8]) -> Vec<u8> {
        let mut v = vec![ty];
        v.extend_from_slice(&(p.len() as u32 + 4).to_be_bytes());
        v.extend_from_slice(p);
        v
    }

    fn described(names: &[&str]) -> Vec<u8> {
        let mut p = (names.len() as u16).to_be_bytes().to_vec();
        for n in names {
            p.extend_from_slice(n.as_bytes());
            p.extend_from_slice(&[0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 20, 0, 8, 0xff, 0xff, 0xff, 0xff, 0, 1]);
        }
        m(b'T', &p)
    }

    /// Found by the fuzzer: the cells of the rows before it no longer
    /// matched the number of columns.
    #[test]
    fn columns_do_not_change_after_the_first_row() {
        let login = Login { user: "u".into(), password: "p".into(), database: "d".into(), nonce: "n".into() };
        let mut s = Session::new(login, false);
        let mut ev = Vec::new();
        let ready = [m(b'R', &[0, 0, 0, 0]), m(b'Z', b"I")].concat();
        s.feed(&ready, &mut ev).unwrap();
        s.query(1, b"select 1", 0, &[], &mut Vec::new()).unwrap();
        let row = m(b'D', &[0, 1, 0xff, 0xff, 0xff, 0xff]);
        let reply = [m(b'1', b""), m(b'2', b""), described(&["a"]), row].concat();
        s.feed(&reply, &mut ev).unwrap();
        assert!(s.feed(&described(&["a", "b"]), &mut ev).is_err());
    }
}
