//! A client that sends anything over a real connection, cut anywhere, to a
//! core whose Dart side answers in every way there is: no panic, whole
//! records only, each request settled once, and nothing said of a request
//! that is settled. And whoever was accepted is open, or has one end, which
//! comes once the client has left and Dart has settled its requests.
#![no_main]
use daravel_native::core::{BROKEN, Core};
use daravel_native::http::Limits;
use libfuzzer_sys::fuzz_target;
use std::cell::RefCell;
use std::collections::HashSet;
use std::io::{Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::time::Duration;

struct Lab {
    core: Core,
    addr: SocketAddr,
}

thread_local! {
    static LAB: RefCell<Option<Lab>> = const { RefCell::new(None) };
}

fn lab() -> Lab {
    let mut core = Core::new().unwrap();
    let s = Duration::from_secs(5);
    let limits =
        Limits { head_bytes: 2048, head_fields: 10, inline: 100, idle: s, head: s, body: s, connections: 10, stall: s };
    let port = core.listen(([127, 0, 0, 1], 0).into(), false, limits).unwrap();
    Lab { core, addr: ([127, 0, 0, 1], port).into() }
}

fn record(say: &mut Vec<u8>, op: u32, parts: &[&[u8]]) {
    let n: usize = parts.iter().map(|p| p.len()).sum();
    say.extend_from_slice(&op.to_le_bytes());
    say.extend_from_slice(&(n as u32 + 8).to_le_bytes());
    parts.iter().for_each(|p| say.extend_from_slice(p));
}

fn answer(say: &mut Vec<u8>, id: u64, flags: u16, body: &[u8]) {
    let (status, zero, n) = (200u16.to_le_bytes(), [0; 4], (body.len() as u32).to_le_bytes());
    let length = (body.len() as u64).to_le_bytes();
    record(say, 1, &[&id.to_le_bytes(), &status, &flags.to_le_bytes(), &zero, &length, &n, &zero, body]);
}

fn part(say: &mut Vec<u8>, id: u64, flags: u32, body: &[u8]) {
    record(say, 2, &[&id.to_le_bytes(), &flags.to_le_bytes(), &(body.len() as u32).to_le_bytes(), body]);
}

/// Reads what a turn gave to Dart, and says what Dart does with it. `open` are
/// the requests that it works on.
fn hear(from: &[u8], seed: u8, open: &mut HashSet<u64>, say: &mut Vec<u8>) {
    // Settled just now, which the core has not heard: only of these may it have
    // said more.
    let mut settled = HashSet::new();
    let mut at = 0;
    while at < from.len() {
        let word = |i: usize| u32::from_le_bytes(from[at + i..at + i + 4].try_into().unwrap());
        let (kind, len) = (word(0), word(4) as usize);
        assert!(len >= 16 && len % 8 == 0 && at + len <= from.len());
        let id = u64::from_le_bytes(from[at + 8..at + 16].try_into().unwrap());
        match kind {
            1 => {
                assert!(open.insert(id));
                if word(52) != 0 && seed & 1 == 0 {
                    record(say, 11, &[&id.to_le_bytes(), &[0; 4]]);
                }
                if react(say, id, seed.wrapping_add((id >> 32) as u8)) {
                    settled.extend(open.take(&id));
                }
            }
            2 => {
                assert!(open.contains(&id) || settled.contains(&id), "a body for a settled request");
                let took = word(20).to_le_bytes();
                record(say, 11, &[&id.to_le_bytes(), &took]);
                if word(16) != 0 && open.remove(&id) {
                    react(say, id, (id >> 32) as u8 % 5);
                    settled.insert(id);
                }
            }
            3 => assert!(open.remove(&id) || settled.contains(&id), "the client of a settled request is gone"),
            8 => {}
            _ => panic!("record {kind}"),
        }
        at += len;
    }
}

/// What Dart does with a request of these last bits of its number.
fn react(say: &mut Vec<u8>, id: u64, how: u8) -> bool {
    match how % 6 {
        0 => answer(say, id, 0, b"hello"),
        1 => answer(say, id, 1, b"bye"),
        2 => {
            answer(say, id, 6, b"");
            part(say, id, 2, b"one");
            part(say, id, 1, b"two");
        }
        3 => record(say, 3, &[&id.to_le_bytes()]),
        4 => answer(say, id, 2, b""),
        // Later: when its body ended.
        _ => return false,
    }
    true
}

fuzz_target!(|b: &[u8]| {
    let [seed, cut, bytes @ ..] = b else { return };
    LAB.with_borrow_mut(|slot| {
        let l = slot.get_or_insert_with(lab);
        let mut c = TcpStream::connect(l.addr).unwrap();
        c.set_nonblocking(true).unwrap();
        let (mut say, mut to) = (Vec::new(), vec![0; 1 << 16]);
        let mut open = HashSet::new();
        let mut turn = |say: &mut Vec<u8>, open: &mut HashSet<u64>, wait| {
            let n = l.core.turn(&std::mem::take(say), &mut to, wait);
            assert!(n != BROKEN && n >= 0);
            let (census, stay) = (l.core.census(), l.core.open_connections());
            assert_eq!(census[0], stay as u64 + census[1..].iter().sum::<u64>());
            hear(&to[..n as usize], *seed, open, say);
            stay
        };
        let mut parts = bytes.chunks((*cut as usize * 7).max(1) + 1);
        let mut quiet = 0;
        let mut client = Some(());
        while quiet < 3 {
            match parts.next() {
                // What it does not take is lost: one more way to cut.
                Some(p) => {
                    let _ = c.write(p);
                    quiet = 0;
                }
                None if client.take().is_some() => c.shutdown(std::net::Shutdown::Write).unwrap_or(()),
                None => quiet += 1,
            }
            // What was written on this machine is there at once, and a turn that
            // has nothing to say waits a whole millisecond, however little it is
            // given: only the last does, for what comes late.
            let wait = if quiet == 3 { Duration::from_millis(1) } else { Duration::ZERO };
            turn(&mut say, &mut open, wait);
        }
        let mut here = Some(c);
        // Dart settles every request, also one that came behind another and
        // has its turn only now: one that nobody answers would keep its place,
        // and after ten of them the core takes nobody in.
        for turns in 0u64.. {
            open.drain().for_each(|id| _ = react(&mut say, id, *seed % 5));
            let stay = turn(&mut say, &mut open, Duration::from_millis((turns / 4).min(1)));
            if let Some(mut c) = here.take() {
                let _ = c.read(&mut [0; 1 << 16]);
            } else if stay == 0 {
                break;
            }
            // Less than the deadline that would end them too.
            assert!(turns < 500, "{stay} stay, and nobody is there");
        }
    });
});
