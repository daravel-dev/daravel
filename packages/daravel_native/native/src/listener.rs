//! The listening sockets of the process: isolates that serve one port
//! together.
use std::io;
use std::net::{SocketAddr, TcpListener};
use std::sync::Mutex;

use socket2::{Domain, Protocol, Socket, Type};

/// The connections that may wait to be accepted (the kernel caps it):
/// `ServeOptions.listenBacklog` of Daravel.
pub const BACKLOG: i32 = 4096;

/// The ports that isolates of this process serve together. Where the kernel
/// does not spread connections over the sockets of one port, they accept from
/// one socket, a copy of it for each. An entry ends with its last user.
static SHARED: Mutex<Vec<(SocketAddr, Shared)>> = Mutex::new(Vec::new());

struct Shared {
    socket: Option<Socket>,
    users: usize,
}

/// Counts as one user of the port until it is dropped, which is to be after
/// the listener: a port that is listened on and not counted looks like that
/// of another process.
pub struct Lease(Option<SocketAddr>);

impl Drop for Lease {
    fn drop(&mut self) {
        if let Some(addr) = self.0 {
            let mut all = SHARED.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(at) = all.iter().position(|s| s.0 == addr) {
                all[at].1.users -= 1;
                if all[at].1.users == 0 {
                    all.swap_remove(at);
                }
            }
        }
    }
}

/// Whether SO_REUSEPORT gives each socket its part of the connections, as on
/// Linux.
const SPREADS: bool = cfg!(any(target_os = "linux", target_os = "android"));

/// The listener, and whether another process listened on the port before
/// (known on Linux only).
pub fn bind(mut addr: SocketAddr, shared: bool) -> io::Result<(mio::net::TcpListener, Lease, bool)> {
    // Held until the socket listens: isolates that start together take turns.
    let mut all = shared.then(|| SHARED.lock().unwrap_or_else(|e| e.into_inner()));
    let ours = all.as_mut().and_then(|all| all.iter_mut().find(|s| s.0 == addr));
    if let Some((_, s)) = ours {
        let l = match &s.socket {
            Some(one) => one.try_clone()?,
            None => open(addr, shared)?,
        };
        s.users += 1;
        return Ok((of(l), Lease(Some(addr)), false));
    }
    // Port 0 is another port each time.
    let beside = SPREADS
        && addr.port() != 0
        && all.as_ref().is_some_and(|all| all.iter().all(|s| s.0.port() != addr.port()))
        && is_taken(addr);
    let l = open(addr, shared)?;
    let Some(all) = &mut all else { return Ok((of(l), Lease(None), false)) };
    // Under the port that the system chose, for who binds to that one.
    if let Some(real) = l.local_addr()?.as_socket() {
        addr.set_port(real.port());
    }
    let socket = if SPREADS { None } else { Some(l.try_clone()?) };
    all.push((addr, Shared { socket, users: 1 }));
    Ok((of(l), Lease(Some(addr)), beside))
}

fn socket(addr: SocketAddr) -> io::Result<Socket> {
    let s = Socket::new(Domain::for_address(addr), Type::STREAM, Some(Protocol::TCP))?;
    #[cfg(unix)]
    s.set_reuse_address(true)?;
    if addr.is_ipv6() {
        // As dart:io binds: `::` takes IPv4 too.
        s.set_only_v6(false)?;
    }
    Ok(s)
}

fn open(addr: SocketAddr, shared: bool) -> io::Result<Socket> {
    let s = socket(addr)?;
    #[cfg(unix)]
    if shared {
        // Also for the processes that serve one port, on any Unix.
        s.set_reuse_port(true)?;
    }
    s.set_nonblocking(true)?;
    s.bind(&addr.into())?;
    s.listen(BACKLOG)?;
    Ok(s)
}

/// Whether somebody listens on the port: a socket without SO_REUSEPORT is
/// refused beside one that listens. It never listens itself, so with
/// SO_REUSEADDR on both it is in nobody's way who binds at that moment.
fn is_taken(addr: SocketAddr) -> bool {
    socket(addr).and_then(|s| s.bind(&addr.into())).is_err_and(|e| e.kind() == io::ErrorKind::AddrInUse)
}

fn of(s: Socket) -> mio::net::TcpListener {
    mio::net::TcpListener::from_std(TcpListener::from(s))
}

// Miri has no SO_REUSEPORT.
#[cfg(all(test, target_os = "linux", not(miri)))]
mod tests {
    use super::*;

    fn free() -> SocketAddr {
        TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap()
    }

    #[test]
    fn a_port_of_this_process_is_not_that_of_another() {
        let addr = free();
        let (first, one, beside) = bind(addr, true).unwrap();
        assert!(!beside, "nobody was there");
        let (second, two, beside) = bind(addr, true).unwrap();
        assert!(!beside, "another isolate");
        drop((first, one));
        let (third, three, beside) = bind(addr, true).unwrap();
        assert!(!beside, "its replacement");
        drop((second, two, third, three));
        assert!(!bind(addr, true).unwrap().2, "all have gone");
        // Of another process: nothing here counts it.
        let _other = open(addr, true).unwrap();
        let (_l, _lease, beside) = bind(addr, true).unwrap();
        assert!(beside);
        assert!(!bind(addr, true).unwrap().2, "said once");
        assert!(bind(addr, false).is_err());
    }

    #[test]
    fn a_port_that_the_system_chose_is_known_too() {
        let (l, lease, beside) = bind("127.0.0.1:0".parse().unwrap(), true).unwrap();
        assert!(!beside);
        let addr = l.local_addr().unwrap();
        let (_second, _two, beside) = bind(addr, true).unwrap();
        assert!(!beside, "another isolate");
        drop((l, lease));
        assert!(!bind(addr, true).unwrap().2);
    }

    #[test]
    fn looking_is_in_nobodys_way() {
        let addr = free();
        let looks = socket(addr).unwrap();
        looks.bind(&addr.into()).unwrap();
        let theirs = open(addr, true).unwrap();
        assert!(is_taken(addr));
        drop((looks, theirs));
        assert!(!is_taken(addr));
    }
}
