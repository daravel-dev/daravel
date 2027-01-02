import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

typedef Reply = ({int status, Map<String, String> headers, String body});

/// A client of its own, since `HttpClient` may send a request again by itself,
/// and a request that was sent twice must be in the history twice. It keeps
/// its connection, and looks for the server on all [ports], as a proxy does.
final class Wire {
  Wire(this.ports);

  final List<int> ports;
  int _at = 0;
  Socket? _socket;
  StreamIterator<Uint8List>? _input;
  final BytesBuilder _rest = BytesBuilder();

  /// Goes to another process with the next request.
  void turn(int by) {
    close();
    _at = (_at + by) % ports.length;
  }

  void close() {
    _socket?.destroy();
    _socket = null;
    _input = null;
    _rest.clear();
  }

  /// The answer, or a `String` that says why there is none. With [leave] the
  /// client goes away that long after it has sent the request, as a phone that
  /// loses its network.
  Future<Object> send(
    String method,
    String path, {
    Map<String, String> headers = const {},
    String body = '',
    required Duration timeout,
    Duration? leave,
  }) async {
    final clock = Stopwatch()..start();
    try {
      while (_socket == null) {
        for (var i = 0; i < ports.length && _socket == null; i++) {
          try {
            _socket = await Socket.connect(
              '127.0.0.1',
              ports[_at],
              timeout: const Duration(seconds: 2),
            );
          } on Object {
            _at = (_at + 1) % ports.length;
          }
        }
        if (_socket case final socket?) {
          socket.setOption(SocketOption.tcpNoDelay, true);
          unawaited(socket.done.then((_) {}, onError: (Object _) {}));
          _input = StreamIterator(socket);
        } else if (clock.elapsed > const Duration(seconds: 1)) {
          return 'refused';
        } else {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }
      final bytes = utf8.encode(body);
      final lines = [
        '$method $path HTTP/1.1',
        'host: 127.0.0.1',
        'accept: application/json',
        for (final MapEntry(:key, :value) in headers.entries) '$key: $value',
        if (bytes.isNotEmpty) 'content-type: application/json',
        'content-length: ${bytes.length}',
        '',
        '',
      ];
      _socket!.add([...ascii.encode(lines.join('\r\n')), ...bytes]);
      if (leave != null) {
        await _socket!.flush();
        await Future<void>.delayed(leave);
        close();
        return 'left';
      }
      return await _read().timeout(timeout);
    } on TimeoutException {
      close();
      return 'timeout';
    } on Object catch (error) {
      close();
      return 'cut: ${error.runtimeType}';
    }
  }

  Future<Reply> _read() async {
    var head = -1;
    while ((head = _headEnd(_rest.toBytes())) < 0) {
      await _more();
    }
    final all = _rest.toBytes();
    final lines = latin1.decode(all.sublist(0, head)).split('\r\n');
    final headers = {
      for (final line in lines.skip(1))
        line.substring(0, line.indexOf(':')).toLowerCase(): line
            .substring(line.indexOf(':') + 1)
            .trim(),
    };
    final length = int.parse(headers['content-length'] ?? '0');
    while (_rest.length < head + 4 + length) {
      await _more();
    }
    final body = _rest.takeBytes().sublist(head + 4, head + 4 + length);
    if (headers['connection']?.toLowerCase() == 'close') {
      close();
    }
    return (
      status: int.parse(lines.first.split(' ')[1]),
      headers: headers,
      body: utf8.decode(body),
    );
  }

  Future<void> _more() async {
    if (!await _input!.moveNext()) {
      throw const SocketException.closed();
    }
    _rest.add(_input!.current);
  }

  static int _headEnd(List<int> bytes) {
    for (var i = 0; i + 3 < bytes.length; i++) {
      if (bytes[i] == 13 && bytes[i + 1] == 10 && bytes[i + 2] == 13) {
        return i;
      }
    }
    return -1;
  }
}
