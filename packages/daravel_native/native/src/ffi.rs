//! The C ABI: the only module with `unsafe`. It turns pointers and lengths
//! into slices, stops panics, and wakes the isolate.
//!
//! Every function takes what Dart got from [dn_open]; Dart calls from one
//! isolate at a time and never again after [dn_close].
use std::alloc::Layout;
use std::ffi::{CStr, c_char, c_int, c_void};
use std::net::{IpAddr, SocketAddr};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::time::{Duration, Instant};

use crate::core::{BROKEN, Core};
use crate::http::Limits;
use crate::json;

/// Changes with every change of a signature or a record.
pub const ABI: i32 = 3;

/// How long a client may take nothing of its answer. `dart:io` waits for
/// ever, with the whole answer in memory.
const STALL: Duration = Duration::from_secs(60);

type Post = unsafe extern "C" fn(i64, i64) -> bool;
static POST: OnceLock<Post> = OnceLock::new();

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
    /// Whether the helper waits on `cv`, and until when the deadlines rest.
    parked: Mutex<Parked>,
    cv: Condvar,
}

struct Parked {
    asleep: bool,
    due: Option<Instant>,
}

/// # Safety
/// `p` points to `n` readable bytes for as long as the call lasts, or `n` is
/// 0 or less.
unsafe fn slice<'a, T>(p: *const T, n: i64) -> &'a [T] {
    match usize::try_from(n) {
        Ok(n) if n > 0 && !p.is_null() => unsafe { std::slice::from_raw_parts(p, n) },
        _ => &[],
    }
}

/// # Safety
/// As [slice], writable and used by nobody else.
unsafe fn slice_mut<'a>(p: *mut u8, n: i64) -> &'a mut [u8] {
    match usize::try_from(n) {
        Ok(n) if n > 0 && !p.is_null() => unsafe { std::slice::from_raw_parts_mut(p, n) },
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
        if api.major != 2 {
            return -1;
        }
        let mut e = api.functions;
        while !(*e).name.is_null() {
            if CStr::from_ptr((*e).name) == c"Dart_PostInteger" {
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
        let link = Arc::new(Link {
            core: Mutex::new(core),
            #[cfg(unix)]
            fd,
            port,
            base: Instant::now(),
            armed: AtomicBool::new(false),
            closed: AtomicBool::new(false),
            parked: Mutex::new(Parked { asleep: false, due: None }),
            cv: Condvar::new(),
        });
        let helper = link.clone();
        std::thread::Builder::new()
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
            self.cv.notify_one();
        }
    }

    /// The helper thread: sleeps while Dart works, watches the poll while
    /// Dart is idle, and tells it once when there is something.
    fn wait_for_dart(&self) {
        loop {
            let due = {
                let mut p = self.parked.lock().unwrap_or_else(|e| e.into_inner());
                while !self.armed.load(Ordering::Acquire) {
                    if self.closed.load(Ordering::Acquire) {
                        return;
                    }
                    p.asleep = true;
                    p = self.cv.wait(p).unwrap_or_else(|e| e.into_inner());
                }
                p.asleep = false;
                p.due
            };
            if self.closed.load(Ordering::Acquire) {
                return;
            }
            let ready = self.ready(due.map(|d| d.saturating_duration_since(Instant::now())));
            let late = due.is_some_and(|d| d <= Instant::now());
            if (ready || late) && self.armed.swap(false, Ordering::AcqRel) {
                // SAFETY: Dart's own function, from a thread of ours; it
                // may be called with a port that is closed.
                if let Some(post) = POST.get()
                    && !unsafe { post(self.port, 1) }
                {
                    // The isolate is gone without having closed.
                    return;
                }
            }
        }
    }

    /// Whether the poll has an event, waiting at most `wait` (and never so
    /// long that a closing goes unseen).
    #[cfg(unix)]
    fn ready(&self, wait: Option<Duration>) -> bool {
        let ms = wait.map_or(1000, |w| w.as_micros().div_ceil(1000).min(1000)) as i32;
        let mut p = libc::pollfd { fd: self.fd, events: libc::POLLIN, revents: 0 };
        // SAFETY: one pollfd, which lives until the call returns; the
        // descriptor is open as long as this thread holds the link.
        unsafe { libc::poll(&mut p, 1, ms) > 0 }
    }

    /// Windows has no descriptor of the poll to wait on. To be written with
    /// the port to Windows: the helper takes the core for short waits.
    #[cfg(not(unix))]
    fn ready(&self, wait: Option<Duration>) -> bool {
        std::thread::sleep(wait.unwrap_or(Duration::from_millis(1)).min(Duration::from_millis(1)));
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
            l.arm(core.ticks().then(|| core.next_tick()));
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

/// Listens; the port, or minus the error number of the system.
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
) -> i64 {
    let (l, ip) = unsafe { (link(l), slice(ip, ip_len)) };
    let ip: IpAddr = if let Ok(b) = <[u8; 4]>::try_from(ip) {
        b.into()
    } else if let Ok(b) = <[u8; 16]>::try_from(ip) {
        b.into()
    } else {
        return -22;
    };
    let ms = |v: i64| Duration::from_millis(v.clamp(1, 86_400_000) as u64);
    let limits = Limits {
        head_bytes: head_bytes.max(1024) as usize,
        head_fields: head_fields.max(1) as usize,
        inline: inline.max(0) as u64,
        idle: ms(idle_ms),
        head: ms(head_ms),
        body: ms(body_ms),
        stall: STALL,
        connections: if max_connections > 0 { max_connections as usize } else { usize::MAX },
    };
    l.with(|core| match core.listen(SocketAddr::new(ip, port as u16), shared, limits) {
        Ok(port) => port as i64,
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
    l.with(|core| core.open_connections() as i64)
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
    let (from, at) = (from.max(0) as usize, at.max(0) as usize);
    let row = cells.get(first.max(0) as usize..).unwrap_or(&[]);
    // A panic is a fault of ours: Dart writes the row.
    let (i, n) =
        catch_unwind(AssertUnwindSafe(|| json::columns(plan, bytes, row, from, out, at))).unwrap_or((from, at));
    (i as i64) << 40 | n as i64
}
