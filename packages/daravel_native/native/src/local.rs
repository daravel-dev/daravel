//! Sockets of this machine (`AF_UNIX`), for a database beside the
//! application: no part of TCP runs for them, on either side.
use std::io;

use mio::net::TcpStream;

/// Connects to the socket in the file `path`. Such a connect is over at once:
/// the server has it in its queue, or there is an error, which is `EAGAIN`
/// where the queue is full, and no event says when it is not any more.
///
/// It is a [TcpStream] by its type and not by what it is: to read, to write,
/// to shut and to ask for its error are the same calls. Its addresses and
/// the options of TCP are not to be asked for.
#[cfg(unix)]
pub fn connect(path: &[u8]) -> io::Result<TcpStream> {
    use std::ffi::OsStr;
    use std::os::unix::ffi::OsStrExt;

    use socket2::{Domain, SockAddr, Socket, Type};

    let s = Socket::new(Domain::UNIX, Type::STREAM, None)?;
    s.set_nonblocking(true)?;
    s.connect(&SockAddr::unix(OsStr::from_bytes(path))?)?;
    Ok(TcpStream::from_std(s.into()))
}

/// Dart does not ask for it there.
#[cfg(not(unix))]
pub fn connect(_: &[u8]) -> io::Result<TcpStream> {
    Err(io::ErrorKind::Unsupported.into())
}
