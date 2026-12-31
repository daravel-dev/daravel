//! The C ABI: the only module with `unsafe`. It turns pointers and lengths
//! into slices, stops panics, and wakes the isolate.
//!
//! Every function takes what Dart got from [dn_open]; Dart calls from one
//! isolate at a time and never again after [dn_close].
use std::alloc::Layout;
use std::ffi::{CStr, c_char, c_int, c_void};
use std::net::{IpAddr, SocketAddr};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::OnceLock;
use std::time::Duration;

use crate::core::{BROKEN, PANIC, WAKE};
use crate::http::Limits;
use crate::json;
#[cfg(unix)]
use crate::sync::libc;
use crate::sync::{Arc, AtomicBool, Condvar, Core, Instant, Mutex, Ordering, Waker, thread};

/// Changes with every change of a signature or a record. Not for a function or
/// a bit of a record that is added: Dart does without what a core has not.
pub const ABI: i32 = 6;

type Post = unsafe extern "C" fn(i64, i64) -> bool;
pub(crate) static POST: OnceLock<Post> = OnceLock::new();

pub struct Link {
    core: Mutex<Core>,
    /// The poll as a descriptor the helper can wait on.
    #[cfg(unix)]
    fd: i32,
    port: i64,
    base: Instant,
    /// Dart is idle and wants to be told.
    armed: AtomicBool,
    closed: AtomicBool,
    /// Where the helper is, and until when the deadlines rest.
    parked: Mutex<Parked>,
    cv: Condvar,
    /// Ends the helper's wait on the poll.
    waker: Waker,
}

struct Parked {
    /// It waits on `cv`.
    asleep: bool,
    /// It waits on the poll, for as long as `due` said then.
    polls: Option<Option<Instant>>,
    /// It posts, or is about to: a close waits for that.
    posts: bool,
    due: Option<Instant>,
}

/// # Safety
/// `p` points to `n` readable bytes for as long as the call lasts, or `n` is
/// 0 or less.
unsafe fn slice<'a, T>(p: *const T, n: i64) -> &'a [T] {
    match usize::try_from(n) {
        Ok(n) if n > 0 && !p.is_null() && p.is_aligned() && n <= isize::MAX as usize / size_of::<T>() => unsafe {
            std::slice::from_raw_parts(p, n)
        },
        _ => &[],
    }
}

/// # Safety
/// As [slice], writable and used by nobody else.
unsafe fn slice_mut<'a>(p: *mut u8, n: i64) -> &'a mut [u8] {
    match usize::try_from(n) {
        Ok(n) if n > 0 && !p.is_null() && n <= isize::MAX as usize => unsafe { std::slice::from_raw_parts_mut(p, n) },
        _ => &mut [],
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn dn_abi() -> i32 {
    ABI
}

/// Finds `Dart_PostInteger` in the table of `NativeApi.initializeApiDLData`.
/// 0, or -1 when this Dart has another table.
///
/// # Safety
/// `data` is `NativeApi.initializeApiDLData`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dn_init(data: *const c_void) -> i32 {
    #[repr(C)]
    struct Entry {
        name: *const c_char,
        function: *const c_void,
    }
    #[repr(C)]
    struct Api {
        major: c_int,
        minor: c_int,
        functions: *const Entry,
    }
    if data.is_null() {
        return -1;
    }
    // SAFETY: the layout of `DartApi` (dart_api_dl_impl.h), whose major
    // version changes when it does; the list ends with a null name.
    unsafe {
        let api = &*(data as *const Api);
        if api.major != 2 || api.functions.is_null() {
            return -1;
        }
        let mut e = api.functions;
        while !(*e).name.is_null() {
            if CStr::from_ptr((*e).name) == c"Dart_PostInteger" && !(*e).function.is_null() {
                let f = std::mem::transmute::<*const c_void, Post>((*e).function);
                let _ = POST.set(f);
                return 0;
            }
            e = e.add(1);
        }
    }
    -1
}

/// The core of one isolate; its helper posts to `port`. 0 when it cannot be.
#[unsafe(no_mangle)]
pub extern "C" fn dn_open(port: i64) -> i64 {
    let made = catch_unwind(|| {
        POST.get()?;
        let core = Core::new().ok()?;
        #[cfg(unix)]
        let fd = {
            use std::os::fd::AsRawFd;
            core.poll.as_raw_fd()
        };
        let waker = Waker::new(core.poll.registry(), WAKE).ok()?;
        let link = Arc::new(Link {
            waker,
            core: Mutex::new(core),
            #[cfg(unix)]
            fd,
            port,
            base: Instant::now(),
            armed: AtomicBool::new(false),
            closed: AtomicBool::new(false),
            parked: Mutex::new(Parked { asleep: false, polls: None, posts: false, due: None }),
            cv: Condvar::new(),
        });
        let helper = link.clone();
        thread::Builder::new()
            .name("daravel-idle".into())
            .stack_size(128 * 1024)
            .spawn(move || helper.wait_for_dart())
            .ok()?;
        Some(Arc::into_raw(link) as i64)
    });
    made.ok().flatten().unwrap_or(0)
}

impl Link {
    fn arm(&self, due: Option<Instant>) {
        let mut p = self.parked.lock().unwrap_or_else(|e| e.into_inner());
        p.due = due;
        self.armed.store(true, Ordering::Release);
        if p.asleep {
            p.asleep = false;
            // Without the lock, which is the first thing it takes: it would
            // wake only to wait for this thread.
            drop(p);
            self.cv.notify_one();
        } else if let Some(until) = p.polls
            && due.is_some_and(|due| until.is_none_or(|until| due < until))
        {
            let _ = self.waker.wake();
        }
    }

    /// The helper thread: sleeps while Dart works, watches the poll while
    /// Dart is idle, and tells it once when there is something.
    fn wait_for_dart(&self) {
        let mut is_heard = true;
        loop {
            let due = {
                let mut p = self.parked.lock().unwrap_or_else(|e| e.into_inner());
                if std::mem::take(&mut p.posts) && self.closed.load(Ordering::Acquire) {
                    self.cv.notify_one();
                }
                if !is_heard {
                    // The isolate is gone without having closed.
                    return;
                }
                while !self.armed.load(Ordering::Acquire) {
                    if self.closed.load(Ordering::Acquire) {
                        return;
                    }
                    p.asleep = true;
                    p = self.cv.wait(p).unwrap_or_else(|e| e.into_inner());
                }
                p.asleep = false;
                p.polls = Some(p.due);
                p.due
            };
            if self.closed.load(Ordering::Acquire) {
                return;
            }
            let ready = self.ready(due.map(|d| d.saturating_duration_since(Instant::now())));
            let posts = {
                let mut p = self.parked.lock().unwrap_or_else(|e| e.into_inner());
                p.polls = None;
                if self.closed.load(Ordering::Acquire) {
                    return;
                }
                let late = !ready && due.is_some_and(|d| d <= Instant::now());
                p.posts = (ready || late) && self.armed.swap(false, Ordering::AcqRel);
                p.posts
            };
            // Without the lock: Dart may run at once, on this core, and take it.
            if posts && let Some(post) = POST.get() {
                // SAFETY: Dart's own function, from a thread of ours; it may
                // be called with a port that is closed.
                is_heard = unsafe { post(self.port, 1) };
            }
        }
    }

    /// Whether the poll has an event, waiting at most `wait`: [Link::arm] ends
    /// it when something is due before.
    #[cfg(all(unix, not(miri)))]
    fn ready(&self, wait: Option<Duration>) -> bool {
        let ms = wait.map_or(-1, |w| w.as_micros().div_ceil(1000).min(60_000) as i32);
        let mut p = libc::pollfd { fd: self.fd, events: libc::POLLIN, revents: 0 };
        // SAFETY: one pollfd, which lives until the call returns; the
        // descriptor is open as long as this thread holds the link.
        unsafe { libc::poll(&mut p, 1, ms) > 0 }
    }

    /// Miri has no `poll`. This takes the event with it, which only a test
    /// without sockets may do.
    #[cfg(miri)]
    fn ready(&self, wait: Option<Duration>) -> bool {
        let ms = wait.map_or(-1, |w| w.as_micros().div_ceil(1000).min(60_000) as i32);
        let mut e = libc::epoll_event { events: 0, u64: 0 };
        // SAFETY: as above, with one event.
        unsafe { libc::epoll_wait(self.fd, &mut e, 1, ms) > 0 }
    }

    /// Windows has no descriptor of the poll to wait on. To be written with
    /// the port to Windows: the helper takes the core for short waits.
    #[cfg(not(unix))]
    fn ready(&self, wait: Option<Duration>) -> bool {
        thread::sleep(wait.unwrap_or(Duration::from_millis(1)).min(Duration::from_millis(1)));
        true
    }

    /// Runs `f` on the core. A panic does not reach Dart: the core starts
    /// anew, without anything that was on it, and Dart hears [BROKEN].
    fn with(&self, f: impl FnOnce(&mut Core) -> i64) -> i64 {
        // Nothing unwinds past the lock with the core in use.
        let mut core = self.core.lock().unwrap_or_else(|e| e.into_inner());
        catch_unwind(AssertUnwindSafe(|| f(&mut core))).unwrap_or_else(|_| {
            // What a second panic leaves, only the end of the process can
            // clean up; the supervisor starts another.
            if catch_unwind(AssertUnwindSafe(|| core.reset())).is_err() {
                std::process::abort();
            }
            BROKEN
        })
    }
}

/// # Safety
/// `link` came from [dn_open] and was not closed.
unsafe fn link<'a>(link: i64) -> &'a Link {
    unsafe { &*(link as *const Link) }
}

/// One turn of the loop ([Core::turn]): bytes written to `to`, 0 when there
/// is nothing (the helper then posts when there is), minus the size when a
/// record needs more room ([dn_more]), or [BROKEN].
///
/// Not a leaf call: it may wait, and a GC of another isolate must not.
///
/// # Safety
/// `l` as [link]; the buffers as [slice] and [slice_mut], in native memory.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dn_turn(l: i64, from: *const u8, len: i64, to: *mut u8, cap: i64, budget_us: i64) -> i64 {
    let (l, from, to) = unsafe { (link(l), slice(from, len), slice_mut(to, cap)) };
    l.armed.store(false, Ordering::Release);
    l.with(|core| {
        let n = core.turn(from, to, Duration::from_micros(budget_us.clamp(0, 10_000) as u64));
        if n == 0 {
            l.arm(core.due());
        }
        n
    })
}

/// The next records of a batch that did not fit, with a larger buffer.
///
/// # Safety
/// As [dn_turn].
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dn_more(l: i64, to: *mut u8, cap: i64) -> i64 {
    let (l, to) = unsafe { (link(l), slice_mut(to, cap)) };
    l.with(|core| core.more(to))
}

/// Listens; the port in the lower 16 bits, and in the next whether another
/// process listened on it before; or minus the error number of the system.
///
/// # Safety
/// `ip` points to `ip_len` (4 or 16) bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dn_listen(
    l: i64,
    ip: *const u8,
    ip_len: i64,
    port: i32,
    shared: bool,
    head_bytes: i64,
    head_fields: i64,
    inline: i64,
    max_connections: i64,
    idle_ms: i64,
    head_ms: i64,
    body_ms: i64,
    stall_ms: i64,
) -> i64 {
    let (l, ip) = unsafe { (link(l), slice(ip, ip_len)) };
    let ip: IpAddr = if let Ok(b) = <[u8; 4]>::try_from(ip) {
        b.into()
    } else if let Ok(b) = <[u8; 16]>::try_from(ip) {
        b.into()
    } else {
        return -22;
    };
    // As [core::PANIC] is, for the tests: this call can fail too.
    if port == -(PANIC as i32) {
        return l.with(|_| panic!("asked for by a test"));
    }
    let Ok(port) = u16::try_from(port) else { return -22 };
    let ms = |v: i64| Duration::from_millis(v.clamp(1, 86_400_000) as u64);
    let limits = Limits {
        head_bytes: usize::try_from(head_bytes.max(1024)).unwrap_or(usize::MAX),
        // A record counts them in 16 bits.
        head_fields: head_fields.clamp(1, u16::MAX as i64) as usize,
        inline: inline.max(0) as u64,
        idle: ms(idle_ms),
        head: ms(head_ms),
        body: ms(body_ms),
        // 0 is no limit: as good as never.
        stall: if stall_ms <= 0 { Duration::from_secs(10 * 365 * 86_400) } else { ms(stall_ms) },
        connections: usize::try_from(max_connections).ok().filter(|n| *n > 0).unwrap_or(usize::MAX),
    };
    l.with(|core| match core.listen(SocketAddr::new(ip, port), shared, limits) {
        Ok(port) => port as i64 | (core.beside() as i64) << 16,
        Err(e) => -(e.raw_os_error().unwrap_or(5) as i64),
    })
}

/// The system's words for its error `code`: how many bytes of them went to
/// `to`.
///
/// # Safety
/// As [slice_mut].
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dn_error(code: i32, to: *mut u8, cap: i64) -> i64 {
    let to = unsafe { slice_mut(to, cap) };
    let text = std::io::Error::from_raw_os_error(code).to_string();
    // Rust adds the number, which Dart keeps apart.
    let text = text.split(" (os error").next().unwrap_or("").as_bytes();
    let n = text.len().min(to.len());
    to[..n].copy_from_slice(&text[..n]);
    n as i64
}

/// How many HTTP connections are open.
///
/// # Safety
/// `l` as [link].
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dn_connections(l: i64) -> i64 {
    let l = unsafe { link(l) };
    l.with(|core| core.open_connections() as i64 | (core.closing() as i64) << 32)
}

/// What became of the connections of this core since it was opened: numbers
/// of 8 bytes that only grow, in the order of [End], with those accepted
/// before them. Writes as many as have room in `to`, and says how many there
/// are.
///
/// [End]: crate::http::End
///
/// # Safety
/// `l` as [link]; `to` as [slice_mut].
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dn_census(l: i64, to: *mut u8, cap: i64) -> i64 {
    let (l, to) = unsafe { (link(l), slice_mut(to, cap)) };
    l.with(|core| {
        let all = core.census();
        for (n, to) in all.iter().zip(to.as_chunks_mut::<8>().0) {
            *to = n.to_le_bytes();
        }
        all.len() as i64
    })
}

/// Ends everything the core holds. `l` is not valid any more. Also what
/// Dart runs when the isolate ends, on whatever thread that is.
///
/// # Safety
/// `l` as [link], once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dn_close(l: *const c_void) {
    let l = unsafe { Arc::from_raw(l as *const Link) };
    // The sockets now, not when the helper looks up.
    l.with(|core| {
        core.reset();
        0
    });
    l.closed.store(true, Ordering::Release);
    l.arm(Some(l.base));
    // No deadlock when it is the VM that closes: a post takes only the locks
    // of the VM's ports, of the port's isolate and of the thread pool, which
    // the thread that runs a finalizer never holds, and whose holders wait
    // for no safepoint. (But for `_getPorts` of the VM service, in a JIT; on
    // that the end of an isolate hangs without this wait too.)
    let mut p = l.parked.lock().unwrap_or_else(|e| e.into_inner());
    while p.posts {
        p = l.cv.wait(p).unwrap_or_else(|e| e.into_inner());
    }
}

/// What lies before the bytes of [dn_alloc]: the size of the whole.
const BEFORE: usize = 16;

fn layout(size: usize) -> Option<Layout> {
    Layout::from_size_align(size, BEFORE).ok()
}

/// `n` zeros at an address that is a multiple of 16, or null.
#[unsafe(no_mangle)]
pub extern "C" fn dn_alloc(n: i64) -> *mut u8 {
    let size = usize::try_from(n).ok().and_then(|n| n.checked_add(BEFORE));
    let Some((size, layout)) = size.and_then(|s| Some((s, layout(s)?))) else {
        return std::ptr::null_mut();
    };
    // SAFETY: the size is not 0, and has room for itself before the bytes.
    unsafe {
        let p = std::alloc::alloc_zeroed(layout);
        if p.is_null() {
            return p;
        }
        p.cast::<usize>().write(size);
        p.add(BEFORE)
    }
}

/// Takes the pointer alone, as a finalizer of Dart does.
///
/// # Safety
/// `p` came from [dn_alloc], and nobody uses it any more.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dn_free(p: *mut u8) {
    if p.is_null() {
        return;
    }
    // SAFETY: as [dn_alloc] left it.
    unsafe {
        let p = p.sub(BEFORE);
        if let Some(layout) = layout(p.cast::<usize>().read()) {
            std::alloc::dealloc(p, layout);
        }
    }
}

/// The columns of a row from `from` on as JSON ([json::columns]), behind
/// `at` bytes of `out`: the column it stopped at, times 2^40, and the length
/// of `out` then.
///
/// # Safety
/// The buffers as [slice] and [slice_mut].
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dn_json(
    plan: *const u8,
    plan_len: i64,
    bytes: *const u8,
    bytes_len: i64,
    cells: *const i32,
    cells_len: i64,
    first: i64,
    from: i64,
    out: *mut u8,
    cap: i64,
    at: i64,
) -> i64 {
    // SAFETY: as the caller promised.
    let (plan, bytes, cells, out) =
        unsafe { (slice(plan, plan_len), slice(bytes, bytes_len), slice(cells, cells_len), slice_mut(out, cap)) };
    let (from, at) = (from.max(0) as usize, (at.max(0) as usize).min(out.len()));
    let row = cells.get(first.max(0) as usize..).unwrap_or(&[]);
    // A panic is a fault of ours: Dart writes the row.
    let (i, n) =
        catch_unwind(AssertUnwindSafe(|| json::columns(plan, bytes, row, from, out, at))).unwrap_or((from, at));
    (i as i64) << 40 | n as i64
}

#[cfg(all(test, not(loom)))]
mod tests {
    use super::*;
    use crate::http::CENSUS;
    use std::sync::Weak;
    use std::sync::mpsc::{Sender, channel};

    static POSTS: Mutex<Option<Sender<i64>>> = Mutex::new(None);

    /// The port whose posts take their time; one began, and is over.
    const SLOW: i64 = 8;
    static BEGAN: AtomicBool = AtomicBool::new(false);
    static OVER: AtomicBool = AtomicBool::new(false);

    unsafe extern "C" fn post(port: i64, _: i64) -> bool {
        if port == SLOW {
            BEGAN.store(true, Ordering::Release);
            std::thread::sleep(Duration::from_millis(100));
            OVER.store(true, Ordering::Release);
            return true;
        }
        POSTS.lock().unwrap().as_ref().is_some_and(|to| to.send(port).is_ok())
    }

    #[test]
    fn the_helper_hears_of_a_shorter_wait_and_of_the_end() {
        let _ = POST.set(post);
        let (to, posts) = channel();
        *POSTS.lock().unwrap() = Some(to);
        let handle = dn_open(7);
        let weak: Weak<Link> = {
            let link = unsafe { Arc::from_raw(handle as *const Link) };
            let weak = Arc::downgrade(&link);
            let _ = Arc::into_raw(link);
            weak
        };
        // How long something takes says nothing on a busy machine: only that
        // it comes.
        let until = |what: &str, is_so: &dyn Fn() -> bool| {
            let end = Instant::now() + Duration::from_secs(30);
            while !is_so() {
                assert!(Instant::now() < end, "never: {what}");
                std::thread::sleep(Duration::from_millis(1));
            }
        };
        let polls = || unsafe { link(handle) }.parked.lock().unwrap().polls.is_some();
        // It waits for as long as it takes, then for 100 ms.
        unsafe { link(handle) }.arm(None);
        until("it waits", &polls);
        unsafe { link(handle) }.arm(Some(Instant::now() + Duration::from_millis(100)));
        posts.recv_timeout(Duration::from_secs(30)).expect("it waits as long as before");
        // The end while it waits: it leaves, and posts nothing.
        let mut to = [0; 1024];
        unsafe { dn_turn(handle, std::ptr::null(), 0, to.as_mut_ptr(), 1024, 0) };
        until("it waits again", &polls);
        unsafe { dn_close(handle as *const c_void) };
        until("it leaves", &|| weak.upgrade().is_none());
        assert!(posts.try_recv().is_err());
    }

    #[test]
    fn the_census_fills_what_room_there_is() {
        let _ = POST.set(post);
        let handle = dn_open(9);
        let mut to = [0xffu8; 8 * CENSUS + 8];
        unsafe {
            assert_eq!(dn_census(handle, std::ptr::null_mut(), 0), CENSUS as i64);
            // Two numbers, and no part of a third.
            assert_eq!(dn_census(handle, to.as_mut_ptr(), 20), CENSUS as i64);
            assert_eq!((&to[..16], to[16]), (&[0; 16][..], 0xff));
            dn_census(handle, to.as_mut_ptr(), to.len() as i64);
            assert_eq!((&to[..8 * CENSUS], to[8 * CENSUS]), (&[0; 8 * CENSUS][..], 0xff));
            dn_close(handle as *const c_void);
        }
    }

    /// The isolate may be gone once the close returns, and Dart's side of the
    /// port with it. The order of the two threads is for Loom (VERIFYING.md).
    #[test]
    fn a_close_waits_for_a_post_that_began() {
        let _ = POST.set(post);
        let handle = dn_open(SLOW);
        unsafe { link(handle) }.arm(Some(Instant::now()));
        let end = Instant::now() + Duration::from_secs(30);
        while !BEGAN.load(Ordering::Acquire) {
            assert!(Instant::now() < end, "never: it posts");
            std::thread::sleep(Duration::from_millis(1));
        }
        unsafe { dn_close(handle as *const c_void) };
        assert!(OVER.load(Ordering::Acquire), "it posts after the close");
    }

    #[test]
    fn memory_frees_by_its_address() {
        for n in [0, 1, 17, if cfg!(miri) { 1 << 12 } else { 1 << 20 }] {
            let p = dn_alloc(n);
            assert!(!p.is_null() && (p as usize).is_multiple_of(16));
            unsafe {
                assert!(slice(p, n).iter().all(|b| *b == 0));
                slice_mut(p, n).fill(0xff);
                dn_free(p);
            }
        }
        assert!(dn_alloc(-1).is_null() && dn_alloc(i64::MAX).is_null());
        unsafe { dn_free(std::ptr::null_mut()) };
    }

    #[test]
    fn a_length_or_a_pointer_that_makes_no_sense_is_no_bytes() {
        let cells = [1i32, 2, 3];
        let p = cells.as_ptr();
        unsafe {
            assert_eq!(slice(p, 3), [1, 2, 3]);
            for n in [0, -1, i64::MIN, i64::MAX, isize::MAX as i64 / 4 + 1] {
                assert!(slice(p, n).is_empty(), "{n}");
            }
            assert!(slice(std::ptr::null::<i32>(), 3).is_empty());
            assert!(slice(p.byte_add(1), 2).is_empty());
            let mut b = [7u8; 4];
            assert_eq!(slice_mut(b.as_mut_ptr(), 4).len(), 4);
            for n in [0, -1, i64::MIN] {
                assert!(slice_mut(b.as_mut_ptr(), n).is_empty(), "{n}");
            }
            assert!(slice_mut(std::ptr::null_mut(), 4).is_empty());
        }
    }

    /// Each buffer is as long as the call says, and no byte longer: Miri sees
    /// a read or a write past it.
    #[test]
    fn json_stays_in_its_buffers() {
        use json::forms::*;
        let mut plan = Vec::new();
        let mut bytes = Vec::new();
        let mut cells = Vec::new();
        for (form, value) in [
            (TEXT, &b"0123456789abcdef\"\n\xc3\xa9"[..]),
            (DIGITS, b"-120"),
            (INT64_BE, &i64::MIN.to_be_bytes()),
            (HIDDEN, b""),
            (DATE_TEXT, b"2026-01-02 03:04:05.12"),
            (DATE_MYSQL, &[0xea, 7, 1, 2, 3, 4, 5, 1, 0, 0, 0]),
            (DATE_PG_MICROS, &[0; 8]),
        ] {
            plan.extend_from_slice(&[form, 0, 2, 0, b',', b'k']);
            cells.extend_from_slice(&[bytes.len() as i32, (bytes.len() + value.len()) as i32]);
            bytes.extend_from_slice(value);
        }
        let call = |plan: &[u8], bytes: &[u8], cells: &[i32], first: i64, from: i64, out: &mut [u8], at: i64| {
            let of = |n: usize| n as i64;
            let end = unsafe {
                dn_json(
                    plan.as_ptr(),
                    of(plan.len()),
                    bytes.as_ptr(),
                    of(bytes.len()),
                    cells.as_ptr(),
                    of(cells.len()),
                    first,
                    from,
                    out.as_mut_ptr(),
                    of(out.len()),
                    at,
                )
            };
            (end >> 40, (end & 0xff_ffff_ffff) as usize)
        };
        let mut out = vec![0; 256];
        let (n, len) = call(&plan, &bytes, &cells, 0, 0, &mut out, 0);
        assert_eq!(n, 7);
        let whole = out[..len].to_vec();
        // Every size of `out`, and going on from where it was full.
        for room in 0..=len {
            let mut out = vec![0; room];
            let (n, at) = call(&plan, &bytes, &cells, 0, 0, &mut out, 0);
            assert!(at <= room && out[..at] == whole[..at], "{room}");
            let mut rest = vec![0; len];
            rest[..at].copy_from_slice(&out[..at]);
            assert_eq!(call(&plan, &bytes, &cells, 0, n, &mut rest, at as i64), (7, len));
            assert_eq!(rest, whole);
        }
        // Every buffer cut short, and offsets of nowhere.
        for cut in 0..plan.len() {
            call(&plan[..cut], &bytes, &cells, 0, 0, &mut out, 0);
        }
        for cut in 0..bytes.len() {
            call(&plan, &bytes[..cut], &cells, 0, 0, &mut out, 0);
        }
        for cut in 0..cells.len() {
            call(&plan, &bytes, &cells[..cut], 0, 0, &mut out, 0);
        }
        for (first, from, at) in [(-1, -1, -1), (i64::MAX, i64::MAX, i64::MAX), (i64::MIN, 6, 255), (13, 0, 256)] {
            call(&plan, &bytes, &cells, first, from, &mut out, at);
        }
        for (i, no) in [(0, i32::MAX), (1, i32::MAX), (1, -1), (4, i32::MAX), (5, i32::MIN)] {
            let mut cells = cells.clone();
            cells[i] = no;
            call(&plan, &bytes, &cells, 0, 0, &mut out, 0);
        }
    }

    #[test]
    fn the_words_of_an_error_are_cut_to_the_buffer() {
        for room in [0, 1, 200] {
            let mut to = vec![0u8; room];
            let n = unsafe { dn_error(2, to.as_mut_ptr(), room as i64) } as usize;
            assert!(n <= room && std::str::from_utf8(&to[..n]).is_ok());
            assert_eq!(n == 0, room == 0);
        }
    }

    /// `dn_init` walks a table that Dart gives it.
    #[test]
    fn the_table_of_dart_is_read_to_its_end() {
        type Entry = (*const c_char, *const c_void);
        #[repr(C)]
        struct Row(Entry);
        #[repr(C)]
        struct Api(c_int, c_int, *const Row);
        let of = |major, rows: *const Row| {
            let api = Api(major, 0, rows);
            unsafe { dn_init((&raw const api).cast()) }
        };
        let other = c"Dart_Other".as_ptr();
        let end = Row((std::ptr::null(), std::ptr::null()));
        let rows = [Row((other, post as *const c_void)), end];
        assert_eq!(unsafe { dn_init(std::ptr::null()) }, -1);
        assert_eq!(of(2, std::ptr::null()), -1);
        assert_eq!(of(1, rows.as_ptr()), -1);
        assert_eq!(of(2, rows.as_ptr()), -1);
        let name = c"Dart_PostInteger".as_ptr();
        let none = [Row((name, std::ptr::null())), Row((std::ptr::null(), std::ptr::null()))];
        assert_eq!(of(2, none.as_ptr()), -1);
        let rows = [
            Row((other, post as *const c_void)),
            Row((name, post as *const c_void)),
            Row((std::ptr::null(), std::ptr::null())),
        ];
        assert_eq!(of(2, rows.as_ptr()), 0);
    }
}

/// Run with `cargo kani`. The calls that need a [Core] are left out: its
/// poll and its sockets are the system's. All they do with a pointer is
/// [slice] and [slice_mut], which are here for any length.
#[cfg(kani)]
mod proofs {
    use super::*;

    /// Any length and any place, as long as the caller keeps its promise: `n`
    /// readable elements, or `n` is 0 or less.
    #[kani::proof]
    #[kani::unwind(6)]
    fn a_slice_is_what_the_caller_promised_or_empty() {
        let all: [u8; 16] = kani::any();
        let (at, n): (usize, i64) = (kani::any_where(|at| *at <= 16), kani::any());
        kani::assume(n <= (16 - at) as i64);
        // SAFETY: as assumed.
        let s = unsafe { slice(all.as_ptr().add(at), n) };
        assert!(s.len() as i64 == n.max(0));
        assert!(s.is_empty() || s[0] == all[at] && s[s.len() - 1] == all[at + s.len() - 1]);
        // SAFETY: as above; one that does not lie on a cell's border is none.
        let cells: &[i32] = unsafe { slice(all.as_ptr().add(at).cast(), n.min((16 - at) as i64 / 4)) };
        if !cells.is_empty() {
            let i: usize = kani::any_where(|i| *i < cells.len());
            let b: [u8; 4] = [0, 1, 2, 3].map(|j| all[at + 4 * i + j]);
            assert!(cells[i] == i32::from_ne_bytes(b));
        }
        kani::cover!(cells.len() == 3);
    }

    /// The length alone, which may be anything when the pointer is null.
    #[kani::proof]
    fn no_pointer_is_no_bytes() {
        let n: i64 = kani::any();
        // SAFETY: nothing is read.
        unsafe {
            assert!(slice(std::ptr::null::<u8>(), n).is_empty());
            assert!(slice(std::ptr::null::<i32>(), n).is_empty());
            assert!(slice_mut(std::ptr::null_mut(), n).is_empty());
        }
    }

    #[kani::proof]
    fn a_buffer_to_write_is_as_long_as_promised() {
        let mut all = [0u8; 16];
        let (at, n): (usize, i64) = (kani::any_where(|at| *at <= 16), kani::any());
        kani::assume(n <= (16 - at) as i64);
        // SAFETY: as assumed.
        let s = unsafe { slice_mut(all.as_mut_ptr().add(at), n) };
        assert!(s.len() as i64 == n.max(0));
        if let Some(last) = s.last_mut() {
            *last = 1;
            assert!(all[at + n as usize - 1] == 1);
        }
    }

    /// Any size: null, or zeros that hold as many bytes and are freed whole.
    #[kani::proof]
    fn memory_is_as_large_as_asked_for() {
        let n: i64 = kani::any();
        kani::assume(!(33..=isize::MAX as i64 - 64).contains(&n));
        let p = dn_alloc(n);
        assert!(n >= 0 || p.is_null());
        // `Layout` allows no size above `isize::MAX - 15`.
        assert!(n <= 32 || n <= isize::MAX as i64 - 31 || p.is_null());
        if (1..=32).contains(&n) && !p.is_null() {
            let i: usize = kani::any_where(|i| *i < n as usize);
            // SAFETY: `i` lies in it.
            unsafe {
                assert!(p.add(i).read() == 0);
                p.add(i).write(1);
            }
        }
        if n <= 32 {
            // SAFETY: from [dn_alloc], once.
            unsafe { dn_free(p) };
        }
        kani::cover!(n == 32 && !p.is_null());
    }
}
