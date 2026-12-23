import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'bindings.dart';
import 'result.dart';

/// A statement the server or the native client refused.
final class CoreDatabaseError implements Exception {
  CoreDatabaseError(
    this.message,
    this.code,
    this.sqlState, {
    required this.server,
  });

  final String message;
  final int code;
  final String sqlState;
  final bool server;

  @override
  String toString() => server ? '$message ($code, $sqlState)' : message;
}

/// What a socket of the core hears.
final class CoreSocketEvents {
  CoreSocketEvents({
    required this.opened,
    required this.data,
    required this.closed,
  });

  /// The connect ended: an error number of the system, or 0.
  final void Function(int error, int localPort) opened;
  final void Function(Uint8List bytes) data;

  /// The end, once: 0 when the peer closed.
  final void Function(int error) closed;

  /// Something was written that nothing has come back for yet.
  bool _waits = false;
}

/// One request as the native side read it.
typedef CoreRequest = void Function(Uint8List batch, ByteData data, int at);

/// The native event loop of this isolate: HTTP and database sockets on one
/// poll, worked on this thread in [_turn]. What Dart has to say (answers,
/// statements) collects in one buffer and goes over with the next turn; what
/// is ready comes back in one batch.
final class NativeCore {
  NativeCore._(this._core, this._port, this._budgetUs, this._micro);

  static NativeCore? _instance;
  static bool? _loaded;

  /// The core of this isolate, opened by its first user; `null` when there
  /// is no library here.
  static NativeCore? get instance {
    if (_instance case final core?) return core;
    if (!(_loaded ??= _load())) return null;
    return _instance = open();
  }

  static bool _load() {
    try {
      return dnAbi() == coreAbi && dnInit(NativeApi.initializeApiDLData) == 0;
    } on ArgumentError {
      return false; // No library was bundled.
    }
  }

  /// Another core, with a poll and a helper thread of its own (to measure
  /// what sharing one is worth).
  static NativeCore? open() {
    if (!(_loaded ??= _load())) return null;
    late final NativeCore core;
    final port = RawReceivePort((Object? _) => core._turn(), 'daravel_native');
    final handle = dnOpen(port.sendPort.nativePort);
    if (handle == 0) {
      port.close();
      return null;
    }
    final env = Platform.environment;
    core = NativeCore._(
      handle,
      port,
      int.parse(env['DN_BUDGET'] ?? '1000'),
      env['DN_PUMP'] == 'micro',
    );
    port.keepIsolateAlive = false;
    return core;
  }

  final int _core;
  final RawReceivePort _port;
  final int _budgetUs;
  final bool _micro;

  /// Called for each request.
  CoreRequest? onRequest;

  /// Requests handed to Dart and not answered.
  int openRequests = 0;

  // ---- to native ----

  static const int _outSize = 1 << 17;
  static const int _inSize = 1 << 18;

  int _outCapacity = _outSize;
  late Pointer<Uint8> _outPointer = dnAlloc(_outSize);
  late Uint8List _out = _outPointer.asTypedList(_outSize);
  late ByteData _outData = ByteData.sublistView(_out);
  int _length = 0;

  int _inCapacity = _inSize;
  late Pointer<Uint8> _inPointer = dnAlloc(_inSize);
  late Uint8List _in = _inPointer.asTypedList(_inSize);
  late ByteData _inData = ByteData.sublistView(_in);

  void _ensure(int more) {
    final need = _length + more;
    if (need <= _outCapacity) return;
    var size = _outCapacity * 2;
    while (size < need) {
      size *= 2;
    }
    final pointer = dnAlloc(size);
    if (pointer == nullptr) throw const OutOfMemoryError();
    final grown = pointer.asTypedList(size)..setRange(0, _length, _out);
    dnFree(_outPointer, _outCapacity);
    _outCapacity = size;
    _outPointer = pointer;
    _out = grown;
    _outData = ByteData.sublistView(grown);
  }

  void _ascii(String text) {
    _ensure(text.length);
    final out = _out;
    var at = _length;
    for (var i = 0; i < text.length; i++) {
      final unit = text.codeUnitAt(i);
      if (unit > 0xff || unit == 0x0D || unit == 0x0A || unit == 0) {
        throw ArgumentError.value(text, 'text', 'does not fit a header');
      }
      out[at++] = unit;
    }
    _length = at;
  }

  void _utf8(String text) {
    _ensure(text.length);
    final out = _out;
    var at = _length;
    for (var i = 0; i < text.length; i++) {
      final unit = text.codeUnitAt(i);
      if (unit >= 0x80) {
        _bytes(utf8.encode(text));
        return;
      }
      out[at++] = unit;
    }
    _length = at;
  }

  void _bytes(List<int> bytes) {
    _ensure(bytes.length);
    _out.setRange(_length, _length + bytes.length, bytes);
    _length += bytes.length;
  }

  int _begin(int op, int head) {
    _ensure(head);
    final at = _length;
    _outData.setUint32(at, op, Endian.little);
    _length += head;
    return at;
  }

  void _end(int at) {
    _outData.setUint32(at + 4, _length - at, Endian.little);
    _schedule();
  }

  /// Answers request [id].
  void answer(
    int id,
    int status,
    Iterable<MapEntry<String, List<String>>> headers,
    List<int> body, {
    required int? contentLength,
    required bool close,
  }) {
    if (status < 100 || status > 999) throw ArgumentError.value(status);
    final at = _begin(1, 40);
    try {
      for (final MapEntry(key: name, value: values) in headers) {
        for (final value in values) {
          _ascii(name);
          _pair(0x3A, 0x20);
          _ascii(value);
          _pair(0x0D, 0x0A);
        }
      }
    } catch (_) {
      _length = at;
      rethrow;
    }
    final lines = _length - at - 40;
    _bytes(body);
    _outData
      ..setUint64(at + 8, id, Endian.little)
      ..setUint16(at + 16, status, Endian.little)
      ..setUint16(
        at + 18,
        (close ? 1 : 0) | (contentLength == null ? 2 : 0),
        Endian.little,
      )
      ..setUint32(at + 20, lines, Endian.little)
      ..setUint64(at + 24, contentLength ?? 0, Endian.little)
      ..setUint32(at + 32, body.length, Endian.little)
      ..setUint32(at + 36, 0, Endian.little);
    openRequests--;
    _end(at);
  }

  void _pair(int a, int b) {
    _ensure(2);
    _out[_length++] = a;
    _out[_length++] = b;
  }

  /// Drops the connection of request [id].
  void abort(int id) {
    final at = _begin(3, 16);
    _outData.setUint64(at + 8, id, Endian.little);
    _end(at);
  }

  /// Accepts no new connection, closes the idle ones.
  void stop() => _end(_begin(4, 8));

  final Map<int, Completer<CoreResult>> _pending =
      HashMap<int, Completer<CoreResult>>();
  int _next = 1;

  /// Runs [sql] on the core's pool.
  Future<CoreResult> query(
    String sql,
    List<Object?> bindings, {
    int timeoutMs = 30000,
  }) {
    final id = _next++;
    final at = _begin(2, 32);
    _utf8(sql);
    final sqlEnd = _length;
    try {
      for (final value in bindings) {
        _param(value);
      }
    } catch (_) {
      _length = at;
      rethrow;
    }
    _outData
      ..setUint64(at + 8, id, Endian.little)
      ..setUint32(at + 16, sqlEnd - at - 32, Endian.little)
      ..setUint32(at + 20, bindings.length, Endian.little)
      ..setUint32(at + 24, _length - sqlEnd, Endian.little)
      ..setUint32(at + 28, timeoutMs, Endian.little);
    _end(at);
    if (_pending.isEmpty && onRequest == null) _port.keepIsolateAlive = true;
    return (_pending[id] = Completer<CoreResult>()).future;
  }

  // ---- plain sockets ----

  final Map<int, CoreSocketEvents> _sockets = HashMap<int, CoreSocketEvents>();
  int _nextSocket = 1;

  /// Sockets with something written and no answer yet.
  int _waiting = 0;

  int connectSocket(
    InternetAddress address,
    int port,
    Duration timeout,
    CoreSocketEvents events,
  ) {
    final id = _nextSocket++;
    final raw = address.rawAddress;
    final at = _begin(5, 24);
    _outData
      ..setUint64(at + 8, id, Endian.little)
      ..setUint32(at + 16, timeout.inMilliseconds, Endian.little)
      ..setUint16(at + 20, port, Endian.little)
      ..setUint8(at + 22, raw.length)
      ..setUint8(at + 23, 0);
    _bytes(raw);
    _sockets[id] = events;
    _end(at);
    return id;
  }

  void writeSocket(int id, List<int> bytes, int offset, int count) {
    final events = _sockets[id];
    if (events == null) return;
    final at = _begin(6, 24);
    _ensure(count);
    _out.setRange(_length, _length + count, bytes, offset);
    _length += count;
    _outData
      ..setUint64(at + 8, id, Endian.little)
      ..setUint32(at + 16, count, Endian.little)
      ..setUint32(at + 20, 0, Endian.little);
    if (!events._waits) {
      events._waits = true;
      _waiting++;
    }
    _end(at);
  }

  void closeSocket(int id) {
    final events = _sockets.remove(id);
    if (events == null) return;
    _answered(events);
    final at = _begin(7, 16);
    _outData.setUint64(at + 8, id, Endian.little);
    _end(at);
  }

  void pauseSocket(int id, {required bool paused}) {
    final at = _begin(8, 20);
    _outData
      ..setUint64(at + 8, id, Endian.little)
      ..setUint32(at + 16, paused ? 1 : 0, Endian.little);
    _end(at);
  }

  void _answered(CoreSocketEvents events) {
    if (events._waits) {
      events._waits = false;
      _waiting--;
    }
  }

  void _param(Object? value) {
    switch (value) {
      case null:
        _ensure(1);
        _out[_length++] = 0;
      case final int v:
        _ensure(9);
        _out[_length] = 1;
        _outData.setInt64(_length + 1, v, Endian.little);
        _length += 9;
      case final double v:
        _ensure(9);
        _out[_length] = 2;
        _outData.setFloat64(_length + 1, v, Endian.little);
        _length += 9;
      case final Uint8List v:
        _ensure(5);
        _out[_length] = 4;
        _outData.setUint32(_length + 1, v.length, Endian.little);
        _length += 5;
        _bytes(v);
      default:
        _ensure(5);
        final at = _length;
        _out[at] = 3;
        _length += 5;
        _utf8('$value');
        _outData.setUint32(at + 1, _length - at - 5, Endian.little);
    }
  }

  void listen(
    InternetAddress address,
    int port, {
    required bool shared,
    required int maxBody,
    required int maxConnections,
    required Duration idle,
    required Duration head,
    required Duration body,
    required void Function(int port) bound,
  }) {
    final raw = address.rawAddress;
    final at = dnAlloc(raw.length);
    at.asTypedList(raw.length).setAll(0, raw);
    final n = dnListen(
      _core,
      at,
      raw.length,
      port,
      shared,
      maxBody,
      maxConnections,
      idle.inMilliseconds,
      head.inMilliseconds,
      body.inMilliseconds,
    );
    dnFree(at, raw.length);
    if (n < 0) {
      throw SocketException(
        'Failed to listen',
        osError: OSError('', -n),
        address: address,
        port: port,
      );
    }
    _port.keepIsolateAlive = true;
    bound(n);
    _schedule();
  }

  void usePool(Uint8List config) {
    final at = dnAlloc(config.length);
    at.asTypedList(config.length).setAll(0, config);
    final n = dnPool(_core, at, config.length);
    dnFree(at, config.length);
    if (n != 0) throw StateError('The native core refused the pool ($n)');
  }

  int get connections => dnConnections(_core);

  // ---- turns ----

  bool _scheduled = false;
  bool _closed = false;
  int _chain = 0;
  late final void Function() _turnCallback = _scheduledTurn;

  void _schedule() {
    if (_scheduled || _closed) return;
    _scheduled = true;
    if (_micro && ++_chain & 15 != 0) {
      scheduleMicrotask(_turnCallback);
    } else {
      // Through the event loop: the work of the last batch ends first, its
      // answers go over together, and timers and other ports get a turn.
      Timer.run(_turnCallback);
    }
  }

  void _scheduledTurn() {
    _scheduled = false;
    _turn();
  }

  void _turn() {
    if (_closed) return;
    final said = _length;
    _length = 0;
    // Nothing in Dart can go on before a reply or a request comes: a short
    // wait here saves two thread switches. A timer or another port waits at
    // most as long.
    final idle = said > 0 && openRequests <= _pending.length + _waiting;
    final n = dnTurn(
      _core,
      _outPointer,
      said,
      _inPointer,
      _inCapacity,
      idle ? _budgetUs : 0,
    );
    _dispatch(n);
  }

  void _dispatch(int n) {
    if (n == 0) return; // The helper posts to the port.
    if (n == -0x8000000000000000) {
      _closed = true;
      throw StateError('The native core failed; this isolate cannot go on.');
    }
    if (n < 0) {
      final pointer = dnAlloc(-n);
      if (pointer == nullptr) throw const OutOfMemoryError();
      dnFree(_inPointer, _inCapacity);
      _inCapacity = -n;
      _inPointer = pointer;
      _in = pointer.asTypedList(-n);
      _inData = ByteData.sublistView(_in);
      return _dispatch(dnMore(_core, pointer, -n));
    }
    final b = _in;
    final d = _inData;
    var at = 0;
    while (at < n) {
      final length = d.getUint32(at + 4, Endian.little);
      switch (d.getUint32(at, Endian.little)) {
        case 1:
          openRequests++;
          onRequest?.call(b, d, at);
        case 2:
          _result(b, d, at);
        case 3:
          openRequests--;
          gone?.call(d.getUint64(at + 8, Endian.little));
        case 4:
          final id = d.getUint64(at + 8, Endian.little);
          final error = d.getUint32(at + 16, Endian.little);
          (error == 0 ? _sockets[id] : _sockets.remove(id))?.opened(
            error,
            d.getUint16(at + 20, Endian.little),
          );
        case 5:
          final events = _sockets[d.getUint64(at + 8, Endian.little)];
          if (events != null) {
            _answered(events);
            final n = d.getUint32(at + 16, Endian.little);
            events.data(Uint8List(n)..setRange(0, n, b, at + 24));
          }
        case 6:
          final events = _sockets.remove(d.getUint64(at + 8, Endian.little));
          if (events != null) {
            _answered(events);
            events.closed(d.getUint32(at + 16, Endian.little));
          }
      }
      at += length;
    }
    _schedule();
  }

  /// Called with the id of a request whose client left.
  void Function(int id)? gone;

  final Map<int, ColumnTable> _tables = <int, ColumnTable>{};
  static final ColumnTable _none = ColumnTable(const [], Uint8List(0));

  void _result(Uint8List b, ByteData d, int at) {
    final pending = _pending.remove(d.getUint64(at + 8, Endian.little));
    if (_pending.isEmpty && onRequest == null) _port.keepIsolateAlive = false;
    final defs = d.getUint32(at + 48, Endian.little);
    final bytes = d.getUint32(at + 52, Endian.little);
    if (d.getUint32(at + 16, Endian.little) case final status
        when status != 0) {
      pending?.completeError(
        CoreDatabaseError(
          utf8.decode(
            Uint8List.sublistView(b, at + 56, at + 56 + bytes),
            allowMalformed: true,
          ),
          d.getUint64(at + 24, Endian.little),
          latin1.decode(
            Uint8List.sublistView(b, at + 56 + bytes, at + 61 + bytes),
          ),
          server: status == 1,
        ),
      );
      return;
    }
    final table = d.getUint32(at + 20, Endian.little);
    final rows = d.getUint32(at + 40, Endian.little);
    final columns = d.getUint32(at + 44, Endian.little);
    final cellCount = 2 * rows * columns;
    final cellsEnd = at + 56 + 4 * cellCount;
    if (defs > 0) {
      // The native side names at most the last 4096 of them.
      if (_tables.length >= 8192) _tables.remove(_tables.keys.first);
      _tables[table] = ColumnTable.read(
        b,
        cellsEnd + bytes,
        cellsEnd + bytes + defs,
      );
    }
    // Copied out of the batch, which the next turn writes over. Both lists
    // are on the Dart heap, which is what makes reading them cheap.
    final cells = Int32List(cellCount);
    if (cellCount > 0) {
      Uint8List.sublistView(cells).setRange(0, 4 * cellCount, b, at + 56);
    }
    pending?.complete(
      CoreResult(
        columns == 0 ? _none : _tables[table]!,
        rows,
        cells,
        Uint8List(bytes)..setRange(0, bytes, b, cellsEnd),
        d.getUint64(at + 24, Endian.little),
        d.getUint64(at + 32, Endian.little),
      ),
    );
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _port.close();
    dnClose(_core);
    if (identical(_instance, this)) _instance = null;
  }
}
