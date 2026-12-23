//! The listening sockets of the process: isolates that serve one port
//! together.
use std::io;
use std::net::{SocketAddr, TcpListener};
use std::sync::Mutex;

use socket2::{Domain, Protocol, Socket, Type};

/// The connections that may wait to be accepted (the kernel caps it):
/// `ServeOptions.listenBacklog` of Daravel.
pub const BACKLOG: i32 = 4096;

/// Where the kernel does not spread connections over the sockets of one
/// port, the isolates of a process accept from one socket: a copy of it for
/// each that binds the same address. Closed with the last of them.
static SHARED: Mutex<Vec<(SocketAddr, Shared)>> = Mutex::new(Vec::new());

struct Shared {
    socket: Socket,
    users: usize,
}

/// Counts as one user of the shared socket until it is dropped.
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

/// `spread`: whether SO_REUSEPORT gives each socket its part of the
/// connections, as on Linux.
const SPREADS: bool = cfg!(any(target_os = "linux", target_os = "android"));

pub fn bind(addr: SocketAddr, shared: bool) -> io::Result<(mio::net::TcpListener, Lease)> {
    let several = shared && addr.port() != 0 && !SPREADS;
    let mut all = several.then(|| SHARED.lock().unwrap_or_else(|e| e.into_inner()));
    if let Some(all) = &mut all
        && let Some((_, s)) = all.iter_mut().find(|s| s.0 == addr)
    {
        let l = s.socket.try_clone()?;
        s.users += 1;
        return Ok((of(l), Lease(Some(addr))));
    }
    let s = Socket::new(Domain::for_address(addr), Type::STREAM, Some(Protocol::TCP))?;
    #[cfg(unix)]
    {
        s.set_reuse_address(true)?;
        if shared {
            // Also for the processes that serve one port, on any Unix.
            s.set_reuse_port(true)?;
        }
    }
    if addr.is_ipv6() {
        // As dart:io binds: `::` takes IPv4 too.
        s.set_only_v6(false)?;
    }
    s.set_nonblocking(true)?;
    s.bind(&addr.into())?;
    s.listen(BACKLOG)?;
    let Some(all) = &mut all else { return Ok((of(s), Lease(None))) };
    let l = s.try_clone()?;
    all.push((addr, Shared { socket: s, users: 1 }));
    Ok((of(l), Lease(Some(addr))))
}

fn of(s: Socket) -> mio::net::TcpListener {
    mio::net::TcpListener::from_std(TcpListener::from(s))
}
