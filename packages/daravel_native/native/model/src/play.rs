//! The two sides of the core: Dart, which knows only what the core told it,
//! and the peers on the network. Both check what they get.
use std::hash::{DefaultHasher, Hash, Hasher};
use std::time::Duration;

use crate::core::{BROKEN, Core};
use crate::http::Limits;
use crate::sim::{self, Stage};

/// `usize` is a peer, in the order they came, or a request, by its place
/// among those that Dart works on.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Move {
    /// The core has its turn.
    Turn,
    /// 2.5 seconds pass: more than the core waits for a last word.
    Time,
    // The network.
    Arrives,
    /// So many requests at once.
    Asks(usize, usize),
    /// A request with a body longer than what is read ahead.
    Posts(usize),
    /// So many bytes on a socket that is not HTTP.
    Sends(usize, usize),
    Ends(usize),
    Resets(usize),
    /// The peer reads all that waits for it.
    Reads(usize),
    Accepts(usize),
    Refuses(usize),
    // Dart.
    Answers(usize),
    /// More than the peer takes without reading.
    AnswersLong(usize),
    Took(usize),
    Aborts(usize),
    Upgrades(usize),
    Stops,
    Connects,
    Writes(usize),
    Pauses(usize),
    Resumes(usize),
    Closes(usize),
}

pub struct Scene {
    pub name: &'static str,
    /// Clients that connect, and sockets that Dart opens, at most.
    clients: usize,
    sockets: usize,
    /// How often each peer sends at most.
    sends: usize,
    /// What may happen besides turns, by the names of [Move].
    may: &'static [&'static str],
}

pub const SCENES: &[Scene] = &[
    // Small enough to be run to the end.
    Scene {
        name: "one-client",
        clients: 1,
        sockets: 0,
        sends: 2,
        may: &["Asks", "Posts", "Ends", "Resets", "Reads", "Answers", "AnswersLong", "Took", "Aborts", "Stops"],
    },
    Scene {
        name: "one-socket",
        clients: 0,
        sockets: 1,
        sends: 2,
        may: &["Sends", "Ends", "Resets", "Accepts", "Refuses", "Pauses", "Resumes", "Closes"],
    },
    Scene {
        name: "two-sockets",
        clients: 0,
        sockets: 2,
        sends: 1,
        may: &["Sends", "Ends", "Resets", "Accepts", "Refuses", "Pauses", "Resumes", "Closes"],
    },
    Scene {
        name: "two-clients",
        clients: 2,
        sockets: 0,
        sends: 1,
        may: &["Asks", "Ends", "Resets", "Answers", "Aborts"],
    },
    Scene {
        name: "client-and-socket",
        clients: 1,
        sockets: 1,
        sends: 1,
        may: &["Asks", "Sends", "Ends", "Resets", "Accepts", "Refuses", "Answers", "Upgrades", "Closes"],
    },
    // Too large for that: up to a depth.
    Scene {
        name: "http",
        clients: 3,
        sockets: 0,
        sends: 2,
        may: &["Asks", "Ends", "Resets", "Reads", "Answers", "AnswersLong", "Aborts"],
    },
    Scene {
        name: "sockets",
        clients: 0,
        sockets: 3,
        sends: 2,
        may: &["Sends", "Ends", "Resets", "Accepts", "Refuses", "Pauses", "Resumes", "Closes"],
    },
    Scene {
        name: "upgrade",
        clients: 2,
        sockets: 1,
        sends: 2,
        may: &["Asks", "Sends", "Ends", "Resets", "Accepts", "Refuses", "Answers", "Upgrades", "Closes", "Time"],
    },
    Scene {
        name: "bodies",
        clients: 2,
        sockets: 0,
        sends: 2,
        may: &["Asks", "Posts", "Ends", "Resets", "Answers", "Took", "Aborts"],
    },
    Scene {
        name: "stop",
        clients: 3,
        sockets: 0,
        sends: 2,
        may: &["Asks", "Ends", "Reads", "Answers", "AnswersLong", "Stops", "Time"],
    },
    Scene {
        name: "closing",
        clients: 1,
        sockets: 2,
        sends: 2,
        may: &["Asks", "Upgrades", "Sends", "Ends", "Resets", "Reads", "Accepts", "Writes", "Closes", "Time"],
    },
];

/// Someone on the network.
#[derive(Hash)]
struct Peer {
    sock: u32,
    /// Its number for Dart, once it is a plain socket.
    id: u64,
    is_client: bool,
    /// All it ever sent, and how much of it Dart has.
    sent: Vec<u8>,
    seen: usize,
    sends: usize,
    asked: u8,
    fin: bool,
    reset: bool,
    connected: bool,
    /// Dart heard that it is open; its end; that it is gone.
    opened: bool,
    ended: bool,
    gone: bool,
    paused: bool,
    /// Dart ended it, or what it sends has no right to be heard.
    let_go: bool,
    /// Nothing waited for Dart when it closed this: it hears nothing more.
    silent: bool,
}

/// A request that Dart works on.
#[derive(Hash)]
struct Asked {
    id: u64,
    peer: usize,
    /// Its body has not ended, and what came of it that Dart has not taken.
    streams: bool,
    waiting: usize,
}

pub struct Play {
    scene: &'static Scene,
    core: Core,
    peers: Vec<Peer>,
    asked: Vec<Asked>,
    stopped: bool,
    /// The numbers of requests that are over for Dart.
    over: Vec<u64>,
    outside: bool,
}

const BODY: usize = 100;
/// Smaller than what the core may have for Dart, so that some of it waits.
const TO: usize = 256;

fn u32_at(b: &[u8], at: usize) -> u32 {
    u32::from_le_bytes(b[at..at + 4].try_into().unwrap())
}
fn u64_at(b: &[u8], at: usize) -> u64 {
    u64::from_le_bytes(b[at..at + 8].try_into().unwrap())
}
fn record(op: u32, body: &[&[u8]]) -> Vec<u8> {
    let body = body.concat();
    [&op.to_le_bytes()[..], &(body.len() as u32 + 8).to_le_bytes(), &body].concat()
}
/// A record with an id, a length, and bytes.
fn bytes(op: u32, id: u64, b: &[u8]) -> Vec<u8> {
    record(op, &[&id.to_le_bytes(), &(b.len() as u32).to_le_bytes(), &[0; 4], b])
}

type Is = Result<(), String>;

impl Play {
    pub fn new(scene: &Scene) -> Result<Self, String> {
        sim::anew();
        let scene = SCENES.iter().find(|s| s.name == scene.name).unwrap();
        let mut core = Core::new().map_err(|e| e.to_string())?;
        let long = Duration::from_secs(1000);
        let limits = Limits {
            head_bytes: 200,
            head_fields: 8,
            inline: 8,
            idle: long,
            head: long,
            body: long,
            connections: 100,
            stall: long,
        };
        core.listen(([127, 0, 0, 1], 80).into(), false, limits).map_err(|e| e.to_string())?;
        let outside = std::env::var_os("OUTSIDE").is_some();
        Ok(Play { scene, core, peers: Vec::new(), asked: Vec::new(), stopped: false, over: Vec::new(), outside })
    }

    pub fn look(&self) -> u128 {
        let of = |seed: u8| {
            let mut to = DefaultHasher::new();
            seed.hash(&mut to);
            self.core.look(&mut to);
            sim::with(|w| (&w.socks, &w.waiting, &w.ready, w.is_ready()).hash(&mut to));
            (&self.peers, &self.asked, self.stopped).hash(&mut to);
            to.finish() as u128
        };
        of(1) << 64 | of(2)
    }

    /// What may happen now.
    pub fn moves(&self) -> Vec<Move> {
        use Move::*;
        let mut all = vec![Turn, Time, Stops];
        if !self.stopped && self.peers.iter().filter(|p| p.is_client).count() < self.scene.clients {
            all.push(Arrives);
        }
        if self.peers.iter().filter(|p| !p.is_client).count() < self.scene.sockets {
            all.push(Connects);
        }
        for (i, p) in self.peers.iter().enumerate() {
            let is_there = sim::with(|w| w.socks.contains_key(&p.sock));
            if is_there && p.connected && !p.reset {
                all.push(Resets(i));
                if sim::with(|w| w.socks[&p.sock].written) > 0 {
                    all.push(Reads(i));
                }
                if !p.fin {
                    all.push(Ends(i));
                    if p.sends < self.scene.sends {
                        if p.id != 0 {
                            all.extend([Sends(i, 10), Sends(i, 100)]);
                        } else {
                            all.extend([Asks(i, 1), Asks(i, 3), Posts(i)]);
                        }
                    }
                }
            }
            if !p.connected && !p.reset && is_there {
                all.extend([Accepts(i), Refuses(i)]);
            }
            if p.id != 0 && !p.gone && !p.let_go {
                all.push(Closes(i));
                if p.opened {
                    all.extend([Writes(i), if p.paused { Resumes(i) } else { Pauses(i) }]);
                }
            }
        }
        for (i, r) in self.asked.iter().enumerate() {
            all.extend([Answers(i), AnswersLong(i), Aborts(i)]);
            if r.waiting > 0 {
                all.push(Took(i));
            }
            if !r.streams {
                all.push(Upgrades(i));
            }
        }
        if self.stopped {
            all.retain(|m| *m != Stops);
        }
        let always = ["Turn", "Arrives", "Connects"];
        all.retain(|m| {
            let name = format!("{m:?}");
            let name = name.split('(').next().unwrap();
            always.contains(&name) || self.scene.may.contains(&name)
        });
        all
    }

    /// Dart says something. No turn: it only takes.
    fn say(&mut self, rec: Vec<u8>) -> Is {
        match self.core.turn(&rec, &mut [], Duration::ZERO) {
            BROKEN => Err("the core does not know what Dart says".into()),
            _ => self.check(),
        }
    }

    pub fn step(&mut self, m: Move) -> Is {
        use Move::*;
        match m {
            Turn => return self.turn().map(|_| ()),
            Time => sim::with(|w| w.now += 2500),
            Arrives => {
                let sock = sim::with(|w| w.arrives());
                self.peers.push(Peer::new(sock, 0, true));
            }
            Asks(i, n) => {
                let mut b = Vec::new();
                for _ in 0..n {
                    let p = &mut self.peers[i];
                    p.asked += 1;
                    b.extend(format!("GET /{i}{} HTTP/1.1\r\nhost:a\r\n\r\n", (b'a' + p.asked) as char).bytes());
                }
                self.send(i, b);
            }
            Posts(i) => {
                let p = &mut self.peers[i];
                p.asked += 1;
                let at = (b'a' + p.asked) as char;
                let mut b = format!("POST /{i}{at} HTTP/1.1\r\nhost:a\r\ncontent-length:{BODY}\r\n\r\n").into_bytes();
                b.extend((0..BODY).map(|n| n as u8));
                self.send(i, b);
            }
            Sends(i, n) => {
                let from = self.peers[i].sent.len();
                // Another byte at each place, and for each peer.
                self.send(i, (from..from + n).map(|at| (i * 80 + at % 79) as u8).collect());
            }
            Ends(i) => {
                self.peers[i].fin = true;
                sim::with(|w| w.ends(self.peers[i].sock, false));
            }
            Resets(i) => {
                self.peers[i].reset = true;
                sim::with(|w| w.ends(self.peers[i].sock, true));
            }
            Reads(i) => sim::with(|w| w.reads(self.peers[i].sock)),
            Accepts(i) => {
                self.peers[i].connected = true;
                sim::with(|w| w.answers(self.peers[i].sock, Stage::Up));
            }
            Refuses(i) => {
                self.peers[i].reset = true;
                sim::with(|w| w.answers(self.peers[i].sock, Stage::Refused));
            }
            Answers(i) => return self.answer(i, 2),
            AnswersLong(i) => return self.answer(i, 500),
            Took(i) => {
                let r = &mut self.asked[i];
                let n = std::mem::take(&mut r.waiting) as u32;
                let id = r.id;
                return self.say(record(11, &[&id.to_le_bytes(), &n.to_le_bytes(), &[0; 4]]));
            }
            Aborts(i) => {
                let r = self.asked.remove(i);
                self.over.push(r.id);
                self.peers[r.peer].let_go = true;
                return self.say(record(3, &[&r.id.to_le_bytes()]));
            }
            Upgrades(i) => {
                let r = self.asked.remove(i);
                self.over.push(r.id);
                let id = 100 + r.peer as u64;
                let p = &mut self.peers[r.peer];
                (p.id, p.opened) = (id, true);
                return self.say(record(
                    13,
                    &[&r.id.to_le_bytes(), &id.to_le_bytes(), &2u32.to_le_bytes(), &[0; 4], b"hi", &[0; 6]],
                ));
            }
            Stops => {
                self.stopped = true;
                return self.say(record(4, &[]));
            }
            Connects => {
                let id = 100 + self.peers.len() as u64;
                self.say(record(
                    5,
                    &[&id.to_le_bytes(), &1_000_000u32.to_le_bytes(), &[80, 0, 4, 0], &[127, 0, 0, 1], &[0; 4]],
                ))?;
                self.peers.push(Peer::new(sim::with(|w| w.last()), id, false));
            }
            Writes(i) => return self.say(bytes(6, self.peers[i].id, &[7; 304])),
            Pauses(i) | Resumes(i) => {
                let p = &mut self.peers[i];
                p.paused = m == Pauses(i);
                let rec = record(8, &[&p.id.to_le_bytes(), &(p.paused as u32).to_le_bytes(), &[0; 4]]);
                return self.say(rec);
            }
            Closes(i) => {
                let silent = self.core.backlog() == 0;
                let p = &mut self.peers[i];
                (p.let_go, p.silent) = (true, silent);
                let rec = record(7, &[&p.id.to_le_bytes()]);
                return self.say(rec);
            }
        }
        self.check()
    }

    /// `OUTSIDE=1`: only what Dart and the peers can see.
    fn check(&self) -> Is {
        if self.outside { Ok(()) } else { self.core.check() }
    }

    fn send(&mut self, i: usize, b: Vec<u8>) {
        let p = &mut self.peers[i];
        p.sends += 1;
        sim::with(|w| w.sends(p.sock, &b));
        p.sent.extend(b);
    }

    fn answer(&mut self, i: usize, n: usize) -> Is {
        let r = self.asked.remove(i);
        self.over.push(r.id);
        if r.streams {
            // The connection ends with the answer.
            self.peers[r.peer].let_go = true;
        }
        let head = [&200u16.to_le_bytes()[..], &0u16.to_le_bytes()].concat();
        let body = vec![b'x'; n.next_multiple_of(4)];
        let (len, long) = (body.len() as u32, body.len() as u64);
        self.say(record(
            1,
            &[&r.id.to_le_bytes(), &head, &0u32.to_le_bytes(), &long.to_le_bytes(), &len.to_le_bytes(), &[0; 4], &body],
        ))
    }

    /// Whether Dart heard anything.
    fn turn(&mut self) -> Result<bool, String> {
        let mut to = [0; TO];
        let n = match self.core.turn(&[], &mut to, Duration::ZERO) {
            n if n < 0 => return Err(format!("a turn gives {n}")),
            n => n as usize,
        };
        let mut b = &to[..n];
        while !b.is_empty() {
            let (record, rest) = b.split_at(u32_at(b, 4) as usize);
            self.hear(record)?;
            b = rest;
        }
        self.check()?;
        Ok(n > 0)
    }

    fn hear(&mut self, b: &[u8]) -> Is {
        let (kind, id) = (u32_at(b, 0), u64_at(b, 8));
        if kind == 1 {
            let (method, target) = (u32_at(b, 20) as usize, u32_at(b, 24) as usize);
            let text = std::str::from_utf8(&b[56..56 + method + target]).unwrap();
            let (method, target) = text.split_at(method);
            let i = (target.as_bytes()[1] - b'0') as usize;
            let p = &mut self.peers[i];
            let line = format!("{method} {target} HTTP/1.1\r\n");
            if !p.sent[p.seen..].starts_with(line.as_bytes()) {
                return Err(format!("{line:?} is not what peer {i} sent next"));
            }
            if p.gone || p.id != 0 || self.asked.iter().any(|r| r.peer == i || r.id == id) || self.over.contains(&id) {
                return Err(format!("{line:?} comes out of its turn"));
            }
            let head = p.sent[p.seen..].windows(4).position(|w| w == b"\r\n\r\n").unwrap() + 4;
            p.seen += head;
            self.asked.push(Asked { id, peer: i, streams: u32_at(b, 52) & 1 != 0, waiting: 0 });
            return Ok(());
        }
        let number = u32_at(b, 16);
        let data = &b[24..24 + u32_at(b, 20) as usize];
        if let 2 | 3 | 8 = kind {
            let Some(at) = self.asked.iter().position(|r| r.id == id) else {
                // Dart answered it meanwhile, and it left.
                return if self.over.contains(&id) { Ok(()) } else { Err(format!("record {kind} for no request")) };
            };
            let r = &mut self.asked[at];
            let p = &mut self.peers[r.peer];
            match kind {
                2 if !r.streams || number > 1 => return Err(format!("a body with {number}, streams: {}", r.streams)),
                2 => {
                    r.streams = number == 0;
                    r.waiting += data.len();
                    return p.takes(data, r.peer);
                }
                3 if !p.reset && !p.fin => {
                    return Err(format!("peer {} is there, and Dart hears that it left", r.peer));
                }
                3 => {
                    p.gone = true;
                    self.over.push(self.asked.remove(at).id);
                }
                _ => return Err("nobody asked for a word when all is sent".into()),
            }
            return Ok(());
        }
        let Some(i) = self.peers.iter().position(|p| p.id == id) else {
            return Err(format!("record {kind} for no socket"));
        };
        let p = &mut self.peers[i];
        if p.silent || p.gone {
            return Err(format!("record {kind} for peer {i} after its end"));
        }
        if kind != 4 && !p.opened {
            return Err(format!("record {kind} (error {number}) for peer {i} before the word that it is open"));
        }
        match (kind, number) {
            (4, _) if p.opened => return Err(format!("peer {i} opens twice")),
            (4, 0) if !p.connected => return Err(format!("peer {i} is open, and nobody accepted it")),
            (4, 0) => p.opened = true,
            (5, _) if p.ended => return Err(format!("bytes of peer {i} after its end")),
            (5, _) => return p.takes(data, i),
            (6, 0) if !p.fin || p.ended => return Err(format!("peer {i} has not ended, or twice")),
            (6, 0) if p.seen < p.sent.len() && !p.reset => return Err(format!("peer {i} ends before its last byte")),
            (6, 0) => p.ended = true,
            (4 | 6, _) if !p.reset => return Err(format!("peer {i} is lost with {number}, and is there")),
            (4 | 6, _) => p.gone = true,
            _ => return Err(format!("a record of the kind {kind}")),
        }
        Ok(())
    }

    /// Nothing more comes from outside. Dart answers all, takes all, holds
    /// nobody back, and the peers read. When all is quiet, nobody may have
    /// been forgotten. The clock stands still, so no deadline helps.
    pub fn run_out(&mut self) -> Is {
        for i in 0..self.peers.len() {
            if !self.peers[i].connected && !self.peers[i].reset {
                self.step(Move::Accepts(i))?;
            }
            if self.peers[i].paused && !self.peers[i].gone && !self.peers[i].let_go {
                self.step(Move::Resumes(i))?;
            }
        }
        let mut quiet = 0;
        for _ in 0..500 {
            let mut said = self.turn()?;
            while let Some(i) = self.asked.iter().position(|r| r.waiting > 0) {
                self.step(Move::Took(i))?;
                said = true;
            }
            while let Some(i) = self.asked.iter().position(|r| !r.streams) {
                self.step(Move::Answers(i))?;
                said = true;
            }
            for p in &self.peers {
                sim::with(|w| w.reads(p.sock));
            }
            let is_behind = self.core.due().is_some_and(|t| t <= crate::sim::time::Instant::now());
            quiet = if said || is_behind || sim::with(|w| w.is_ready()) { 0 } else { quiet + 1 };
            if quiet == 2 {
                self.nobody_is_forgotten()?;
                return self.the_closed_leave();
            }
        }
        Err("it never comes to rest".into())
    }

    /// What Dart closed is gone when its time is over, whatever the peer does.
    fn the_closed_leave(&mut self) -> Is {
        let is_there = |p: &&Peer| p.let_go && sim::with(|w| w.socks.contains_key(&p.sock));
        for _ in 0..60 {
            if !self.peers.iter().any(|p| is_there(&p)) {
                return Ok(());
            }
            sim::with(|w| w.now += 2500);
            self.turn()?;
        }
        Err("a socket that Dart closed stays".into())
    }

    fn nobody_is_forgotten(&self) -> Is {
        for (i, p) in self.peers.iter().enumerate() {
            let (there, left) = sim::with(|w| w.socks.get(&p.sock).map_or((false, 0), |s| (true, s.inbox.len())));
            let has_right = !p.let_go && !p.reset && !(self.stopped && p.is_client && p.id == 0);
            if has_right && p.seen < p.sent.len() {
                return Err(format!("{} bytes of peer {i} never came to Dart", p.sent.len() - p.seen));
            }
            // A socket that Dart closed has its deadlines: see below.
            let there = there && !(p.id != 0 && p.let_go);
            if there && left > 0 {
                return Err(format!("{left} bytes of peer {i} are never read"));
            }
            if there && p.reset {
                return Err(format!("peer {i} was reset, and its socket stays"));
            }
            if there && p.fin && p.id == 0 {
                return Err(format!("peer {i} has left, and its connection stays"));
            }
            if p.id != 0 && !p.let_go && (p.reset && !p.gone || p.fin && !p.ended && !p.gone) {
                return Err(format!("Dart never hears of the end of peer {i}"));
            }
        }
        match self.asked.iter().find(|r| self.peers[r.peer].reset || self.peers[r.peer].fin) {
            Some(r) => Err(format!("Dart waits for the body of peer {}, which has left", r.peer)),
            None => Ok(()),
        }
    }
}

impl Peer {
    fn new(sock: u32, id: u64, is_client: bool) -> Self {
        Peer {
            sock,
            id,
            is_client,
            sent: Vec::new(),
            seen: 0,
            sends: 0,
            asked: 0,
            fin: false,
            reset: false,
            connected: is_client,
            opened: false,
            ended: false,
            gone: false,
            paused: false,
            let_go: false,
            silent: false,
        }
    }

    fn takes(&mut self, data: &[u8], i: usize) -> Is {
        if !self.sent[self.seen..].starts_with(data) {
            return Err(format!("{} bytes that peer {i} did not send next", data.len()));
        }
        self.seen += data.len();
        Ok(())
    }
}
