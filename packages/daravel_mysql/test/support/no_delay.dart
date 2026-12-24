import 'dart:io';

/// Sends what is written to [socket] at once, as the servers of the tests do
/// with each connection they accept. macOS answers `EINVAL`, an [OSError],
/// for one that its client has reset by then: that is no failure of a test.
void noDelay(Socket socket) {
  try {
    socket.setOption(SocketOption.tcpNoDelay, true);
  } on OSError {
    // The end of the connection comes to whoever listens to it.
  }
}
