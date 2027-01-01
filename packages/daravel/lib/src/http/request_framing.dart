import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'stop_census.dart';

/// The body framing of the requests on one connection, read from its bytes
/// before `dart:io` reads them ([RequestFramingSocket]).
///
/// A request with ambiguous framing, one that carries
/// `Transfer-Encoding: chunked` together with a `Content-Length` or that
/// names `chunked` more than once, is refused (RFC 9112 §6.1), and so is
/// one with more than one `Host` line (§3.2), of which `dart:io` keeps the
/// last and a proxy in front may have read the first, or whose target has a
/// path that [Uri] makes another one of: with a `\`, which is no `/`
/// (RFC 3986 §3.3), or with a segment `.` or `..`. `dart:io`
/// does not always expose `Content-Length` when `Transfer-Encoding` is
/// present, so the head is read here, from the bytes, as `dart:io`'s
/// parser reads it (`_HttpParser` of Dart 3.14), and each body is skipped
/// as it skips it, to find the next head. Such a head is handed on with
/// the [marker] header added and, if its body is chunked, an empty one, and
/// nothing after it is: the engine answers it 400 and closes the connection
/// ([isRefused]).
///
/// A line of the chunks of a body that has not the form of RFC 9112 §7.1, or
/// more than 1 KiB, ends the connection too, as on the native core: `dart:io`
/// takes one that a LF alone ends, one without a size, any byte in an
/// extension and any number of CRs at the end. In place of the byte that makes
/// the line so, `dart:io` gets what it fails on.
///
/// What `dart:io` refuses itself (a transfer coding that does not end in
/// `chunked`, a `Content-Length` that is not digits or comes twice, a
/// trailer, a CR without its LF, a byte that a method, a header name or a
/// header value may not hold, a head over its size limit) is left to
/// it, and fails closed here: the bytes up to the one `dart:io` fails on,
/// or to the end of the head it refuses, are handed on, and nothing after
/// them. Should a later SDK accept one of these, the connection stalls
/// rather than going on unchecked. Only after an upgrade, when the
/// connection is no longer HTTP, are the bytes handed on as they are.
///
/// `dart:io` takes a request for the last of its connection, and gives it no
/// body, once its `Connection` names `upgrade`, whatever to. A server may
/// ignore an upgrade (RFC 9110 §7.8), and only one to a WebSocket is served
/// here: for any other, such as the `h2c` that Java's `HttpClient` asks for
/// with its first request, `upgrade` is taken out of `Connection`. Until the
/// head ends or names `websocket`, it is held back from that line on. Where
/// more than a few bytes would have to go with it, it stays, and a request
/// with a body, which would lose that, is refused.
///
/// `dart:io` puts each header it reads into a map, and a client can choose
/// tens of thousands of names that want one place there. So of a head with
/// more of them than [ServeOptions.maxHeaders] it is given no more than that
/// many, and once all of it has come the head is refused.
///
/// A target may come as the bytes of its text, `/é` in UTF-8, which RFC 3986
/// does not allow and PHP takes. `dart:io` reads each byte as a character
/// and encodes that, so nobody could tell `é` from `Ã©` afterwards. Such a
/// byte is handed on percent-encoded.
final class RequestFraming {
  /// For requests that may have [maxHeaders] headers, or any number for null.
  RequestFraming({this._maxHeaders});

  final int? _maxHeaders;

  /// The header a refused head is handed on with: its name is drawn at
  /// random once per process, so a client cannot send it to be refused.
  static final String marker = 'x-daravel-framing-${_token()}';

  static String _token() {
    final random = Random.secure();
    return [
      for (var i = 0; i < 8; i++)
        random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ].join();
  }

  /// Whether [request] is one whose framing was refused (see the class).
  static bool isRefused(HttpRequest request) => request.headers[marker] != null;

  /// Whether [request], one [isRefused], had more than one `Host` line, or a
  /// target whose path [Uri] makes another one of.
  static bool hadMalformedTarget(HttpRequest request) =>
      request.headers.value(marker) == 'host';

  /// Whether [request], one [isRefused], had more headers than it may have.
  static bool hadTooManyHeaders(HttpRequest request) =>
      request.headers.value(marker) == 'lines';

  static final Uint8List _markerLine = latin1.encode('$marker: 1\r\n');
  static final Uint8List _hostMarkerLine = latin1.encode('$marker: host\r\n');
  static final Uint8List _linesMarkerLine = latin1.encode(
    '$marker: lines\r\n\r\n', // with the empty line
  );
  static final Uint8List _emptyBody = latin1.encode('0\r\n\r\n');

  /// `dart:io`'s limit on the bytes of a head (`_headerTotalSizeLimit`). A
  /// header value kept here counts no more bytes than `dart:io` counted
  /// for it: one kept past this limit is in a head `dart:io` refused.
  static const int _headLimit = 1024 * 1024;

  static const int _cr = 13;
  static const int _lf = 10;
  static const int _sp = 32;
  static const int _ht = 9;
  static const int _colon = 58;
  static const int _question = 63;
  static const int _backslash = 92;
  static const int _slash = 47;
  static const int _hash = 35;
  static const int _percent = 37;
  static const int _dot = 46;

  /// `HTTP` and `HTTP/1.1`, as dart:io matches a request line's version.
  static const List<int> _http = [0x48, 0x54, 0x54, 0x50];
  static const List<int> _http11 = [
    0x48, 0x54, 0x54, 0x50, 0x2f, 0x31, 0x2e, 0x31, //
  ];
  static const int _semicolon = 59;

  static final Uint8List _transferEncoding = latin1.encode('transfer-encoding');
  static final Uint8List _contentLength = latin1.encode('content-length');
  static final Uint8List _connection = latin1.encode('connection');
  static final Uint8List _host = latin1.encode('host');
  static final Uint8List _upgradeName = latin1.encode('upgrade');

  _Mode _mode = _Mode.requestLine;

  // The request line being read: where in `HTTP/1.1` it is, and how long
  // its target is.
  int _index = 0;
  int _uriLength = 0;

  /// Whether the query of the target has begun, and whether [Uri] makes
  /// another path of what came before it.
  bool _inQuery = false;
  bool _otherPath = false;

  /// What the segment of the path being read is so far ([_segmentAfter]).
  int _segment = 0;

  /// A CR that may begin the empty line ending a head, held back from the
  /// end of the last chunk so the marker can still go before it.
  bool _heldCr = false;

  // The head being read: how many headers it has so far, from where on in
  // the chunk they are too many, and how many bytes of those came before it.
  int _headers = 0;
  int? _tooManyAt;
  int _tooManyBytes = 0;
  final Uint8List _name = Uint8List(17);
  int _nameLength = 0;
  _Header _header = _Header.other;
  Uint8List _value = Uint8List(64);
  int _valueLength = 0;
  bool _transfer = false;
  bool _chunked = false;
  int _chunkedCount = 0;
  int _lengths = 0;

  /// The first `Content-Length`, as dart:io reads it (-1: it fails).
  int _length = 0;
  bool _upgrade = false;
  int _hosts = 0;

  /// Whether `upgrade` stays in this head: it is to a WebSocket, or more than
  /// [_takenOutLimit] would have to go.
  bool _keepsUpgrade = false;

  /// Whether a `Transfer-Encoding` holds white space that is none in HTTP.
  bool _isOddCoding = false;
  static final RegExp _oddSpace = RegExp(r"[\x0b\x0c\x1c-\x1f\x85\xa0]");

  /// Whether it is to a WebSocket.
  bool _isToWebSocket = false;

  /// How many bytes of this head go with `upgrade`. The limits on a head
  /// (`HTTP_MAX_HEADER_BYTES`) count what `dart:io` read of it, and so
  /// without these.
  int _takenOut = 0;
  static const int _takenOutLimit = 256;

  /// Where the line of the header being read begins in the chunk, when its
  /// name is kept.
  int _lineAt = 0;

  /// The `Connection` lines of this head that name `upgrade`, by where they
  /// are in the chunk, and what they are without it.
  List<({int from, int to, Uint8List line})> _upgradeLines = const [];

  /// Whether they are to be replaced: the head that ended asks for an
  /// upgrade that is not served.
  bool _ignoresUpgrade = false;

  /// What is held back of a head, from the first of these lines on, in a
  /// buffer that grows.
  Uint8List? _heldHead;
  int _heldLength = 0;

  /// Whether a header name began with a byte that no name may hold.
  bool _isNoName = false;

  // The body being skipped: what is left of it, or of its current chunk.
  int _remaining = 0;

  /// How long the line with the size of a chunk is so far, and the most it
  /// may be. Its extensions count for no limit on a body.
  int _chunkLine = 0;
  static const int _chunkLineLimit = 1024;

  /// Whether a line of the chunks has not the form of RFC 9112 §7.1, for the
  /// byte it failed on, though `dart:io` takes it.
  bool _isOddLine = false;

  /// How many requests were read to their end, body included.
  int _whole = 0;

  /// Whether the request being read is one that anybody may answer and keep
  /// the connection: HTTP/1.1 without a `Connection` header but
  /// `keep-alive`. That of the last whole one: [_wasPlain].
  bool _plain = true;
  bool _wasPlain = false;

  /// Whether nothing of a request has been read since the last whole one.
  bool get _isBetween => _mode == _Mode.requestLine && !_heldCr;

  /// [take], and whether [chunk] is one whole request, no more and no less,
  /// that a server may answer without reading on ([isWhole]): one that is
  /// [_plain], or any when the answer [closes] the connection.
  ({Uint8List? handed, bool isWhole}) takeWhole(
    Uint8List chunk, {
    bool closes = false,
  }) {
    final between = _isBetween;
    final before = _whole;
    final handed = take(chunk);
    return (
      handed: handed,
      isWhole:
          between &&
          _isBetween &&
          _whole == before + 1 &&
          (closes || _wasPlain) &&
          // A head that dart:io takes for too large is no shorter.
          chunk.length < _headLimit &&
          identical(handed, chunk),
    );
  }

  /// What of [chunk] to hand on to `dart:io`, in order: [chunk] itself as
  /// long as nothing is refused, escaped or taken out, or `null` for nothing.
  Uint8List? take(Uint8List chunk) {
    var handed = _take(chunk);
    if (_behind == null) {
      return handed;
    }
    final out = BytesBuilder(copy: false);
    while (true) {
      if (handed != null) {
        out.add(handed);
      }
      final behind = _behind;
      if (behind == null) {
        return out.isEmpty ? null : out.takeBytes();
      }
      _behind = null;
      handed = _take(behind);
    }
  }

  Uint8List? _take(Uint8List chunk) {
    if (_mode == _Mode.pass) {
      return chunk;
    }
    if (_mode == _Mode.refused || _mode == _Mode.failed || chunk.isEmpty) {
      return null;
    }
    final held = _heldCr;
    _heldCr = false;
    // Where the empty line that may end the head begins: an index in
    // [chunk], or -1 for the CR held back from the last chunk.
    var blank = -1;
    var i = 0;
    if (_heldLength > 0) {
      i = _heldLength;
      chunk = _joinHeld(chunk);
      if (_mode == _Mode.headEnding) {
        blank = i - 1;
      }
    }
    var n = chunk.length;
    ByteData? words;
    loop:
    while (i < n) {
      switch (_mode) {
        // The request line, as dart:io reads it: a method, which may hold
        // one byte of any value (also a separator) right after an `H`, `HT`, `HTT` or `HTTP`
        // that does not go on as `HTTP/` (dart:io first reads it as a
        // response's version), a target, and
        // `HTTP/1.0` or `HTTP/1.1` and whatever follows up to the CR LF.
        case _Mode.requestLine:
          final byte = chunk[i++];
          if (byte == 0x48) {
            _index = 1;
            _mode = _Mode.methodOrVersion;
          } else if (_isTokenByte[byte] == 0) {
            _mode = _Mode.failed; // dart:io fails on it
          } else {
            _mode = _Mode.method;
          }
        case _Mode.methodOrVersion:
          final byte = chunk[i++];
          if (_index < 4 && byte == _http[_index]) {
            _index++;
          } else if (_index == 4 && byte == 0x2f) {
            _mode = _Mode.failed; // a response line
          } else {
            _uriLength = 0;
            _mode = byte == _sp ? _Mode.target : _Mode.method;
          }
        case _Mode.method:
          while (i < n) {
            final byte = chunk[i++];
            if (byte == _sp) {
              _uriLength = 0;
              _mode = _Mode.target;
              break;
            }
            if (byte == _cr || byte == _lf || _isSeparator(byte)) {
              _mode = _Mode.failed; // dart:io fails on it
              break;
            }
          }
        case _Mode.target:
          while (i < n) {
            final byte = chunk[i++];
            if (byte == _sp) {
              _index = 0;
              _mode = _uriLength == 0 ? _Mode.failed : _Mode.version;
              _otherPath |= !_inQuery && _isDots(_segment);
              break;
            }
            if (byte == _cr || byte == _lf) {
              _mode = _Mode.failed; // dart:io fails on it
              break;
            }
            if (!_inQuery) {
              if (byte == _slash || byte == _question || byte == _hash) {
                _otherPath |= _isDots(_segment);
                _inQuery = byte == _question;
                _segment = 0;
              } else if (byte == _backslash) {
                _otherPath = true;
              } else if (_segment >= 0) {
                _segment = _segmentAfter(_segment, byte);
              }
            }
            if (byte >= 0x80) {
              // Only as far as the target goes: what is behind it is taken
              // on its own, so nothing is copied for each target. The two
              // digits behind the `%` are read as the rest of it.
              chunk = _escapedTarget(chunk, i - 1);
              n = chunk.length;
            }
            _uriLength++;
          }
        case _Mode.version:
          while (i < n && _mode == _Mode.version) {
            final byte = chunk[i++];
            if (_index < _http11.length - 1) {
              if (byte != _http11[_index++]) {
                _mode = _Mode.failed; // dart:io fails on it
              }
            } else if (_index == _http11.length - 1) {
              _index++;
              if (byte != 0x30 && byte != 0x31) {
                _mode = _Mode.failed; // dart:io fails on it
              }
              _plain = byte == 0x31;
            } else if (byte == _cr) {
              _mode = _Mode.requestLineLf;
            } else if (byte == _lf) {
              _mode = _Mode.headerStart;
            }
            // dart:io ignores anything else after the version.
          }
        case _Mode.requestLineLf:
          _mode = chunk[i++] == _lf ? _Mode.headerStart : _Mode.failed;
        case _Mode.headerStart:
          final byte = chunk[i++];
          if (byte == _cr) {
            blank = i - 1;
            _mode = _Mode.headEnding;
          } else if (byte == _lf) {
            blank = i - 1;
            _headEnd();
          } else {
            _startName(byte, i - 1);
          }
        case _Mode.otherName:
          final isToken = _isTokenByte;
          while (i < n) {
            final byte = chunk[i++];
            if (isToken[byte] == 0) {
              // dart:io fails on it.
              _mode = byte == _colon ? _Mode.skipLine : _Mode.failed;
              break;
            }
          }
        case _Mode.name:
          final isToken = _isTokenByte;
          while (i < n) {
            final byte = chunk[i++];
            if (byte == _colon) {
              _header = _headerNamed();
              _mode = _header == _Header.other
                  ? _Mode.skipLine
                  : _Mode.valueStart;
              break;
            }
            if (isToken[byte] == 0) {
              _mode = _Mode.failed; // dart:io fails on it
              break;
            }
            if (_nameLength < _name.length) {
              _name[_nameLength++] = _lower(byte);
            } else {
              _nameLength = _name.length + 1; // longer than any read here
            }
          }
        case _Mode.skipLine:
          // A header not read here: on to the CR or LF that ends its line
          // (dart:io fails on a CR that no LF follows, and on a NUL).
          i = _lineBreak(chunk, words ??= ByteData.sublistView(chunk), i);
          if (i < n) {
            _mode = switch (chunk[i++]) {
              _lf => _Mode.foldOrEnd,
              _cr => _Mode.foldOrEndCr,
              _ => _Mode.failed,
            };
          }
        case _Mode.valueStart:
          final byte = chunk[i++];
          if (byte == _cr) {
            _mode = _Mode.foldOrEndCr;
          } else if (byte == _lf) {
            _mode = _Mode.foldOrEnd;
          } else if (byte == 0) {
            _mode = _Mode.failed; // dart:io fails on it
          } else if (byte != _sp && byte != _ht) {
            _addToValue(byte);
            if (_mode == _Mode.valueStart) {
              _mode = _Mode.value;
            }
          }
        case _Mode.value:
          final byte = chunk[i++];
          if (byte == _cr) {
            _mode = _Mode.foldOrEndCr;
          } else if (byte == _lf) {
            _mode = _Mode.foldOrEnd;
          } else if (byte == 0) {
            _mode = _Mode.failed; // dart:io fails on it
          } else {
            _addToValue(byte);
          }
        case _Mode.foldOrEndCr:
          // dart:io fails on anything but the LF.
          _mode = chunk[i++] == _lf ? _Mode.foldOrEnd : _Mode.failed;
        case _Mode.foldOrEnd:
          final byte = chunk[i++];
          if (byte == _sp || byte == _ht) {
            // obs-fold: one SP in the value, as dart:io reads it.
            if (_header == _Header.other) {
              _mode = _Mode.skipLine;
            } else {
              _addToValue(_sp);
              if (_mode == _Mode.foldOrEnd) {
                _mode = _Mode.valueStart;
              }
            }
            break;
          }
          _endHeader(i - 1);
          if (byte == _cr) {
            blank = i - 1;
            _mode = _Mode.headEnding;
          } else if (byte == _lf) {
            blank = i - 1;
            _headEnd();
          } else {
            _startName(byte, i - 1);
          }
        case _Mode.headEnding:
          if (chunk[i++] == _lf) {
            _headEnd();
          } else {
            _mode = _Mode.failed; // dart:io fails on it
          }
        case _Mode.body || _Mode.chunkData:
          final skipped = min(_remaining, n - i);
          i += skipped;
          _remaining -= skipped;
          if (_remaining == 0) {
            if (_mode == _Mode.body) {
              _nextHead();
            } else {
              _mode = _Mode.chunkDataEnd;
            }
          }
        case _Mode.chunkStart:
          final byte = chunk[i++];
          final digit = _hexDigit(byte);
          if (digit >= 0) {
            _chunkLine = 1;
            _remaining = digit;
            _mode = _Mode.chunkSize;
          } else {
            _mode = _Mode.failed;
            _isOddLine = byte == _cr || byte == _lf || byte == _semicolon;
          }
        case _Mode.chunkSize:
          final byte = chunk[i++];
          _chunkLine++;
          if (byte == _cr) {
            _mode = _Mode.chunkSizeEnd;
          } else if (byte == _semicolon) {
            _mode = _Mode.chunkExtension;
          } else {
            final digit = _hexDigit(byte);
            if (byte == _lf || digit >= 0 && _chunkLine > _chunkLineLimit) {
              _mode = _Mode.failed;
              _isOddLine = true;
            } else if (digit < 0 || _remaining > _chunkSizeLimit >> 4) {
              _mode = _Mode.failed; // dart:io fails on it
            } else {
              _remaining = _remaining * 16 + digit;
            }
          }
        case _Mode.chunkExtension:
          final byte = chunk[i++];
          _chunkLine++;
          if (byte == _cr) {
            _mode = _Mode.chunkSizeEnd;
          } else if (byte < 0x20 && byte != _ht ||
              byte == 0x7F ||
              _chunkLine > _chunkLineLimit) {
            _mode = _Mode.failed;
            _isOddLine = true;
          }
        case _Mode.chunkSizeEnd:
          if (chunk[i++] != _lf) {
            _mode = _Mode.failed;
          } else {
            _mode = _remaining > 0 ? _Mode.chunkData : _Mode.lastChunkEnd;
          }
        case _Mode.chunkDataEnd || _Mode.lastChunkEnd:
          final byte = chunk[i++];
          if (byte == _cr) {
            _mode = _mode == _Mode.chunkDataEnd
                ? _Mode.chunkDataEndLf
                : _Mode.lastChunkEndLf;
          } else {
            _mode = _Mode.failed;
            _isOddLine = byte == _lf;
          }
        case _Mode.chunkDataEndLf:
          _mode = chunk[i++] == _lf ? _Mode.chunkStart : _Mode.failed;
        case _Mode.lastChunkEndLf:
          final byte = chunk[i++];
          if (byte == _lf) {
            _nextHead();
          } else {
            _mode = _Mode.failed;
            _isOddLine = byte == _cr;
          }
        case _Mode.refused:
          // The head that ended just before i is refused: the marker goes
          // before the empty line that ended it, the rest is dropped.
          return _refuse(chunk, held, blank, i);
        case _Mode.failed:
          // dart:io fails on the byte just before i: nothing after it.
          return _fail(chunk, held, i);
        case _Mode.pass:
          break loop;
      }
      if (_ignoresUpgrade) {
        // The head ended just before i, behind all of these lines.
        final whole = chunk.length;
        chunk = _withoutUpgrade(chunk);
        i += chunk.length - whole;
        blank += blank < 0 ? 0 : chunk.length - whole;
        n = chunk.length;
        words = null;
      }
    }
    if (_mode == _Mode.refused) {
      return _refuse(chunk, held, blank, n);
    }
    if (_mode == _Mode.failed) {
      return _fail(chunk, held, n);
    }
    if (_tooManyAt case final at?) {
      _tooManyBytes += n - at;
      if (_tooManyBytes > _headLimit) {
        _mode = _Mode.refused; // dart:io, which reads it no more, would
        return _refuse(chunk, held, blank, n);
      }
      _tooManyAt = 0;
      return _handOn(chunk, held, at);
    }
    if (_holdFrom case final from when from >= 0) {
      if (n - from > _headLimit) {
        _mode = _Mode.failed; // dart:io refuses a head this large
        return _handOn(chunk, held, n);
      }
      _hold(chunk, from);
      return _handOn(chunk, held, from);
    }
    _heldHead = null;
    var end = n;
    if (_mode == _Mode.headEnding) {
      // The chunk ends on a CR that may begin the empty line: held back.
      _heldCr = true;
      end = n - 1;
    }
    if (!held && end == n) {
      return chunk;
    }
    return _handOn(chunk, held, end);
  }

  /// From where on the head in the chunk is held back, whose end is still to
  /// come: from its first line that names an upgrade nobody said is to a
  /// WebSocket, or from the one being read if that may become such a line.
  /// -1 for nothing.
  int get _holdFrom {
    if (_upgradeLines.isNotEmpty) {
      return _upgradeLines.first.from;
    }
    if (_keepsUpgrade) {
      return -1;
    }
    switch (_mode) {
      case _Mode.name:
        if (_nameLength > _connection.length) {
          return -1;
        }
        for (var i = 0; i < _nameLength; i++) {
          if (_name[i] != _connection[i]) {
            return -1;
          }
        }
        return _lineAt;
      case _Mode.valueStart ||
              _Mode.value ||
              _Mode.foldOrEndCr ||
              _Mode.foldOrEnd
          when _header == _Header.connection:
        return _lineAt;
      default:
        return -1;
    }
  }

  /// Holds [chunk] back from [from] on; the places in it are counted from
  /// there.
  void _hold(Uint8List chunk, int from) {
    final length = chunk.length - from;
    if (from > 0 || _heldHead == null) {
      _heldHead = Uint8List(max(256, length * 2))
        ..setRange(0, length, chunk, from);
      _lineAt -= from;
      _upgradeLines = [
        for (final it in _upgradeLines)
          (from: it.from - from, to: it.to - from, line: it.line),
      ];
    }
    _heldLength = length;
  }

  /// What was held back, with [chunk] behind it. The buffer is kept for the
  /// case that this is held back again, whole ([_hold]).
  Uint8List _joinHeld(Uint8List chunk) {
    var buffer = _heldHead!;
    final length = _heldLength + chunk.length;
    if (length > buffer.length) {
      buffer = Uint8List(length * 2)..setRange(0, _heldLength, buffer);
      _heldHead = buffer;
    }
    buffer.setRange(_heldLength, length, chunk);
    _heldLength = 0;
    return Uint8List.sublistView(buffer, 0, length);
  }

  /// What is behind a target that [_escapedTarget] escaped, still to be
  /// read.
  Uint8List? _behind;

  /// [chunk] up to the end of the target it is in at [from], with every byte
  /// past ASCII from there on percent-encoded. The rest is [_behind].
  Uint8List _escapedTarget(Uint8List chunk, int from) {
    var end = from;
    var more = 0;
    for (; end < chunk.length; end++) {
      final byte = chunk[end];
      if (byte == _sp || byte == _cr || byte == _lf) {
        break;
      }
      if (byte >= 0x80) {
        more += 2;
      }
    }
    _behind = Uint8List.sublistView(chunk, end);
    final out = Uint8List(end + more)..setRange(0, from, chunk);
    var at = from;
    for (var i = from; i < end; i++) {
      final byte = chunk[i];
      if (byte < 0x80) {
        out[at++] = byte;
      } else {
        out[at++] = 0x25;
        out[at++] = _upperHex.codeUnitAt(byte >> 4);
        out[at++] = _upperHex.codeUnitAt(byte & 0xf);
      }
    }
    return out;
  }

  static const String _upperHex = '0123456789ABCDEF';

  /// [chunk] with [_upgradeLines] replaced.
  Uint8List _withoutUpgrade(Uint8List chunk) {
    final out = BytesBuilder(copy: false);
    var at = 0;
    for (final (:from, :to, :line) in _upgradeLines) {
      out
        ..add(Uint8List.sublistView(chunk, at, from))
        ..add(line);
      at = to;
    }
    out.add(Uint8List.sublistView(chunk, at));
    _upgradeLines = const [];
    _ignoresUpgrade = false;
    return out.takeBytes();
  }

  /// [_handOn] up to [end], where `dart:io` fails. It takes any byte as the
  /// first of a header name, but for an `assert`: a NUL behind that one, which
  /// no name may hold, is what it fails on then.
  Uint8List? _fail(Uint8List chunk, bool held, int end) {
    if (_tooManyAt != null) {
      _mode = _Mode.refused;
      return _refuse(chunk, held, -1, end);
    }
    if (_isOddLine) {
      // Wherever that byte is, dart:io fails on a CR with no LF after it.
      return Uint8List.fromList([...?_handOn(chunk, held, end - 1), _cr, 0]);
    }
    final bytes = _handOn(chunk, held, end);
    return bytes == null || !_isNoName
        ? bytes
        : (Uint8List(bytes.length + 1)..setAll(0, bytes));
  }

  /// The [held] CR, if any, and [chunk] up to [end]; `null` for nothing.
  static Uint8List? _handOn(Uint8List chunk, bool held, int end) {
    if (!held) {
      return end == 0 ? null : Uint8List.sublistView(chunk, 0, end);
    }
    final out = BytesBuilder(copy: false)
      ..addByte(_cr)
      ..add(Uint8List.sublistView(chunk, 0, end));
    return out.takeBytes();
  }

  /// [chunk] up to [end], where a refused head ends, with the marker
  /// before the empty line that ends it (at [blank], or before the [held]
  /// CR for -1) and after it an empty chunked body, if it announces one. One
  /// with too many headers is handed on without those.
  Uint8List _refuse(Uint8List chunk, bool held, int blank, int end) {
    final out = BytesBuilder(copy: false);
    final markerLine = _hosts > 1 || _otherPath ? _hostMarkerLine : _markerLine;
    if (_tooManyAt case final at?) {
      if (_handOn(chunk, held, at) case final before?) {
        out.add(before);
      }
      out.add(_linesMarkerLine);
    } else if (blank < 0) {
      out.add(markerLine);
      if (held) {
        out.addByte(_cr);
      }
      out.add(Uint8List.sublistView(chunk, 0, end));
    } else {
      if (held) {
        out.addByte(_cr);
      }
      out
        ..add(Uint8List.sublistView(chunk, 0, blank))
        ..add(markerLine)
        ..add(Uint8List.sublistView(chunk, blank, end));
    }
    if (_transfer) {
      out.add(_emptyBody);
    }
    return out.takeBytes();
  }

  /// What [take] held back at the end of the stream, or `null`.
  Uint8List? flush() {
    if (_heldLength > 0) {
      final held = Uint8List.sublistView(_heldHead!, 0, _heldLength);
      _heldLength = 0;
      return held;
    }
    if (!_heldCr) {
      return null;
    }
    _heldCr = false;
    return Uint8List.fromList(const [_cr]);
  }

  /// A header name starting with [byte], which is at [at] in the chunk. Only
  /// names that start with `t`, `c`, `h` or `u` are kept: the others are none
  /// of those read here.
  void _startName(int byte, int at) {
    if (_headers++ == _maxHeaders) {
      _tooManyAt = at;
      _keepsUpgrade = true; // nothing is held back any more
      _upgradeLines = const [];
    }
    if (_isTokenByte[byte] == 0) {
      _isNoName = true;
      _mode = _Mode.failed;
      return;
    }
    final lower = _lower(byte);
    if (_tooManyAt != null ||
        lower != 0x74 && lower != 0x63 && lower != 0x68 && lower != 0x75) {
      _header = _Header.other;
      _mode = _Mode.otherName;
      return;
    }
    _lineAt = at;
    _nameLength = 1;
    _name[0] = lower;
    _mode = _Mode.name;
  }

  _Header _headerNamed() {
    bool named(Uint8List name) {
      if (_nameLength != name.length) {
        return false;
      }
      for (var i = 0; i < name.length; i++) {
        if (_name[i] != name[i]) {
          return false;
        }
      }
      return true;
    }

    if (named(_transferEncoding)) {
      return _Header.transferEncoding;
    }
    if (named(_contentLength)) {
      return _Header.contentLength;
    }
    if (named(_connection)) {
      return _Header.connection;
    }
    if (named(_host)) {
      _hosts++; // how many is all that counts here, not what they say
    }
    if (named(_upgradeName)) {
      return _Header.upgrade;
    }
    return _Header.other;
  }

  void _addToValue(int byte) {
    if (_header == _Header.other) {
      return;
    }
    if (_valueLength == _value.length) {
      if (_valueLength >= _headLimit) {
        _mode = _Mode.failed; // dart:io refused this head already
        return;
      }
      _value = Uint8List(_valueLength * 2)..setRange(0, _valueLength, _value);
    }
    _value[_valueLength++] = byte;
  }

  /// The header just read, as `dart:io` takes it (`_HttpParser`, at the end
  /// of a header field). The next line begins at [end] in the chunk.
  void _endHeader(int end) {
    if (_header == _Header.other) {
      return;
    }
    final bytes = _value;
    var length = _valueLength;
    _valueLength = 0;
    while (length > 0 &&
        (bytes[length - 1] == _sp || bytes[length - 1] == _ht)) {
      length--;
    }
    switch (_header) {
      case _Header.transferEncoding:
        _transfer = true;
        final value = latin1.decode(bytes.sublist(0, length));
        final tokens = _tokens(value);
        if (tokens.isNotEmpty) {
          _chunked = tokens.last.trim().toLowerCase() == 'chunked';
        }
        // How often the head names `chunked` is counted as a list reads
        // (RFC 9110 §5.6.1: an empty element is passed over), not from
        // the tokens above, which are split as dart:io splits them: there
        // a comma that starts an element stays in its token.
        _chunkedCount += value
            .split(',')
            .where((element) => element.trim().toLowerCase() == 'chunked')
            .length;
        // dart:io trims what Dart calls white space, a list only spaces and
        // tabs (RFC 9110 §5.6.3): with any other this names no coding that
        // somebody in front of the server has to know.
        _isOddCoding |= value.contains(_oddSpace);
      case _Header.contentLength:
        if (_lengths++ == 0) {
          _length = _contentLengthOf(bytes, length);
        }
      case _Header.connection:
        if (_hasUpgrade(bytes, length)) {
          _upgrade = true;
          if (!_keepsUpgrade) {
            final line = _lineWithoutUpgrade(length);
            _takenOut += max(0, end - _lineAt - line.length);
            _keepsUpgrade = _takenOut > _takenOutLimit;
            if (_keepsUpgrade) {
              _upgradeLines = const [];
            } else {
              // Added to, not copied: a head may be made of such lines.
              if (_upgradeLines.isEmpty) {
                _upgradeLines = [];
              }
              _upgradeLines.add((from: _lineAt, to: end, line: line));
            }
          }
        }
        if (!_isKeepAlive(bytes, length)) {
          _plain = false;
        }
      case _Header.upgrade:
        // The whole word, as WebSocketTransformer.isUpgradeRequest asks for it.
        if (latin1
                .decode(Uint8List.sublistView(bytes, 0, length))
                .toLowerCase() ==
            'websocket') {
          _isToWebSocket = _keepsUpgrade = true;
          _upgradeLines = const [];
        }
      case _Header.other:
        break;
    }
    _header = _Header.other;
  }

  /// The `Connection` line whose value is in [_value] up to [length], without
  /// `upgrade`: empty when it says nothing else.
  Uint8List _lineWithoutUpgrade(int length) {
    final rest = _tokens(
      latin1.decode(Uint8List.sublistView(_value, 0, length)),
    ).where((token) => token.toLowerCase() != 'upgrade');
    return latin1.encode(
      rest.isEmpty ? '' : 'Connection: ${rest.join(', ')}\r\n',
    );
  }

  /// The end of a head: on to its body, as `dart:io` frames it
  /// (`_HttpParser._headersEnd`), unless it is refused.
  void _headEnd() {
    if (_tooManyAt != null) {
      _mode = _Mode.refused;
      return;
    }
    _ignoresUpgrade = _upgrade && !_keepsUpgrade;
    if (_transfer &&
        _chunked &&
        (_lengths > 0 || _chunkedCount > 1 || _isOddCoding)) {
      _mode = _Mode.refused;
      return;
    }
    if (_transfer && !_chunked) {
      _mode = _Mode.failed; // dart:io refuses it
      return;
    }
    if (_hosts > 1 || _otherPath) {
      _mode = _Mode.refused;
      return;
    }
    if (_upgrade && !_ignoresUpgrade) {
      // dart:io gives it no body: one that is to nothing served here would
      // lose its own.
      _mode = !_isToWebSocket && (_transfer || _length > 0)
          ? _Mode.refused
          : _Mode.pass; // the connection is no longer HTTP
      return;
    }

    if (_transfer) {
      _resetHead();
      _mode = _Mode.chunkStart;
      return;
    }
    if (_lengths > 1) {
      _mode = _Mode.failed; // dart:io refuses it
      return;
    }
    final length = _lengths == 1 ? _length : 0;
    if (length < 0) {
      _mode = _Mode.failed; // dart:io refuses it
      return;
    }
    _resetHead();
    if (length == 0) {
      _nextHead();
    } else {
      _remaining = length;
      _mode = _Mode.body;
    }
  }

  void _nextHead() {
    _whole++;
    _wasPlain = _plain;
    _resetHead();
    _mode = _Mode.requestLine;
  }

  void _resetHead() {
    _headers = 0;
    _nameLength = 0;
    _header = _Header.other;
    _valueLength = 0;
    _transfer = false;
    _chunked = false;
    _chunkedCount = 0;
    _lengths = 0;
    _length = 0;
    _upgrade = false;
    _keepsUpgrade = false;
    _isToWebSocket = false;
    _isOddCoding = false;
    _takenOut = 0;
    _hosts = 0;
    _inQuery = false;
    _otherPath = false;
    _segment = 0;
  }

  /// The segment of a path read so far, with [byte], which does not end it:
  /// three times its dots, plus 1 after the `%` and 2 after the `%2` of an
  /// escaped one (`%2e`), or -1 once it is more than one or two dots.
  static int _segmentAfter(int segment, int byte) {
    final escape = segment % 3;
    if (escape == 0 && byte == _dot || escape == 2 && byte | 0x20 == 0x65) {
      return segment < 6 ? segment - escape + 3 : -1;
    }
    if (escape == 0 && byte == _percent || escape == 1 && byte == 0x32) {
      return segment + 1;
    }
    return -1;
  }

  /// Whether a whole [segment] is `.` or `..`.
  static bool _isDots(int segment) => segment == 3 || segment == 6;

  /// The index of the first CR, LF or NUL in [chunk] from [from], or its
  /// length: eight bytes at a time through [words] (a view of [chunk]),
  /// then one.
  static int _lineBreak(Uint8List chunk, ByteData words, int from) {
    const lfs = 0x0A0A0A0A0A0A0A0A;
    const crs = 0x0D0D0D0D0D0D0D0D;
    const ones = 0x0101010101010101;
    const highs = 0x8080808080808080;
    final n = chunk.length;
    var i = from;
    while (i + 8 <= n) {
      final word = words.getUint64(i, Endian.little);
      final lf = word ^ lfs;
      final cr = word ^ crs;
      if ((((lf - ones) & ~lf) |
                  ((cr - ones) & ~cr) |
                  ((word - ones) & ~word)) &
              highs !=
          0) {
        break; // a CR, LF or NUL among these eight
      }
      i += 8;
    }
    while (i < n && chunk[i] != _lf && chunk[i] != _cr && chunk[i] != 0) {
      i++;
    }
    return i;
  }

  /// `dart:io`'s `_chunkSizeLimit`.
  static const int _chunkSizeLimit = 0x7FFFFFFF;

  static int _hexDigit(int byte) {
    if (byte >= 0x30 && byte <= 0x39) {
      return byte - 0x30;
    }
    final lower = byte | 0x20;
    if (lower >= 0x61 && lower <= 0x66) {
      return lower - 0x61 + 10;
    }
    return -1;
  }

  /// `dart:io`'s `_Const.SEPARATOR_MAP`.
  static bool _isSeparator(int byte) =>
      byte == _ht || byte >= _sp && byte < 0x7f && _isTokenByte[byte] == 0;

  /// 1 for each byte that `dart:io`'s `_HttpParser._isTokenChar` takes.
  static final Uint8List _isTokenByte = () {
    final table = Uint8List(256)..fillRange(_sp, 0x80, 1);
    for (final separator in latin1.encode('()<>@,;:\\"/[]?={} ')) {
      table[separator] = 0;
    }
    return table;
  }();

  /// `dart:io`'s `_HttpParser._toLowerCaseByte`.
  static int _lower(int byte) =>
      (((byte - 0x41) & 0x7f) < 26) ? (byte | 0x20) : byte;

  /// `dart:io`'s `_HttpParser._tokenizeFieldValue`.
  static List<String> _tokens(String value) {
    final length = value.length;
    final tokens = <String>[];
    var start = 0;
    while (start < length) {
      var end = start + 1;
      while (end < length && value.codeUnitAt(end) != 0x2c) {
        end++;
      }
      final comma = end;
      while (start < end && _isOws(value.codeUnitAt(end - 1))) {
        end--;
      }
      tokens.add(value.substring(start, end));
      start = comma + 1;
      while (start < length && _isOws(value.codeUnitAt(start))) {
        start++;
      }
    }
    return tokens;
  }

  static bool _isOws(int unit) => unit == _sp || unit == _ht;

  static bool _isKeepAlive(Uint8List bytes, int length) {
    const keepAlive = 'keep-alive';
    if (length != keepAlive.length) {
      return false;
    }
    for (var i = 0; i < length; i++) {
      if (_lower(bytes[i]) != keepAlive.codeUnitAt(i)) {
        return false;
      }
    }
    return true;
  }

  /// Whether the `Connection` value in [bytes] (up to [length]) has an
  /// `upgrade` token, as `dart:io` splits it ([_tokens]) and compares it.
  static bool _hasUpgrade(Uint8List bytes, int length) {
    const upgrade = 'upgrade';
    var start = 0;
    while (start < length) {
      var end = start + 1;
      while (end < length && bytes[end] != 0x2c) {
        end++;
      }
      final comma = end;
      while (start < end && _isOws(bytes[end - 1])) {
        end--;
      }
      if (end - start == upgrade.length) {
        var same = true;
        for (var i = 0; i < upgrade.length && same; i++) {
          same = upgrade.codeUnitAt(i) == _lower(bytes[start + i]);
        }
        if (same) {
          return true;
        }
      }
      start = comma + 1;
      while (start < length && _isOws(bytes[start])) {
        start++;
      }
    }
    return false;
  }

  /// The length `dart:io` reads from a `Content-Length` value in [bytes]
  /// (up to [length]; `_HttpHeaders._addContentLength`), or -1 where it
  /// fails.
  static int _contentLengthOf(Uint8List bytes, int length) {
    if (length == 0) {
      return -1;
    }
    var number = 0;
    var digits = 0;
    for (var i = 0; i < length; i++) {
      final digit = bytes[i] ^ 0x30;
      if (digit > 9) {
        return -1;
      }
      number = number * 10 + digit;
      if (number != 0) {
        digits++;
      }
    }
    return digits >= 16 ? -1 : number;
  }
}

enum _Mode {
  requestLine,
  methodOrVersion,
  method,
  target,
  version,
  headerStart,
  name,
  otherName,
  requestLineLf,
  skipLine,
  valueStart,
  value,
  foldOrEndCr,
  foldOrEnd,
  headEnding,
  body,
  chunkStart,
  chunkSize,
  chunkExtension,
  chunkSizeEnd,
  chunkData,
  chunkDataEnd,
  chunkDataEndLf,
  lastChunkEnd,
  lastChunkEndLf,

  /// A head was refused: nothing more is handed on.
  refused,

  /// `dart:io` fails on what was handed on last: nothing more is.
  failed,

  /// Handed on as it is: the connection was upgraded.
  pass,
}

enum _Header { transferEncoding, contentLength, connection, upgrade, other }

/// A connection the engine's `dart:io` server reads through
/// [RequestFraming]; everything else is the socket's.
final class RequestFramingSocket extends Stream<Uint8List>
    with LinkedListEntry<RequestFramingSocket>
    implements Socket {
  /// [inner], read through [RequestFraming]; one of [connections] until it
  /// ends.
  RequestFramingSocket(
    this._inner, {
    this.stallCheck = defaultStallCheck,
    Duration? sendTimeout,
    this._refusal,
    this._refuses,
    this._tells,
    this._closes,
    this._onHeard,
    this._connections,
    this._onFirst,
    Duration? idleTimeout,
    int? maxHeaders,
  }) : _framing = RequestFraming(maxHeaders: maxHeaders),
       _peer = _peerOf(_inner),
       _sendTimeout = Platform.isLinux ? sendTimeout : null,
       _unseenUs = idleTimeout == null
           ? null
           : idleTimeout.inMicroseconds ~/ 2 {
    _connections?.add(this);
  }

  final Socket _inner;

  /// Those of the server, which count how each ends when it stops.
  final OpenConnections? _connections;

  /// Whether the server has begun to read it.
  bool _isListenedTo = false;

  /// Whether the client's side has ended, or was reset.
  bool _hasLeft = false;

  /// Whether a write failed, or was under way as the connection closed.
  bool _isBroken = false;

  /// How its last request ended, by [endedAs], and what had been read of it
  /// then ([_read]; -1 when nothing that comes later counts).
  ConnectionEnd? _end;
  int _endedAt = 0;

  /// Whether [endedAs] is to come: see [owes].
  bool _isOwed = false;

  /// As what it was counted when it closed, and whether nothing said later
  /// changes that.
  ConnectionEnd? _counted;
  bool _isFinal = false;

  int get _read => _framing._whole * 2 + (_framing._isBetween ? 1 : 0);

  /// How its last request ended, unless that is not known or more came since.
  ConnectionEnd? get lastEnd =>
      !_isOwed && (_endedAt < 0 || _endedAt == _read && !_asksMore)
      ? _end
      : null;

  /// How many of its requests `dart:io` handed on, or were refused here.
  int _given = 0;

  /// `dart:io` hands on one more of its requests.
  void gives() => _given++;

  /// How many bytes of it were read here.
  int _bytes = 0;

  /// Whether the client sent more than the server has begun to answer: it was
  /// not told that its last answer was that, and closing the connection loses
  /// a request. `dart:io` may have read it ahead, and reads nothing more until
  /// the answer is done. What lies in the system only Linux tells.
  bool get _asksMore =>
      _askedMore ??
      switch (_framing._whole - _given) {
        // The rest of a body whose request was handed on is no other request.
        < 0 => false,
        0 => !_framing._isBetween || _waitsInSystem,
        _ => true,
      };

  /// That, as it was when the connection closed during a stop.
  bool? _askedMore;

  bool get _waitsInSystem {
    final info = _info;
    if (info == null) {
      return false;
    }
    // `tcpi_bytes_received`, with the end of the client's side as one more:
    // it has come in the state `CLOSE_WAIT`.
    final came = info.getUint64(128, Endian.host);
    return came - (info.getUint8(0) == _closeWait ? 1 : 0) > _bytes;
  }

  /// How many bytes have reached the client (`tcpi_bytes_acked`), whether the
  /// system holds more that have not (`tcpi_unacked`, `tcpi_notsent_bytes`), and
  /// whether that is all once the server has closed its side. Only Linux tells,
  /// whose own buffer takes megabytes that a slow client gets for seconds; and
  /// not one that says that nothing came either (`tcpi_bytes_received`), where
  /// a request did: it does not count. A system that does not tell of bytes not
  /// sent (before Linux 4.6) leaves them at zero: a client that has no room for
  /// them is not seen to be behind, and is waited for.
  ({int bytes, bool isBehind, bool isAll})? get reached => switch (_info) {
    final info? when info.getUint64(128, Endian.host) > 0 => (
      bytes: info.getUint64(120, Endian.host),
      isBehind:
          info.getUint32(24, Endian.host) + info.getUint32(144, Endian.host) >
          0,
      isAll: info.getUint8(0) != _finWait1,
    ),
    _ => null,
  };

  ByteData? get _info {
    if (!Platform.isLinux) {
      return null;
    }
    try {
      return ByteData.sublistView(
        _inner.getRawOption(RawSocketOption(_tcp, _tcpInfo, Uint8List(148))),
      );
    } on Object {
      return null; // No TCP, an older system, or the socket is gone.
    }
  }

  static const int _tcp = 6;
  static const int _tcpInfo = 11;
  static const int _finWait1 = 4;
  static const int _closeWait = 8;

  /// The answer to its request is being written, and nobody waits for that:
  /// [endedAs] will tell. Until then it has no end, also when it closes.
  void owes() => _isOwed = true;

  /// [endedAs] a failed write, if it [owes] an end: it is closed now, and
  /// what is said later of that write changes nothing.
  void giveUp() {
    if (_isOwed) {
      _isBroken = true;
      endedAs(.writeFailed, isLast: true);
    }
  }

  /// Its last request ended as [end]; with [isLast] nothing that comes after
  /// it is served, and the client knows. An answer is one once it is written: `dart:io` may have
  /// closed the connection by then, whose end was guessed.
  ///
  /// `dart:io` keeps the failure of a flush to itself when the client is to
  /// blame, so an answer it calls written is looked at here.
  void endedAs(ConnectionEnd end, {bool isLast = false}) {
    _isOwed = false;
    if (end == .upgraded) {
      _isUpgraded = true;
    }
    final connections = _connections;
    if (_isFinal || connections == null) {
      return;
    }
    final said = _isBroken && end != .upgraded
        ? ConnectionEnd.writeFailed
        : end;
    _end = said;
    _endedAt = isLast ? -1 : _read;
    if (list == null) {
      final isOutrun = !isLast && _asksMore && said != .writeFailed;
      final counted = isOutrun ? ConnectionEnd.droppedUnread : said;
      connections.count(counted, before: _counted);
      _counted = counted;
    }
  }

  /// It closes: out of the list of those that are open, and into the count of
  /// a stop as what it looks like.
  void _leave() {
    final connections = _connections;
    if (connections == null || list == null) {
      return;
    }
    unlink();
    if (!connections.isCounting) {
      _isFinal = true;
      return;
    }
    _askedMore = _isListenedTo && _endedAt >= 0 && _asksMore;
    final ConnectionEnd? end;
    if (!_isListenedTo) {
      _isFinal = true;
      end = .droppedWaiting;
    } else if (connections.isCuttingOff) {
      // The handler that goes on without it has nobody to answer.
      _isFinal = true;
      end = _isBroken ? .writeFailed : .droppedHandling;
    } else if (_isOwed) {
      end = null;
    } else if (lastEnd case final last?) {
      end = last;
    } else if (_hasLeft || _framing._mode == _Mode.failed) {
      // In the middle of a request there is no answer to come.
      _isFinal = !_framing._isBetween;
      end = .gone;
    } else if (_asksMore) {
      end = .droppedUnread;
    } else if (_framing._isBetween && _framing._whole > 0) {
      // Or its answer was the last, which the engine tells in a moment.
      end = .idleClosed;
    } else if (_framing._isBetween && !connections.mayBeUnread) {
      end = .neverUsed;
    } else {
      end = .droppedUnread;
    }
    connections.count(end);
    _counted = end;
  }

  /// The connection that [request] came on, also when `dart:io` had read it
  /// ahead and nobody is [handing] it: it asks the socket for its peer.
  static RequestFramingSocket? of(HttpRequest request) {
    _isSought = true;
    try {
      request.connectionInfo;
      return _found;
    } finally {
      _isSought = false;
      _found = null;
    }
  }

  static bool _isSought = false;
  // Closed with its connection.
  // ignore: close_sinks
  static RequestFramingSocket? _found;

  /// The whole answer to a request that is refused, given its bytes, or
  /// `null` for one that is to be served. `dart:io` never sees one that was
  /// refused: to read it, to make a response of it and to write that costs
  /// several times what its answer is worth, and a server that is given five
  /// times what it can do spends its processor on refusals.
  ///
  /// Asked only about a request that arrived whole, in one piece, on a
  /// connection where nothing else is to be answered ([_isAnswered]), and
  /// only while [_mayRefuse].
  final Uint8List? Function(Uint8List request)? _refusal;

  /// Whether requests are refused at all just now, or always without it:
  /// asked first, so that a request costs next to nothing more while none
  /// is.
  final bool Function()? _refuses;

  /// Is given what writes a refusal, to be called once there is time for it
  /// ([RefusalLine]); without it each is written at once.
  final void Function(void Function() tell)? _tells;

  /// Whether a connection ends with the refusal, whose bytes say so: while the
  /// server stops.
  final bool Function()? _closes;

  /// Called once, with the first bytes that come while the server stops
  /// ([_closes]). Once for a connection, so that no client holds up a stop by
  /// sending a little at a time.
  final void Function()? _onHeard;
  bool _isHeard = false;

  /// Called with the first bytes, before they are read, or with the end of a
  /// connection that sent none.
  final void Function(RequestFramingSocket connection)? _onFirst;

  bool _hasSent = false;

  /// How often something came on a connection that had sent something before,
  /// of all connections of this isolate. A number that whoever wants to know
  /// looks at: to call somebody each time was 2 % of what a small request on a
  /// kept connection costs.
  static int get heardAgain => _heardAgain;
  static int _heardAgain = 0;

  /// For how long `dart:io` may be shown nothing of a connection in use: it
  /// closes one that it takes for idle, and knows only of what it reads.
  /// Half of its idle timeout, or `null` when it has none.
  final int? _unseenUs;

  /// When `dart:io` was last given a request, on [_clock], or a while before
  /// that: see [tick].
  int _seenUs = _clock.elapsedMicroseconds;

  /// Reads the clock for all connections, every few milliseconds while there
  /// are requests: a look at it for each request that is served would cost
  /// more than the rest of what is done here.
  static void tick() => _lastTickUs = _clock.elapsedMicroseconds;
  static int _lastTickUs = _clock.elapsedMicroseconds;
  static final Stopwatch _clock = Stopwatch()..start();

  /// How many requests were refused since then. `dart:io` reads no request
  /// before the client has taken the last answer; here nothing waits for
  /// that, and what a client that only sends does not take is kept in
  /// memory. So every [_mostUnseen] requests one is left to `dart:io`.
  int _unseen = 0;
  static const int _mostUnseen = 32;

  /// The requests of this connection up to the last that was answered: those
  /// `dart:io` was given, once their answer is flushed ([answered]), and those
  /// refused here, once they are told.
  int _answers = 0;

  /// The answer to the last request, refused here and not told yet.
  Uint8List? _untold;

  /// Tells that, unless something did before: whatever follows on the
  /// connection goes out behind it, also its end.
  void _tell() {
    if (_untold case final answer?) {
      _untold = null;
      _answers++;
      // Client gone.
      _inner.done.ignore();
      _inner.add(answer);
    }
  }

  /// Those that were whole before the bytes `dart:io` was given last.
  int _wholeBefore = 0;

  /// Whether every request that came was answered. `dart:io` reads one
  /// request ahead while an answer is under way, so a client that sends
  /// several at once would otherwise get a refusal before the answer to an
  /// earlier one, or in the middle of it.
  ///
  /// An answer nobody told of counts as under way, and `dart:io` gets what
  /// follows: for good after an upgrade or a failed write, and after a request
  /// that `dart:io` read later than it was given ([handing]) until a later one
  /// was answered of which it is known which one it is.
  bool get _isAnswered => _framing._isBetween && _framing._whole == _answers;

  /// The connection that `dart:io` is being given bytes of right now: a
  /// request it hands to its listener meanwhile, which it does before it
  /// returns, is this one's. `null` for one that waited behind another.
  static RequestFramingSocket? get handing => _handing;
  // Closed with its connection.
  // ignore: close_sinks
  static RequestFramingSocket? _handing;

  /// Which request of the connection comes while this is [handing], counted
  /// from 0: asked then, for [answered]. `dart:io` hands on none before the
  /// answer to the one before is done, so what was whole before these bytes
  /// was answered.
  int get number => _wholeBefore;

  /// The answer to request [number], and with it to those before, is written
  /// and flushed. Called once for each, or never.
  void answered(int number) {
    if (number >= _answers) {
      _answers = number + 1;
    }
  }

  void _hand(EventSink<Uint8List> sink, Uint8List bytes, int wholeBefore) {
    _handing = this;
    _wholeBefore = wholeBefore;
    try {
      sink.add(bytes);
    } finally {
      _handing = null;
    }
  }

  /// Whether [close] or [destroy] was called: nothing is written any more.
  bool _ending = false;

  /// Whether nothing can be written to it any more.
  bool get isEnded => _ending;

  /// Whether [close] was called: it ends once all is sent, and as well when
  /// [destroy] leaves some of that unsent.
  bool _isClosing = false;

  /// Whether the last request was refused, and the connection closed with it.
  bool _isRefusedForGood = false;

  /// Whether `dart:io`, which knows of no answer, has closed the connection
  /// while that refusal was being written: it closes behind it, or when the
  /// stop waits no more ([OpenConnections.cutEarly]).
  bool _isLeft = false;

  bool get _mayRefuse {
    final unseenUs = _unseenUs;
    return _unseen < _mostUnseen &&
        !_ending &&
        (unseenUs == null || _clock.elapsedMicroseconds - _seenUs < unseenUs);
  }

  /// The writes under way, failed by [_failPending].
  final Set<Completer<void>> _pending = <Completer<void>>{};

  /// Whether it was destroyed, and [_failPending] is to come.
  bool _isFailing = false;

  /// Armed while a write is under way: [_onCheck] asks the socket about
  /// the writes still under way when it fires.
  Timer? _check;

  /// How long a write may be under way before the socket is checked, and
  /// how often it is checked from then on.
  final Duration stallCheck;

  /// [stallCheck] of the engine's connections.
  static const Duration defaultStallCheck = Duration(seconds: 1);

  /// [write] (a flush, a stream added), failed once the connection has
  /// closed under it (#958). `dart:io` reads a connection only between its
  /// requests: a client that resets it while a request is handled closes
  /// the socket, whose writes then neither complete nor fail, not even
  /// once it is destroyed, and the response with its slot waited for the
  /// whole drain.
  ///
  /// One timer per socket, armed by a write when none is: when it fires
  /// with a write still under way, the socket is asked for its peer, which
  /// a closed socket cannot tell, and the timer is armed again; with none,
  /// it lapses. A write that ends before it fires asks nothing. A
  /// connection that is always writing (a WebSocket, a server-sent event
  /// stream) is asked once per [stallCheck]: one system call a second per
  /// such connection, and one more with a [_sendTimeout] ([_standsStill]).
  Future<void> _settled(Future<void> write, {bool endsAnswer = false}) {
    final settled = Completer<void>();
    _pending.add(settled);
    _check ??= Timer(stallCheck, _onCheck);
    write.then(
      (_) {
        // Still under way unless failed by [_failPending], or about to be.
        if (!_isFailing && _pending.remove(settled)) {
          _isAnswerOut = endsAnswer;
          if (endsAnswer && _endsByClosing) {
            _endsByClosing = false;
            _setReset(false);
          }
          settled.complete();
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        _isBroken = true;
        if (_pending.remove(settled)) {
          settled.completeError(error, stackTrace);
        }
      },
    );
    return settled.future;
  }

  void _onCheck() {
    _check = null;
    if (_pending.isEmpty) {
      _taken = null;
      return;
    }
    if (_closedUnderWrite || _standsStill()) {
      _inner.destroy();
      _failPending();
      return;
    }
    _check = Timer(stallCheck, _onCheck);
  }

  /// How long the client may take nothing while something waits for it, or
  /// `null` for no limit (`ServeOptions.sendTimeout`): so where the system
  /// does not tell what arrived ([reached]). There a client that reads
  /// steadily is seen to go on only once a good part of what the system holds
  /// for it is gone, megabytes that may take it longer than any limit.
  final Duration? _sendTimeout;

  /// Whether it was ended because the client took nothing for [_sendTimeout].
  /// `dart:io` keeps the failure of that write to itself.
  bool get isGivenUp => _isGivenUp;
  bool _isGivenUp = false;

  /// How many were, of all connections of this isolate: an answer has to ask its
  /// connection only when one was while it was written.
  static int get givenUp => _givenUp;
  static int _givenUp = 0;

  /// Whether the connection is a WebSocket now ([endedAs]), which has limits of
  /// its own: [_sendTimeout] does not count for it.
  bool _isUpgraded = false;

  /// How far the client was at the last check: the write under way, which is
  /// one for all of a stream, and the bytes that had arrived. `null` when
  /// nothing waited for the client, or the system did not tell.
  (Completer<void>, int)? _taken;

  /// How many checks since then have found it no further.
  int _stillChecks = 0;

  /// Whether the client has taken nothing for [_sendTimeout], and something
  /// waited for it all that time: in the system, which holds what was given to
  /// it until the client confirms it, and is full while `dart:io` holds more. A
  /// stream of which all has arrived waits for its source and not for the
  /// client. Each answer has the whole time, also behind one that the system
  /// still holds.
  ///
  /// Counted in checks and not by the clock: after a turn of the event loop
  /// that took long, or a machine that slept, what the client took meanwhile
  /// may not be known yet.
  bool _standsStill() {
    final limit = _sendTimeout;
    if (limit == null || _isUpgraded) {
      return false;
    }
    final taken = switch (reached) {
      (:final bytes, isBehind: true, isAll: _) => (_pending.last, bytes),
      _ => null,
    };
    if (taken == null || taken != _taken) {
      _taken = taken;
      _stillChecks = 0;
      return false;
    }
    _stillChecks++;
    if (stallCheck * _stillChecks < limit) {
      return false;
    }
    _isGivenUp = true;
    _givenUp++;
    return true;
  }

  /// Whether the socket has closed while `dart:io` still holds it: it can
  /// no longer tell its peer. It asks [_inner], never [remoteAddress],
  /// which answers from what was read at accept, whatever the socket has
  /// become. The address, not the port: a Unix domain socket tells its
  /// port (0) without looking. A socket that `dart:io` has not marked as
  /// closing yet asks the system, which fails (`ENOTCONN`) once the reset
  /// came: an [OSError].
  bool get _closedUnderWrite {
    try {
      _inner.remoteAddress;
      return false;
    } on SocketException {
      return true;
    } on OSError {
      return true;
    }
  }

  /// Fails every write under way, and stops the check: its socket is
  /// gone.
  void _failPending() {
    _check?.cancel();
    _check = null;
    if (_pending.isEmpty) {
      return;
    }
    _isBroken = true;
    final pending = _pending.toList();
    _pending.clear();
    for (final write in pending) {
      write.completeError(
        const SocketException('The connection was closed during a write.'),
      );
    }
  }

  /// The peer's address and port and the local port, read once as the
  /// connection is accepted: `dart:io` asks the socket for all three each
  /// time a request reads its connection info, and has none once the
  /// socket is gone. Null when the socket could not tell them then either;
  /// it is asked again.
  final ({InternetAddress address, int port, int local})? _peer;

  static ({InternetAddress address, int port, int local})? _peerOf(
    Socket socket,
  ) {
    try {
      return (
        address: socket.remoteAddress,
        port: socket.remotePort,
        // Kept by the socket once read: no system call after the first.
        local: socket.port,
      );
    } on SocketException {
      return null;
    } on OSError {
      return null;
    }
  }

  final RequestFraming _framing;

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    _isListenedTo = true;
    _onDone = onDone;
    // Ends with the connection.
    // ignore: cancel_subscriptions
    return _reads = _inner
        .transform(
          StreamTransformer<Uint8List, Uint8List>.fromHandlers(
            handleData: (bytes, sink) {
              if (_isLingering) {
                return;
              }
              _bytes += bytes.length;
              if (_hasSent) {
                _heardAgain++;
              } else {
                _hasSent = true;
                _onFirst?.call(this);
              }
              if (!_isHeard && (_closes?.call() ?? false)) {
                _isHeard = true;
                _onHeard?.call();
              }
              if (_isRefusedForGood) {
                return; // Sent before the client read that it was the last.
              }
              _tell();
              final whole = _framing._whole;
              final refusal = _refusal;
              if (refusal == null || !(_refuses?.call() ?? true)) {
                _unseen = 0;
                _seenUs = _lastTickUs;
                if (_framing.take(bytes) case final handed?) {
                  _hand(sink, handed, whole);
                }
                return;
              }
              final isAnswered = _isAnswered;
              final closes = _closes?.call() ?? false;
              final (:handed, :isWhole) = _framing.takeWhole(
                bytes,
                closes: closes,
              );
              if (isWhole) {
                if (isAnswered && _mayRefuse) {
                  if (refusal(bytes) case final answer?) {
                    _unseen++;
                    _given++;
                    _untold = answer;
                    if (_tells case final tells? when !closes) {
                      tells(_tell);
                    } else {
                      _tell();
                    }
                    if (closes) {
                      _isRefusedForGood = true;
                      owes();
                      final written = close()
                          .then<void>(
                            (_) => endedAs(.refused, isLast: true),
                            onError: (Object _) =>
                                endedAs(.writeFailed, isLast: true),
                          )
                          .whenComplete(() {
                            if (_isLeft) {
                              destroy();
                            }
                          });
                      _connections?.writes(this, written);
                    }
                    return;
                  }
                }
                _unseen = 0;
                _seenUs = _clock.elapsedMicroseconds;
              }
              if (handed != null) {
                _hand(sink, handed, whole);
              }
            },
            handleError: (error, stackTrace, sink) {
              _hasLeft = true;
              sink.addError(error, stackTrace);
            },
            handleDone: (sink) {
              _hasLeft = true;
              if (!_hasSent) {
                _hasSent = true;
                _onFirst?.call(this);
              }
              if (_framing.flush() case final held?) {
                sink.add(held);
              }
              sink.close();
            },
          ),
        )
        .listen(
          onData,
          onError: onError,
          onDone: onDone,
          cancelOnError: cancelOnError,
        );
  }

  @override
  Encoding get encoding => _inner.encoding;
  @override
  set encoding(Encoding value) => _inner.encoding = value;

  /// Runs [write], which gives a `dart:io` response its whole body, held in
  /// memory, so that its head and that body go out in one write: `dart:io`
  /// writes the head on its own, a system call and a packet more for every
  /// response. A response on any other socket is written as ever.
  static void writeWhole(void Function() write) {
    _whole = true;
    try {
      write();
    } finally {
      _whole = false;
    }
  }

  /// Whether [addStream] is called from [writeWhole], which calls it before
  /// it returns, if at all.
  static bool _whole = false;

  /// The largest body [writeWhole] is worth copying behind its head for.
  static const int largestWhole = 32 << 10;

  /// What [writeWhole] keeps until the end of the response comes, with
  /// [add] and [flush].
  final BytesBuilder _held = BytesBuilder(copy: false);

  /// Writes what is held, before anything that comes after it.
  void _release() {
    if (_held.isNotEmpty) {
      _inner.add(_held.takeBytes());
    }
  }

  @override
  void add(List<int> data) {
    _isAnswerOut = false;
    if (_held.isEmpty) {
      _inner.add(data);
      return;
    }
    _held.add(data);
    _release();
  }

  @override
  void addError(Object error, [StackTrace? stackTrace]) {
    _release();
    _inner.addError(error, stackTrace);
  }

  @override
  Future<void> addStream(Stream<List<int>> stream) {
    _isAnswerOut = false;
    if (_whole) {
      return _hold(stream);
    }
    _release();
    return _settled(_inner.addStream(stream));
  }

  Future<void> _hold(Stream<List<int>> stream) {
    final held = Completer<void>();
    stream.listen(
      _held.add,
      onError: (Object error, StackTrace stackTrace) {
        _held.clear();
        held.completeError(error, stackTrace);
      },
      onDone: held.complete,
      cancelOnError: true,
    );
    return held.future;
  }

  @override
  Future<void> close() {
    _tell();
    _ending = _isClosing = true;
    _release();
    return _inner.close();
  }

  @override
  void destroy() {
    _tell();
    _ending = true;
    if (_isRefusedForGood && _isOwed && !(_connections?.isCuttingOff ?? true)) {
      _isLeft = true;
      return;
    }
    if (_mayReset) {
      _linger();
      return;
    }
    _held.clear();
    if (_pending.isNotEmpty || _isOwed && _isClosing) {
      _isBroken = true;
    }
    // A stream that failed has closed the socket, and its error is on its way
    // to who wrote it: that is the reason, and comes first.
    final hasFailed = _pending.isNotEmpty && _closedUnderWrite;
    // Before the socket ends, which looks like a client that left.
    _leave();
    _endLinger();
    _isFailing = hasFailed;
    _inner.destroy();
    if (hasFailed) {
      Timer.run(_failPending);
    } else {
      _failPending();
    }
  }

  /// An answer begins whose end is that of the connection: to HTTP/1.0, and
  /// without a length. Until it is out, whole, whatever ends the connection
  /// resets it: its client would take a part for all there is. Not on Windows,
  /// where Dart ends every connection in order.
  void endsByClosing() {
    if (!Platform.isWindows) {
      _endsByClosing = true;
      _setReset(true);
    }
  }

  bool _endsByClosing = false;

  /// Whether the system resets the connection when it is closed (`SO_LINGER`
  /// with no time).
  void _setReset(bool resets) {
    try {
      _inner.setRawOption(
        RawSocketOption(
          RawSocketOption.levelSocket,
          Platform.isLinux || Platform.isAndroid ? 13 : 0x80,
          Int32List.fromList([if (resets) 1 else 0, 0]).buffer.asUint8List(),
        ),
      );
    } on Object {
      // No TCP, or the socket is gone.
    }
  }

  /// Whether the last that was done to it was to flush it. `dart:io` does so
  /// at the end of an answer and nowhere else: that one is out, and whole.
  bool _isAnswerOut = false;

  /// Whether its end would take an answer from the client. That is out, but
  /// the client has sent more than was read, or is still sending: to close the
  /// connection now makes the system reset it, and a client that is reset
  /// loses what it has not read yet. So far as it was read here: a further
  /// request that still lies in the system unseen is not known of, and every
  /// last answer would have to ask for it.
  bool get _mayReset =>
      _isAnswerOut &&
      !_isLingering &&
      !_isClosing &&
      !_isUpgraded &&
      !_hasLeft &&
      !(_connections?.isCuttingOff ?? false) &&
      (!_framing._isBetween || _framing._whole > _given);

  /// For how long what the client still sends is read, and thrown away, once
  /// its answer is out and nothing of that arrives any more.
  static const Duration lingering = Duration(seconds: 1);

  /// Whether only that is done yet: for `dart:io` it is closed, and for a stop
  /// it was answered. It is open all the same ([OpenConnections.lingering]).
  bool _isLingering = false;
  Timer? _lingers;

  /// What [listen] gave, and was given for its end.
  // Ends with the connection.
  // ignore: cancel_subscriptions
  StreamSubscription<Uint8List>? _reads;
  void Function()? _onDone;

  /// Closes the side of the server, which tells the client that the answer is
  /// all there is, and the connection once the client has closed its own. Or
  /// after [lingering], as long as the client takes what the system holds of
  /// the answer (where that is known: [reached]) for `HTTP_SEND_TIMEOUT`
  /// without a byte: the bounds of an answer that the engine writes itself.
  void _linger() {
    _isLingering = true;
    _leave();
    // Client gone.
    _inner.close().ignore();
    // Ends with the connection.
    // ignore: cancel_subscriptions
    final reads = _reads!
      ..onData((_) {})
      ..onError((Object _) => destroy())
      ..onDone(destroy);
    // `dart:io` lets go of it, as of one that is closed. It would cancel the
    // reading otherwise, and the system reset the connection after all.
    _onDone?.call();
    if (reads.isPaused) {
      reads.resume(); // `dart:io` pauses it once at most.
    }
    _connections?.lingering++;
    _lingerOn(reached?.bytes, 0);
  }

  void _lingerOn(int? before, int still) {
    _lingers = Timer(lingering, () {
      final now = (_closes?.call() ?? false) ? null : reached;
      if (now == null || now.isAll) {
        destroy();
      } else if (now.bytes != before) {
        _lingerOn(now.bytes, 0);
      } else if (lingering * (still + 1) < (_sendTimeout ?? Duration.zero)) {
        _lingerOn(before, still + 1);
      } else {
        destroy();
      }
    });
  }

  void _endLinger() {
    if (_lingers case final timer?) {
      timer.cancel();
      _lingers = null;
      _connections?.lingering--;
    }
  }

  @override
  Future<void> get done => _inner.done;

  @override
  Future<void> flush() {
    _release();
    return _settled(_inner.flush(), endsAnswer: true);
  }

  @override
  void write(Object? object) {
    _release();
    _inner.write(object);
  }

  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) {
    _release();
    _inner.writeAll(objects, separator);
  }

  @override
  void writeCharCode(int charCode) {
    _release();
    _inner.writeCharCode(charCode);
  }

  @override
  void writeln([Object? object = '']) {
    _release();
    _inner.writeln(object);
  }

  @override
  int get port => _peer?.local ?? _inner.port;

  @override
  int get remotePort => _peer?.port ?? _inner.remotePort;

  @override
  InternetAddress get address => _inner.address;

  @override
  InternetAddress get remoteAddress {
    if (_isSought) {
      _found = this;
    }
    return _peer?.address ?? _inner.remoteAddress;
  }

  /// False for a connection that was reset, of which macOS says that the
  /// option is not valid. `HttpServer` sets one on each connection it is
  /// handed, before it listens to it: an [OSError] would leave the connection
  /// open with nobody to hear of its end, and be an error of the server.
  @override
  bool setOption(SocketOption option, bool enabled) {
    try {
      return _inner.setOption(option, enabled);
    } on OSError {
      return false;
    }
  }

  @override
  Uint8List getRawOption(RawSocketOption option) => _inner.getRawOption(option);

  @override
  void setRawOption(RawSocketOption option) => _inner.setRawOption(option);
}
