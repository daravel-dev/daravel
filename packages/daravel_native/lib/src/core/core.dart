// `Headers.forEachList` is the framework's own.
// ignore_for_file: invalid_use_of_internal_member

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/daravel.dart' show Headers;
import 'package:meta/meta.dart';

import 'bindings.dart';
import 'field_names.dart';

/// What a socket of the core hears.
final class CoreSocketEvents {
  CoreSocketEvents({
    required this.opened,
    required this.data,
    required this.ended,
    required this.written,
  });

  /// The connect ended: an error number of the system, or 0 and the local
  /// port and address.
  final void Function(int error, Uint8List local) opened;
  final void Function(Uint8List bytes) data;

  /// Error 0: the peer sends no more. Any other: the socket is gone.
  final void Function(int error) ended;

  /// Everything written until [NativeCore.tellSocket] is on its way.
  final void Function() written;

  bool _isOpen = false;

  /// A connection that left HTTP: what it is sent asks for no reply.
  bool _isUpgraded = false;

  /// Something was written that nothing has come back for yet.
  bool _waits = false;
}

/// What a server on the core hears.
abstract interface class CoreHttpEvents {
  /// A request, at [at] in the batch, which the next turn writes over.
  void request(Uint8List batch, ByteData data, int at);

  /// The next part of the body of request [id]. [end] is 0 when more comes,
  /// 1 with the last, or the status that refuses it.
  void body(int id, int end, Uint8List bytes);

  /// The client of request [id] left.
  void gone(int id);

  /// What was written of the answer to [id] is on its way.
  void flushed(int id);

  /// The core lost everything on it, this server too, and works again.
  void lost();
}

/// The header fields of an answer. A class of this library, since a list of
/// an application's making may do anything while it is read (see
/// [NativeCore.own]).
final class CoreFields {
  CoreFields() : _headers = null, _close = false;

  /// Those of [headers], which are written as they are, without a list in
  /// between, but for the length and the framing, which the core writes, and
  /// with [close] for `connection`, which it writes too. Only for headers that are
  /// `isChecked`: the lists in them are the framework's then, so nothing of
  /// an application runs while they are read.
  CoreFields.of(Headers headers, {required this._close})
    : assert(headers.isChecked),
      _headers = headers;

  final Headers? _headers;
  final bool _close;

  /// Names and values, in turn.
  List<String> _all = const <String>[];

  void add(String name, String value) {
    if (_all.isEmpty) _all = <String>[];
    _all
      ..add(name)
      ..add(value);
  }

  void _writeTo(NativeCore core) {
    _headers?.forEachList((name, values) {
      if (values.length == 1 && core._begins(name, values[0])) return;
      if (name == 'content-length' ||
          name == 'transfer-encoding' ||
          (_close && name == 'connection')) {
        return;
      }
      for (var i = 0; i < values.length; i++) {
        core._field(name, values[i]);
      }
    });
    for (var i = 0; i < _all.length; i += 2) {
      core._field(_all[i], _all[i + 1]);
    }
  }
}

/// The native event loop of this isolate: HTTP and the plain sockets of its
/// clients on one poll, worked on this thread in [_turn]. What Dart has to
/// say (answers, bytes) collects in one buffer and goes over with the next
/// turn; what is ready comes back in one batch.
final class NativeCore implements Finalizable {
  NativeCore._(this._handle, this._port, int inSize) : _in = DnBuffer(inSize) {
    _useOut(DnBuffer(_outSize));
  }

  static NativeCore? _instance;
  static bool? _loaded;

  /// The core of this isolate, opened by its first user; `null` when there
  /// is no library here.
  static NativeCore? get instance {
    if (_instance case final core?) return core;
    if (!(_loaded ??= _load())) return null;
    final core = _open();
    _error = core == null ? 'the system gave it no event loop or thread' : null;
    return _instance = core;
  }

  /// Why the library of this build gives no [instance]; `null` when it does,
  /// or when the build has none.
  @internal
  static String? get error => instance == null ? _error : null;
  static String? _error;

  static bool _load() {
    try {
      if (dnAbi() != coreAbi) {
        _error = 'it is of another version of daravel_native';
      } else if (dnInit(NativeApi.initializeApiDLData) != 0) {
        _error = 'it does not work with this version of Dart';
      }
      return _error == null;
    } on ArgumentError catch (error) {
      final message = '${error.message}';
      if (!message.contains('No asset with id')) {
        // The last part names the file and what the system said of it.
        final at = message.lastIndexOf('Failed to load dynamic library');
        _error = message
            .substring(at < 0 ? 0 : at)
            .replaceAll(RegExp(r'\s+'), ' ')
            .replaceFirst(RegExp(r'[. ]+$'), '');
      }
      return false;
    }
  }

  /// A core that has no server: that of the isolate, or, for one more
  /// server in it (as tests start), another, which [close] ends.
  static NativeCore? forServer() {
    final core = instance;
    return core == null || core.http == null ? core : _open();
  }

  bool get isShared => identical(this, _instance);

  /// With [inSize] bytes for what comes; another number is for the tests.
  @visibleForTesting
  static NativeCore? open([int inSize = _inSize]) => _open(inSize);

  static NativeCore? _open([int inSize = _inSize]) {
    late final NativeCore core;
    final port = RawReceivePort((Object? message) {
      // The helper thread posts a 1, [_schedule] a 0.
      if (message == 0) core._scheduled = false;
      core._turn();
    }, 'daravel_native');
    final handle = dnOpen(port.sendPort.nativePort);
    if (handle == 0) {
      port.close();
      return null;
    }
    try {
      core = NativeCore._(handle, port, inSize);
    } catch (_) {
      // No memory for its buffers.
      dnClose(Pointer.fromAddress(handle));
      port.close();
      rethrow;
    }
    _closer.attach(core, core._pointer, detach: core);
    port.keepIsolateAlive = false;
    return core;
  }

  final int _handle;
  final RawReceivePort _port;
  late final SendPort _toItself = _port.sendPort;

  /// The core for a call into the library, which frees it with [close]:
  /// every call takes it from here.
  int get _core {
    if (_closed) throw StateError('The native core is closed');
    return _handle;
  }

  Pointer<Void> get _pointer => Pointer.fromAddress(_core);

  /// An isolate may end without [close], as a worker does: its connections
  /// close with it, as those of `dart:io`.
  static final NativeFinalizer _closer = NativeFinalizer(dnCloser);

  /// The server of this isolate, while there is one.
  CoreHttpEvents? http;

  /// The longest wait for a reply inside a turn, in microseconds: less than
  /// what a switch to the helper thread and back costs under load, and too
  /// short to be seen by a timer.
  static const int _budgetUs = 1000;

  /// Requests that Dart works on: counted here as they come, and down by
  /// the server ([http]).
  int openRequests = 0;

  // ---- to native ----

  static const int _outSize = 1 << 17;
  static const int _inSize = 1 << 18;

  /// The most room kept once a large answer has gone over.
  static const int _outKept = 1 << 20;

  late Pointer<Uint8> _outPointer;
  late Uint8List _out;
  late ByteData _outData;
  int _length = 0;

  void _useOut(DnBuffer buffer) {
    _outPointer = buffer.pointer;
    _out = buffer.bytes;
    _outData = buffer.data;
  }

  DnBuffer _in;

  void _ensure(int more) {
    final need = _length + more;
    if (need <= _out.length) return;
    var size = _out.length * 2;
    while (size < need) {
      size *= 2;
    }
    _useOut(DnBuffer(size)..bytes.setRange(0, _length, _out));
  }

  /// The characters of a field name (RFC 9110, `tchar`).
  static final Uint8List _isToken = () {
    final table = Uint8List(256);
    for (final unit in "!#\$%&'*+-.^_`|~0123456789".codeUnits) {
      table[unit] = 1;
    }
    for (var unit = 0x41; unit <= 0x5A; unit++) {
      table[unit] = table[unit | 0x20] = 1;
    }
    return table;
  }();

  /// Of every core of the isolate.
  static final FieldNames _names = FieldNames();

  void _name(String text) {
    _ensure(text.length);
    final out = _out;
    var at = _length;
    for (var i = 0; i < text.length; i++) {
      final unit = text.codeUnitAt(i);
      if (unit > 0x7f || _isToken[unit] == 0) at = -1;
      if (at < 0) break;
      out[at++] = unit;
    }
    if (at < 0 || text.isEmpty) {
      throw const FormatException('Invalid HTTP header field name');
    }
    _length = at;
  }

  void _value(String name, String text) {
    _ensure(text.length);
    final out = _out;
    var at = _length;
    for (var i = 0; i < text.length; i++) {
      final unit = text.codeUnitAt(i);
      if ((unit < 0x20 || unit > 0x7e) &&
          (unit < 0x20 && unit != 0x09 || unit == 0x7f || unit > 0xff)) {
        throw FormatException('Invalid HTTP header field value of $name');
      }
      out[at++] = unit;
    }
    _length = at;
  }

  // Nothing of an application runs between [_begin] and [_end]. It could say
  // something else to the core, whose record then lies within the one that is
  // open, or have that one handed over half written ([_say]). So what goes
  // into a record is of a type that nobody can implement: a number, a
  // [String], a [Uint8List], [CoreFields]. A list, an iterable, a [Duration]
  // or an address that an application may have made is read before.

  /// [count] of [list] from [offset] on, for a record: [list] itself is of an
  /// application's making, unless it is a [Uint8List]. It throws when that
  /// does, and for an element that is no `int`.
  static Uint8List own(List<int> list, [int offset = 0, int? count]) {
    if (list is Uint8List && offset == 0 && count == null) return list;
    final length = count ?? list.length - offset;
    if (length > _mostRecord) throw _tooLong();
    return Uint8List(length)..setRange(0, length, list, offset);
  }

  static final Uint8List none = Uint8List(0);

  /// Adds [length] of [bytes] to the record that began at [at], or leaves no
  /// record.
  void _bytes(int at, Uint8List bytes, int offset, int length) {
    try {
      if (_length - at + length > _mostRecord) throw _tooLong();
      _ensure(length);
    } catch (_) {
      _length = at;
      rethrow;
    }
    _out.setRange(_length, _length + length, bytes, offset);
    _length += length;
  }

  /// A record says its length in 32 bits.
  static const int _mostRecord = 0xFFFFFFFF;

  static RangeError _tooLong() =>
      RangeError('More than 4 GB at once for the native core');

  int _begin(int op, int head) {
    _ensure(head);
    final at = _length;
    _outData.setUint32(at, op, Endian.little);
    _length += head;
    return at;
  }

  void _end(int at) {
    if (_length - at > _mostRecord) {
      _length = at;
      throw _tooLong();
    }
    _outData.setUint32(at + 4, _length - at, Endian.little);
    _schedule();
  }

  /// Answers request [id]: whole, or with no [body] and [part]s to follow.
  /// Throws a [FormatException], and has sent nothing, for a field that cannot
  /// be written.
  void answer(
    int id,
    int status,
    CoreFields fields,
    Uint8List body, {
    required int? contentLength,
    required bool close,
    bool inParts = false,
    bool isRefusal = false,
  }) {
    if (status < 100 || status > 999) throw ArgumentError.value(status);
    final at = _begin(1, 40);
    try {
      _first.begin();
      _isFirst = true;
      fields._writeTo(this);
      if (_isFirst) _copyFirst();
    } catch (_) {
      _length = at;
      rethrow;
    }
    final lines = _length - at - 40;
    final length = body.length;
    _bytes(at, body, 0, length);
    _outData
      ..setUint64(at + 8, id, Endian.little)
      ..setUint16(at + 16, status, Endian.little)
      ..setUint16(
        at + 18,
        (close ? 1 : 0) |
            (contentLength == null ? 2 : 0) |
            (inParts ? 4 : 0) |
            // A core before 0.2.0 does not look at it.
            (isRefusal ? 8 : 0),
        Endian.little,
      )
      ..setUint32(at + 20, lines, Endian.little)
      ..setUint64(at + 24, contentLength ?? 0, Endian.little)
      ..setUint32(at + 32, length, Endian.little)
      ..setUint32(at + 36, 0, Endian.little);
    _end(at);
  }

  static final FirstFields _first = FirstFields(_names);

  /// Whether every field of the answer so far is one of [_first].
  bool _isFirst = false;

  /// Whether this field is one of [_first]: never one that the core writes.
  bool _begins(String name, String value) =>
      _isFirst && _first.takes(name, value);

  void _copyFirst() {
    _isFirst = false;
    final length = _first.length;
    _ensure(length);
    _out.setRange(_length, _length + length, _first.bytes);
    _length += length;
  }

  void _field(String name, String value) {
    if (_isFirst) _copyFirst();
    final known = _names[name];
    if (known == null) {
      _name(name);
      _pair(0x3A, 0x20);
      _names.keep(name);
    } else {
      final line = known.line(value);
      final bytes = line ?? known.bytes;
      _ensure(bytes.length);
      _out.setRange(_length, _length + bytes.length, bytes);
      _length += bytes.length;
      if (line != null) return;
    }
    _value(name, value);
    _pair(0x0D, 0x0A);
  }

  void _pair(int a, int b) {
    _ensure(2);
    _out[_length++] = a;
    _out[_length++] = b;
  }

  /// The next part of the answer to [id]; [tell] asks for
  /// [CoreHttpEvents.flushed].
  void part(int id, Uint8List bytes, {bool last = false, bool tell = false}) {
    final length = bytes.length;
    final at = _begin(2, 24);
    _bytes(at, bytes, 0, length);
    _outData
      ..setUint64(at + 8, id, Endian.little)
      ..setUint32(at + 16, (last ? 1 : 0) | (tell ? 2 : 0), Endian.little)
      ..setUint32(at + 20, length, Endian.little);
    _end(at);
  }

  /// [bytes] of the body of [id] were taken; 0 when reading begins.
  void took(int id, int bytes) => _number(11, id, bytes);

  void _number(int op, int id, int number) {
    final at = _begin(op, 20);
    _outData
      ..setUint64(at + 8, id, Endian.little)
      ..setUint32(at + 16, number, Endian.little);
    _end(at);
  }

  void _id(int op, int id) {
    final at = _begin(op, 16);
    _outData.setUint64(at + 8, id, Endian.little);
    _end(at);
  }

  /// Drops the connection of request [id].
  void abort(int id) {
    _id(3, id);
  }

  /// Accepts no new connection from now on, and closes the idle ones.
  void stop() {
    _end(_begin(4, 8));
    _say();
  }

  /// Ends the server: every connection closes, answered or not. The sockets
  /// of clients stay.
  void end() {
    _heldFor = null; // Its requests end with their connections.
    _end(_begin(12, 8));
    _listening = false;
    _keepAlive();
    _say();
  }

  // ---- plain sockets ----

  final Map<int, CoreSocketEvents> _sockets = HashMap<int, CoreSocketEvents>();
  int _nextSocket = 1;

  /// Sockets of clients, such as database drivers, with something written and
  /// no answer yet. Not those that left HTTP: a WebSocket is sent what nobody
  /// answers, and would count until its client says something of its own.
  int _waiting = 0;

  /// How much of what is to go over is for pushes to sockets that left HTTP.
  int _pushed = 0;

  /// Refuses a [port] that is none, in the words of `dart:io`. A record has
  /// room for the lower 16 bits, which are another port.
  static void checkPort(int port) {
    if (port < 0 || port > 0xFFFF) throw ArgumentError('Invalid port $port');
  }

  int connectSocket(
    InternetAddress address,
    int port,
    Duration timeout,
    CoreSocketEvents events,
  ) {
    _hearFailure();
    _core; // Of a closed one nobody would hear.
    checkPort(port);
    final id = _nextSocket++;
    final isLocal = address.type == InternetAddressType.unix;
    final raw = own(
      isLocal ? utf8.encode(address.address) : address.rawAddress,
    );
    final ms = min(timeout.inMilliseconds, 1 << 31);
    final at = _begin(5, 24);
    _outData
      ..setUint64(at + 8, id, Endian.little)
      ..setUint32(at + 16, ms, Endian.little)
      ..setUint16(at + 20, port, Endian.little)
      ..setUint8(at + 22, raw.length)
      ..setUint8(at + 23, isLocal ? 1 : 0);
    _bytes(at, raw, 0, raw.length);
    _end(at);
    _sockets[id] = events;
    _keepAlive();
    return id;
  }

  /// Takes the connection of [request] out of HTTP, after [bytes] in place
  /// of an answer: a socket with [events], whose id this returns.
  int detach(int request, Uint8List bytes, CoreSocketEvents events) {
    final id = _nextSocket++;
    final length = bytes.length;
    final at = _begin(13, 32);
    _bytes(at, bytes, 0, length);
    _outData
      ..setUint64(at + 8, request, Endian.little)
      ..setUint64(at + 16, id, Endian.little)
      ..setUint32(at + 24, length, Endian.little)
      ..setUint32(at + 28, 0, Endian.little);
    _end(at);
    _sockets[id] = events
      .._isOpen = true
      .._isUpgraded = true;
    _keepAlive();
    return id;
  }

  void writeSocket(int id, Uint8List bytes, int offset, int count) {
    final events = _sockets[id];
    if (events == null) return;
    final at = _begin(6, 24);
    _bytes(at, bytes, offset, count);
    _outData
      ..setUint64(at + 8, id, Endian.little)
      ..setUint32(at + 16, count, Endian.little)
      ..setUint32(at + 20, 0, Endian.little);
    if (events._isUpgraded) {
      _pushed += _length - at;
    } else if (!events._waits) {
      events._waits = true;
      _waiting++;
    }
    _end(at);
  }

  void closeSocket(int id) {
    final events = _sockets.remove(id);
    if (events == null) return;
    _answered(events);
    _id(7, id);
    // Not with the next turn: the isolate may end before (`Isolate.exit`),
    // and the goodbye of a driver and the close must be out by then.
    _say();
    _keepAlive();
  }

  /// Ends what this side sends.
  void shutdownSocket(int id) => _id(9, id);

  /// Asks for [CoreSocketEvents.written].
  void tellSocket(int id) {
    final at = _length;
    _id(10, id);
    // Part of a push: the core says it once all is sent, to the port.
    if (_sockets[id]?._isUpgraded ?? false) _pushed += _length - at;
  }

  void pauseSocket(int id, {required bool paused}) =>
      _number(8, id, paused ? 1 : 0);

  /// Reads nothing of it any more: the peer is held back once the system's
  /// buffer is full.
  void deafenSocket(int id) => _number(8, id, 2);

  /// As with `dart:io`, an open socket or a server keeps the isolate alive.
  /// So does one that was closed while the core still has something of it to
  /// send, which `write` has said is taken: `dart:io` leaves that with the
  /// system. The core gives up on it by itself.
  void _keepAlive() {
    final isUsed = _listening || _sockets.isNotEmpty;
    _isLeaving = !isUsed && _closing > 0;
    _port.keepIsolateAlive = _isAlive = isUsed || _isLeaving;
    // Not from within a turn, whose batch is being read.
    if (_endsIdle && _sockets.isEmpty) unawaited(_endWhenSent());
  }

  /// Whether only closed sockets keep the isolate alive. They end in a turn.
  bool _isLeaving = false;

  /// Whether [_port] keeps the isolate alive.
  bool _isAlive = false;
  @visibleForTesting
  bool get holdsIsolate => _isAlive;

  bool _endsIdle = false;
  bool _isEnding = false;

  Future<void> _endWhenSent() async {
    if (_isEnding) return;
    _isEnding = true;
    await null;
    while (_closing > 0) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    _isEnding = false;
    if (_sockets.isEmpty && !_listening) close();
  }

  /// Closes it once it has no socket left and all is sent. Nobody may give it
  /// a new one.
  void closeWhenIdle() {
    _endsIdle = true;
    _keepAlive();
  }

  void _answered(CoreSocketEvents events) {
    if (events._waits) {
      events._waits = false;
      _waiting--;
    }
  }

  bool _listening = false;

  /// Listens; the port.
  int listen(
    InternetAddress address,
    int port, {
    required bool shared,
    required int headBytes,
    required int headFields,
    required int inlineBody,
    required int maxConnections,
    required Duration idle,
    required Duration head,
    required Duration body,
    required Duration stall,
  }) {
    _hearFailure();
    // The end of the server before this one, if it waits to be said.
    _say();
    // Before the core is taken: an address may be of an application's making.
    final raw = address.rawAddress;
    final at = dnAlloc(raw.length);
    final int n;
    try {
      at.asTypedList(raw.length).setAll(0, raw);
      n = dnListen(
        _core,
        at,
        raw.length,
        port,
        shared,
        headBytes,
        headFields,
        inlineBody,
        maxConnections,
        idle.inMilliseconds,
        head.inMilliseconds,
        body.inMilliseconds,
        stall.inMilliseconds,
      );
    } finally {
      dnFree(at);
    }
    if (n == _broken) {
      _failed();
      throw StateError('The native core failed to listen');
    }
    if (n < 0) {
      throw SocketException(
        'Failed to create server socket',
        osError: systemError(-n),
        address: address,
        port: port,
      );
    }
    _listening = true;
    _keepAlive();
    _schedule();
    _isBeside = n >> 16 != 0;
    return n & 0xFFFF;
  }

  /// Whether another process listened on the port of [listen] before, and
  /// has its part of the new connections since. True for the first isolate
  /// of this process on that port only.
  bool get isBeside => _isBeside;
  bool _isBeside = false;

  /// Open connections of the server, the idle ones too; none that left HTTP.
  int get connections => _connections & 0xFFFFFFFF;

  /// Sockets that were closed here and are not gone yet: what they were sent
  /// is on its way.
  int get _closing => _connections >> 32;

  int get _connections {
    if (_closed) return 0;
    final n = dnConnections(_core);
    if (n == _broken) _failed();
    return max(0, n);
  }

  /// What became of all connections of the servers on this core so far, or
  /// `null` from a library that does not count them. With what was said and
  /// not handed over: a connection that left HTTP a moment ago is a WebSocket
  /// here, and would be one of [connections] there as well.
  CoreCensus? census() {
    if (_closed) return null;
    _say();
    final to = DnBuffer(8 * CoreCensus._length);
    final int n;
    try {
      n = dnCensus(_core, to.pointer, to.bytes.length);
    } on ArgumentError {
      return null;
    }
    if (n == _broken) _failed();
    return n < CoreCensus._length ? null : CoreCensus._(to.data);
  }

  // ---- faults of the core itself ----

  static const int _broken = -0x8000000000000000;

  /// Where a failure of the core is told.
  void Function(String message) log = stderr.writeln;

  /// Gives [message] to [log], and to stderr when that throws. That throws too
  /// once the application has closed it, and while it is flushed: nobody is
  /// left to tell then, and whoever has something to say goes on all the same.
  static void tell(void Function(String message) log, String message) {
    try {
      log(message);
    } on Object catch (error) {
      try {
        stderr
          ..writeln(message)
          ..writeln('(It is said here, for the log failed: $error)');
      } on Object {
        // Nobody is left.
      }
    }
  }

  /// When it failed last, newest at the end.
  final List<Duration> _failures = [];
  static final Stopwatch _clock = Stopwatch()..start();

  /// A fault in the native code was caught before it reached Dart, and the
  /// core started anew with nothing on it. So this isolate has lost its
  /// connections: the clients see theirs reset, as the drivers theirs, and
  /// the server listens again. A core that keeps failing ends the process,
  /// for its supervisor to start another.
  void _failed() {
    // Taken before anything of the application is called, the log too: that
    // may connect or listen, on the new core, or fail in there once more.
    final generation = ++_generation;
    final failed = http;
    final sockets = _takeSockets();
    _waiting = _pushed = 0;
    _length = 0;
    _held = 0;
    _heldFor = null;
    final now = _clock.elapsed;
    _failures
      ..removeWhere((then) => now - then > const Duration(minutes: 1))
      ..add(now);
    tell(
      log,
      'The native core failed (the reason is on stderr) and was started '
      'anew: this isolate lost $openRequests requests and '
      '${sockets.length} connections of its clients. Please report it. '
      'HTTP_NATIVE_BACKEND=relic or DARAVEL_ENGINE=io serves without it.',
    );
    if (_failures.length > 3) {
      tell(
        log,
        'The native core failed 4 times in a minute: the process ends.',
      );
      exit(70);
    }
    _cutSockets(sockets);
    _keepAlive();
    try {
      // Not one that began meanwhile, nor one that a failure since has told.
      if (generation == _generation && identical(failed, http)) failed?.lost();
    } finally {
      _schedule();
    }
  }

  /// Tells of a failure that waits for its turn ([_turnAtOnce]) now. Before a
  /// socket or a server is registered: it is on the new core, and would be
  /// told that it is gone with those of the old one.
  void _hearFailure() {
    if (_held == _broken && !_closed) _failed();
  }

  List<CoreSocketEvents> _takeSockets() {
    final sockets = _sockets.values.toList();
    _sockets.clear();
    return sockets;
  }

  /// Tells each of [sockets] that it is gone.
  void _cutSockets(List<CoreSocketEvents> sockets) {
    final reset = Platform.isWindows
        ? 10054
        : Platform.isMacOS
        ? 54
        : 104;
    for (final events in sockets) {
      try {
        events._isOpen
            ? events.ended(reset)
            : events.opened(reset, Uint8List(0));
      } on Object catch (error, stackTrace) {
        // One listener's error is not another's.
        Zone.current.handleUncaughtError(error, stackTrace);
      }
    }
  }

  /// Makes the native side panic, for the tests of [_failed].
  @visibleForTesting
  void fail() => _end(_begin(0xDEAD, 8));

  /// As [fail], in the call that listens.
  @visibleForTesting
  void failToListen() => listen(
    InternetAddress.loopbackIPv4,
    -0xDEAD,
    shared: false,
    headBytes: 0,
    headFields: 0,
    inlineBody: 0,
    maxConnections: 0,
    idle: Duration.zero,
    head: Duration.zero,
    body: Duration.zero,
    stall: Duration.zero,
  );

  // ---- turns ----

  bool _scheduled = false;
  bool _closed = false;
  bool get isClosed => _closed;

  void _schedule() {
    // What a batch wants said has its turn as that ends.
    if (_scheduled || _dispatching || _closed) return;
    _scheduled = true;
    // Through the event loop: the work of the last batch ends first, its
    // answers go over together, and timers and other ports get a turn.
    if (_isAlive) {
      // A small number: the VM hands it over as it is.
      _toItself.send(0);
    } else {
      _scheduleLast();
    }
  }

  /// Without a socket or a server the isolate may end before it hears its own
  /// port: it waits for a timer. In the root zone, since it is nobody's work
  /// in particular.
  void _scheduleLast() => Zone.root.run(
    () => Timer.run(() {
      _scheduled = false;
      _turn();
    }),
  );

  /// Hands over what was said, which takes effect before this returns, and
  /// fetches nothing, so no listener hears of anything meanwhile: what is
  /// ready, and a batch that is held, wait for the turn that is scheduled.
  void _say() {
    if (_closed || _length == 0) return;
    if (_cross(0, 0) == _broken) _failed();
  }

  /// What was said takes effect now, and is heard of in the next turn.
  void handOver() => _say();

  int _cross(int capacity, int budget) {
    final said = _length;
    _pushed = 0;
    _length = 0;
    final n = dnTurn(_core, _outPointer, said, _in.pointer, capacity, budget);
    if (_out.length > _outKept) _useOut(DnBuffer(_outSize));
    return n;
  }

  bool _dispatching = false;

  /// Counts the ends of what a batch may tell of: [close] and [_failed],
  /// which a callback can bring about in the middle of one.
  int _generation = 0;

  /// Turns that do not wait, after waits that brought nothing: a slow
  /// statement must not hold up timers at every turn.
  int _rest = 0;
  int _resting = 0;

  /// Turns that waited.
  @visibleForTesting
  int waits = 0;

  /// The records of a batch that was fetched and is not handed out yet, and
  /// the server they are for.
  int _held = 0;
  CoreHttpEvents? _heldFor;

  /// Whether a batch was fetched and waits to be handed out, or its server is
  /// kept for that.
  @visibleForTesting
  bool get holdsBatch => _held != 0 || _heldFor != null;

  /// The turn after a batch whose requests are all answered: now, for nobody
  /// else has anything to say. What it brings is handed out through the event
  /// loop: the work of the last batch ends first, and timers and other ports
  /// get a turn. Mostly it brings nothing, and that saves a message.
  void _turnAtOnce() {
    final n = _cross(_in.bytes.length, 0);
    // The end of the last closed socket may have come with it, of which the
    // helper says nothing then.
    if (_isLeaving) _keepAlive();
    if (n == 0) return; // The helper posts to the port.
    // Also [_broken]: listeners hear of that in a turn of its own too.
    _held = n;
    _heldFor = http;
    _schedule();
  }

  void _turn() {
    if (_closed) return;
    if (_held != 0) {
      _say();
      final held = _held; // None, if the core failed at that.
      final server = _heldFor;
      _held = 0;
      _heldFor = null;
      return _dispatch(held, server);
    }
    // Nothing in Dart can go on before a reply or a request comes: a short
    // wait here saves two thread switches. A timer or another port waits at
    // most as long, so a turn that only pushes to sockets that left HTTP does
    // not wait: there may be thousands a second, and nothing comes of them.
    var budget = 0;
    if (_length > 0 && _waiting > 0 && openRequests <= _waiting) {
      if (_resting > 0) {
        _resting--;
      } else if (_length > _pushed) {
        budget = _budgetUs;
        waits++;
      }
    }
    final n = _cross(_in.bytes.length, budget);
    if (budget > 0) {
      if (n == 0) {
        _rest = _rest == 0 ? 1 : (_rest < 64 ? _rest * 2 : 64);
        _resting = _rest;
      } else {
        _rest = 0;
      }
    }
    if (_isLeaving) _keepAlive();
    _dispatch(n, http);
  }

  /// Hands out a batch of [n] bytes, fetched for [server].
  void _dispatch(int n, CoreHttpEvents? server) {
    if (n == 0) return; // The helper posts to the port.
    if (n == _broken) return _failed();
    if (n < 0) {
      _in = DnBuffer(-n);
      return _dispatch(dnMore(_core, _in.pointer, -n), server);
    }
    final b = _in.bytes;
    final d = _in.data;
    var at = 0;
    final generation = _generation;
    _dispatching = true;
    try {
      while (at < n && generation == _generation) {
        final record = at;
        final kind = d.getUint32(record, Endian.little);
        at += d.getUint32(record + 4, Endian.little);
        try {
          _record(kind, identical(server, http) ? http : null, b, d, record);
        } on Object catch (error, stackTrace) {
          // One listener's error is not another's.
          Zone.current.handleUncaughtError(error, stackTrace);
        }
      }
    } finally {
      _dispatching = false;
      if (_length > 0 &&
          openRequests == 0 &&
          _waiting == 0 &&
          !_scheduled &&
          !_closed) {
        _turnAtOnce();
      } else {
        _schedule();
      }
    }
  }

  /// [http] is `null` when the server that the record is for has ended.
  void _record(
    int kind,
    CoreHttpEvents? http,
    Uint8List b,
    ByteData d,
    int at,
  ) {
    if (kind == 1) {
      if (http == null) return;
      openRequests++;
      http.request(b, d, at);
      return;
    }
    final id = d.getUint64(at + 8, Endian.little);
    final number = d.getUint32(at + 16, Endian.little);
    final length = d.getUint32(at + 20, Endian.little);
    // Copied out of the batch, which the next turn writes over.
    Uint8List bytes() => Uint8List(length)..setRange(0, length, b, at + 24);
    switch (kind) {
      case 2:
        http?.body(id, number, bytes());
      case 3:
        http?.gone(id);
      case 4:
        final events = _sockets[id];
        if (number != 0) {
          _sockets.remove(id);
          _keepAlive();
          if (events != null) _answered(events);
        } else {
          events?._isOpen = true;
        }
        events?.opened(number, bytes());
      case 5:
        final events = _sockets[id];
        if (events != null) {
          _answered(events);
          events.data(bytes());
        }
      case 6:
        final events = _sockets[id];
        if (events != null) {
          _answered(events);
          if (number != 0) {
            _sockets.remove(id);
            _keepAlive();
          }
          events.ended(number);
        }
      case 7:
        _sockets[id]?.written();
      case 8:
        http?.flushed(id);
    }
  }

  /// Ends the core, with all that is on it.
  void close() {
    if (_closed) return;
    final pointer = _pointer;
    _closed = true;
    _generation++;
    _port.close();
    _closer.detach(this);
    dnClose(pointer);
    if (isShared) _instance = null;
    _cutSockets(_takeSockets());
  }
}

/// The error of the system with the number [code], in its own words.
OSError systemError(int code) => OSError(dnError(code), code);

/// How many connections were accepted, and how those ended that are closed:
/// the numbers of `End` in `native/src/http.rs`, which only grow.
final class CoreCensus {
  CoreCensus._(this._numbers);

  final ByteData _numbers;
  static const int _length = 11;

  int _at(int n) => _numbers.getUint64(8 * n, Endian.little);

  int get accepted => _at(0);
  int get answered => _at(1);
  int get refused => _at(2);
  int get idleClosed => _at(3);
  int get neverUsed => _at(4);
  int get gone => _at(5);
  int get upgraded => _at(6);
  int get droppedUnread => _at(7);
  int get droppedHandling => _at(8);
  int get writeFailed => _at(9);
  int get droppedWaiting => _at(10);

  /// All that ended.
  int get ended {
    var all = 0;
    for (var n = 1; n < _length; n++) {
      all += _at(n);
    }
    return all;
  }
}
