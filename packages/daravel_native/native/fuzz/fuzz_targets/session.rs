//! A client that sends anything over a real connection, cut anywhere, to a
//! core whose Dart side answers in every way there is: no panic, whole
//! records only, each request settled once, and nothing said of a request
//! that is settled. And whoever was accepted is open, or has one end.
#![no_main]
use daravel_native::core::{BROKEN, Core};
use daravel_native::http::Limits;
use libfuzzer_sys::fuzz_target;
use std::cell::RefCell;
use std::collections::HashMap;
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
        // Requests that Dart works on.
        let mut open: HashMap<u64, ()> = HashMap::new();
        let mut parts = bytes.chunks((*cut as usize * 7).max(1) + 1);
        let mut quiet = 0;
        let mut client = Some(());
        let mut turns = 0u32;
        while quiet < 3 {
            turns += 1;
            match parts.next() {
                // What it does not take is lost: one more way to cut.
                Some(p) => {
                    let _ = c.write(p);
                    quiet = 0;
                }
                None if client.take().is_some() => c.shutdown(std::net::Shutdown::Write).unwrap_or(()),
                None => quiet += 1,
            }
            let n = l.core.turn(&std::mem::take(&mut say), &mut to, Duration::from_micros(200));
            assert!(n != BROKEN && n >= 0);
            let census = l.core.census();
            assert_eq!(census[0], l.core.open_connections() as u64 + census[1..].iter().sum::<u64>());
            let mut at = 0;
            while at < n as usize {
                let word = |i: usize| u32::from_le_bytes(to[at + i..at + i + 4].try_into().unwrap());
                let (kind, len) = (word(0), word(4) as usize);
                assert!(len >= 16 && len % 8 == 0 && at + len <= n as usize);
                let id = u64::from_le_bytes(to[at + 8..at + 16].try_into().unwrap());
                match kind {
                    1 => {
                        assert!(open.insert(id, ()).is_none());
                        if word(52) != 0 && seed & 1 == 0 {
                            record(&mut say, 11, &[&id.to_le_bytes(), &[0; 4]]);
                        }
                        if react(&mut say, id, seed.wrapping_add((id >> 32) as u8)) {
                            open.remove(&id);
                        }
                    }
                    2 => {
                        // Said before this turn's answer reached the core.
                        let took = word(20).to_le_bytes();
                        record(&mut say, 11, &[&id.to_le_bytes(), &took]);
                        if word(16) != 0 && open.remove(&id).is_some() {
                            react(&mut say, id, (id >> 32) as u8 % 5);
                        }
                    }
                    3 => {
                        open.remove(&id);
                    }
                    8 => {}
                    _ => panic!("record {kind}"),
                }
                at += len;
            }
            assert!(turns < 100_000);
        }
        for id in open.into_keys() {
            react(&mut say, id, *seed % 5);
        }
        l.core.turn(&say, &mut to, Duration::ZERO);
        let _ = c.read(&mut to);
        drop(c);
        // The next input finds it empty.
        for _ in 0..50 {
            if l.core.open_connections() == 0 {
                break;
            }
            l.core.turn(&[], &mut to, Duration::from_millis(1));
        }
    });
});
