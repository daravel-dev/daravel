// The engine implements Daravel's transport interface, experimental
// while this package is (#762).
// ignore_for_file: experimental_member_use
// The headers are read as they are, without a copy of each list.
// ignore_for_file: invalid_use_of_internal_member

import 'dart:async';
import 'dart:ffi' show Abi;
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/daravel.dart' as daravel;
import 'package:meta/meta.dart';

import '../hook/core_pins.dart';
import '../hook/core_release.dart';
import '../preflight.dart' show platformText;
import '../request_path.dart';
import '../version.dart';
import 'core.dart';
import 'json_cells.dart';
import 'recent_targets.dart';
import 'socket.dart';
import 'stream_socket.dart';

/// HTTP/1.1 through Daravel's own native core (`DARAVEL_ENGINE=native`, where
/// the build has its library). In an isolate it serves, the plain sockets of
/// the database clients are on the same loop.
final class CoreTransport implements daravel.ServerTransportArrivals {
  /// [inlineBody] is the largest body that is read before the request is
  /// handed over, [maxConnections] the most open connections of an isolate
  /// (0 for no cap), [sendTimeout] how long a client may take nothing of its
  /// answer (0 for no limit; that of the `ServeOptions` without it). [note] is
  /// that of its [info].
  CoreTransport({
    this.inlineBody = defaultInlineBody,
    this.maxConnections = 0,
    this.sendTimeout,
    this.note,
  });

  /// From `HTTP_NATIVE_INLINE_BODY`, `HTTP_NATIVE_MAX_CONNECTIONS` and
  /// `HTTP_NATIVE_SEND_TIMEOUT` (without that, `HTTP_SEND_TIMEOUT` counts).
  /// `HTTP_NATIVE_CHUNKED_BODIES` is relic's: the core reads the chunks as
  /// strictly as `dart:io`, and takes such a body as that does.
  factory CoreTransport.fromEnv(daravel.Env env, {String? note}) =>
      CoreTransport(
        inlineBody: env.integer('HTTP_NATIVE_INLINE_BODY', defaultInlineBody),
        maxConnections: env.integer('HTTP_NATIVE_MAX_CONNECTIONS', 0),
        sendTimeout: switch (env.maybeString('HTTP_NATIVE_SEND_TIMEOUT')) {
          final value? when value.trim().isNotEmpty => env.duration(
            'HTTP_NATIVE_SEND_TIMEOUT',
          ),
          _ => null,
        },
        note: note,
      );

  static const int defaultInlineBody = 1 << 20;

  /// That of `ServeOptions.sendTimeout`, which counts without a
  /// [sendTimeout] here.
  static const Duration defaultSendTimeout = Duration(seconds: 300);

  final int inlineBody;
  final int maxConnections;
  final Duration? sendTimeout;
  final String? note;

  /// Why there is no library to serve with, in sentences: that of this build
  /// does not work ([error]), the platform has none ([pins] says which
  /// have), or the build went without.
  @internal
  static String missing({Abi? abi, CorePins? pins = corePins, String? error}) {
    if (error != null) {
      return "the library of Daravel's own native core (experimental) in "
          'this build does not work on this machine: $error.';
    }
    final target = '${abi ?? Abi.current()}'.replaceFirst('_', '-');
    const place =
        'under `hooks: user_defines: daravel_native:` in the pubspec.yaml of '
        'the application (of the workspace, in one)';
    return pins?.sums[target] == null
        ? "there is no released library of Daravel's own native core "
              '(experimental) for $target in this version of daravel_native; '
              '`core_lib:` '
              '$place names one of your own.'
        : "this build has no library of Daravel's own native core "
              '(experimental): it was made with `core: false` $place, or '
              'could not fetch the library, which it then said. Build again '
              'with `dart build cli`; with `core: true` there, a build that '
              'cannot fetch it stops.';
  }

  /// Gives the plain sockets of this isolate's database clients to its
  /// core, where there is one, and the plain columns of its models' JSON.
  static void useForClients({void Function(String message)? log}) {
    if (NativeCore.instance == null) return;
    daravel.ClientSockets.use(
      (host, port, {timeout}) => CoreSocket.connect(
        NativeCore.instance!,
        host,
        port,
        timeout: timeout,
      ),
      unixSockets: CoreSocket.offersUnixSockets,
      log: log,
    );
    daravel.JsonCells.current = const NativeJsonCells();
  }

  @override
  Future<daravel.ServerTransportListener> bind(
    daravel.ServeOptions options,
    void Function(daravel.ServerTransportExchange exchange) onExchange,
  ) => bindArrivals(options, (arrival) {
    if (arrival.read() case final exchange?) onExchange(exchange);
  });

  @override
  Future<daravel.ServerTransportListener> bindArrivals(
    daravel.ServeOptions options,
    void Function(daravel.ServerTransportArrival arrival) onArrival,
  ) async {
    if (NativeCore.instance == null) {
      throw daravel.ServerTransportUnavailable(
        missing(error: NativeCore.error),
      );
    }
    final address =
        InternetAddress.tryParse(options.host) ??
        (await InternetAddress.lookup(options.host)).first;
    final core = NativeCore.forServer();
    if (core == null) {
      throw const daravel.ServerTransportUnavailable(
        'the system gave the native core no event loop or thread.',
      );
    }
    final timeout = options.requestTimeout ?? const Duration(seconds: 30);
    final limit = options.maxBodyBytes;
    final server = _Server(
      core,
      address,
      onArrival,
      Zone.current,
      headBytes: options.maxHeaderBytes ?? 0,
      headFields: options.maxHeaders ?? 0,
    );
    core.http = server;
    int listen(int port) => core.listen(
      address,
      port,
      shared: options.shared,
      // The engine applies the limits and answers; these, further out,
      // bound what is read before it can.
      headBytes: switch (options.maxHeaderBytes) {
        null || 0 => 1 << 20,
        final bytes => max(2 * bytes, bytes + (64 << 10)),
      },
      headFields: switch (options.maxHeaders) {
        null || 0 => 10000,
        final fields => 2 * fields + 28,
      },
      inlineBody: limit == null ? inlineBody : min(limit, inlineBody),
      maxConnections: maxConnections,
      idle: options.idleTimeout,
      head: timeout,
      body: timeout,
      stall: sendTimeout ?? options.sendTimeout,
    );
    server._listen = listen;
    try {
      server.port = listen(options.port);
    } catch (_) {
      server._release();
      rethrow;
    }
    if (core.isBeside) {
      _warn(
        'Port ${server.port}: another process of this user serves on it too, '
        'and the two share the requests from now on. That is right only '
        'during a handover, until the old one has been stopped (SIGTERM).',
      );
    }
    return server;
  }

  /// The server listens by now, and nobody else could close it: nothing is
  /// thrown.
  static void _warn(String message) => NativeCore.tell((message) {
    final logger = daravel.Container.currentOrNull?.tryMake<daravel.Logger>();
    logger == null ? stderr.writeln(message) : logger.warning(message);
  }, message);

  @override
  daravel.ServerTransportInfo get info => daravel.ServerTransportInfo(
    package: 'daravel_native',
    version: daravelNativeVersion,
    backend: "Daravel's own core",
    backendVersion: daravelNativeVersion,
    platform: platformText(),
    // The finalizer of [NativeCore] ends the loop with the isolate, and its
    // part of the port with that.
    closesWithIsolate: true,
    note: note,
  );

  @override
  Future<String?> unavailableReason() async =>
      NativeCore.instance == null ? missing(error: NativeCore.error) : null;
}

final class _Server implements daravel.ServerTransportCounted, CoreHttpEvents {
  _Server(
    this._core,
    this.address,
    this._onArrival,
    this._zone, {
    required this._headBytes,
    required this._headFields,
  });

  final NativeCore _core;
  final void Function(daravel.ServerTransportArrival arrival) _onArrival;
  final Zone _zone;

  /// The limits of a request's head, 0 for none.
  final int _headBytes;
  final int _headFields;

  bool _isOverLimit({required int bytes, required int fields}) =>
      _headBytes > 0 && bytes > _headBytes ||
      _headFields > 0 && fields > _headFields;

  @override
  final InternetAddress address;

  @override
  int port = 0;

  /// The requests that are not answered whole.
  final _OpenRequests _open = _OpenRequests();

  late final _Arrival _arrival = _Arrival(this);

  @override
  void request(Uint8List batch, ByteData data, int at) {
    _arrival._begin(batch, data, at);
    // An error is the application's, in the zone it serves in, as with
    // `dart:io`.
    _zone.runUnaryGuarded(_hand, _arrival);
  }

  static void _hand(_Arrival arrival) {
    try {
      arrival._server._onArrival(arrival);
    } catch (_) {
      // Nobody is left who would answer.
      arrival._abort();
      rethrow;
    } finally {
      arrival._end();
    }
  }

  @override
  void body(int id, int end, Uint8List bytes) =>
      _exchange(id)?._incoming?.add(end, bytes);

  @override
  void gone(int id) => _open[id]?._gone();

  @override
  void flushed(int id) => _exchange(id)?._outgoing?.flushed();

  /// One that streams, or whose answer does, has been read.
  _Exchange? _exchange(int id) => switch (_open[id]) {
    final _Exchange exchange => exchange,
    _ => null,
  };

  late final int Function(int port) _listen;
  bool _isStopping = false;

  @override
  void lost() {
    if (_isCounting) _lostInStop = true;
    _open.toList().forEach(_gone);
    // One that fails as it begins to listen has no port yet, and no server.
    if (port != 0) _listenAgain();
  }

  Timer? _nextTry;

  /// How often it began to listen again.
  int _tries = 0;

  /// Listens on [port] again, now or as soon as the system lets it.
  void _listenAgain() {
    _nextTry?.cancel();
    if (_isStopping) return;
    final attempt = ++_tries;
    try {
      _listen(port);
    } on Object catch (error) {
      // The core failed in there once more, and that has seen to it.
      if (attempt != _tries) return;
      NativeCore.tell(
        _core.log,
        'The server cannot listen on port $port again ($error). It takes no '
        'connection until it can: the next try is in a second.',
      );
      _nextTry = _zone.createTimer(const Duration(seconds: 1), _listenAgain);
    }
  }

  /// The end of [request], whoever brought it about: see [_Exchange].
  void _settled(_Request request) {
    if (!_open.remove(request)) return;
    _core.openRequests--;
    if (request is _Exchange) request._incoming?.cutShort();
  }

  @override
  Future<void> close() async {
    // The core may be the next server's by now.
    if (_released) return;
    _isStopping = true;
    _core.stop();
    while (!_released && (_open.isNotEmpty || _core.connections > 0)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    if (_released) return;
    // Nothing is left of it, so it keeps neither the isolate alive nor the
    // core from the next server.
    _core.end();
    _atEnd = _core.census();
    _release();
  }

  bool _released = false;

  // The core may be the next server's by now.
  @override
  int get connections => _released ? 0 : _core.connections;

  @override
  int get unanswered =>
      _open.toList().where((request) => !request._isGone).length;

  @override
  bool hasLeft(daravel.ServerTransportExchange exchange) =>
      exchange is _Exchange && exchange._isGone;

  /// The numbers of the core, which only grow, and the connections that were
  /// open, as the stop began; and the numbers once every connection is closed.
  CoreCensus? _atStop;
  int? _openAtStop;
  CoreCensus? _atEnd;

  /// Whether the core failed since the stop began, which may be as it is asked
  /// for the numbers. It is without its connections then, and nobody heard how
  /// they ended.
  bool _isCounting = false;
  bool _lostInStop = false;

  @override
  void stopBegins() {
    // The core may be the next server's by now.
    if (_released) return;
    _isCounting = true;
    _atStop = _core.census();
    final open = connections;
    if (!_lostInStop) _openAtStop = open;
  }

  @override
  void refuses(daravel.ServerTransportExchange exchange) {
    if (exchange is _Exchange) exchange._isRefused = true;
  }

  @override
  daravel.StopCensus? stopCensus({
    required String engine,
    required Duration elapsed,
    required bool isTimedOut,
  }) {
    final (open, before, after) = (_openAtStop, _atStop, _atEnd);
    if (_lostInStop) {
      return daravel.StopCensus(
        engine: engine,
        elapsed: elapsed,
        isTimedOut: isTimedOut,
        open: open,
      );
    }
    if (open == null || before == null || after == null) return null;
    int since(int Function(CoreCensus census) of) => of(after) - of(before);
    final accepted = since((census) => census.accepted);
    return daravel.StopCensus(
      engine: engine,
      elapsed: elapsed,
      isTimedOut: isTimedOut,
      open: open,
      accepted: accepted,
      answered: since((census) => census.answered),
      refused: since((census) => census.refused),
      idleClosed: since((census) => census.idleClosed),
      neverUsed: since((census) => census.neverUsed),
      gone: since((census) => census.gone),
      upgraded: since((census) => census.upgraded),
      droppedWaiting: since((census) => census.droppedWaiting),
      droppedUnread: since((census) => census.droppedUnread),
      droppedHandling: since((census) => census.droppedHandling),
      writeFailed: since((census) => census.writeFailed),
      unresolved: open + accepted - since((census) => census.ended),
    );
  }

  @override
  Future<void> forceClose() async {
    if (_released) return;
    _isStopping = true;
    // Told one by one that their client is gone.
    _core.end();
    _atEnd = _core.census();
    _open.toList().forEach(_gone);
    _release();
  }

  static void _gone(_Request request) => request._gone();

  void _release() {
    // What the last turn of a server tells an application may stop it too,
    // and start the next.
    if (_released) return;
    _released = true;
    _nextTry?.cancel();
    _core.http = null;
    if (_core.isShared) return;
    // One of its own ends with it, or with the last connection that it
    // upgraded: as on the isolate's, those are not the server's any more.
    _core.closeWhenIdle();
  }
}

/// The requests of a server that are open, without a map: every one goes in and
/// out of it.
///
/// The lower 24 bits of an id say where the core has its connection. A client
/// that left while Dart worked on its request has given that place up, and
/// another may have it by now. The core speaks only of the newest there: of
/// each before that it said that its client is gone.
final class _OpenRequests {
  static const int _place = (1 << 24) - 1;

  final List<_Request?> _newest = [];

  /// Those whose place another has.
  final Set<_Request> _others = {};

  int _length = 0;
  bool get isNotEmpty => _length > 0;

  /// The request [id], if it is open and the newest of its place.
  _Request? operator [](int id) {
    final place = id & _place;
    if (place >= _newest.length) return null;
    final request = _newest[place];
    return request != null && request._id == id ? request : null;
  }

  void add(_Request request) {
    final place = request._id & _place;
    while (place >= _newest.length) {
      _newest.add(null);
    }
    if (_newest[place] case final other?) _others.add(other);
    _newest[place] = request;
    _length++;
  }

  bool contains(_Request request) =>
      identical(this[request._id], request) || _others.contains(request);

  /// Whether [request] was open.
  bool remove(_Request request) {
    final place = request._id & _place;
    if (identical(_newest[place], request)) {
      _newest[place] = null;
    } else if (!_others.remove(request)) {
      return false;
    }
    _length--;
    return true;
  }

  /// Has [exchange] where [kept] was, which it was read from.
  void replace(_Kept kept, _Exchange exchange) {
    final place = kept._id & _place;
    if (identical(_newest[place], kept)) {
      _newest[place] = exchange;
    } else if (_others.remove(kept)) {
      _others.add(exchange);
    }
  }

  /// Those that are open now: what is done to one may end others.
  List<_Request> toList() => [..._newest.nonNulls, ..._others];
}

/// The target of a request line as a [Uri]. One such as `//x` is a path
/// here, written as `dart:io` gives it, which takes `x` for an authority as
/// it reads it, and refuses what is none. What [Uri] would make another path
/// of is refused too ([checkRequestPath]). A byte past ASCII, here a character
/// of its own, is percent-encoded: [Uri] would encode the character, `Ã` for
/// the first byte of an `é`.
@visibleForTesting
Uri coreTarget(String target) {
  var isAscii = true;
  var query = -1;
  for (var i = target.length - 1; i >= 0; i--) {
    final unit = target.codeUnitAt(i);
    if (unit == 0x3f) {
      query = i; // The first `?`, at last.
    } else if (unit >= 0x80) {
      isAscii = false;
    }
  }
  if (!isAscii) {
    target = target.replaceAllMapped(
      RegExp(r'[\x80-\xff]'),
      (byte) => '%${byte[0]!.codeUnitAt(0).toRadixString(16).toUpperCase()}',
    );
    query = target.indexOf('?');
  }
  checkRequestPath(target, query < 0 ? null : query);
  if (!target.startsWith('//')) return Uri.parse(target);
  final read = '${Uri.parse(target)}';
  return Uri.parse(read.startsWith('//') ? '/.$read' : read);
}

/// The path of the target of [length] bytes at [from] in [b], if [coreTarget]
/// leaves it as it stands there. Null where that has to read it to know: with
/// an escape, a character that no path has, or what may be a dot segment or
/// an authority.
@visibleForTesting
String? plainPath(Uint8List b, int from, int length) {
  final end = from + length;
  if (length == 0 || b[from] != 0x2f) return null;
  final isPlain = _isPlain;
  var at = from + 1;
  for (var before = 0x2f; at < end; at++) {
    final unit = b[at];
    if (unit == 0x3f) break; // `?`
    if (!isPlain[unit] || before == 0x2f && (unit == 0x2f || unit == 0x2e)) {
      return null;
    }
    before = unit;
  }
  return String.fromCharCodes(b, from, at);
}

/// The characters that stand for themselves in a path (RFC 3986).
final List<bool> _isPlain = () {
  final isPlain = List.filled(256, false);
  for (final unit
      in r"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~"
              r"!$&'()*+,;=:@/"
          .codeUnits) {
    isPlain[unit] = true;
  }
  return isPlain;
}();

/// A request that is not over.
sealed class _Request {
  _Request(this._server, this._id);

  final _Server _server;
  final int _id;

  /// Whether its client has left, or its server has ended.
  bool _isGone = false;

  void _gone() => _isGone = true;

  /// Ends it without an answer, and with it its connection.
  void abort();
}

/// The request of a batch that is handed over: one for all of a server, since
/// most are read at once.
final class _Arrival implements daravel.ServerTransportArrival {
  _Arrival(this._server);

  final _Server _server;
  Uint8List _batch = NativeCore.none;
  ByteData _data = ByteData(0);
  int _at = 0;

  /// Whether it was read or kept, and what came of that.
  bool _isTaken = false;
  _Request? _taken;

  void _begin(Uint8List batch, ByteData data, int at) {
    _batch = batch;
    _data = data;
    _at = at;
    _isTaken = false;
  }

  @override
  String get method => _Exchange._methodOf(_batch, _data, _at);

  @override
  String? get path {
    final d = _data;
    final fields = d.getUint16(_at + 18, Endian.little);
    // Without the numbers, the lengths of the fields and the body.
    final head =
        d.getUint32(_at + 4, Endian.little) -
        56 -
        8 * fields -
        d.getUint32(_at + 28, Endian.little);
    final streams = d.getUint32(_at + 52, Endian.little) != 0;
    return streams || _server._isOverLimit(bytes: head, fields: fields)
        ? null
        : plainPath(
            _batch,
            _at + 56 + d.getUint32(_at + 20, Endian.little),
            d.getUint32(_at + 24, Endian.little),
          );
  }

  @override
  _Kept keep() {
    assert(!_isTaken && path != null, 'Kept, but it cannot wait');
    _isTaken = true;
    final length = _data.getUint32(_at + 4, Endian.little);
    final kept = _taken = _Kept(
      _server,
      _data.getUint64(_at + 8, Endian.little),
      Uint8List(length)..setRange(0, length, _batch, _at),
    );
    _server._open.add(kept);
    return kept;
  }

  @override
  _Exchange? read() {
    assert(!_isTaken, 'Read once');
    _isTaken = true;
    final _Exchange exchange;
    try {
      exchange = _Exchange.read(_server, _batch, _data, _at);
    } on FormatException {
      // A target that is not one.
      _server._core
        ..openRequests -= 1
        ..answer(
          _data.getUint64(_at + 8, Endian.little),
          400,
          CoreFields()
            ..add('content-type', 'application/json; charset=utf-8')
            ..add('cache-control', 'no-store'),
          NativeCore.own('{"message":"Bad Request"}'.codeUnits),
          contentLength: 25,
          close: true,
        );
      return null;
    }
    _server._open.add(exchange);
    _taken = exchange;
    return exchange;
  }

  /// Who it was handed to has thrown.
  void _abort() {
    if (!_isTaken) {
      _server._core
        ..openRequests -= 1
        ..abort(_data.getUint64(_at + 8, Endian.little));
    }
    switch (_taken) {
      case null || _Exchange(_responding: true):
        break;
      case final request:
        request.abort();
    }
  }

  /// The call that handed it over is over: nothing keeps what came of it until
  /// the next request comes.
  void _end() => _taken = null;
}

/// A request that waits for its turn, as the core wrote it down. It is one of
/// thousands then, which live long enough for the garbage collector to move
/// each a few times: this is a third of the objects of an [_Exchange].
final class _Kept extends _Request implements daravel.ServerTransportKept {
  _Kept(super._server, super._id, this._record);

  /// What the batch had of it.
  final Uint8List _record;

  @override
  _Exchange read() {
    final data = ByteData.sublistView(_record);
    final exchange = _Exchange.read(_server, _record, data, 0)
      .._isGone = _isGone;
    _server._open.replace(this, exchange);
    return exchange;
  }

  @override
  void abort() {
    if (!_isGone) _server._core.abort(_id);
    _isGone = true;
    _server._settled(this);
  }
}

/// A request, and the way back for its answer.
///
/// **When it ends, every future and every stream of it ends**, whoever ends
/// it (the client that leaves, [abort], an answer given before the body was
/// read, a handler that throws, a time limit, the end of the server) and
/// whatever is open then: nothing comes from the core for it any more, so
/// what waits would wait for ever. There are three of them:
///
/// - the body ([_Incoming]): an error, as with `dart:io`, and its end, unless
///   the core has given all of it;
/// - the future of [respond];
/// - the source of the answer ([_Outgoing]), which is cancelled.
///
/// Two places see to it. [_gone] is for an exchange that lost its client,
/// which a handler may still answer; [_Server._settled], which every way to
/// an end comes through, is for one that is over. Both may run code of the
/// application, so what they change is changed before. The table in
/// `test/core/core_exchange_end_test.dart` has each end against each state.
final class _Exchange extends _Request
    implements daravel.ServerTransportUpgradable {
  _Exchange._(
    super._server,
    super._id,
    this.method,
    this.target,
    this.headers,
    this.remoteAddress,
    this._remotePort,
    this.protocolVersion,
    this.body,
    this._incoming,
  );

  /// Reads everything out of the batch, which the next turn writes over.
  factory _Exchange.read(_Server server, Uint8List b, ByteData d, int at) {
    final id = d.getUint64(at + 8, Endian.little);
    final count = d.getUint16(at + 18, Endian.little);
    final methodLength = d.getUint32(at + 20, Endian.little);
    final targetLength = d.getUint32(at + 24, Endian.little);
    final bodyLength = d.getUint32(at + 28, Endian.little);
    final streams = d.getUint32(at + 52, Endian.little) != 0;
    final method = _methodOf(b, d, at);
    var p = at + 56 + methodLength;
    final target = _targets.read(b, d, p, targetLength);
    p += targetLength;
    final headers = daravel.Headers.unread(b, data: d, from: p, count: count);
    p += headers.unreadLength;
    return _Exchange._(
      server,
      id,
      method,
      target,
      headers,
      _peer(b, d, at),
      d.getUint32(at + 32, Endian.little),
      b[at + 16] == 0 ? '1.0' : '1.1',
      streams
          ? null
          : bodyLength == 0
          ? const <int>[]
          : (Uint8List(bodyLength)..setRange(0, bodyLength, b, p)),
      streams
          ? _Incoming(
              server._core,
              id,
              isChunked: headers.has('transfer-encoding'),
            )
          : null,
    );
  }

  static String _methodOf(Uint8List b, ByteData d, int at) {
    final length = d.getUint32(at + 20, Endian.little);
    final p = at + 56;
    return length == 3 && b[p] == 71 && b[p + 1] == 69 && b[p + 2] == 84
        ? 'GET'
        : String.fromCharCodes(b, p, p + length);
  }

  static final RecentTargets _targets = RecentTargets(coreTarget);

  // The peer of the last request, as two halves of its 16 bytes and its family.
  static int _lastHigh = 0;
  static int _lastLow = 0;
  static int _lastFamily = 0;
  static String _last = '';

  static String _peer(Uint8List b, ByteData d, int at) {
    // Compared only: in whatever order the machine reads them.
    final high = d.getUint64(at + 36, Endian.host);
    final low = d.getUint64(at + 44, Endian.host);
    final family = d.getUint8(at + 17);
    if (high != _lastHigh ||
        low != _lastLow ||
        family != _lastFamily ||
        _last.isEmpty) {
      _lastHigh = high;
      _lastLow = low;
      _lastFamily = family;
      _last = InternetAddress.fromRawAddress(
        Uint8List.fromList(
          Uint8List.sublistView(b, at + 36, at + (b[at + 17] == 1 ? 52 : 40)),
        ),
      ).address;
    }
    return _last;
  }

  final _Incoming? _incoming;
  _Outgoing? _outgoing;

  /// Whether [respond] was called, or [abort].
  bool _responding = false;

  /// Whether the server sends it away with its answer.
  bool _isRefused = false;

  @override
  final String method;
  @override
  final Uri target;
  @override
  final daravel.Headers headers;
  @override
  final String remoteAddress;
  final int _remotePort;
  @override
  final String protocolVersion;
  @override
  final List<int>? body;
  @override
  Stream<List<int>>? get bodyStream => _incoming?.stream;

  static final Future<void> _done = daravel.ServerTransportExchange.written;

  @override
  Future<void> respond(daravel.ServerTransportResponse response) {
    if (_responding) throw StateError('The exchange was already answered');
    _responding = true;
    final core = _server._core;
    final declared = switch (response.contentLength) {
      final length? when length >= 0 => length,
      _ => null,
    };
    // What the application did not read of a body is not read off the
    // connection either.
    // The client of a body over a limit may be sending more of the kind.
    var close =
        response.close ||
        response.status == 413 ||
        (_incoming != null && !_incoming.isReadToEnd);
    final whole = response.hasBody && method != 'HEAD';
    final Uint8List? bytes;
    final int length;
    try {
      final body = response.bytes;
      bytes = whole && body != null ? NativeCore.own(body) : null;
      length = (bytes ?? body)?.length ?? 0;
    } catch (_) {
      _responding = false;
      rethrow;
    }
    // After the body, which may be a list of an application's making: nothing
    // of it runs from here until the core has the answer.
    final headers = response.headers;
    // The core alone says whether the connection goes on: it also closes one
    // that the application would keep, as while the server stops.
    var ownConnection = close;
    String? connection;
    if (headers.valuesOfLower('connection') case final values?) {
      ownConnection = true;
      close = close || values.any(_saysClose);
      connection = _otherWords(values);
    }
    final CoreFields fields;
    if (headers.isChecked) {
      fields = CoreFields.of(headers, close: ownConnection);
    } else {
      // An application may have changed the lists in it since.
      fields = CoreFields();
      headers.forEachList((name, values) {
        if (name == 'content-length' ||
            name == 'transfer-encoding' ||
            (ownConnection && name == 'connection')) {
          return;
        }
        for (final value in values) {
          fields.add(name, value);
        }
      });
    }
    if (connection != null) fields.add('connection', connection);
    if (!whole ||
        (response.stream == null && (declared == null || declared == length))) {
      if (!_isGone) {
        try {
          core.answer(
            _id,
            response.status,
            fields,
            bytes ?? NativeCore.none,
            contentLength: response.hasBody
                ? declared ?? (response.stream == null ? length : null)
                : null,
            close: close,
            isRefusal: _isRefused,
          );
        } catch (_) {
          // Nothing was sent: another answer may be.
          _responding = false;
          rethrow;
        }
      }
      _server._settled(this);
      if (response.stream case final stream?) _letGo(stream);
      return _done;
    }
    final stream = response.stream ?? Stream<List<int>>.fromIterable([?bytes]);
    if (_isGone) {
      _server._settled(this);
      _letGo(stream);
      return _done;
    }
    try {
      core.answer(
        _id,
        response.status,
        fields,
        NativeCore.none,
        contentLength: declared,
        close: close,
        inParts: true,
        isRefusal: _isRefused,
      );
    } catch (_) {
      _responding = false;
      rethrow;
    }
    // Known before it starts: the source may end the exchange as it is
    // listened to.
    final outgoing = _outgoing = _Outgoing(this, declared);
    outgoing.start(stream);
    return outgoing._written.future;
  }

  @override
  Socket detach(List<int> head) {
    if (_responding) throw StateError('Answered already');
    if (_incoming != null && !_incoming.isReadToEnd) {
      throw const FormatException('A request to upgrade with a body');
    }
    if (_server._released) throw const SocketException.closed();
    final remote = InternetAddress(remoteAddress);
    final socket = CoreSocket.detached(
      _server._core,
      _id,
      head,
      address: _server.address,
      port: _server.port,
      remoteAddress: remote,
      remotePort: _remotePort,
    );
    _responding = true;
    _server._settled(this);
    return StreamSocket(socket);
  }

  static bool _saysClose(String value) =>
      value.toLowerCase().split(',').any((word) => word.trim() == 'close');

  /// What is in the `connection` fields [values] but whether it stays open,
  /// such as `upgrade` or the name of a field that is for this connection only.
  static String? _otherWords(List<String> values) {
    final words = [
      for (final value in values)
        for (final word in value.split(','))
          if (word.trim() case final word
              when word.isNotEmpty &&
                  !const {'keep-alive', 'close'}.contains(word.toLowerCase()))
            word,
    ];
    return words.isEmpty ? null : words.join(', ');
  }

  /// Ends a stream that nobody will read, so that what it holds is freed.
  static void _letGo(Stream<List<int>> stream) {
    try {
      stream.listen(null, onError: (Object _) {}).cancel().ignore();
    } on Object {
      // Read already: nothing to let go of.
    }
  }

  @override
  void _gone() {
    if (_isGone) return;
    _isGone = true;
    _incoming?.cutShort();
    // A client that leaves is not a failed write.
    _outgoing?.end();
  }

  @override
  void abort() {
    _responding = true;
    if (!_isGone && _server._open.contains(this)) _server._core.abort(_id);
    _outgoing?.end(
      const SocketException('The response was given up'),
      StackTrace.current,
    );
    _server._settled(this);
  }
}

/// A request body that streams. The core stops reading the connection when
/// too much of it waits to be taken.
final class _Incoming {
  _Incoming(this._core, this._id, {required this.isChunked}) {
    _controller = StreamController<List<int>>(
      sync: true,
      // The client may wait for a `100 Continue`.
      onListen: () {
        if (!_controller.isClosed) _core.took(_id, 0);
        _take();
      },
      onResume: _take,
      onCancel: () {
        _isLetGo = true;
        // This comes before the listener hears of the end, however it asked for
        // that. Nothing of a whole body is left on the connection either when
        // the listener takes no more of it.
        if (_isWhole) isReadToEnd = true;
      },
    );
  }

  final NativeCore _core;
  final int _id;
  final bool isChunked;
  late final StreamController<List<int>> _controller;

  /// Bytes in the controller that the core does not know as taken.
  int _untold = 0;
  bool _isLetGo = false;

  /// Whether the core has given all of it, or the reason why not.
  bool _isOver = false;

  /// Whether the application read the body to its end.
  bool isReadToEnd = false;

  /// Whether the body came whole.
  bool _isWhole = false;

  Stream<List<int>> get stream => _controller.stream;

  void _take() {
    // The controller hands over what it holds after this.
    if (_untold > 0 && !_controller.isClosed) _core.took(_id, _untold);
    _untold = 0;
  }

  void add(int end, Uint8List bytes) {
    if (_isOver || _isLetGo) return;
    _isOver = end != 0;
    _isWhole = end == 1;
    // Before the listener hears the last of it, who may answer at once; also
    // when what was read last is still being worked on.
    if (end == 1 && _controller.hasListener && !_controller.isPaused) {
      isReadToEnd = true;
    }
    if (bytes.isNotEmpty) {
      _untold += bytes.length;
      _controller.add(bytes);
      if (_controller.hasListener && !_controller.isPaused) _take();
    }
    switch (end) {
      case 0:
        return;
      case 1:
        unawaited(_controller.close());
      case 408:
        _fail(const daravel.HttpException(408, 'Request Timeout'));
      default:
        // Also for a client that stops once an answer has begun, which it may
        // still read. Only one of these can be true of a body with a length,
        // and nobody says which it is of one in chunks.
        _fail(
          isChunked
              ? const HttpException(
                  'Malformed chunked body, or one that stopped half way',
                )
              : _stopped,
        );
    }
  }

  /// No more of it comes.
  void cutShort() {
    if (_isOver) return;
    _isOver = true;
    _fail(_stopped);
  }

  /// In the words of `dart:io`, by which the framework knows it.
  static const HttpException _stopped = HttpException(
    'Connection closed while receiving data',
  );

  void _fail(Object error) {
    if (!_isLetGo) _controller.addError(error, StackTrace.empty);
    unawaited(_controller.close());
  }
}

/// An answer that streams, on its way.
final class _Outgoing {
  _Outgoing(this._exchange, this._declared) {
    // Failures nobody waits for any more (the engine gave up first).
    _written.future.ignore();
  }

  final _Exchange _exchange;
  final int? _declared;

  /// That of the request, which answers.
  final Zone _zone = Zone.current;
  final Completer<void> _written = Completer<void>();
  StreamSubscription<List<int>>? _subscription;
  bool _isEnded = false;
  int _sent = 0;

  /// Bytes given to the core since it last said that all is on its way.
  int _unflushed = 0;
  bool _waits = false;

  /// Above this much, the source waits for the client.
  static const int _most = 32 << 10;

  void start(Stream<List<int>> source) {
    try {
      _subscription = source.listen(
        _add,
        onError: _failed,
        onDone: _done,
        cancelOnError: true,
      );
      // It may have delivered before there was a subscription.
      if (_isEnded) {
        _cancel();
      } else if (_waits) {
        _subscription!.pause();
      }
    } on Object catch (error, stackTrace) {
      // A stream of one listener that something, such as a middleware that
      // inspects answers, read before.
      _failed(error, stackTrace);
    }
  }

  void _add(List<int> chunk) {
    if (_isEnded) return;
    final Uint8List bytes;
    try {
      bytes = NativeCore.own(chunk);
    } on Object catch (error, stackTrace) {
      // A chunk that is no bytes.
      return _failed(error, stackTrace);
    }
    // A list of an application's making may have ended it meanwhile.
    if (_isEnded) return;
    final length = bytes.length;
    if (length == 0) return;
    _sent += length;
    if (_declared case final declared? when _sent > declared) {
      return _failed(
        HttpException(
          'Content size exceeds specified contentLength. '
          '$_sent bytes written while expected $declared.',
        ),
        StackTrace.current,
      );
    }
    _unflushed += length;
    final wait = _unflushed >= _most && !_waits;
    try {
      _exchange._server._core.part(_exchange._id, bytes, tell: wait);
    } on Object catch (error, stackTrace) {
      // More of them than a record can say.
      return _failed(error, stackTrace);
    }
    if (wait) {
      _waits = true;
      _subscription?.pause();
    }
  }

  void flushed() {
    if (!_waits) return;
    _waits = false;
    _unflushed = 0;
    _subscription?.resume();
  }

  void _done() {
    if (_isEnded) return;
    if (_declared case final length? when _sent < length) {
      return _failed(
        HttpException(
          'Content size below specified contentLength. '
          ' $_sent bytes written but expected $length.',
        ),
        StackTrace.current,
      );
    }
    _exchange._server._core.part(_exchange._id, NativeCore.none, last: true);
    end();
  }

  void _failed(Object error, StackTrace stackTrace) {
    if (_isEnded) return;
    if (!_exchange._isGone) _exchange._server._core.abort(_exchange._id);
    end(error, stackTrace);
  }

  void end([Object? error, StackTrace? stackTrace]) {
    if (_isEnded) return;
    _isEnded = true;
    if (error == null) {
      _written.complete();
    } else {
      _written.completeError(error, stackTrace);
    }
    _exchange._server._settled(_exchange);
    _cancel();
  }

  /// Lets go of the source. How that fails is the application's to hear: it
  /// holds up nothing of the exchange, nor the end of the others.
  ///
  /// In the zone of the request: an `async*` source that waits as its client
  /// goes may fail later, and the core tells of that client in the root zone,
  /// where an error ends the isolate.
  void _cancel() {
    final subscription = _subscription;
    if (subscription == null) return;
    try {
      unawaited(_zone.run(subscription.cancel));
    } on Object catch (error, stackTrace) {
      _exchange._server._zone.handleUncaughtError(error, stackTrace);
    }
  }
}
