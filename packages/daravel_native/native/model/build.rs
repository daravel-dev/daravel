//! Takes the core's own sources, with three things changed and nothing else:
//! the system under it (`mio`, `socket2`, the clock) is that of `sim.rs`, its
//! sizes are so small that a few bytes fill them (and one search is counted),
//! and what is private can be looked at (`look/*.rs`, put behind each file).
//! Each change has to find its place exactly as often as it says, or the build
//! fails.
//!
//! `BREAK=<name>` takes a repair out, to see that the model finds the fault.
use std::{env, fs, path::Path};

/// File, what stands there, what stands there now.
const SMALL: &[(&str, &str, &str)] = &[
    ("batch", "pub const SCRATCH: usize = 64 * 1024;", "pub const SCRATCH: usize = 32;"),
    ("batch", "pub const ROUNDS: usize = 4;", "pub const ROUNDS: usize = 2;"),
    ("batch", "pub const TURN: usize = 32 * SCRATCH;", "pub const TURN: usize = 2 * SCRATCH;"),
    ("batch", "pub const BACKLOG: usize = 8 * SCRATCH;", "pub const BACKLOG: usize = 4 * SCRATCH;"),
    // Of the answers here, short ones go in one piece and long ones do not.
    ("batch", "const JOINED: usize = 2048;", "const JOINED: usize = 160;"),
    ("http", "const MAX_AHEAD: usize = 64 * 1024;", "const MAX_AHEAD: usize = 64;"),
    ("http", "const WINDOW: usize = 256 * 1024;", "const WINDOW: usize = 64;"),
    ("http", "const ACCEPTS: usize = 256;", "const ACCEPTS: usize = 1;"),
    ("pipe", "const PARTED: usize = 512 << 10;", "const PARTED: usize = 64;"),
    // No size, but a count: who looks through all that waits for Dart.
    (
        "batch",
        "        let from = std::iter::once(self.taken)",
        "        crate::sim::with(|w| w.searches += 1);\n        let from = std::iter::once(self.taken)",
    ),
];

/// Name, file, the repair, the code without it.
const BREAKS: &[(&str, &str, &str, &str)] = &[
    // Round 2 of the reviews: who left a slot stayed in the queue, and the
    // next one in the slot was read in its name.
    (
        "place",
        "batch",
        "            self.within.remove(&token);\n        }\n    }",
        "            let _ = token;\n        }\n    }",
    ),
    // The same round: a request is answered while bytes wait for their turn,
    // and that turn does not know of them.
    (
        "unread",
        "http",
        "                c.unread = true;\n                cx.queue.push(Lane::Http, Self::token(k).0);",
        "                cx.queue.push(Lane::Http, Self::token(k).0);",
    ),
    // A client that closed its side behind a long answer.
    ("ended", "http", "Rx::Busy(ahead) => is_owed || !ahead.is_empty(),", "Rx::Busy(_) => c.id != 0,"),
    // Two events of one socket in a poll, and a new client between them, in the
    // slot that the first has freed (only with `KQUEUE=1`).
    ("behind", "core", "LISTENER => arrived = true,", "LISTENER => self.http.accept(cx!(self)),"),
    // The end of the core's own side is one of the peer's to it, and a client that
    // still sends is reset with its answer under way (only with `KQUEUE=1`).
    ("own-end", "http", "e.is_write_closed() && !is_ours", "e.is_write_closed()"),
    // A pause that ends does not say that there is more.
    ("pause", "pipe", "if !p.paused && std::mem::take(&mut p.unread) {", "if false && std::mem::take(&mut p.unread) {"),
    // No event says what an upgrade finds.
    ("adopt", "pipe", "        cx.queue.push(Lane::Upgraded, Self::token(k).0);\n", ""),
    // Found by review, and then by the model once it had such clients: half of
    // one leaves in the middle of its body, and its answer is cut.
    ("half", "http", "matches!(c.rx, Rx::Stream(..)) && c.tx != Tx::None", "false"),
    // A socket of this machine: an end is no error, until there is something
    // for the peer; room to write is told of only when asked for; and who left
    // before Dart wrote is found by asking anew.
    (
        "local-end",
        "pipe",
        "let left = e.is_write_closed() && !(p.local && p.out.is_empty());",
        "let left = e.is_write_closed();",
    ),
    ("local-left", "pipe", "let left = e.is_write_closed() && !(p.local && p.out.is_empty());", "let left = false;"),
    // The write that fails says so as well: only without both is it lost.
    ("local-left", "batch", "            self.failed = Some(e);\n", "            let _ = e;\n"),
    ("local-room", "pipe", "if self.local && waits != self.watched {", "if false && waits != self.watched {"),
    // Found by review: a write takes along what waited, the poll is not asked
    // for room any more, and Dart waits for ever for the word that all is sent.
    (
        "along",
        "pipe",
        "                        Self::sent(p, cx.batch);\n                    }",
        "                    }",
    ),
    // The word to one that has closed meanwhile.
    ("tell-closed", "pipe", "        p.tell = false;\n", ""),
    // An end that is said again at the event that it makes itself.
    ("end-again", "pipe", "if p.shut && !std::mem::replace(&mut p.told, true) {", "if p.shut {"),
    // The last words of a peer that left while Dart paused.
    ("words", "pipe", "self.broken && !self.adopted", "false"),
    // Found by review: Dart reads no more while those words wait their turn, and
    // never hears that the peer is gone.
    ("deaf", "pipe", "if p.deaf && p.broken {", "if false {"),
    // One time for what a client sends and for what it takes.
    (
        "times",
        "http",
        "Rx::Stream(decoder, waiting) => {\n",
        "Rx::Stream(decoder, waiting) => {\n                    c.stall = cx.now + limits.body;\n",
    ),
    // A stop that does not know that an upgraded connection has just left.
    (
        "place-of-upgraded",
        "core",
        "                    self.http.upgraded = self.pipes.adopted();\n                    self.http.parting",
        "                    self.http.parting",
    ),
    // Nor of those that only their client's last word keeps, of either kind.
    ("parting", "core", "                    self.http.parting = self.pipes.parting();\n", ""),
    ("said", "http", "        self.parting += self.list", "        let _ = self.list"),
    // Nor by one that is idle, or whose next request is not served.
    ("idle-place", "http", "(is_empty && self.served).then_some(End::Idle)", "None"),
    ("unserved", "http", "            } else if self.waits(k) {", "            } else if false {"),
    // The same with a part of what it sent still unread, by one that left before
    // it asked, and by one that there is no room to read.
    (
        "unserved-unread",
        "http",
        "            } else if self.waits(k) {",
        "            } else if self.waits(k) && self.list[k].as_ref().is_some_and(|c| !c.unread) {",
    ),
    (
        "left",
        "http",
        "                // What it sent may wait to be read.\n                self.read(k, true, cx);\n",
        "",
    ),
    (
        "no-room",
        "http",
        "            if let Some(end) = self.conn(k).and_then(|c| c.is_over()) {",
        "            if let Some(end) = self.conn(k).filter(|c| !c.unread).and_then(|c| c.is_over()) {",
    ),
    // A part that takes the room its client made says nothing of it, so that
    // a client that reads is cut.
    ("taken", "http", "if moves || was_empty {", "if was_empty && (moves || true) {"),
    // The time to ask again, from the end of the answer.
    ("idle", "http", "        c.deadline = cx.now + idle;\n", "        let _ = idle;\n"),
    // A socket that takes a part of what goes out in one piece.
    (
        "joined",
        "http",
        "            c.out.send(&mut c.sock, &[&text]);\n",
        "            let _ = io::Write::write(&mut c.sock, &text);\n",
    ),
    // An end or an error that was there already when the read came back short:
    // no later event tells of it.
    (
        "short-http",
        "http",
        "if cfg!(unix) && !closed && n < scratch.len() {",
        "if (!closed || true) && n < scratch.len() {",
    ),
    (
        "short-pipe",
        "pipe",
        "if cfg!(unix) && !closed && n < cx.scratch.len() {",
        "if (!closed || true) && n < cx.scratch.len() {",
    ),
    // The two times of a client that says and reads nothing more.
    (
        "stall",
        "http",
        "                    // The client does not read its answer.\n                    self.drop(k, cx);",
        "",
    ),
    ("body", "http", "if *waiting < WINDOW && !c.expects {", "if false && *waiting < WINDOW && !c.expects {"),
    // The ends that are counted: one with a request behind an answer that did
    // not say it was the last, read before the stop and after it, and one that
    // left HTTP.
    (
        "census-ahead",
        "http",
        "if matches!(&c.rx, Rx::Busy(ahead) if c.keep_alive && !ahead.is_empty()) {",
        "if false {",
    ),
    ("census-behind", "http", "if c.keep_alive && c.id == 0 {", "if false {"),
    ("census-upgraded", "pipe", "        http.census[End::Upgraded as usize] += 1;\n", ""),
    // Found by review, and then by the model once Dart could force an end, had
    // less room than there was for it, and the system refused things. A client
    // that the poll does not take, and those behind it at a stop.
    ("census-refused", "http", "self.census[End::Waiting as usize] += 1;\n", "\n"),
    ("refused-behind", "http", "if self.draining {\n                            // No tick", "if false {\n// No tick"),
    // An upgrade that the poll does not take.
    ("census-adopt", "pipe", "http.census[End::Unwritten as usize] += 1;", "http.census[End::Upgraded as usize] += 1;"),
    // At a forced end: a request that nobody has read, also behind an answer
    // that did not say it was the last; one that Dart never got; and none where
    // the core stopped reading behind the only one.
    (
        "census-looks",
        "http",
        "match self.looks() {\n            Ok(1..) => End::Unread,",
        "match Err::<usize, io::Error>(ErrorKind::WouldBlock.into()) {\nOk(1..) => End::Unread,",
    ),
    ("census-said", "http", "self.keep_alive && matches!(self.looks(), Ok(1..))", "false"),
    ("census-waiting", "http", "for id in cx.batch.waiting(REQUEST).collect::<Vec<_>>() {", "for id in Vec::new() {"),
    ("census-full", "http", "Rx::Head(b, _) | Rx::Busy(b) if b.is_empty()", "Rx::Head(b, _) if b.is_empty()"),
    ("census-interrupted", "http", "for _ in 0..3 {", "for _ in 0..1 {"),
    // Found by review, and then by the model once each closed client had one end
    // that is right: an answer that was out before the stop, though the core
    // could not know that nothing is behind it; one that is only begun; who left
    // and holds the place of one who waits, also with something unread before a
    // reset; and a call that fails is not tried for ever, nor for long.
    ("census-done", "http", "            Rx::Busy(ahead) if ahead.is_empty() => true,\n", ""),
    ("census-begun", "http", "self.tx != Tx::None || self.id == 0 && !self.out.is_empty()", "!self.out.is_empty()"),
    ("left-place", "http", "            Ok(0) => Some(End::Gone),\n", "            Ok(0) => None,\n"),
    ("reset-place", "http", "if matches!(self.sock.take_error(), Ok(Some(_))) {", "if false {"),
    ("accept-tries", "http", "            tries += 1;\n", ""),
    ("accept-time", "http", "if !self.more || Instant::now() >= end {", "if !self.more {"),
    // Nor is all that waits for Dart looked through for each body that stopped.
    (
        "body-search",
        "http",
        "waiting.get_or_insert_with(|| cx.batch.waiting(REQUEST).collect()).contains(&c.id)",
        "waiting.insert(cx.batch.waiting(REQUEST).collect()).contains(&c.id)",
    ),
    ("look-tries", "http", "for _ in 0..3 {", "loop {"),
];

fn main() {
    println!("cargo:rerun-if-env-changed=BREAK");
    println!("cargo:rerun-if-changed=look");
    println!("cargo:rerun-if-changed=../src");
    let out = env::var("OUT_DIR").unwrap();
    let broken = env::var("BREAK").unwrap_or_default();
    assert!(broken.is_empty() || BREAKS.iter().any(|b| b.0 == broken), "no repair is called {broken}");
    for file in ["batch", "core", "http", "http1", "pipe", "wire"] {
        let mut s = fs::read_to_string(format!("../src/{file}.rs")).unwrap();
        // The tests and proofs stay behind.
        for end in ["\n#[cfg(test)]", "\n/// Run with `cargo kani`"] {
            s.truncate(s.find(end).unwrap_or(s.len()));
        }
        let mut change = |from: &str, to: &str| {
            assert_eq!(s.matches(from).count(), 1, "{file}.rs: {from}");
            s = s.replace(from, to);
        };
        SMALL.iter().filter(|c| c.0 == file).for_each(|c| change(c.1, c.2));
        BREAKS.iter().filter(|b| b.0 == broken && b.1 == file).for_each(|b| change(b.2, b.3));
        let mut s = s
            .replace("std::time::{", "crate::sim::time::{")
            .replace("std::time::Instant;", "crate::sim::time::Instant;")
            .replace(" mio::", " crate::sim::mio::")
            .replace("&mio::", "&crate::sim::mio::")
            .replace("socket2::", "crate::sim::socket2::");
        // As a module in a file that is included, it has no `//!`.
        s = s.lines().filter(|l| !l.starts_with("//!")).collect::<Vec<_>>().join("\n");
        let look = format!("look/{file}.rs");
        if Path::new(&look).exists() {
            s += "\n";
            s += &fs::read_to_string(look).unwrap();
        }
        fs::write(format!("{out}/{file}.rs"), s).unwrap();
    }
}
