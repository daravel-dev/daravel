import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

/// One keep-alive HTTP/1.1 connection of the load generator, with one
/// request at a time on it.
///
/// It works on a bare socket. `HttpClient` spends several times as long on
/// a request as the servers measured here do: the generator's cores were
/// full before the faster servers were, and their numbers were its own.
final class LoadConnection {
  LoadConnection(this._port);

  final int _port;
  final AnswerReader _answer = AnswerReader();
  Socket? _socket;
  Completer<int>? _waiting;

  /// Sends [request], the bytes of a whole request, and gives the status of
  /// its answer once that is read to its end. Opens the connection when
  /// there is none, or the server ended it with the answer before. Throws
  /// when the connection ends before the answer does.
  Future<int> send(Uint8List request) {
    // Completed in the socket's own turn: the next request goes out in it.
    final waiting = _waiting = Completer<int>.sync();
    final socket = _socket;
    if (socket == null) {
      return _open(request, waiting);
    }
    socket.add(request);
    return waiting.future;
  }

  Future<int> _open(Uint8List request, Completer<int> waiting) async {
    final socket = await Socket.connect(InternetAddress.loopbackIPv4, _port);
    socket.setOption(SocketOption.tcpNoDelay, true);
    // A write that fails is told by the end of the stream as well.
    socket.done.ignore();
    socket.listen(
      (bytes) => _take(socket, bytes),
      onError: (Object _) => _end(socket, isBroken: true),
      onDone: () => _end(socket),
    );
    _socket = socket;
    socket.add(request);
    return waiting.future;
  }

  void _take(Socket socket, Uint8List bytes) {
    final waiting = _waiting;
    if (!identical(socket, _socket)) {
      return;
    }
    if (waiting == null) {
      // More than was asked for: what follows on it means nothing.
      close();
      return;
    }
    try {
      if (!_answer.add(bytes)) {
        return;
      }
    } on FormatException catch (error, stackTrace) {
      close();
      _waiting = null;
      waiting.completeError(error, stackTrace);
      return;
    }
    final status = _answer.status;
    if (_answer.isLast) {
      close();
    } else {
      _answer.clear();
    }
    _waiting = null;
    waiting.complete(status);
  }

  void _end(Socket socket, {bool isBroken = false}) {
    if (!identical(socket, _socket)) {
      return;
    }
    final isWhole = _answer.endsWithConnection && !isBroken;
    final status = _answer.status;
    close();
    final waiting = _waiting;
    _waiting = null;
    if (isWhole) {
      waiting?.complete(status);
    } else {
      waiting?.completeError(
        const HttpException('The connection ended before the answer.'),
        StackTrace.empty,
      );
    }
  }

  /// Ends the connection; the next [send] opens another.
  void close() {
    _socket?.destroy();
    _socket = null;
    _answer.clear();
  }

  /// Ends the connection, and the wait for an answer on it with an error.
  void giveUp() {
    close();
    final waiting = _waiting;
    _waiting = null;
    waiting?.completeError(
      const HttpException('No whole answer in time.'),
      StackTrace.empty,
    );
  }
}

/// Reads one answer after the other off a connection, in whatever pieces it
/// comes, and keeps of it what a load generator needs: its status, and
/// where it ends.
final class AnswerReader {
  /// The status of the answer, once its head is read.
  int status = 0;

  /// Whether the server ends the connection with this answer.
  bool isLast = false;

  /// The start of a head that did not come in one piece.
  final BytesBuilder _head = BytesBuilder(copy: false);
  var _body = _Body.none;

  /// Bytes left of the body or of the chunk.
  int _left = 0;
  var _chunk = _Chunk.size;
  bool _hasSize = false;
  bool _inExtension = false;
  int _line = 0;

  /// Whether the answer read so far is one that only the end of the
  /// connection ends.
  bool get endsWithConnection => _body == _Body.untilEnd;

  /// Forgets the answer read, for the next one.
  void clear() {
    status = 0;
    isLast = false;
    _head.clear();
    _body = _Body.none;
    _left = 0;
    _chunk = _Chunk.size;
    _hasSize = false;
    _inExtension = false;
    _line = 0;
  }

  /// Takes the next [bytes] of the connection; true once the answer is
  /// whole. Throws a [FormatException] for what is no HTTP/1.x answer, or
  /// for bytes after its end, since only one request is out at a time.
  bool add(Uint8List bytes) {
    if (status != 0) {
      return _read(bytes, 0);
    }
    var all = bytes;
    if (_head.isNotEmpty) {
      _head.add(bytes);
      all = _head.takeBytes();
    }
    final end = _endOfHead(all);
    if (end < 0) {
      if (all.length > _maxHead) {
        throw const FormatException('The head of the answer has no end.');
      }
      _head.add(all);
      return false;
    }
    _readHead(all, end);
    return _read(all, end + 4);
  }

  static const _maxHead = 64 * 1024;

  static int _endOfHead(Uint8List bytes) {
    for (var i = 3; i < bytes.length; i++) {
      if (bytes[i] == 0x0a &&
          bytes[i - 1] == 0x0d &&
          bytes[i - 2] == 0x0a &&
          bytes[i - 3] == 0x0d) {
        return i - 3;
      }
    }
    return -1;
  }

  void _readHead(Uint8List bytes, int end) {
    if (end < 12 || !_starts(bytes, 0, end, 'http/1.')) {
      throw const FormatException('Not an HTTP/1.x answer.');
    }
    var code = 0;
    for (var i = 9; i < 12; i++) {
      final digit = bytes[i] - 0x30;
      if (digit < 0 || digit > 9) {
        throw const FormatException('An answer without a status.');
      }
      code = code * 10 + digit;
    }
    if (code < 200) {
      throw FormatException(
        'An interim answer ($code), which nobody asked for.',
      );
    }
    status = code;
    // HTTP/1.0 ends the connection with every answer.
    isLast = bytes[7] == 0x30;
    int? length;
    var chunked = false;
    var line = _nextLine(bytes, 0, end);
    while (line < end) {
      final next = _nextLine(bytes, line, end);
      switch (bytes[line] | 0x20) {
        case 0x63: // c
          if (_starts(bytes, line, end, 'content-length:')) {
            length = _number(bytes, line + 15, next);
          } else if (_starts(bytes, line, end, 'connection:')) {
            isLast = isLast || _holds(bytes, line + 11, next, 'close');
          }
        case 0x74: // t
          if (_starts(bytes, line, end, 'transfer-encoding:')) {
            chunked = _holds(bytes, line + 18, next, 'chunked');
          }
      }
      line = next;
    }
    if (code == 204 || code == 304) {
      _body = _Body.none;
    } else if (chunked) {
      _body = _Body.chunked;
    } else if (length != null) {
      _body = _Body.counted;
      _left = length;
    } else {
      _body = _Body.untilEnd;
      isLast = true;
    }
  }

  /// The body from [at] on.
  bool _read(Uint8List bytes, int at) {
    switch (_body) {
      case _Body.untilEnd:
        return false;
      case _Body.none || _Body.counted:
        _left -= bytes.length - at;
        if (_left < 0) {
          throw const FormatException('Bytes after the end of the answer.');
        }
        return _left == 0;
      case _Body.chunked:
        return _readChunks(bytes, at);
    }
  }

  bool _readChunks(Uint8List bytes, int from) {
    var at = from;
    while (at < bytes.length) {
      if (_chunk == _Chunk.data) {
        final count = min(_left, bytes.length - at);
        at += count;
        _left -= count;
        if (_left == 0) {
          _chunk = _Chunk.dataEnd;
        }
        continue;
      }
      final byte = bytes[at++];
      switch (_chunk) {
        case _Chunk.size when byte == 0x0a:
          if (!_hasSize) {
            throw const FormatException('A chunk without a size.');
          }
          _chunk = _left == 0 ? _Chunk.trailer : _Chunk.data;
          _hasSize = false;
          _inExtension = false;
        case _Chunk.size when byte == 0x3b:
          _inExtension = true;
        case _Chunk.size when byte != 0x0d && !_inExtension:
          _left = _left * 16 + _hex(byte);
          _hasSize = true;
        case _Chunk.dataEnd when byte == 0x0a:
          _chunk = _Chunk.size;
        case _Chunk.trailer when byte == 0x0a:
          if (_line == 0) {
            if (at < bytes.length) {
              throw const FormatException('Bytes after the end of the answer.');
            }
            return true;
          }
          _line = 0;
        case _Chunk.trailer when byte != 0x0d:
          _line++;
        case _:
          break;
      }
    }
    return false;
  }

  /// The start of the line after the one [from] is in, at most [end].
  static int _nextLine(Uint8List bytes, int from, int end) {
    for (var i = from; i < end; i++) {
      if (bytes[i] == 0x0a) {
        return i + 1;
      }
    }
    return end;
  }

  /// Whether [text], in small letters, stands at [at], in any case.
  static bool _starts(Uint8List bytes, int at, int end, String text) {
    if (end - at < text.length) {
      return false;
    }
    for (var i = 0; i < text.length; i++) {
      final byte = bytes[at + i];
      final small = byte >= 0x41 && byte <= 0x5a ? byte | 0x20 : byte;
      if (small != text.codeUnitAt(i)) {
        return false;
      }
    }
    return true;
  }

  static bool _holds(Uint8List bytes, int from, int end, String text) {
    for (var i = from; i <= end - text.length; i++) {
      if (_starts(bytes, i, end, text)) {
        return true;
      }
    }
    return false;
  }

  static int _number(Uint8List bytes, int from, int end) {
    var value = 0;
    var digits = 0;
    for (var i = from; i < end; i++) {
      final byte = bytes[i];
      if (byte >= 0x30 && byte <= 0x39) {
        value = value * 10 + byte - 0x30;
        digits++;
      } else if (byte != 0x20 && byte != 0x09 && byte != 0x0d && byte != 0x0a) {
        throw const FormatException('A Content-Length that is no number.');
      }
    }
    if (digits == 0) {
      throw const FormatException('An empty Content-Length.');
    }
    return value;
  }

  static int _hex(int byte) => switch (byte) {
    >= 0x30 && <= 0x39 => byte - 0x30,
    >= 0x41 && <= 0x46 => byte - 0x41 + 10,
    >= 0x61 && <= 0x66 => byte - 0x61 + 10,
    _ => throw const FormatException('A chunk size that is no number.'),
  };
}

enum _Body { none, counted, chunked, untilEnd }

enum _Chunk { size, data, dataEnd, trailer }
