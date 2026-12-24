//! What Dart does (the first thread), what the world does meanwhile (the
//! third), and what the helper of [dn_open] owes them. A post that never
//! comes, or a helper that never ends, is a deadlock to Loom.
use std::cell::{Cell, RefCell};
use std::ffi::c_void;
use std::sync::Arc as Shared;
use std::sync::atomic::{AtomicU64, Ordering};

use ::loom::model::Builder;

use super::system::{Condvar, DUE, Kernel, Mutex, thread};
use crate::core::BROKEN;
use crate::ffi::{POST, dn_close, dn_open, dn_turn};

/// Deadlines and times, in milliseconds.
const SOON: u8 = 10;
const LATE: u8 = 100;

thread_local! {
    static PORT: RefCell<Option<Shared<Port>>> = const { RefCell::new(None) };
}

/// The port of the isolate, and what is remembered of the posts. The cells
/// put nothing in order: Loom does not know of them.
#[derive(Default)]
struct Port {
    queue: Mutex<Queue>,
    came: Condvar,
    /// How many posts may come: one for the arm, and one for the arm before
    /// if that was taken and its post is still under way.
    posts: Cell<u32>,
    /// [dn_close] has returned.
    closed: Cell<bool>,
    /// A panic cannot leave [post].
    fault: Cell<Option<&'static str>>,
}

#[derive(Default)]
struct Queue {
    messages: u32,
    gone: bool,
    /// Somebody found it gone.
    missed: bool,
}

// SAFETY: as for the kernel: Loom runs one thread at a time.
unsafe impl Send for Port {}
unsafe impl Sync for Port {}

impl Port {
    fn gone(&self) {
        self.queue.lock().unwrap().gone = true;
    }

    fn check(&self) {
        if let Some(fault) = self.fault.get() {
            panic!("{fault}");
        }
    }
}

unsafe extern "C" fn post(_: i64, _: i64) -> bool {
    let port = PORT.with(|p| p.borrow().clone()).unwrap();
    // First, so that others may run between the helper's last look and this.
    let mut queue = port.queue.lock().unwrap();
    match port.posts.get().checked_sub(1) {
        Some(n) => port.posts.set(n),
        None => port.fault.set(Some("more posts than arms")),
    }
    if port.closed.get() {
        port.fault.set(Some("a post after the close"));
    }
    if queue.gone {
        queue.missed = true;
    } else {
        queue.messages += 1;
    }
    port.came.notify_all();
    // After a fault it leaves, so that the scene ends and says which.
    !queue.gone && port.fault.get().is_none()
}

/// The isolate, as `core.dart` calls the library.
struct Dart {
    core: i64,
    kernel: Shared<Kernel>,
    port: Shared<Port>,
    /// What the turns took, and what the last one said.
    events: i64,
    dues: i64,
    last: i64,
}

impl Dart {
    fn open() -> Self {
        let kernel = Kernel::boot();
        let port = Shared::new(Port::default());
        PORT.with(|p| *p.borrow_mut() = Some(port.clone()));
        let core = dn_open(7);
        assert!(core != 0);
        Dart { core, kernel, port, events: 0, dues: 0, last: 1 }
    }

    /// `due`: when the core has something to do from now on, 0 for never.
    fn turn(&mut self, due: Option<u8>) {
        let from = due.as_slice();
        let mut to = [0u8; 8];
        self.port.posts.set(self.port.posts.get().min(1) + 1);
        // SAFETY: the core is open, and the buffers are here.
        let n = unsafe { dn_turn(self.core, from.as_ptr(), from.len() as i64, to.as_mut_ptr(), 8, 0) };
        // A panic of Loom's would end as this.
        assert!(n != BROKEN, "the core panicked");
        if n != 0 {
            // It did not arm.
            self.port.posts.set(self.port.posts.get().saturating_sub(1));
        }
        self.events += n % DUE;
        self.dues += n / DUE;
        self.last = n;
    }

    /// Sleeps until the helper posts.
    fn sleep(&self) {
        let mut queue = self.port.queue.lock().unwrap();
        while queue.messages == 0 {
            queue = self.port.came.wait(queue).unwrap();
        }
        queue.messages -= 1;
    }

    /// As an isolate with nothing else to do: a turn for each post, and one
    /// after each that had something, until it has had all this.
    fn until(&mut self, events: i64, dues: i64) {
        let mut turns = 0;
        while (self.events, self.dues) != (events, dues) {
            if self.last == 0 {
                self.sleep();
            }
            self.turn(None);
            turns += 1;
            assert!(turns < 12, "it posts for nothing, without end");
        }
    }

    /// As `NativeCore.close`, and then all has to come to rest.
    fn close(self) {
        // SAFETY: once, and nothing after it.
        unsafe { dn_close(self.core as *const c_void) };
        self.port.closed.set(true);
        self.kernel.until_closed();
        self.port.check();
    }
}

/// How often Loom may stop a thread that could go on, in one order;
/// `LOOM_MAX_PREEMPTIONS` says otherwise.
const SWITCHES: usize = 4;

/// Every order of the threads of `scene` with so many switches.
fn all(name: &str, scene: impl Fn() + Sync + Send + 'static) {
    let _ = POST.set(post);
    let runs = Shared::new(AtomicU64::new(0));
    let (began, count) = (std::time::Instant::now(), runs.clone());
    let mut loom = Builder::new();
    loom.max_branches = 10_000;
    loom.preemption_bound = loom.preemption_bound.or(Some(SWITCHES));
    loom.check(move || {
        count.fetch_add(1, Ordering::Relaxed);
        scene();
    });
    println!("{name}: {} orders, {:.1?}", runs.load(Ordering::Relaxed), began.elapsed());
}

/// Before, while and after Dart arms.
#[test]
fn an_event_wakes_dart() {
    all("an event", || {
        let mut dart = Dart::open();
        let kernel = dart.kernel.clone();
        let world = thread::spawn(move || kernel.event());
        dart.turn(Some(0));
        dart.until(1, 0);
        world.join().unwrap();
        dart.close();
    });
}

#[test]
fn two_events_wake_dart() {
    all("two events", || {
        let mut dart = Dart::open();
        let kernel = dart.kernel.clone();
        let world = thread::spawn(move || {
            kernel.event();
            kernel.event();
        });
        dart.turn(Some(0));
        dart.until(2, 0);
        world.join().unwrap();
        dart.close();
    });
}

#[test]
fn a_deadline_wakes_dart() {
    all("a deadline", || {
        let mut dart = Dart::open();
        let kernel = dart.kernel.clone();
        let world = thread::spawn(move || kernel.clock(SOON as u64));
        dart.turn(Some(SOON));
        dart.until(0, 1);
        world.join().unwrap();
        dart.close();
    });
}

/// The helper may wait for the late one already, or not yet: it is told.
fn a_shorter_wait(name: &str, first: u8) {
    all(name, move || {
        let mut dart = Dart::open();
        dart.turn(Some(first));
        dart.turn(Some(SOON));
        // The clock goes no further, so the first deadline helps nobody.
        let kernel = dart.kernel.clone();
        let world = thread::spawn(move || kernel.clock(SOON as u64));
        dart.until(0, 1);
        world.join().unwrap();
        dart.close();
    });
}

#[test]
fn a_shorter_deadline_wakes_dart() {
    a_shorter_wait("a shorter deadline", LATE);
}

#[test]
fn a_deadline_after_none_wakes_dart() {
    a_shorter_wait("a deadline after none", 0);
}

/// Dart took the wake for the shorter deadline itself, and arms once more.
#[test]
fn a_wake_that_dart_took_is_not_missed() {
    all("a wake that Dart took", || {
        let mut dart = Dart::open();
        for due in [LATE, SOON, SOON] {
            dart.turn(Some(due));
        }
        dart.kernel.clock(SOON as u64);
        dart.until(0, 1);
        dart.close();
    });
}

/// It is over before Dart arms, as what a turn left is.
#[test]
fn a_deadline_that_is_over_wakes_dart_at_once() {
    all("a deadline that is over", || {
        let mut dart = Dart::open();
        dart.turn(Some(SOON));
        dart.kernel.clock(SOON as u64);
        dart.until(0, 1);
        dart.close();
    });
}

#[test]
fn an_event_after_a_second_arm_wakes_dart() {
    all("arm twice", || {
        let mut dart = Dart::open();
        let kernel = dart.kernel.clone();
        let world = thread::spawn(move || kernel.event());
        dart.turn(Some(LATE));
        dart.turn(Some(0));
        dart.until(1, 0);
        world.join().unwrap();
        dart.close();
    });
}

/// Dart closes after so many turns, whatever the helper is at, while an event
/// comes or a deadline ends. The helper ends, posts nothing any more, and the
/// core is freed once.
fn a_close(name: &'static str, turns: &'static [u8], world: fn(&Kernel)) {
    all(name, move || {
        let mut dart = Dart::open();
        let kernel = dart.kernel.clone();
        let world = thread::spawn(move || world(&kernel));
        for due in turns {
            dart.turn(Some(*due));
        }
        dart.close();
        world.join().unwrap();
    });
}

#[test]
fn a_close_before_any_turn_ends_the_helper() {
    a_close("a close at once", &[], |kernel| kernel.event());
}

#[test]
fn a_close_beside_an_event_ends_the_helper() {
    a_close("a close beside an event", &[0], |kernel| kernel.event());
}

#[test]
fn a_close_beside_a_deadline_ends_the_helper() {
    a_close("a close beside a deadline", &[SOON], |kernel| kernel.clock(SOON as u64));
}

#[test]
fn a_close_after_two_arms_ends_the_helper() {
    a_close("a close after two arms", &[LATE, SOON], |kernel| kernel.event());
}

/// The isolate ends without a word: its port goes first, and some thread of
/// the VM closes the core, before or after the helper has found that out.
#[test]
fn an_isolate_that_is_gone_ends_the_helper() {
    all("an isolate that is gone", || {
        let mut dart = Dart::open();
        dart.turn(Some(0));
        let kernel = dart.kernel.clone();
        let world = thread::spawn(move || kernel.event());
        let vm = thread::spawn(move || {
            dart.port.gone();
            dart.close();
        });
        world.join().unwrap();
        vm.join().unwrap();
    });
}

/// The same, once the helper has surely found it out.
#[test]
fn a_close_after_the_helper_has_left_frees_the_core() {
    all("a helper that left", || {
        let mut dart = Dart::open();
        dart.turn(Some(0));
        dart.port.gone();
        dart.kernel.event();
        let mut queue = dart.port.queue.lock().unwrap();
        while !queue.missed {
            queue = dart.port.came.wait(queue).unwrap();
        }
        drop(queue);
        dart.close();
    });
}
