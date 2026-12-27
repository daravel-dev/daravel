import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// What came back for one request written to a socket as given.
final class Exchange {
  /// [bytes] received; [closed] when the server ended the connection;
  /// [timedOut] when neither a whole response nor the end came in time.
  Exchange(this.bytes, {required this.closed, required this.timedOut});

  /// Everything received.
  final Uint8List bytes;

  /// Whether the server ended the connection.
  final bool closed;

  /// Whether the wait ran into its ceiling.
  final bool timedOut;

  late final String _text = latin1.decode(bytes);
  late final int _headerEnd = _text.indexOf('\r\n\r\n');

  /// The status code, or null when no status line and headers arrived.
  late final int? status = _headerEnd < 0
      ? null
      : int.tryParse(_text.split('\r\n').first.split(' ').elementAt(1));

  /// The headers, names in lower case.
  late final Map<String, String> headers = _headerEnd < 0
      ? const <String, String>{}
      : <String, String>{
          for (final line
              in _text.substring(0, _headerEnd).split('\r\n').skip(1))
            line.substring(0, line.indexOf(':')).toLowerCase(): line
                .substring(line.indexOf(':') + 1)
                .trim(),
        };

  /// The bytes after the headers, as they came (chunk framing included).
  late final Uint8List wireBody = _headerEnd < 0
      ? Uint8List(0)
      : Uint8List.sublistView(bytes, _headerEnd + 4);

  /// The body, without the framing of a chunked one.
  late final Uint8List body = headers['transfer-encoding'] == 'chunked'
      ? _dechunk(wireBody)
      : wireBody;

  static Uint8List _dechunk(Uint8List wire) {
    final out = BytesBuilder(copy: false);
    var at = 0;
    while (at < wire.length) {
      final lineEnd = wire.indexOf(0x0d, at);
      if (lineEnd < 0) {
        break;
      }
      final size = int.tryParse(
        latin1.decode(wire.sublist(at, lineEnd)),
        radix: 16,
      );
      if (size == null || size == 0) {
        break;
      }
      at = lineEnd + 2;
      final end = at + size > wire.length ? wire.length : at + size;
      out.add(Uint8List.sublistView(wire, at, end));
      at = end + 2;
    }
    return out.takeBytes();
  }

  @override
  String toString() =>
      'Exchange(status: $status, headers: $headers, '
      '${wireBody.length} body bytes on the wire, closed: $closed, '
      'timedOut: $timedOut)';
}

/// Writes [request] (its request line, then any `Name: value` lines of
/// [headers] and [body]) to a new connection to `127.0.0.1:[port]` and
/// reads the answer.
///
/// By default it reads one whole response by its framing and leaves; a
/// response has no body when [bodiless] (the method was exactly `HEAD`) or
/// its status is 1xx, 204 or 304. With [untilClosed] it reads until the
/// server ends the connection. With [resetAfter] it asks for a small
/// receive buffer ([shrinkReceiveBuffer]), stops reading once that many
/// bytes arrived, awaits [beforeReset] with the response held by a client
/// that takes no more of it, then resets the connection (`SO_LINGER` 0).
Future<Exchange> exchange(
  int port,
  String request, {
  List<String> headers = const <String>[],
  String body = '',
  bool untilClosed = false,
  bool bodiless = false,
  int? resetAfter,
  Future<void> Function()? beforeReset,
  Duration ceiling = const Duration(seconds: 20),
}) async {
  final socket = await Socket.connect(InternetAddress.loopbackIPv4, port);
  if (resetAfter != null) {
    shrinkReceiveBuffer(socket);
  }
  final received = BytesBuilder(copy: false);
  var closed = false;
  late final StreamSubscription<Uint8List> reading;
  reading = socket.listen(
    (data) {
      received.add(data);
      // Stopped where the bytes arrive, not at the next look at them.
      if (resetAfter != null && received.length >= resetAfter) {
        reading.pause();
      }
    },
    onError: (Object _) => closed = true,
    onDone: () => closed = true,
    cancelOnError: true,
  );
  // A write to a connection the server has ended fails on `done`.
  socket.done.ignore();
  socket.write(
    '$request HTTP/1.1\r\nHost: localhost\r\n'
    '${headers.map((line) => '$line\r\n').join()}\r\n$body',
  );

  bool whole() {
    final text = latin1.decode(received.toBytes());
    final end = text.indexOf('\r\n\r\n');
    if (end < 0) {
      return false;
    }
    final lines = text.substring(0, end).split('\r\n');
    final status = int.tryParse(lines.first.split(' ').elementAt(1)) ?? 0;
    if (bodiless || status < 200 || status == 204 || status == 304) {
      return true;
    }
    final have = text.length - end - 4;
    for (final line in lines.skip(1)) {
      final lower = line.toLowerCase();
      if (lower.startsWith('content-length:')) {
        return have >= int.parse(lower.substring(15).trim());
      }
      if (lower.startsWith('transfer-encoding:') && lower.contains('chunked')) {
        return text.endsWith('0\r\n\r\n');
      }
    }
    return false;
  }

  final deadline = DateTime.now().add(ceiling);
  var timedOut = false;
  // Whatever [beforeReset] throws, the connection does not stay behind.
  try {
    while (true) {
      if (closed) {
        break;
      }
      if (resetAfter != null && received.length >= resetAfter) {
        if (!reading.isPaused) {
          reading.pause();
        }
        await beforeReset?.call();
        // struct linger: two u_short on Windows, two int elsewhere.
        final linger = Platform.isWindows
            ? (Uint8List(4)..[0] = 1)
            : (Uint8List(8)..[0] = 1);
        socket.setRawOption(
          RawSocketOption(
            RawSocketOption.levelSocket,
            Platform.isLinux || Platform.isAndroid ? 13 : 0x80,
            linger,
          ),
        );
        break;
      }
      if (!untilClosed && resetAfter == null && whole()) {
        break;
      }
      if (DateTime.now().isAfter(deadline)) {
        timedOut = true;
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
  } finally {
    await reading.cancel();
    socket.destroy();
  }
  return Exchange(received.toBytes(), closed: closed, timedOut: timedOut);
}

/// The receive buffer a client that stops reading asks for.
const int pausedReceiveBuffer = 4096;

/// Asks the kernel for a receive buffer of so many [bytes] for
/// [socket] (`SO_RCVBUF`), which also keeps Linux from growing it to
/// `tcp_rmem`'s maximum for a client that read fast; false where the
/// system refuses it. Linux takes it and doubles it, Windows takes
/// it as given.
bool shrinkReceiveBuffer(Socket socket, [int bytes = pausedReceiveBuffer]) {
  try {
    socket.setRawOption(
      RawSocketOption.fromInt(
        RawSocketOption.levelSocket,
        Platform.isLinux || Platform.isAndroid ? 8 : 0x1002,
        bytes,
      ),
    );
    return true;
  } on Object {
    return false;
  }
}

/// How much of [data] a writer gets into the kernel toward a client that,
/// as [exchange] does with `resetAfter`, asks for a small receive buffer,
/// reads [read] bytes and stops: the most a response can be ahead of such
/// a client. Measured on a connection of its own, with no server in
/// between; the writer writes until it has made no progress for 300 ms.
Future<int> heldForPausedClient(Uint8List data, {int read = 4096}) async {
  final server = await RawServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final accepted = server.first;
  final client = await Socket.connect(
    InternetAddress.loopbackIPv4,
    server.port,
  );
  shrinkReceiveBuffer(client);
  final writer = await accepted;
  var got = 0;
  late final StreamSubscription<Uint8List> reading;
  reading = client.listen(
    (bytes) {
      got += bytes.length;
      if (got >= read) {
        reading.pause();
      }
    },
    onError: (Object _) {},
    cancelOnError: true,
  );
  client.done.ignore();
  var written = 0;
  try {
    var idle = 0;
    while (written < data.length && idle < 30) {
      final count = writer.write(data, written);
      if (count > 0) {
        written += count;
        idle = 0;
      } else {
        idle++;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    }
  } finally {
    await reading.cancel();
    client.destroy();
    await writer.close();
    await server.close();
  }
  return written;
}

/// What the server tells at `GET /__stats` (see `WriteOutcomeApp`).
Future<Map<String, Object?>> serverStats(int port) async {
  final answer = await exchange(port, 'GET /__stats');
  return jsonDecode(utf8.decode(answer.body)) as Map<String, Object?>;
}
