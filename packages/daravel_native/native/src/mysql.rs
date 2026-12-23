//! The MySQL client protocol, without a socket: bytes in, [Event]s out.
//!
//! Not here yet: TLS, the password over RSA (a server that has not cached
//! the password asks for it), packets of 16 MB and more, LOAD DATA.
use std::collections::VecDeque;

use sha2::{Digest, Sha256};

use crate::rows::{DbError, Event, Rows};
use crate::wire::{Param, Reader, param};

const PROTOCOL_41: u32 = 1 << 9;
const TRANSACTIONS: u32 = 1 << 13;
const SECURE_CONNECTION: u32 = 1 << 15;
const PLUGIN_AUTH: u32 = 1 << 19;
const CONNECT_WITH_DB: u32 = 1 << 3;
const LONG_PASSWORD: u32 = 1;
const LONG_FLAG: u32 = 4;
const DEPRECATE_EOF: u32 = 1 << 24;
/// No MULTI_STATEMENTS: a second statement in a text is an error.
const CAPS: u32 = PROTOCOL_41
    | TRANSACTIONS
    | SECURE_CONNECTION
    | PLUGIN_AUTH
    | CONNECT_WITH_DB
    | LONG_PASSWORD
    | LONG_FLAG
    | DEPRECATE_EOF;
const PLUGIN: &[u8] = b"caching_sha2_password";
const BIG: usize = 0xff_ffff;
/// More columns than MySQL allows in a result.
const MAX_COLUMNS: u64 = 4096;

pub struct Login {
    pub user: String,
    pub password: String,
    pub database: String,
}

enum Phase {
    Greeting,
    Auth,
    /// Statements that set the session up: answers still to come.
    Setup(u32),
    Ready,
}

#[derive(Clone, Copy)]
pub enum What {
    Text,
    Binary,
    Prepare,
}

struct Reply {
    tag: u64,
    what: What,
    at: At,
    rows: Rows,
    types: Vec<u8>,
}

enum At {
    First,
    Columns(u32),
    Rows,
    /// The definitions after a prepare that nobody reads: how many.
    Skip {
        left: u32,
        id: u32,
    },
}

pub struct Session {
    login: Login,
    phase: Phase,
    replies: VecDeque<Reply>,
}

fn packet(seq: u8, body: &[u8]) -> Vec<u8> {
    let mut v = Vec::with_capacity(body.len() + 4);
    head(&mut v, body.len(), seq);
    v.extend_from_slice(body);
    v
}

fn head(v: &mut Vec<u8>, len: usize, seq: u8) {
    v.extend_from_slice(&(len as u32).to_le_bytes()[..3]);
    v.push(seq);
}

/// A length-encoded integer; `Some(None)` is NULL.
fn lenenc(r: &mut Reader) -> Option<Option<u64>> {
    Some(match r.u8()? {
        n @ 0..=250 => Some(n as u64),
        0xfb => None,
        0xfc => Some(r.u16()? as u64),
        0xfd => {
            let b = r.take(3)?;
            Some(b[0] as u64 | (b[1] as u64) << 8 | (b[2] as u64) << 16)
        }
        0xfe => Some(r.u64()?),
        0xff => return None,
    })
}

fn lenenc_bytes<'a>(r: &mut Reader<'a>) -> Option<&'a [u8]> {
    let n = lenenc(r)??;
    r.take(usize::try_from(n).ok()?)
}

fn scramble(password: &[u8], salt: &[u8]) -> Vec<u8> {
    if password.is_empty() {
        return Vec::new();
    }
    let one = Sha256::digest(password);
    let mut h = Sha256::new();
    h.update(Sha256::digest(one));
    h.update(salt);
    let two = h.finalize();
    one.iter().zip(two.iter()).map(|(a, b)| a ^ b).collect()
}

fn error(p: &[u8]) -> DbError {
    let mut r = Reader::new(p);
    r.u8();
    let code = r.u16().unwrap_or(0) as u32;
    let rest = r.rest();
    let (state, message) = match rest {
        [b'#', a, b, c, d, e, m @ ..] => ([*a, *b, *c, *d, *e], m),
        m => (*b"HY000", m),
    };
    DbError { code, sqlstate: state, message: message.to_vec(), server: true }
}

impl Session {
    pub fn new(login: Login) -> Self {
        Session { login, phase: Phase::Greeting, replies: VecDeque::new() }
    }

    pub fn is_ready(&self) -> bool {
        matches!(self.phase, Phase::Ready)
    }

    /// The tags of the statements that wait for an answer.
    pub fn waiting(&mut self) -> impl Iterator<Item = u64> + '_ {
        self.replies.drain(..).filter(|r| !matches!(r.what, What::Prepare)).map(|r| r.tag)
    }

    fn expect(&mut self, tag: u64, what: What) {
        self.replies.push_back(Reply { tag, what, at: At::First, rows: Rows::default(), types: Vec::new() });
    }

    /// COM_QUERY.
    pub fn query(&mut self, tag: u64, sql: &[u8], out: &mut Vec<u8>) -> Result<(), DbError> {
        if sql.len() + 1 >= BIG {
            return Err(DbError::client("the statement is larger than 16 MB"));
        }
        head(out, sql.len() + 1, 0);
        out.push(3);
        out.extend_from_slice(sql);
        self.expect(tag, What::Text);
        Ok(())
    }

    /// COM_STMT_PREPARE; answered by [Event::Prepared] with `slot`, or by an
    /// error for the tag `slot`.
    pub fn prepare(&mut self, slot: u64, sql: &[u8], out: &mut Vec<u8>) -> Result<(), DbError> {
        if sql.len() + 1 >= BIG {
            return Err(DbError::client("the statement is larger than 16 MB"));
        }
        head(out, sql.len() + 1, 0);
        out.push(0x16);
        out.extend_from_slice(sql);
        self.expect(slot, What::Prepare);
        Ok(())
    }

    /// COM_STMT_EXECUTE with `params` as Dart wrote them ([param]).
    pub fn execute(
        &mut self,
        tag: u64,
        id: u32,
        count: usize,
        params: &[u8],
        out: &mut Vec<u8>,
    ) -> Result<(), DbError> {
        let start = out.len();
        head(out, 0, 0);
        out.push(0x17);
        out.extend_from_slice(&id.to_le_bytes());
        out.extend_from_slice(&[0, 1, 0, 0, 0]);
        if count > 0 {
            let nulls = out.len();
            out.resize(nulls + count.div_ceil(8), 0);
            out.push(1);
            let types = out.len();
            out.resize(types + 2 * count, 0);
            let mut r = Reader::new(params);
            for i in 0..count {
                let Some(p) = param(&mut r) else {
                    out.truncate(start);
                    return Err(DbError::client("a broken parameter record"));
                };
                out[types + 2 * i] = match p {
                    Param::Null => {
                        out[nulls + i / 8] |= 1 << (i % 8);
                        6
                    }
                    Param::Int(v) => {
                        out.extend_from_slice(&v.to_le_bytes());
                        8
                    }
                    Param::Double(v) => {
                        out.extend_from_slice(&v.to_le_bytes());
                        5
                    }
                    Param::Text(b) | Param::Bytes(b) => {
                        let n = b.len();
                        if n < 251 {
                            out.push(n as u8);
                        } else if n < 1 << 16 {
                            out.push(0xfc);
                            out.extend_from_slice(&(n as u16).to_le_bytes());
                        } else {
                            out.push(0xfe);
                            out.extend_from_slice(&(n as u64).to_le_bytes());
                        }
                        out.extend_from_slice(b);
                        if matches!(p, Param::Text(_)) { 253 } else { 252 }
                    }
                };
            }
        }
        let len = out.len() - start - 4;
        if len >= BIG {
            out.truncate(start);
            return Err(DbError::client("the parameters are larger than 16 MB"));
        }
        out[start..start + 3].copy_from_slice(&(len as u32).to_le_bytes()[..3]);
        self.expect(tag, What::Binary);
        Ok(())
    }

    /// COM_STMT_CLOSE, which has no answer.
    pub fn close_statement(id: u32, out: &mut Vec<u8>) {
        head(out, 5, 0);
        out.push(0x19);
        out.extend_from_slice(&id.to_le_bytes());
    }

    /// Reads whole packets from `b`; how many bytes were used. An `Err` ends
    /// the connection: the peer does not speak the protocol, or refused the
    /// login.
    pub fn feed(&mut self, b: &[u8], ev: &mut Vec<Event>) -> Result<usize, DbError> {
        let mut at = 0;
        while let Some(h) = b.get(at..at + 4) {
            let len = h[0] as usize | (h[1] as usize) << 8 | (h[2] as usize) << 16;
            if len == BIG {
                return Err(DbError::client("a packet of 16 MB or more is not supported yet"));
            }
            let Some(p) = b.get(at + 4..at + 4 + len) else { break };
            self.packet(h[3], p, ev)?;
            at += 4 + len;
        }
        Ok(at)
    }

    fn packet(&mut self, seq: u8, p: &[u8], ev: &mut Vec<Event>) -> Result<(), DbError> {
        let broken = || DbError::client("the server sent a broken packet");
        match self.phase {
            Phase::Greeting => {
                if p.first() == Some(&0xff) {
                    return Err(error(p));
                }
                let answer = self.greeting(p).ok_or_else(broken)?;
                ev.push(Event::Send(packet(seq.wrapping_add(1), &answer)));
                self.phase = Phase::Auth;
                Ok(())
            }
            Phase::Auth => match p.first().ok_or_else(broken)? {
                0 => {
                    let mut out = Vec::new();
                    self.query(0, b"set time_zone='+00:00'", &mut out)?;
                    ev.push(Event::Send(out));
                    self.phase = Phase::Setup(1);
                    Ok(())
                }
                1 if p.get(1) == Some(&3) => Ok(()),
                1 => Err(DbError::client("the server asks for the whole password, which needs TLS; not supported yet")),
                0xfe => {
                    let mut r = Reader::new(&p[1..]);
                    let plugin = r.cstr().ok_or_else(broken)?;
                    if plugin != PLUGIN {
                        return Err(DbError::client(format!(
                            "the login method {} is not supported",
                            String::from_utf8_lossy(plugin)
                        )));
                    }
                    let salt = r.rest();
                    let salt = salt.strip_suffix(&[0]).unwrap_or(salt);
                    let a = scramble(self.login.password.as_bytes(), salt);
                    ev.push(Event::Send(packet(seq.wrapping_add(1), &a)));
                    Ok(())
                }
                0xff => Err(error(p)),
                _ => Err(broken()),
            },
            Phase::Setup(left) => {
                let mut inner = Vec::new();
                self.reply(p, &mut inner)?;
                for e in inner {
                    if let Event::Done { outcome, .. } = e {
                        outcome?;
                        self.phase = if left == 1 { Phase::Ready } else { Phase::Setup(left - 1) };
                        if left == 1 {
                            ev.push(Event::Ready);
                        }
                    }
                }
                Ok(())
            }
            Phase::Ready => self.reply(p, ev),
        }
    }

    fn greeting(&self, p: &[u8]) -> Option<Vec<u8>> {
        let mut r = Reader::new(p);
        if r.u8()? != 10 {
            return None;
        }
        r.cstr()?;
        r.u32()?;
        let mut salt = r.take(8)?.to_vec();
        r.u8()?;
        let low = r.u16()? as u32;
        r.u8()?;
        r.u16()?;
        let caps = low | (r.u16()? as u32) << 16;
        if caps & CAPS != CAPS {
            return None;
        }
        let len = r.u8()? as usize;
        r.take(10)?;
        let more = r.take(len.saturating_sub(8).max(13))?;
        salt.extend_from_slice(more.strip_suffix(&[0]).unwrap_or(more));
        let l = &self.login;
        let mut v = Vec::with_capacity(160);
        v.extend_from_slice(&CAPS.to_le_bytes());
        v.extend_from_slice(&(BIG as u32).to_le_bytes());
        v.push(45); // utf8mb4
        v.extend_from_slice(&[0; 23]);
        v.extend_from_slice(l.user.as_bytes());
        v.push(0);
        let a = scramble(l.password.as_bytes(), &salt);
        v.push(a.len() as u8);
        v.extend_from_slice(&a);
        v.extend_from_slice(l.database.as_bytes());
        v.push(0);
        v.extend_from_slice(PLUGIN);
        v.push(0);
        Some(v)
    }

    fn reply(&mut self, p: &[u8], ev: &mut Vec<Event>) -> Result<(), DbError> {
        let broken = || DbError::client("the server sent a broken packet");
        let Some(r) = self.replies.front_mut() else {
            // Such as the reason why the server ends the connection.
            return Err(if p.first() == Some(&0xff) { error(p) } else { broken() });
        };
        let first = *p.first().ok_or_else(broken)?;
        let done = match r.at {
            At::First if first == 0xff => Some(Err(error(p))),
            At::First => match r.what {
                What::Prepare => {
                    let mut q = Reader::new(&p[1..]);
                    let id = q.u32().ok_or_else(broken)?;
                    let columns = q.u16().ok_or_else(broken)? as u32;
                    let params = q.u16().ok_or_else(broken)? as u32;
                    let left = columns + params;
                    if left > 0 {
                        r.at = At::Skip { left, id };
                        return Ok(());
                    }
                    let slot = r.tag;
                    self.replies.pop_front();
                    ev.push(Event::Prepared { slot, id });
                    return Ok(());
                }
                _ if first == 0 => {
                    let mut q = Reader::new(&p[1..]);
                    r.rows.affected = lenenc(&mut q).flatten().ok_or_else(broken)?;
                    r.rows.insert_id = lenenc(&mut q).flatten().ok_or_else(broken)?;
                    Some(Ok(()))
                }
                _ => {
                    // 0xfb asks for a local file: never answered.
                    let n = lenenc(&mut Reader::new(p)).flatten().ok_or_else(broken)?;
                    if n == 0 || n > MAX_COLUMNS {
                        return Err(broken());
                    }
                    r.rows.cols = n as u32;
                    r.rows.defs.push(matches!(r.what, What::Binary) as u8);
                    r.at = At::Columns(n as u32);
                    return Ok(());
                }
            },
            At::Skip { left, id } => {
                if left > 1 {
                    r.at = At::Skip { left: left - 1, id };
                } else {
                    let slot = r.tag;
                    self.replies.pop_front();
                    ev.push(Event::Prepared { slot, id });
                }
                return Ok(());
            }
            At::Columns(left) => {
                let ty = column(p, &mut r.rows.defs).ok_or_else(broken)?;
                r.types.push(ty);
                r.at = if left > 1 { At::Columns(left - 1) } else { At::Rows };
                return Ok(());
            }
            At::Rows if first == 0xff => Some(Err(error(p))),
            // The OK packet that ends the rows. A row starts with 0xfe only
            // when its first cell is 16 MB or larger, which no packet this
            // client takes can hold.
            At::Rows if first == 0xfe => Some(Ok(())),
            At::Rows => {
                let rows = &mut r.rows;
                let base = rows.room(p.len()).map_err(DbError::client)?;
                let ok = match r.what {
                    What::Binary => binary_row(p, base, &r.types, rows),
                    _ => text_row(p, base, r.types.len(), rows),
                };
                ok.ok_or_else(broken)?;
                rows.bytes.extend_from_slice(p);
                rows.rows += 1;
                return Ok(());
            }
        };
        if let (Some(done), Some(r)) = (done, self.replies.pop_front()) {
            ev.push(Event::Done { tag: r.tag, outcome: done.map(|_| r.rows) });
        }
        Ok(())
    }
}

/// Adds the definition of a column to `defs` and gives its type.
fn column(p: &[u8], defs: &mut Vec<u8>) -> Option<u8> {
    let mut r = Reader::new(p);
    for _ in 0..4 {
        lenenc_bytes(&mut r)?;
    }
    let name = lenenc_bytes(&mut r)?;
    lenenc_bytes(&mut r)?;
    r.u8()?;
    let charset = r.u16()?;
    let length = r.u32()?;
    let ty = r.u8()?;
    let flags = r.u16()?;
    let decimals = r.u8()?;
    defs.extend_from_slice(&u16::try_from(name.len()).ok()?.to_le_bytes());
    defs.extend_from_slice(name);
    defs.push(ty);
    defs.push(decimals);
    defs.extend_from_slice(&flags.to_le_bytes());
    defs.extend_from_slice(&charset.to_le_bytes());
    defs.extend_from_slice(&length.to_le_bytes());
    Some(ty)
}

fn text_row(p: &[u8], base: i32, cols: usize, rows: &mut Rows) -> Option<()> {
    let mut r = Reader::new(p);
    for _ in 0..cols {
        match lenenc(&mut r)? {
            None => rows.null(),
            Some(n) => {
                let s = r.at;
                r.take(usize::try_from(n).ok()?)?;
                rows.cell(base + s as i32, base + r.at as i32);
            }
        }
    }
    (r.left() == 0).then_some(())
}

fn binary_row(p: &[u8], base: i32, types: &[u8], rows: &mut Rows) -> Option<()> {
    let mut r = Reader::new(p);
    if r.u8()? != 0 {
        return None;
    }
    let nulls = r.take((types.len() + 9) / 8)?;
    for (i, ty) in types.iter().enumerate() {
        if nulls[(i + 2) / 8] & (1 << ((i + 2) % 8)) != 0 {
            rows.null();
            continue;
        }
        let n = match ty {
            1 => 1,
            2 | 13 => 2,
            3 | 4 | 9 => 4,
            5 | 8 => 8,
            7 | 10 | 11 | 12 => r.u8()? as usize,
            6 => 0,
            _ => usize::try_from(lenenc(&mut r)??).ok()?,
        };
        let s = r.at;
        r.take(n)?;
        rows.cell(base + s as i32, base + r.at as i32);
    }
    (r.left() == 0).then_some(())
}
