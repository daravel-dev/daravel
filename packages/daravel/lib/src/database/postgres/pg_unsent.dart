import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

/// What a socket has not taken yet, in the order it was written.
///
/// Every write is copied once and then sent from where the socket stopped:
/// TLS takes 8 KB at a time, of a value of any size.
final class PgUnsent {
  final ListQueue<Uint8List> _waiting = ListQueue<Uint8List>();

  /// How much of the first is sent.
  int _sent = 0;

  /// Puts [bytes] from [start] on behind what waits; the caller may use them
  /// again.
  void add(Uint8List bytes, [int start = 0]) {
    // Not a view: `dart:io` copies what is left of one with every write.
    _waiting.add(
      Uint8List(bytes.length - start)
        ..setRange(0, bytes.length - start, bytes, start),
    );
  }

  /// Gives [socket] what it takes now; true when nothing waits any more.
  bool sendTo(RawSocket socket) {
    while (_waiting.isNotEmpty) {
      final bytes = _waiting.first;
      while (_sent < bytes.length) {
        final taken = socket.write(bytes, _sent, bytes.length - _sent);
        if (taken == 0) {
          return false;
        }
        _sent += taken;
      }
      _waiting.removeFirst();
      _sent = 0;
    }
    return true;
  }
}
