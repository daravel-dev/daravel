//! The system under `ffi.rs` for Loom: a poll, its waker, a clock, and a core
//! that does nothing but take what the poll has. It stands in for epoll as
//! far as the helper thread sees it:
//!
//! - The descriptor of the poll can be read as long as an event or a wake
//!   lies in it, also one that came before the wait, and until Dart's turn
//!   takes it.
//! - A wait ends when there is something in it or when its time is over. The
//!   clock moves only when a scene says so. A wait that is not told of a
//!   shorter deadline therefore never ends, and Loom calls that a deadlock.
//! - Between reading the clock and waiting no time passes. In life some may,
//!   and the wait then ends that much later.
//!
//! What tells one thread of the other here has a lock of Loom's own around
//! it, so it also puts their memory in order, as the calls of a kernel do in
//! practice. The bookkeeping of the scenes uses plain cells instead: Loom does
//! not see them, and they put nothing in order.
use std::cell::{Cell, RefCell};
use std::io;
use std::net::SocketAddr;
use std::sync::Arc as Shared;
use std::time::Duration;

use ::loom::sync::MutexGuard;
pub use ::loom::sync::atomic::Ordering;
pub use ::loom::sync::{Arc, Condvar, Mutex};
pub use ::loom::thread;

use crate::http::Limits;

/// Loom's, but a store is a swap whose answer nobody reads.
///
/// Loom 0.7.3 does not conclude that a store lies behind a swap when it lies
/// behind the store that the swap read, though nothing can lie between those
/// two (its `rt/atomic.rs` leaves "RMW Atomicity" open). It then lets the
/// helper read `false` from its own swap though it must see the `true` of an
/// arm after it, and reports a deadlock that no machine can have. As swaps,
/// the writes lie in the order in which they ran. No order is lost by that:
/// Dart writes one after the other, and each swap of the helper lies right
/// behind the write it read, so a later write of Dart is behind it anyway.
/// What it hides: a relaxed store hands on what an earlier release did.
pub struct AtomicBool(::loom::sync::atomic::AtomicBool);

impl AtomicBool {
    pub fn new(value: bool) -> Self {
        Self(::loom::sync::atomic::AtomicBool::new(value))
    }

    pub fn load(&self, order: Ordering) -> bool {
        self.0.load(order)
    }

    pub fn store(&self, value: bool, order: Ordering) {
        self.0.swap(value, order);
    }

    pub fn swap(&self, value: bool, order: Ordering) -> bool {
        self.0.swap(value, order)
    }
}

thread_local! {
    /// All threads of a Loom run are on one of the system.
    static KERNEL: RefCell<Option<Shared<Kernel>>> = const { RefCell::new(None) };
}

pub struct Kernel {
    lists: Mutex<Lists>,
    changed: Condvar,
    /// Milliseconds.
    now: Cell<u64>,
    /// The clock as the helper read it before it waits.
    read: Cell<u64>,
}

#[derive(Default)]
struct Lists {
    /// Events of sockets that no turn has taken.
    events: u8,
    woken: bool,
    /// The core is gone, and the poll with it.
    closed: bool,
}

impl Kernel {
    /// A new one for this run.
    pub fn boot() -> Shared<Self> {
        let kernel = Shared::new(Kernel {
            lists: Mutex::new(Lists::default()),
            changed: Condvar::new(),
            now: Cell::new(1),
            read: Cell::new(0),
        });
        KERNEL.with(|k| *k.borrow_mut() = Some(kernel.clone()));
        kernel
    }

    fn get() -> Shared<Self> {
        KERNEL.with(|k| k.borrow().clone()).expect("no scene runs")
    }

    fn lists(&self) -> MutexGuard<'_, Lists> {
        self.lists.lock().unwrap()
    }

    /// Something comes on a socket.
    pub fn event(&self) {
        self.lists().events += 1;
        self.changed.notify_all();
    }

    /// It is `ms` now.
    pub fn clock(&self, ms: u64) {
        let lists = self.lists();
        self.now.set(ms);
        drop(lists);
        self.changed.notify_all();
    }

    /// Returns once the last who held the core has let go of it.
    pub fn until_closed(&self) {
        let mut lists = self.lists();
        while !lists.closed {
            lists = self.changed.wait(lists).unwrap();
        }
    }
}

// SAFETY: Loom runs its threads one at a time, on one thread of the system.
unsafe impl Send for Kernel {}
unsafe impl Sync for Kernel {}

#[derive(Clone, Copy, PartialEq, PartialOrd, Debug)]
pub struct Instant(pub u64);

impl Instant {
    pub fn now() -> Self {
        Instant(Kernel::get().now.get())
    }

    pub fn saturating_duration_since(&self, now: Instant) -> Duration {
        Kernel::get().read.set(now.0);
        Duration::from_millis(self.0.saturating_sub(now.0))
    }
}

pub mod libc {
    #![allow(non_camel_case_types)]
    use super::Kernel;

    pub const POLLIN: i16 = 1;

    pub struct pollfd {
        pub fd: i32,
        pub events: i16,
        pub revents: i16,
    }

    /// # Safety
    /// None is needed: it is `unsafe` as the real one is.
    pub unsafe fn poll(p: &mut pollfd, n: u64, ms: i32) -> i32 {
        assert!(p.fd == super::FD && p.events == POLLIN && n == 1);
        let kernel = Kernel::get();
        let until = u64::try_from(ms).ok().map(|ms| kernel.read.get() + ms);
        let mut lists = kernel.lists();
        loop {
            assert!(!lists.closed, "a wait on a poll that is closed");
            if lists.events > 0 || lists.woken {
                p.revents = POLLIN;
                return 1;
            }
            if until.is_some_and(|until| kernel.now.get() >= until) {
                return 0;
            }
            lists = kernel.changed.wait(lists).unwrap();
        }
    }
}

const FD: i32 = 3;

pub struct Poll;

impl Poll {
    pub fn registry(&self) -> &Self {
        self
    }
}

impl std::os::fd::AsRawFd for Poll {
    fn as_raw_fd(&self) -> i32 {
        FD
    }
}

pub struct Waker;

impl Waker {
    pub fn new(_: &Poll, _: mio::Token) -> io::Result<Self> {
        Ok(Waker)
    }

    pub fn wake(&self) -> io::Result<()> {
        let kernel = Kernel::get();
        kernel.lists().woken = true;
        kernel.changed.notify_all();
        Ok(())
    }
}

/// Knows no connection: a turn takes the events, and the deadline if it is
/// over.
pub struct Core {
    pub poll: Poll,
    due: Option<Instant>,
}

/// What [Core::turn] says of a deadline that was over, beside the number of
/// events.
pub const DUE: i64 = 100;

impl Core {
    pub fn new() -> io::Result<Self> {
        Ok(Core { poll: Poll, due: None })
    }

    /// `from`: the deadline from now on, in one byte, 0 for none; or nothing,
    /// and it stays. It never waits: that something comes while a turn waits
    /// is the same to the helper as that it came before.
    pub fn turn(&mut self, from: &[u8], _: &mut [u8], _: Duration) -> i64 {
        if let Some(ms) = from.first() {
            self.due = (*ms > 0).then_some(Instant(*ms as u64));
        }
        let kernel = Kernel::get();
        let mut lists = kernel.lists();
        lists.woken = false;
        let mut n = std::mem::take(&mut lists.events) as i64;
        if self.due.is_some_and(|due| due <= Instant::now()) {
            self.due = None;
            n += DUE;
        }
        n
    }

    pub fn due(&self) -> Option<Instant> {
        self.due
    }

    pub fn reset(&mut self) {
        self.due = None;
    }

    // What the helper has no part in.
    pub fn more(&mut self, _: &mut [u8]) -> i64 {
        0
    }
    pub fn listen(&mut self, _: SocketAddr, _: bool, _: Limits) -> io::Result<u16> {
        Ok(0)
    }
    pub fn beside(&self) -> bool {
        false
    }
    pub fn open_connections(&self) -> usize {
        0
    }
    pub fn closing(&self) -> usize {
        0
    }
    pub fn census(&self) -> [u64; 1] {
        [0]
    }
}

impl Drop for Core {
    fn drop(&mut self) {
        // One that Loom gave up in the middle says nothing more.
        if std::thread::panicking() {
            return;
        }
        let kernel = Kernel::get();
        let mut lists = kernel.lists();
        assert!(!lists.closed, "the core is freed twice");
        lists.closed = true;
        drop(lists);
        kernel.changed.notify_all();
    }
}
