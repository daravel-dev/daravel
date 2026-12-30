//! The two sides of the core: Dart, which knows only what the core told it,
//! and the peers on the network. Both check what they get.
use std::hash::{DefaultHasher, Hash, Hasher};
use std::time::Duration;

use crate::batch::SCRATCH;
use crate::core::{BROKEN, Core};
use crate::http::{End, Limits};
use crate::pipe::ALLOWED;
use crate::sim::{self, Stage};

/// `usize` is a peer, in the order they came, or a request, by its place
/// among those that Dart works on.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Move {
    /// The core has its turn.
    Turn,
    /// The same, and Dart has room for one record: others wait in the core.
    TurnLittle,
    /// 2.5 seconds pass: more than the core waits for a last word.
    Time,
    // The network.
    Arrives,
    /// So many requests at once.
    Asks(usize, usize),
    /// One that is as long as a read: the core stops behind it, and cannot know
    /// that this was all.
    AsksLong(usize),
    /// A request with the first part of a body longer than what is read
    /// ahead, and its rest.
    Posts(usize),
    Rest(usize),
    /// The beginning of a request, and then the client leaves.
    Halves(usize),
    /// So many bytes on a socket that is not HTTP.
    Sends(usize, usize),
    Ends(usize),
    Resets(usize),
    /// The peer reads all that waits for it.
    Reads(usize),
    Accepts(usize),
    Refuses(usize),
    // The system: the poll takes no socket the next time, and the next call
    // that reads is interrupted; or all of them that look or accept fail, for
    // one step.
    Fails,
    Interrupts,
    Storms,
    // Dart.
    Answers(usize),
    /// More than the peer takes without reading.
    AnswersLong(usize),
    /// One by which the server sends the request away.
    Declines(usize),
    /// An answer in parts: a first one, more than the peer takes, or a little,
    /// and the last.
    Begins(usize),
    BeginsLittle(usize),
    Finishes(usize),
    Took(usize),
    Aborts(usize),
    Upgrades(usize),
    Stops,
    /// The end of the server, whoever still waits for something.
    Forces,
    Connects,
    /// To a socket of this machine: open, or failed, at once.
    ConnectsHere,
    ConnectsNowhere,
    /// More than the peer takes without reading, or a little.
    Writes(usize),
    WritesLittle(usize),
    /// Dart asks for the word that all it wrote is with the system.
    Tells(usize),
    /// Dart ends its side.
    Shuts(usize),
    Pauses(usize),
    Resumes(usize),
    /// Dart reads nothing of it any more.
    Deafens(usize),
    Closes(usize),
}

pub struct Scene {
    pub name: &'static str,
    /// Clients that connect, and sockets that Dart opens, at most.
    clients: usize,
    sockets: usize,
    /// Those are of this machine.
    local: bool,
    /// How often each peer sends at most.
    sends: usize,
    /// How many clients the core takes, and the seconds it waits for more of
    /// a body.
    room: usize,
    body: u64,
    /// And for all else.
    all: u64,
    /// What may happen besides turns, by the names of [Move].
    may: &'static [&'static str],
}

pub const SCENES: &[Scene] = &[
    // Small enough to be run to the end.
    Scene {
        name: "one-client",
        clients: 1,
        sockets: 0,
        local: false,
        sends: 2,
        room: 100,
        body: 1000,
        all: 1000,
        may: &["Asks", "Posts", "Rest", "Ends", "Resets", "Reads", "Answers", "AnswersLong", "Took", "Aborts", "Stops"],
    },
    Scene {
        name: "one-socket",
        clients: 0,
        sockets: 1,
        local: false,
        sends: 2,
        room: 100,
        body: 1000,
        all: 1000,
        may: &["Sends", "Ends", "Resets", "Accepts", "Refuses", "Pauses", "Resumes", "Closes"],
    },
    Scene {
        name: "two-sockets",
        clients: 0,
        sockets: 2,
        local: false,
        sends: 1,
        room: 100,
        body: 1000,
        all: 1000,
        may: &["Sends", "Ends", "Resets", "Accepts", "Refuses", "Pauses", "Resumes", "Closes"],
    },
    Scene {
        name: "two-clients",
        clients: 2,
        sockets: 0,
        local: false,
        sends: 1,
        room: 100,
        body: 1000,
        all: 1000,
        may: &["Asks", "Ends", "Resets", "Answers", "Aborts"],
    },
    Scene {
        name: "client-and-socket",
        clients: 1,
        sockets: 1,
        local: false,
        sends: 1,
        room: 100,
        body: 1000,
        all: 1000,
        may: &["Asks", "Sends", "Ends", "Resets", "Accepts", "Refuses", "Answers", "Upgrades", "Closes"],
    },
    // Answers in parts, and clients that stop in the middle.
    Scene {
        name: "parts",
        clients: 1,
        sockets: 0,
        local: false,
        sends: 2,
        room: 100,
        body: 1000,
        all: 1000,
        may: &["Asks", "Posts", "Rest", "Ends", "Resets", "Reads", "Begins", "Finishes", "Took"],
    },
    // The time for a body is over soon, that for an answer never.
    Scene {
        name: "slow",
        clients: 1,
        sockets: 0,
        local: false,
        sends: 1,
        room: 100,
        body: 2,
        all: 1000,
        may: &["Posts", "Rest", "Reads", "Begins", "Finishes", "AnswersLong", "Took", "Time"],
    },
    // The bodies of two stop at once.
    Scene {
        name: "slow-crowd",
        clients: 2,
        sockets: 0,
        local: false,
        sends: 1,
        room: 100,
        body: 2,
        all: 1000,
        may: &["Posts", "Time"],
    },
    // Every time is over after two steps of time. Nobody is cut before, and
    // nobody stays for ever.
    Scene {
        name: "times",
        clients: 1,
        sockets: 0,
        local: false,
        sends: 2,
        room: 100,
        body: 4,
        all: 4,
        may: &["Asks", "Posts", "Rest", "Reads", "Answers", "AnswersLong", "Begins", "Finishes", "Took", "Time"],
    },
    // One client at a time, also when it left HTTP.
    Scene {
        name: "limit",
        clients: 2,
        sockets: 0,
        local: false,
        sends: 1,
        room: 1,
        body: 1000,
        all: 1000,
        may: &["Asks", "Posts", "Ends", "Resets", "Answers", "Aborts", "Upgrades", "Closes", "Stops"],
    },
    // So much comes at once that a stop has no room to read them all.
    Scene {
        name: "full",
        clients: 4,
        sockets: 0,
        local: false,
        sends: 1,
        room: 3,
        body: 1000,
        all: 1000,
        may: &["Asks", "Answers", "Stops"],
    },
    // Some leave just before a stop that has no room to read them all, and hold
    // no place of who waits.
    Scene {
        name: "leaving",
        clients: 3,
        sockets: 0,
        local: false,
        sends: 1,
        room: 2,
        body: 1000,
        all: 1000,
        may: &["Asks", "Halves", "Ends", "Resets", "Answers", "Stops"],
    },
    // The end that Dart forces, before a stop, in it, or instead of it.
    Scene {
        name: "forced",
        clients: 1,
        sockets: 0,
        local: false,
        sends: 2,
        room: 100,
        body: 4,
        all: 1000,
        may: &[
            "Asks",
            "AsksLong",
            "Posts",
            "Rest",
            "Ends",
            "Resets",
            "Reads",
            "Answers",
            "Declines",
            "Begins",
            "BeginsLittle",
            "Finishes",
            "Aborts",
            "Stops",
            "Forces",
            "Time",
        ],
    },
    // The same with more for Dart than it takes at once.
    Scene {
        name: "forced-crowd",
        clients: 3,
        sockets: 0,
        local: false,
        sends: 1,
        room: 2,
        body: 2,
        all: 1000,
        may: &["TurnLittle", "Asks", "Posts", "Ends", "Answers", "Upgrades", "Stops", "Forces", "Time"],
    },
    // What the system refuses.
    Scene {
        name: "failures",
        clients: 2,
        sockets: 0,
        local: false,
        sends: 2,
        room: 100,
        body: 1000,
        all: 1000,
        may: &["Asks", "Answers", "Upgrades", "Closes", "Fails", "Interrupts", "Storms", "Stops", "Forces"],
    },
    // Sockets of this machine, whose peer leaves whole.
    Scene {
        name: "local",
        clients: 0,
        sockets: 1,
        local: true,
        sends: 2,
        room: 100,
        body: 1000,
        all: 1000,
        may: &["Sends", "Ends", "Resets", "Reads", "Writes", "Pauses", "Resumes", "Deafens", "Closes"],
    },
    // Dart asks whether all is sent, and ends its side, on a socket of this
    // machine and on one of the network.
    Scene {
        name: "told",
        clients: 0,
        sockets: 1,
        local: true,
        sends: 2,
        room: 100,
        body: 1000,
        all: 1000,
        may: &["Reads", "Writes", "WritesLittle", "Tells", "Shuts", "Ends", "Resets", "Closes"],
    },
    Scene {
        name: "told-far",
        clients: 0,
        sockets: 1,
        local: false,
        sends: 2,
        room: 100,
        body: 1000,
        all: 1000,
        may: &["Accepts", "Reads", "Writes", "WritesLittle", "Tells", "Shuts", "Ends", "Resets", "Closes"],
    },
    // What a peer said last, while Dart pauses and has something for it.
    Scene {
        name: "words",
        clients: 0,
        sockets: 1,
        local: false,
        sends: 2,
        room: 100,
        body: 1000,
        all: 1000,
        may: &[
            "Accepts", "Sends", "Reads", "Writes", "Tells", "Shuts", "Ends", "Resets", "Pauses", "Resumes", "Deafens",
            "Closes",
        ],
    },
    // Too large for that: up to a depth.
    Scene {
        name: "locals",
        clients: 1,
        sockets: 2,
        local: true,
        sends: 1,
        room: 100,
        body: 1000,
        all: 1000,
        may: &["Asks", "Answers", "Sends", "Ends", "Resets", "Reads", "Writes", "Pauses", "Resumes", "Closes", "Time"],
    },
    Scene {
        name: "http",
        clients: 3,
        sockets: 0,
        local: false,
        sends: 2,
        room: 100,
        body: 1000,
        all: 1000,
        may: &["Asks", "Ends", "Resets", "Reads", "Answers", "AnswersLong", "Aborts"],
    },
    Scene {
        name: "sockets",
        clients: 0,
        sockets: 3,
        local: false,
        sends: 2,
        room: 100,
        body: 1000,
        all: 1000,
        may: &["Sends", "Ends", "Resets", "Accepts", "Refuses", "Pauses", "Resumes", "Closes"],
    },
    Scene {
        name: "upgrade",
        clients: 2,
        sockets: 1,
        local: false,
        sends: 2,
        room: 100,
        body: 1000,
        all: 1000,
        may: &["Asks", "Sends", "Ends", "Resets", "Accepts", "Refuses", "Answers", "Upgrades", "Closes", "Time"],
    },
    Scene {
        name: "bodies",
        clients: 2,
        sockets: 0,
        local: false,
        sends: 2,
        room: 100,
        body: 1000,
        all: 1000,
        may: &["Asks", "Posts", "Rest", "Ends", "Resets", "Answers", "Took", "Aborts"],
    },
    Scene {
        name: "stop",
        clients: 3,
        sockets: 0,
        local: false,
        sends: 2,
        room: 100,
        body: 1000,
        all: 1000,
        may: &["Asks", "Ends", "Reads", "Answers", "AnswersLong", "Stops", "Time"],
    },
    Scene {
        name: "closing",
        clients: 1,
        sockets: 2,
        local: false,
        sends: 2,
        room: 100,
        body: 1000,
        all: 1000,
        may: &["Asks", "Upgrades", "Sends", "Ends", "Resets", "Reads", "Accepts", "Writes", "Closes", "Time"],
    },
];

/// Someone on the network.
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
    /// Of a body that it has not sent whole.
    owes: usize,
    /// The `x` that Dart said to it.
    said: usize,
    /// Since when it has the time that it has: to say something, to take some
    /// of its answer, and for more of its body.
    idle: u64,
    stall: u64,
    body: u64,
    fin: bool,
    reset: bool,
    connected: bool,
    /// Dart heard that it is open; its end; that it is gone.
    opened: bool,
    ended: bool,
    gone: bool,
    paused: bool,
    deaf: bool,
    /// Dart ended it, or what it sends has no right to be heard.
    let_go: bool,
    /// Nothing waited for Dart when it closed this: it hears nothing more.
    silent: bool,
    /// A socket of this machine; how often Dart wrote to it.
    local: bool,
    writes: usize,
    /// Dart asked whether all is sent, and what it had said then.
    asks: Option<usize>,
    /// Dart ended its side.
    shut: bool,
    /// When Dart closed it.
    closed: Option<u64>,
    /// The last answer of Dart sent its request away.
    declined: bool,
    /// The poll did not take its socket.
    failed: bool,
    /// It had all of its answers before the stop.
    is_done: bool,
}

impl Hash for Peer {
    fn hash<H: Hasher>(&self, to: &mut H) {
        let now = sim::with(|w| w.now);
        // Longer ago than any time there is makes no difference.
        let ago = [self.idle, self.stall, self.body].map(|t| (now - t).min(1_000_000));
        let flags = [self.is_client, self.fin, self.reset, self.connected, self.opened, self.ended];
        let more = [self.gone, self.paused, self.deaf, self.let_go, self.silent, self.local, self.shut];
        (self.sock, self.id, &self.sent, self.seen, self.sends, self.asked, self.owes, self.said, self.writes).hash(to);
        // Later than the time it has then makes no difference.
        let closed = self.closed.map(|t| (now - t).min(LINGER));
        let parted = self.parted().map(|t| (now - t).min(PARTING));
        (self.asks, closed, parted, ago, flags, more, self.declined, self.failed, self.is_done).hash(to);
    }
}

/// A request that Dart works on.
#[derive(Hash)]
struct Asked {
    id: u64,
    peer: usize,
    /// Its body has not ended, and what came of it that Dart has not taken.
    streams: bool,
    waiting: usize,
    /// Dart began an answer in parts.
    begun: bool,
    /// The core still had the connection then.
    in_time: bool,
}

pub struct Play {
    scene: &'static Scene,
    core: Core,
    peers: Vec<Peer>,
    asked: Vec<Asked>,
    stopped: bool,
    /// Dart ended the server.
    forced: bool,
    /// It stopped in a storm: those who waited to be accepted may still do.
    misses: bool,
    /// The numbers of requests that are over for Dart.
    over: Vec<u64>,
    /// Peers whose request Dart gave up.
    aborted: Vec<usize>,
    outside: bool,
    /// Every time has been over, so any deadline may have passed.
    is_late: bool,
    /// Whether the last turn told Dart anything.
    heard: bool,
}

const BODY: usize = 100;
/// As in `pipe.rs`, in milliseconds.
const LINGER: u64 = 10_000;
/// How long a client may still send behind its last answer: `LINGER` of `http.rs`.
const PARTING: u64 = 2_000;
/// How long one step may take in a storm: `TAKES` of `http.rs`, and what was begun.
const SLOWEST: u64 = 1_300;
/// What the core reads ahead of a body, as in `build.rs`.
const WINDOW: usize = 64;
/// Smaller than what the core may have for Dart, so that some of it waits.
const TO: usize = 256;
/// Room for a request, and not for two.
const LITTLE: usize = 104;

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

/// The `x` of a long answer, more than a peer takes without reading, and of a
/// short one or a last part.
const LONG: usize = 500;
const LAST: usize = 4;

fn answer(id: u64, flags: u16, n: usize) -> Vec<u8> {
    let head = [200u16.to_le_bytes(), flags.to_le_bytes()].concat();
    let (len, long) = ((n as u32).to_le_bytes(), (n as u64).to_le_bytes());
    record(1, &[&id.to_le_bytes(), &head, &[0; 4], &long, &len, &[0; 4], &vec![b'x'; n]])
}

type Is = Result<(), String>;

/// What a client was before a step.
struct Before {
    is_there: bool,
    /// Whether Dart worked on a request of it, and had begun the answer.
    asked: Option<bool>,
    /// Whether more of its body was to come, for all that Dart knew.
    streams: bool,
}

impl Play {
    pub fn new(scene: &Scene) -> Result<Self, String> {
        sim::anew();
        let scene = SCENES.iter().find(|s| s.name == scene.name).unwrap();
        let mut core = Core::new().map_err(|e| e.to_string())?;
        let long = Duration::from_secs(scene.all);
        let limits = Limits {
            head_bytes: 200,
            head_fields: 8,
            inline: 8,
            idle: long,
            head: long,
            body: Duration::from_secs(scene.body),
            connections: scene.room,
            stall: long,
        };
        core.listen(([127, 0, 0, 1], 80).into(), false, limits).map_err(|e| e.to_string())?;
        let outside = std::env::var_os("OUTSIDE").is_some();
        Ok(Play {
            scene,
            core,
            peers: Vec::new(),
            asked: Vec::new(),
            stopped: false,
            forced: false,
            misses: false,
            over: Vec::new(),
            aborted: Vec::new(),
            outside,
            is_late: false,
            heard: false,
        })
    }

    pub fn look(&self) -> u128 {
        let of = |seed: u8| {
            let mut to = DefaultHasher::new();
            seed.hash(&mut to);
            self.core.look(&mut to);
            sim::with(|w| (&w.got, &w.socks, &w.waiting, &w.ready, w.is_ready()).hash(&mut to));
            sim::with(|w| (&w.told, w.fails, w.interrupts, w.storms).hash(&mut to));
            (&self.peers, &self.asked, self.stopped, self.forced, self.misses, &self.aborted).hash(&mut to);
            to.finish() as u128
        };
        of(1) << 64 | of(2)
    }

    /// What may happen now.
    pub fn moves(&self) -> Vec<Move> {
        use Move::*;
        let mut all = vec![Turn, TurnLittle, Time, Stops, Forces];
        // One at a time is enough.
        if sim::with(|w| !w.fails && !w.interrupts && !w.storms) {
            all.extend([Fails, Interrupts, Storms]);
        }
        if !self.stopped && self.peers.iter().filter(|p| p.is_client).count() < self.scene.clients {
            all.push(Arrives);
        }
        if self.peers.iter().filter(|p| !p.is_client).count() < self.scene.sockets {
            all.extend(if self.scene.local { &[ConnectsHere, ConnectsNowhere][..] } else { &[Connects] });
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
                        if p.owes > 0 {
                            all.push(Rest(i));
                        } else if p.id != 0 {
                            all.extend([Sends(i, 10), Sends(i, 100)]);
                        } else {
                            all.extend([Asks(i, 1), Asks(i, 3), AsksLong(i), Posts(i), Halves(i)]);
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
                    if p.paused {
                        all.push(Resumes(i));
                    } else if !p.deaf {
                        all.push(Pauses(i));
                    }
                    // Both is not in it: `dart:io` closes such a socket.
                    if !p.deaf && !p.shut {
                        all.push(Deafens(i));
                    }
                    if p.writes < self.scene.sends && !p.shut {
                        all.extend([Writes(i), WritesLittle(i)]);
                    }
                    if p.asks.is_none() {
                        all.push(Tells(i));
                    }
                    if !p.shut && !p.deaf {
                        all.push(Shuts(i));
                    }
                }
            }
        }
        for (i, r) in self.asked.iter().enumerate() {
            if r.begun {
                all.push(Finishes(i));
            } else {
                all.extend([Answers(i), AnswersLong(i), Declines(i), Begins(i), BeginsLittle(i)]);
            }
            all.push(Aborts(i));
            if r.waiting > 0 {
                all.push(Took(i));
            }
            // Nor one whose body stopped: the connection is about to end.
            if !r.streams && !r.begun && !self.peers[r.peer].let_go {
                all.push(Upgrades(i));
            }
        }
        if self.stopped {
            all.retain(|m| *m != Stops);
        }
        if self.forced {
            all.retain(|m| *m != Forces);
        }
        let always = ["Turn", "Arrives", "Connects", "ConnectsHere", "ConnectsNowhere"];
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

    /// And whether anybody was cut before its time, or is told of in a wrong
    /// way when Dart asks what became of the connections.
    pub fn step(&mut self, m: Move) -> Is {
        let is_there = |p: &Peer| p.is_client && p.id == 0 && sim::with(|w| w.socks.contains_key(&p.sock));
        let is_asked = |asked: &[Asked], i: usize| asked.iter().find(|r| r.peer == i).map(|r| r.begun);
        let was = self.core.census();
        let before = self.peers.iter().enumerate().map(|(i, p)| Before {
            is_there: is_there(p),
            asked: is_asked(&self.asked, i),
            streams: self.asked.iter().any(|r| r.peer == i && r.streams),
        });
        let before: Vec<_> = before.collect();
        let since = sim::with(|w| {
            (w.in_vain, w.searches, w.unseen) = (0, 0, Vec::new());
            w.now
        });
        self.go(m)?;
        let (tries, took) = sim::with(|w| {
            w.storms &= m == Move::Storms;
            (w.in_vain, w.now - since)
        });
        // Once is enough for however many connections.
        if sim::with(|w| w.searches) > 1 {
            return Err("all that waits for Dart is looked through more than once".into());
        }
        if tries == sim::FOR_EVER {
            return Err("a call that fails is tried for ever".into());
        }
        if m != Move::Time && took > SLOWEST {
            return Err(format!("the others wait {took} ms for those who are accepted"));
        }
        let is = self.core.census();
        let (open, accepted) = (self.core.open_connections() as u64, sim::with(|w| w.accepted));
        if is[0] != accepted || accepted != open + is[1..].iter().sum::<u64>() {
            return Err(format!("{accepted} came and {open} are open, and these are all: {is:?}"));
        }
        let ends: Vec<_> = (0..is.len()).skip(1).flat_map(|e| vec![e; (is[e] - was[e]) as usize]).collect();
        let closed: Vec<_> = (0..before.len()).filter(|i| before[*i].is_there && !is_there(&self.peers[*i])).collect();
        // Each that closed has one end that is right.
        let end = |i: &usize| self.end(*i, &before[*i], is_asked(&self.asked, *i), m);
        let right: Vec<End> = closed.iter().map(end).collect();
        let mut sorted: Vec<_> = right.iter().map(|e| *e as usize).collect();
        sorted.sort();
        if ends != sorted {
            return Err(format!("these ended: {closed:?}, as {right:?} ({sorted:?}), and are counted as {ends:?}"));
        }
        if m == Move::Stops {
            for i in 0..self.peers.len() {
                self.peers[i].is_done = is_asked(&self.asked, i).is_none() && self.has_all(i);
            }
        }
        Ok(())
    }

    /// Whether the last answer to this client is with the system, to its end.
    fn has_all(&self, i: usize) -> bool {
        let p = &self.peers[i];
        p.got() == p.said && sim::with(|w| w.told.get(&p.sock).is_some_and(|t| t.is_whole()))
    }

    /// How the connection of a client ended that this move closed: from what
    /// the client sent, what it was told, and what Dart had of it. `now` is
    /// what Dart has heard in this step.
    fn end(&self, i: usize, before: &Before, now: Option<bool>, m: Move) -> End {
        let p = &self.peers[i];
        if p.id != 0 {
            // Without a place in the poll nobody got the handshake.
            return if p.failed { End::Unwritten } else { End::Upgraded };
        }
        if p.failed {
            return End::Waiting;
        }
        let was_told = sim::with(|w| w.told.contains_key(&p.sock));
        let is_last = sim::with(|w| w.told.get(&p.sock).is_some_and(|t| t.is_last()));
        // Dart may hear of a request in the turn that closes its connection.
        let asked = before.asked.or(now);
        let answers = matches!(m, Move::Finishes(_) | Move::Answers(_) | Move::AnswersLong(_) | Move::Declines(_));
        // Dart began an answer and has not said its end, or not all of it went out.
        if asked == Some(true) && !answers || (was_told || p.said > 0) && !self.has_all(i) {
            return End::Unwritten;
        }
        // The core hears in its turn, or in the reads of a stop, that a client left.
        let hears = matches!(m, Move::Turn | Move::TurnLittle | Move::Stops);
        if asked == Some(false) && !answers {
            // Half of a client still reads its answer, also when the core has
            // given up its body.
            let streams = before.streams || before.asked.is_none();
            let left = p.reset || p.fin && p.owes > 0 && streams;
            return if left && hears { End::Gone } else { End::Handling };
        }
        let is_answered = if p.declined { End::Refused } else { End::Answered };
        // To have asked again is no loss for who was told that this was the last.
        if is_last {
            return is_answered;
        }
        // What nobody could look at is not known, only what was read before.
        let unseen = sim::with(|w| w.unseen.iter().find(|u| u.0 == p.sock).map(|u| u.1));
        let left = unseen.is_none() && (p.fin || p.reset);
        let is_behind = p.seen + unseen.unwrap_or(0) < p.sent.len();
        // The end of our own side said that nothing more is served.
        if p.parted().is_some() && !(p.is_done && !is_behind) {
            return if is_behind { End::Unread } else { is_answered };
        }
        match (left, is_behind) {
            (true, true) if hears => End::Gone,
            (_, true) => End::Unread,
            (true, _) => End::Gone,
            _ if was_told => End::Idle,
            _ => End::NeverUsed,
        }
    }

    fn go(&mut self, m: Move) -> Is {
        let before: Vec<_> = self.peers.iter().map(|p| self.core.waits_to_send(p.sock)).collect();
        let full = |r: &Asked| (r.peer, r.waiting >= WINDOW);
        let full: Vec<_> = self.asked.iter().map(full).collect();
        let asked: Vec<_> = self.asked.iter().map(|r| r.peer).collect();
        self.act(m)?;
        for sock in sim::with(|w| std::mem::take(&mut w.failed)) {
            let i = self.peers.iter().position(|p| p.sock == sock).unwrap();
            // One that had left HTTP is told of to Dart.
            (self.peers[i].failed, self.peers[i].let_go) = (true, self.peers[i].id == 0);
            self.aborted.push(i);
        }
        let now = sim::with(|w| w.now);
        for (i, before) in before.into_iter().enumerate() {
            let after = self.core.waits_to_send(self.peers[i].sock);
            let p = &mut self.peers[i];
            let long = |since: u64| now - since >= self.scene.all * 1000;
            match m {
                Move::Reads(of) if of == i && before == Some(true) => p.stall = now,
                // A part gives no more time to who has taken nothing.
                Move::Finishes(at) if asked[at] == i && before == Some(true) => {}
                Move::Answers(at)
                | Move::AnswersLong(at)
                | Move::Declines(at)
                | Move::Begins(at)
                | Move::BeginsLittle(at)
                | Move::Finishes(at)
                    if asked[at] == i =>
                {
                    (p.idle, p.stall) = (now, now);
                }
                // The word that its time is over may wait for Dart already.
                Move::Rest(of) if of == i && self.core.backlog() > 0 => {}
                Move::Posts(of) | Move::Rest(of) if of == i => p.body = now,
                Move::Took(at) if full[at] == (i, true) => p.body = now,
                _ => {}
            }
            // What it still sends would find nobody: the system resets it, and the
            // end of its answer is lost on the way.
            if before.is_some() && after.is_none() && !p.fin && !p.reset && !self.aborted.contains(&i) && p.id == 0 {
                if p.parted().is_some_and(|t| now - t < PARTING) {
                    return Err(format!("peer {i} is not waited for behind its last answer"));
                }
            }
            match (before, after) {
                (Some(true), Some(false)) => p.idle = now,
                (Some(true), None) if !p.fin && !p.reset && !self.aborted.contains(&i) && p.id == 0 => {
                    if !long(p.stall) {
                        return Err(format!("peer {i} is cut while it takes its answer"));
                    }
                    p.let_go = true;
                    self.aborted.push(i);
                }
                (Some(false), None) if !p.fin && !p.reset && !p.let_go && !self.stopped && p.id == 0 => {
                    if !long(p.idle) || asked.contains(&i) || p.seen < p.sent.len() {
                        return Err(format!("peer {i} is cut before its time"));
                    }
                    p.let_go = true;
                }
                _ => {}
            }
        }
        Ok(())
    }

    fn act(&mut self, m: Move) -> Is {
        use Move::*;
        match m {
            Turn | TurnLittle => {
                self.heard = self.turn(if m == Turn { TO } else { LITTLE })?;
                // Nothing waits, neither for the system nor for Dart.
                let forgets =
                    |p: &Peer| p.asks.is_some() && p.listens() && p.got() == p.said && self.core.backlog() == 0;
                return match self.peers.iter().position(forgets) {
                    Some(i) => Err(format!("all for peer {i} is sent, and Dart asked and does not hear it")),
                    None => Ok(()),
                };
            }
            Time => sim::with(|w| w.now += 2500),
            Fails => sim::with(|w| w.fails = true),
            Interrupts => sim::with(|w| w.interrupts = true),
            Storms => sim::with(|w| w.storms = true),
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
            AsksLong(i) => {
                let p = &mut self.peers[i];
                p.asked += 1;
                let b = format!("GET /{i}{} HTTP/1.1\r\nhost:abcde\r\n\r\n", (b'a' + p.asked) as char).into_bytes();
                assert_eq!(b.len(), SCRATCH);
                self.send(i, b);
            }
            Posts(i) => {
                let p = &mut self.peers[i];
                p.asked += 1;
                let at = (b'a' + p.asked) as char;
                let mut b = format!("POST /{i}{at} HTTP/1.1\r\nhost:a\r\ncontent-length:{BODY}\r\n\r\n").into_bytes();
                b.extend((0..BODY / 2).map(|n| n as u8));
                p.owes = BODY - BODY / 2;
                self.send(i, b);
                // The rest is no other sending.
                self.peers[i].sends -= 1;
            }
            Rest(i) => {
                let n = std::mem::take(&mut self.peers[i].owes);
                self.send(i, (BODY - n..BODY).map(|n| n as u8).collect());
            }
            Halves(i) => {
                self.send(i, b"GET /".into());
                self.peers[i].let_go = true;
                return self.act(Ends(i));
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
            Answers(i) => return self.answer(i, LAST, false),
            AnswersLong(i) => return self.answer(i, LONG, false),
            Declines(i) => return self.answer(i, LAST, true),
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
                self.aborted.push(r.peer);
                return self.say(record(3, &[&r.id.to_le_bytes()]));
            }
            Begins(i) | BeginsLittle(i) => {
                let n = if m == Begins(i) { LONG } else { LAST };
                let r = &mut self.asked[i];
                (r.begun, r.in_time) = (true, self.core.holds(r.id));
                let p = &mut self.peers[r.peer];
                p.let_go |= r.streams;
                p.declined = false;
                p.said += n * r.in_time as usize;
                let id = r.id;
                return self.say(answer(id, 2 | 4, n));
            }
            Finishes(i) => {
                let r = self.asked.remove(i);
                self.over.push(r.id);
                self.peers[r.peer].said += LAST * r.in_time as usize;
                return self.say(record(
                    2,
                    &[&r.id.to_le_bytes(), &1u32.to_le_bytes(), &(LAST as u32).to_le_bytes(), &[b'x'; LAST]],
                ));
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
                self.misses = sim::with(|w| w.storms);
                // Those who had connected, as far as there was room.
                let waiting = || sim::with(|w| w.waiting.len());
                let (before, room) = (waiting(), self.free(true));
                self.say(record(4, &[]))?;
                if !self.misses && waiting() > before.saturating_sub(room) {
                    return Err("the stop leaves out one who had connected".into());
                }
                return Ok(());
            }
            Forces => {
                (self.stopped, self.forced) = (true, true);
                // Dart knows none of them any more, and none of them gets more.
                self.over.extend(self.asked.drain(..).map(|r| r.id));
                for i in 0..self.peers.len() {
                    if self.peers[i].is_client && self.peers[i].id == 0 {
                        self.peers[i].let_go = true;
                        self.aborted.push(i);
                    }
                }
                self.say(record(12, &[]))?;
                return match self.core.open_connections() {
                    0 => Ok(()),
                    n => Err(format!("{n} connections outlive the end of their server")),
                };
            }
            Connects => {
                let id = 100 + self.peers.len() as u64;
                self.say(record(
                    5,
                    &[&id.to_le_bytes(), &1_000_000u32.to_le_bytes(), &[80, 0, 4, 0], &[127, 0, 0, 1], &[0; 4]],
                ))?;
                self.peers.push(Peer::new(sim::with(|w| w.last()), id, false));
            }
            ConnectsHere | ConnectsNowhere => {
                let id = 100 + self.peers.len() as u64;
                let is_there = m == ConnectsHere;
                let path: &[u8] = if is_there { b"/there" } else { b"/where" };
                self.say(record(
                    5,
                    &[&id.to_le_bytes(), &1_000_000u32.to_le_bytes(), &[80, 0, path.len() as u8, 1], path, &[0; 2]],
                ))?;
                // One that failed has no socket.
                let sock = if is_there { sim::with(|w| w.last()) } else { 0 };
                let mut peer = Peer::new(sock, id, false);
                (peer.local, peer.connected, peer.reset) = (true, is_there, !is_there);
                self.peers.push(peer);
            }
            Writes(i) | WritesLittle(i) => {
                let p = &mut self.peers[i];
                let n = if m == Writes(i) { 304 } else { 8 };
                p.writes += 1;
                p.said += n;
                let rec = bytes(6, p.id, &vec![b'x'; n]);
                return self.say(rec);
            }
            Tells(i) => {
                let p = &mut self.peers[i];
                p.asks = Some(p.said);
                let rec = record(10, &[&p.id.to_le_bytes()]);
                return self.say(rec);
            }
            Shuts(i) => {
                let p = &mut self.peers[i];
                p.shut = true;
                let rec = record(9, &[&p.id.to_le_bytes()]);
                return self.say(rec);
            }
            Pauses(i) | Resumes(i) => {
                let p = &mut self.peers[i];
                p.paused = m == Pauses(i);
                let rec = record(8, &[&p.id.to_le_bytes(), &(p.paused as u32).to_le_bytes(), &[0; 4]]);
                return self.say(rec);
            }
            Deafens(i) => {
                let p = &mut self.peers[i];
                p.deaf = true;
                let rec = record(8, &[&p.id.to_le_bytes(), &2u32.to_le_bytes(), &[0; 4]]);
                return self.say(rec);
            }
            Closes(i) => {
                let silent = self.core.backlog() == 0;
                let p = &mut self.peers[i];
                (p.let_go, p.silent, p.closed) = (true, silent, Some(sim::with(|w| w.now)));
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

    fn answer(&mut self, i: usize, n: usize, declines: bool) -> Is {
        let r = self.asked.remove(i);
        // One that is gone gets nothing, and Dart is about to hear of it.
        let gets = n * self.core.holds(r.id) as usize;
        self.over.push(r.id);
        let p = &mut self.peers[r.peer];
        // The connection ends with the answer when its body has not.
        p.let_go |= r.streams;
        p.declined = declines;
        p.said += gets;
        self.say(answer(r.id, if declines { 8 } else { 0 }, n))
    }

    /// Whether Dart heard anything.
    fn turn(&mut self, room: usize) -> Result<bool, String> {
        let mut to = [0; TO];
        let n = match self.core.turn(&[], &mut to[..room], Duration::ZERO) {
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
        if self.forced && matches!(kind, 1 | 2 | 3 | 8) {
            return Err(format!("record {kind} of a server that has ended"));
        }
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
            self.asked.push(Asked {
                id,
                peer: i,
                streams: u32_at(b, 52) & 1 != 0,
                waiting: 0,
                begun: false,
                in_time: true,
            });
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
                // The body stopped: its time is over, or half of the client
                // left. What came of it is no matter then.
                2 if number == 408 && sim::with(|w| w.now) - p.body < self.scene.body * 1000 => {
                    return Err(format!("the body of peer {} is given up before its time", r.peer));
                }
                2 if r.streams
                    && (number == 408 && (self.is_late || self.scene.body < 1000)
                        || number == 400 && p.fin && p.owes > 0) =>
                {
                    r.streams = false;
                    p.let_go = true;
                }
                2 if !r.streams || number > 1 => return Err(format!("a body with {number}, streams: {}", r.streams)),
                2 => {
                    r.streams = number == 0;
                    r.waiting += data.len();
                    return p.takes(data, r.peer);
                }
                // Half of a client that left still reads its answer. Without
                // the rest of its body and without an answer it is gone.
                3 if p.fin && !p.reset && !p.let_go && (p.owes == 0 || r.begun && r.in_time) => {
                    return Err(format!("peer {} still reads, and its request is dropped", r.peer));
                }
                // It was told that the body stopped, and said nothing.
                3 if (self.is_late || self.scene.body < 1000) && p.let_go && !r.begun => {
                    p.gone = true;
                    self.over.push(self.asked.remove(at).id);
                }
                // It took nothing of its answer for as long as it may.
                3 if r.begun && sim::with(|w| w.now) - p.stall >= self.scene.all * 1000 => {
                    p.gone = true;
                    self.over.push(self.asked.remove(at).id);
                }
                3 if !p.reset && !p.fin => {
                    return Err(format!("peer {} is there, and Dart hears that it left", r.peer));
                }
                3 => {
                    p.gone = true;
                    let r = self.asked.remove(at);
                    self.over.push(r.id);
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
        // One that Dart connected to: what it said comes before the error that it
        // is gone, whether Dart pauses or not, as long as it wants them. Of one that
        // refused what Dart said, so much of it: it may never end.
        let owed = if p.got() < p.said { p.sent.len().min(ALLOWED) } else { p.sent.len() };
        if kind == 6 && number != 0 && !p.is_client && !p.let_go && !p.deaf && p.seen < owed {
            return Err(format!("peer {i} is lost before its last words"));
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
            // Nobody accepted it in all that time.
            (4, 110) if self.is_late && !p.connected => p.gone = true,
            // It closed, and Dart had something for it.
            (6, 32) if p.local && p.fin && p.got() < p.said => p.gone = true,
            (7, _) => match p.asks.take() {
                Some(said) if p.got() >= said => {}
                Some(_) => return Err(format!("not all for peer {i} is sent, and Dart hears that it is")),
                None => return Err(format!("Dart hears that all is sent to peer {i}, and has not asked")),
            },
            (6, n) if p.failed && n == sim::NO_ROOM as u32 => p.gone = true,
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
            if self.peers[i].owes > 0 && !self.peers[i].fin && !self.peers[i].reset {
                self.step(Move::Rest(i))?;
            }
            if self.peers[i].paused && !self.peers[i].gone && !self.peers[i].let_go {
                self.step(Move::Resumes(i))?;
            }
        }
        // The system takes sockets again, and a tick looks for who waits.
        sim::with(|w| w.fails = false);
        if self.peers.iter().any(|p| p.failed) {
            sim::with(|w| w.now += 2500);
        }
        self.settle(true)?;
        self.nobody_is_forgotten()?;
        self.the_closed_leave()
    }

    /// The peers say and read nothing more. Dart takes and answers what it has
    /// heard, and time goes on: each deadline has to end its connection.
    pub fn fall_silent(&mut self) -> Is {
        self.is_late = true;
        for _ in 0..6 {
            self.settle(false)?;
            sim::with(|w| w.now += 1_001_000);
        }
        self.settle(false)?;
        let stays = |p: &Peer| {
            p.is_client && p.id == 0 && sim::with(|w| w.socks.contains_key(&p.sock) && !w.waiting.contains(&p.sock))
        };
        match self.peers.iter().position(stays) {
            Some(i) => Err(format!("peer {i} says and reads nothing, and its connection stays for ever")),
            None => Ok(()),
        }
    }

    /// Until nobody has anything to say; the clock stands still. With `reads`
    /// the peers read what comes.
    fn settle(&mut self, reads: bool) -> Is {
        let mut quiet = 0;
        for _ in 0..500 {
            self.step(Move::Turn)?;
            let mut said = self.heard;
            while let Some(i) = self.asked.iter().position(|r| r.waiting > 0) {
                self.step(Move::Took(i))?;
                said = true;
            }
            while let Some(i) = self.asked.iter().position(|r| !r.streams || r.begun) {
                self.step(if self.asked[i].begun { Move::Finishes(i) } else { Move::Answers(i) })?;
                said = true;
            }
            for i in (0..self.peers.len()).filter(|_| reads) {
                self.step(Move::Reads(i))?;
            }
            let is_behind = self.core.due().is_some_and(|t| t <= crate::sim::time::Instant::now());
            quiet = if said || is_behind || sim::with(|w| w.is_ready()) { 0 } else { quiet + 1 };
            if quiet == 2 {
                return Ok(());
            }
        }
        Err("it never comes to rest".into())
    }

    /// How many more clients the core may take. At a stop none is held by those
    /// to whom it has said all: they have only their last word to say, or are
    /// idle, or have left, or sent a next request behind the answered one, read
    /// or not, which the core does not serve.
    fn free(&self, at_a_stop: bool) -> usize {
        sim::with(|w| {
            let has_room = || self.peers.iter().all(|p| p.sent.is_empty() || p.is_half());
            let is_owed = |i: usize, p: &Peer| {
                if p.id != 0 || p.reset {
                    return p.id != 0;
                }
                self.asked.iter().any(|r| r.peer == i)
                    || self.core.waits_to_send(p.sock) == Some(true)
                    || if p.seen < p.sent.len() {
                        // One that left within its request is gone, if there is
                        // room to read so far.
                        self.core.listens_to(p.sock) && !(p.is_half() && has_room())
                    } else {
                        // It has just connected, and its request may be on the way.
                        p.seen == 0 && !p.fin
                    }
            };
            let is_in = |(i, p): &(usize, &Peer)| {
                p.is_client
                    && w.socks.get(&p.sock).is_some_and(|s| !at_a_stop || !s.shut && is_owed(*i, p))
                    && !w.waiting.contains(&p.sock)
            };
            self.scene.room.saturating_sub(self.peers.iter().enumerate().filter(is_in).count())
        })
    }

    /// Whether somebody waits to be accepted though there is room.
    fn has_room(&self) -> bool {
        self.free(false) > 0 && sim::with(|w| !w.waiting.is_empty())
    }

    /// What Dart closed is gone when its time is over, whatever the peer does.
    fn the_closed_leave(&mut self) -> Is {
        let is_there =
            |p: &&Peer| p.let_go && sim::with(|w| w.socks.contains_key(&p.sock) && !w.waiting.contains(&p.sock));
        for _ in 0..60 {
            if !self.peers.iter().any(|p| is_there(&p)) {
                break;
            }
            sim::with(|w| w.now += 2500);
            self.step(Move::Turn)?;
        }
        if self.peers.iter().any(|p| is_there(&p)) {
            return Err("a socket that Dart closed stays".into());
        }
        // When the core was full, a tick looks for who waits.
        if self.has_room() && !self.stopped {
            sim::with(|w| w.now += 2500);
            self.step(Move::Turn)?;
        }
        if self.has_room() && !self.stopped {
            return Err("a client waits though there is room".into());
        }
        // Nobody says anything more: every connection has an end.
        for _ in 0..4 {
            sim::with(|w| w.now += 1_001_000);
            self.settle(true)?;
        }
        let stays = |p: &Peer| p.is_client && p.id == 0 && self.core.waits_to_send(p.sock).is_some();
        match self.peers.iter().position(stays) {
            Some(i) => Err(format!("the connection of peer {i} stays for ever")),
            None => Ok(()),
        }
    }

    fn nobody_is_forgotten(&self) -> Is {
        // Who the core has no room for waits until there is some, or until the
        // system sends it away with the listener.
        let waits = |p: &Peer| {
            (self.forced || self.misses || self.scene.room < 100) && sim::with(|w| w.waiting.contains(&p.sock))
        };
        for (i, p) in self.peers.iter().enumerate() {
            if waits(p) {
                continue;
            }
            let got = p.got();
            if p.local && p.fin && !p.reset && !p.let_go && !p.gone && got < p.said {
                return Err(format!("Dart never hears that peer {i} refused what was for it"));
            }
            // One that took nothing for so long after Dart closed it is cut.
            let is_late = p.closed.is_some_and(|t| sim::with(|w| w.now) - t >= LINGER);
            let is_cut = is_late || p.let_go && p.id == 0 && self.aborted.contains(&i);
            if !p.reset && !p.failed && !(p.local && p.fin) && !is_cut && got < p.said {
                return Err(format!("peer {i} got {got} of the {} bytes of its answers", p.said));
            }
            if p.asks.is_some() && p.listens() {
                return Err(format!("Dart asked whether all is sent to peer {i}, and never hears it"));
            }
            if p.shut && p.listens() && sim::with(|w| w.socks.get(&p.sock).is_some_and(|s| !s.shut)) {
                return Err(format!("peer {i} never hears that Dart ended its side"));
            }
            let (there, left) = sim::with(|w| w.socks.get(&p.sock).map_or((false, 0), |s| (true, s.inbox.len())));
            let has_right = !p.let_go
                && !p.deaf
                && !p.reset
                && !p.failed
                && !(p.local && p.gone)
                && !(self.stopped && p.is_client && p.id == 0);
            if has_right && p.seen < p.sent.len() {
                return Err(format!("{} bytes of peer {i} never came to Dart", p.sent.len() - p.seen));
            }
            // A socket that Dart closed has its deadlines: see below.
            let there = there && !(p.id != 0 && p.let_go);
            if there && left > 0 && !p.deaf {
                return Err(format!("{left} bytes of peer {i} are never read"));
            }
            if there && p.reset {
                return Err(format!("peer {i} was reset, and its socket stays"));
            }
            if there && p.fin && p.id == 0 {
                return Err(format!("peer {i} has left, and its connection stays"));
            }
            if p.id != 0 && !p.let_go && (p.reset && !p.gone || p.fin && !p.ended && !p.gone && !p.deaf) {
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
    /// When the core ended its side.
    fn parted(&self) -> Option<u64> {
        sim::with(|w| w.shut.get(&self.sock).copied())
    }

    fn new(sock: u32, id: u64, is_client: bool) -> Self {
        let now = sim::with(|w| w.now);
        Peer {
            sock,
            id,
            is_client,
            sent: Vec::new(),
            seen: 0,
            sends: 0,
            asked: 0,
            owes: 0,
            said: 0,
            idle: now,
            stall: now,
            body: now,
            fin: false,
            reset: false,
            connected: is_client,
            opened: false,
            ended: false,
            gone: false,
            paused: false,
            deaf: false,
            let_go: false,
            silent: false,
            local: false,
            writes: 0,
            asks: None,
            shut: false,
            closed: None,
            declined: false,
            failed: false,
            is_done: false,
        }
    }

    /// It left within its first request.
    fn is_half(&self) -> bool {
        self.sent == b"GET /"
    }

    /// It is there for what Dart writes, and Dart has not closed it.
    fn listens(&self) -> bool {
        self.opened && !self.gone && !self.let_go && !self.reset && !(self.local && self.fin)
    }

    /// The `x` that it took.
    fn got(&self) -> usize {
        sim::with(|w| w.got.get(&self.sock).copied().unwrap_or(0))
    }

    fn takes(&mut self, data: &[u8], i: usize) -> Is {
        if !self.sent[self.seen..].starts_with(data) {
            return Err(format!("{} bytes that peer {i} did not send next", data.len()));
        }
        self.seen += data.len();
        Ok(())
    }
}
