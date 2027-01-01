import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// One thing a [RawPeer] does, in the order given: writes bytes, waits for a
/// while, or waits until something came.
sealed class Step {
  const Step();
}

/// Writes [bytes] as fast as the connection takes them.
final class Send extends Step {
  const Send(this.bytes);
  final List<int> bytes;
}

/// Waits before the next step.
final class Rest extends Step {
  const Rest(this.time);
  final Duration time;
}

/// Waits until the server said anything.
final class AwaitWord extends Step {
  const AwaitWord();
}

/// How a connection ended for the client.
enum PeerEnd {
  /// The server closed its side in order.
  closed,

  /// The connection was reset, or broke.
  reset,

  /// The client left, with all it waited for.
  left,

  /// Nothing more came for as long as the client was patient.
  timedOut,
}

/// What a [RawPeer] got, each byte of it, and how the connection ended.
final class Heard {
  Heard(this.bytes, this.end, {required this.took, required this.wrote});
  final Uint8List bytes;
  final PeerEnd end;
  final Duration took;

  /// How long it took to write all, or until nothing more could be.
  final Duration wrote;
}

/// A client that knows no HTTP: it writes what it is told, when it is told, and
/// keeps every byte that comes.
final class RawPeer {
  RawPeer._(this._socket);

  final RawSocket _socket;
  final BytesBuilder _got = BytesBuilder(copy: false);
  final Completer<PeerEnd> _end = Completer<PeerEnd>();
  Completer<void>? _writable;
  final Completer<void> _word = Completer<void>();

  /// Runs [steps] on a new connection to [port] and reads until the server
  /// ends the connection, [isEnough] says that what came is all (never, without
  /// it), or nothing ended it within [patience]. With [closes] its side is closed after the
  /// last step; with [readsLate] it reads nothing before that, as a client
  /// that first writes and then reads.
  static Future<Heard> run(
    int port,
    List<Step> steps, {
    bool Function(Uint8List got)? isEnough,
    bool closes = false,
    bool readsLate = false,
    Duration patience = const Duration(seconds: 15),
  }) async {
    final watch = Stopwatch()..start();
    final socket = await RawSocket.connect(InternetAddress.loopbackIPv4, port);
    final peer = RawPeer._(socket);
    if (readsLate) {
      socket.readEventsEnabled = false;
    }
    socket.writeEventsEnabled = false;
    socket.listen(
      (event) => peer._on(event, isEnough),
      onError: (Object _) => peer._finish(.reset),
      onDone: () => peer._finish(.reset),
    );
    Duration? wrote;
    unawaited(
      peer
          ._play(steps, closes: closes, readsLate: readsLate)
          .whenComplete(() => wrote = watch.elapsed),
    );
    final end = await peer._end.future.timeout(
      patience,
      onTimeout: () => PeerEnd.timedOut,
    );
    peer._finish(end);
    // Nobody waits for it: on Windows it ends with the writes under way.
    unawaited(socket.close());
    return Heard(
      peer._got.toBytes(),
      end,
      took: watch.elapsed,
      wrote: wrote ?? watch.elapsed,
    );
  }

  void _finish(PeerEnd end) {
    if (!_end.isCompleted) {
      _end.complete(end);
    }
    if (!_word.isCompleted) {
      _word.complete();
    }
    _writable?.complete();
    _writable = null;
  }

  void _on(RawSocketEvent event, bool Function(Uint8List got)? isEnough) {
    switch (event) {
      case .read:
        if (_socket.read() case final bytes?) {
          _got.add(bytes);
          if (!_word.isCompleted) {
            _word.complete();
          }
          if (isEnough != null && isEnough(_got.toBytes())) {
            _finish(.left);
          }
        }
      case .write:
        _writable?.complete();
        _writable = null;
      case .readClosed:
        _finish(.closed);
      case .closed:
        _finish(.reset);
    }
  }

  Future<void> _play(
    List<Step> steps, {
    required bool closes,
    required bool readsLate,
  }) async {
    for (final step in steps) {
      if (_end.isCompleted) {
        return;
      }
      switch (step) {
        case Send(:final bytes):
          for (var at = 0; at < bytes.length && !_end.isCompleted;) {
            final int wrote;
            try {
              wrote = _socket.write(bytes, at);
            } on Object {
              return; // Closed under it: the events tell.
            }
            at += wrote;
            if (at < bytes.length) {
              final writable = _writable = Completer<void>();
              _socket.writeEventsEnabled = true;
              await writable.future;
            }
          }
        case Rest(:final time):
          await Future<void>.delayed(time);
        case AwaitWord():
          await _word.future;
      }
    }
    if (_end.isCompleted) {
      return;
    }
    if (closes) {
      _socket.shutdown(SocketDirection.send);
    }
    if (readsLate) {
      _socket.readEventsEnabled = true;
    }
  }
}

/// One answer as its framing tells it.
final class Told {
  Told(
    this.status,
    this.headers,
    this.body,
    this.next, {
    required this.isWhole,
  });

  final int status;
  final Map<String, String> headers;
  final Uint8List body;

  /// Where the bytes after it begin.
  final int next;

  /// Whether its framing says that this is all of it.
  final bool isWhole;

  /// Whether nothing comes after it on its connection.
  bool get isLast => headers['connection']?.toLowerCase() == 'close';

  /// Reads the answer that begins at [from] of [got], behind any status below
  /// 200 but 101; `null` when there is no whole head. [isOver] tells that no
  /// more comes, which ends a body without a length.
  static Told? read(
    Uint8List got,
    int from, {
    required bool head,
    required bool isOver,
  }) {
    final end = _headEnd(got, from);
    if (end < 0) {
      return null;
    }
    final lines = latin1.decode(got.sublist(from, end)).split('\r\n');
    final status = int.parse(lines.first.split(' ')[1]);
    if (status < 200 && status != 101) {
      return read(got, end + 4, head: head, isOver: isOver);
    }
    final headers = <String, String>{
      for (final line in lines.skip(1))
        line.substring(0, line.indexOf(':')).toLowerCase(): line
            .substring(line.indexOf(':') + 1)
            .trim(),
    };
    Told told(Uint8List body, int next, {required bool isWhole}) =>
        Told(status, headers, body, next, isWhole: isWhole);
    final at = end + 4;
    if (head || status == 101 || status == 204 || status == 304) {
      return told(Uint8List(0), at, isWhole: true);
    }
    if (headers['transfer-encoding'] == 'chunked') {
      final body = BytesBuilder(copy: false);
      var i = at;
      while (true) {
        final lineEnd = got.indexOf(0x0d, i);
        if (lineEnd < 0 || lineEnd + 2 > got.length) {
          return told(body.takeBytes(), got.length, isWhole: false);
        }
        final size = int.parse(
          latin1.decode(got.sublist(i, lineEnd)),
          radix: 16,
        );
        i = lineEnd + 2;
        if (i + size + 2 > got.length) {
          body.add(
            got.sublist(i, i + size > got.length ? got.length : i + size),
          );
          return told(body.takeBytes(), got.length, isWhole: false);
        }
        body.add(got.sublist(i, i + size));
        i += size + 2;
        if (size == 0) {
          return told(body.takeBytes(), i, isWhole: true);
        }
      }
    }
    if (headers['content-length'] case final declared?) {
      final length = int.parse(declared);
      final has = got.length - at;
      return has < length
          ? told(got.sublist(at), got.length, isWhole: false)
          : told(got.sublist(at, at + length), at + length, isWhole: true);
    }
    return told(got.sublist(at), got.length, isWhole: isOver);
  }

  static int _headEnd(Uint8List got, int from) {
    for (var i = from; i + 3 < got.length; i++) {
      if (got[i] == 0x0d &&
          got[i + 1] == 0x0a &&
          got[i + 2] == 0x0d &&
          got[i + 3] == 0x0a) {
        return i;
      }
    }
    return -1;
  }
}
