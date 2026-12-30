import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import 'core.dart';

/// A TCP or Unix socket on the native loop: it reads and writes on the isolate's own
/// thread, together with HTTP and the isolate's other sockets, and what
/// happened to all of them crosses into Dart at once.
///
/// It is a `RawSocket` as `dart:io` makes them, in what a client can see:
/// the order of the events, the end of one direction, partial writes and
/// errors (`test/core/raw_socket_contract_test.dart` runs against both). The
/// one difference is time: an event comes within the turn that read it, and
/// not a microtask later.
///
/// `TCP_NODELAY` and `SO_KEEPALIVE` are on, over TCP. Not offered: raw options
/// and control messages.
final class CoreSocket extends Stream<RawSocketEvent> implements RawSocket {
  CoreSocket._(
    this._core,
    this.remoteAddress,
    this.remotePort,
    this.address,
    this.port,
  ) {
    _events
      ..onListen = _more
      ..onResume = _more
      ..onCancel = close;
  }

  /// Whether [connect] opens Unix sockets itself: on macOS and Windows they
  /// stay with `dart:io`.
  static final bool offersUnixSockets = Platform.isLinux;

  /// Connects as `RawSocket.connect` does; [host] is a name or an
  /// [InternetAddress], also of a Unix socket.
  static Future<RawSocket> connect(
    NativeCore core,
    Object host,
    int port, {
    Duration? timeout,
    @visibleForTesting
    Future<List<InternetAddress>> Function(String host) lookup =
        InternetAddress.lookup,
    @visibleForTesting
    Future<RawSocket> Function(Object host, int port, {Duration? timeout})
        otherwise =
        RawSocket.connect,
  }) async {
    // In the words of `dart:io`. A record has room for the lower 16 bits, which
    // are another port.
    if (port < 0 || port > 0xFFFF) throw ArgumentError('Invalid port $port');
    if (host is InternetAddress && host.type == InternetAddressType.unix) {
      return offersUnixSockets && !_isForDartIo(host.address)
          ? _connectUnix(core, host, port, timeout)
          : otherwise(host, port, timeout: timeout);
    }
    final watch = Stopwatch()..start();
    SocketException timedOut() => _timedOut(host, port);
    var addresses = switch (host) {
      final InternetAddress address => [address],
      _ => [?InternetAddress.tryParse('$host')],
    };
    if (addresses.isEmpty) {
      final found = lookup('$host');
      addresses = timeout == null
          ? await found
          : await found.timeout(timeout, onTimeout: () => throw timedOut());
      if (addresses.isEmpty) {
        throw SocketException("Failed host lookup: '$host'");
      }
    }
    final rest = (timeout ?? _noTimeout) - watch.elapsed;
    if (rest <= Duration.zero) throw timedOut();
    // Such an address is one of an interface (`fe80::1%eth0`), which only
    // `dart:io` can name to the system.
    if (addresses.any((address) => address.isLinkLocal)) {
      return otherwise(host, port, timeout: timeout == null ? null : rest);
    }
    try {
      return await connectAny(core, addresses, port, rest);
    } on SocketException {
      if (timeout != null && watch.elapsed >= timeout) throw timedOut();
      rethrow;
    }
  }

  /// As long as Linux tries by itself, when nobody sets a limit.
  static const Duration _noTimeout = Duration(seconds: 130);

  static SocketException _timedOut(Object host, int port) => SocketException(
    'Connection timed out, host: $host, port: $port',
    osError: OSError(
      'Connection timed out',
      Platform.isWindows
          ? 10060
          : Platform.isMacOS
          ? 60
          : 110,
    ),
  );

  /// `dart:io` knows the names without a file (`@`), and what to say of a path
  /// that is longer than Linux has room for.
  static bool _isForDartIo(String path) =>
      path.startsWith('@') || utf8.encode(path).length >= 108;

  /// The core takes the rest, if it is one: the system would read a path up to
  /// its NUL, and so connect to the file of another.
  static bool _isPath(String path) =>
      path.isNotEmpty && !path.contains('\u0000') && !_isForDartIo(path);

  /// What Linux says when the queue of the server is full. No event tells
  /// when it is not any more, so the connect asks again, less and less often.
  static const int _queueFull = 11;
  static const Duration _firstWait = Duration(milliseconds: 1);
  static const Duration _longestWait = Duration(milliseconds: 50);

  static Future<RawSocket> _connectUnix(
    NativeCore core,
    InternetAddress address,
    int port,
    Duration? timeout,
  ) async {
    final watch = Stopwatch()..start();
    final limit = timeout ?? _noTimeout;
    var wait = _firstWait;
    while (true) {
      // Before the first attempt as well, and when the isolate was busy for
      // longer than the pause.
      final rest = limit - watch.elapsed;
      if (rest <= Duration.zero) throw _timedOut(address.address, port);
      try {
        return await connectAny(core, [address], port, rest);
      } on SocketException catch (error) {
        if (error.osError?.errorCode != _queueFull) rethrow;
      }
      final left = limit - watch.elapsed;
      if (left > Duration.zero) {
        await Future<void>.delayed(wait < left ? wait : left);
      }
      wait = wait * 2 < _longestWait ? wait * 2 : _longestWait;
    }
  }

  /// How long an address has for itself before the next one of the name is
  /// tried beside it, as with `dart:io`.
  static const Duration _headStart = Duration(milliseconds: 250);

  /// The first of [addresses] that answers, or the error of the first that
  /// failed. After [timeout] none is tried any more; one that has answered by
  /// the time the isolate looks is taken, however late that is.
  @visibleForTesting
  static Future<CoreSocket> connectAny(
    NativeCore core,
    List<InternetAddress> addresses,
    int port,
    Duration timeout,
  ) {
    for (final address in addresses) {
      if (address.type == InternetAddressType.unix &&
          !_isPath(address.address)) {
        return Future.error(
          SocketException(
            "Not the path of a Unix socket: '${address.address}'",
            osError: const OSError('Invalid argument', 22),
            address: address,
            port: port,
          ),
          StackTrace.current,
        );
      }
    }
    final done = Completer<CoreSocket>();
    final watch = Stopwatch()..start();
    final trying = <int>{};
    SocketException? first;
    Timer? headStart;
    var next = 0;
    // The caller has its answer.
    var isOver = false;
    // The core may have closed, which is what ended the last attempt.
    bool mayTry() =>
        !isOver &&
        next < addresses.length &&
        watch.elapsed < timeout &&
        !core.isClosed;
    void tryNext() {
      headStart?.cancel();
      late final int id;
      id = _connect(core, addresses[next++], port, timeout - watch.elapsed, (
        socket,
        error,
      ) {
        trying.remove(id);
        // The core failed as the others were closed, and ends them all.
        if (isOver) return;
        if (socket != null) {
          isOver = true;
          headStart?.cancel();
          trying.toList().forEach(core.closeSocket);
          done.complete(socket);
          return;
        }
        first ??= error;
        if (mayTry()) {
          tryNext();
        } else if (trying.isEmpty) {
          isOver = true;
          headStart?.cancel();
          done.completeError(first!, StackTrace.current);
        }
      });
      trying.add(id);
      if (next < addresses.length) {
        headStart = Timer(_headStart, () {
          if (mayTry()) tryNext();
        });
      }
      // Its time runs from here, also when the isolate is busy for a while. The
      // core may fail in there, and this attempt with it: the next one begins
      // before this returns, and has a timer of its own.
      core.handOver();
    }

    tryNext();
    return done.future;
  }

  static int _connect(
    NativeCore core,
    InternetAddress address,
    int port,
    Duration timeout,
    void Function(CoreSocket? socket, SocketException? error) ended,
  ) {
    final isUnix = address.type == InternetAddressType.unix;
    late final CoreSocket socket;
    late final int id;
    id = core.connectSocket(
      address,
      port,
      timeout.isNegative ? Duration.zero : timeout,
      CoreSocketEvents(
        opened: (error, local) {
          if (error != 0) {
            final os = systemError(error);
            ended(
              null,
              SocketException(
                os.message,
                osError: os,
                address: address,
                port: port,
              ),
            );
            return;
          }
          socket = CoreSocket._(
            core,
            address,
            isUnix ? 0 : port,
            // As dart:io has it: both ends have the name of the server's.
            isUnix
                ? address
                : InternetAddress.fromRawAddress(
                    Uint8List.sublistView(local, 2),
                  ),
            isUnix ? 0 : local[0] | local[1] << 8,
          ).._id = id;
          ended(socket, null);
        },
        data: (bytes) => socket._arrived(bytes),
        ended: (error) => socket._ended(error),
        written: () => socket._written(),
      ),
    );
    return id;
  }

  /// The connection of the HTTP request [request], after [bytes]: from here
  /// on it is a socket like any other.
  factory CoreSocket.detached(
    NativeCore core,
    int request,
    List<int> bytes, {
    required InternetAddress address,
    required int port,
    required InternetAddress remoteAddress,
    required int remotePort,
  }) {
    final head = NativeCore.own(bytes);
    final socket = CoreSocket._(core, remoteAddress, remotePort, address, port);
    socket._id = core.detach(
      request,
      head,
      CoreSocketEvents(
        opened: (_, _) {},
        data: socket._arrived,
        ended: socket._ended,
        written: socket._written,
      ),
    );
    return socket;
  }

  final NativeCore _core;
  late final int _id;
  final StreamController<RawSocketEvent> _events =
      StreamController<RawSocketEvent>(sync: true);
  final Completer<RawSocket> _closed = Completer<RawSocket>();

  @override
  final InternetAddress remoteAddress;
  @override
  final int remotePort;
  @override
  final InternetAddress address;
  @override
  final int port;

  /// [close] was called, by the client or for an error.
  bool _isClosing = false;

  // ---- reading ----

  final ListQueue<Uint8List> _chunks = ListQueue<Uint8List>();

  /// What was read of the first chunk.
  int _first = 0;
  int _available = 0;

  /// The peer sends no more, or this side reads no more.
  bool _isReadClosed = false;

  /// This side reads no more.
  bool _isDeaf = false;
  bool _toldReadClosed = false;
  bool _isPaused = false;

  /// Above this much unread, the rest stays in the kernel, and the peer's
  /// writes wait.
  static const int _mostUnread = 256 << 10;

  void _arrived(Uint8List bytes) {
    if (_isClosing || _isReadClosed) return;
    _chunks.add(bytes);
    _available += bytes.length;
    if (_available > _mostUnread && !_isPaused) {
      _isPaused = true;
      _core.pauseSocket(_id, paused: true);
    }
    _tellRead();
  }

  void _ended(int error) {
    if (_isClosing) return;
    if (error == 0) {
      _isReadClosed = true;
      _tellRead();
      return;
    }
    _isGone = true;
    if (_available == 0 || _isDeaf) {
      _fail(systemError(error));
      return;
    }
    // What the peer said last comes first, such as why a server ends a
    // session. Who waits to write may try again, and hears of it then.
    _failure = systemError(error);
    _isFull = false;
    _tellWrite();
  }

  bool _isGone = false;

  /// The error of a socket that is gone, while something is unread.
  OSError? _failure;

  void _fail(OSError os) {
    _events.addError(
      SocketException(os.message, osError: os, address: address, port: port),
      StackTrace.empty,
    );
    unawaited(close());
  }

  bool get _listens => _events.hasListener && !_events.isPaused && !_isClosing;

  /// Read events while there is something, as a listener may take a part at
  /// each; one that takes nothing is told again with the next bytes.
  void _tellRead() {
    while (_listens && _readEvents && _available > 0) {
      final before = _available;
      _events.add(RawSocketEvent.read);
      if (_available >= before) return;
    }
    if (_isReadClosed &&
        !_toldReadClosed &&
        _available == 0 &&
        _listens &&
        _readEvents) {
      _toldReadClosed = true;
      if (_isWriteClosed && _failure == null) unawaited(close());
      _events.add(RawSocketEvent.readClosed);
    }
    if (_failure case final os? when _available == 0 || _isDeaf) {
      if (!_isClosing) _fail(os);
    }
  }

  bool _scheduled = false;

  /// Tells what waits in a microtask, not within the listener's own call.
  void _more() {
    if (_scheduled) return;
    _scheduled = true;
    scheduleMicrotask(() {
      _scheduled = false;
      _tellWrite();
      _tellRead();
    });
  }

  @override
  int available() => _isClosing ? 0 : _available;

  @override
  Uint8List? read([int? len]) {
    if (len != null && len <= 0) throw ArgumentError('Illegal length $len');
    if (_isClosing || _available == 0) return null;
    final want = len == null || len > _available ? _available : len;
    final chunk = _chunks.first;
    final rest = chunk.length - _first;
    final Uint8List out;
    if (want == rest) {
      _chunks.removeFirst();
      out = _first == 0 ? chunk : Uint8List.sublistView(chunk, _first);
      _first = 0;
    } else if (want < rest) {
      out = Uint8List.sublistView(chunk, _first, _first += want);
    } else {
      out = Uint8List(want);
      var at = 0;
      while (at < want) {
        final chunk = _chunks.first;
        final rest = chunk.length - _first;
        final n = rest <= want - at ? rest : want - at;
        out.setRange(at, at + n, chunk, _first);
        at += n;
        if (n == rest) {
          _chunks.removeFirst();
          _first = 0;
        } else {
          _first += n;
        }
      }
    }
    _available -= want;
    // Who reads later than at the event has not heard of the end, nor that
    // something is left.
    if (_available > 0 || _isReadClosed || _failure != null) _more();
    if (_isPaused && _available < _mostUnread ~/ 2) {
      _isPaused = false;
      _core.pauseSocket(_id, paused: false);
    }
    return out;
  }

  bool _readEvents = true;
  @override
  bool get readEventsEnabled => _readEvents;
  @override
  set readEventsEnabled(bool value) {
    if (value == _readEvents) return;
    _readEvents = value;
    if (value) _more();
  }

  // ---- writing ----

  /// Above this much on its way, [write] takes no more until a write event,
  /// as when the buffer of a socket is full.
  static const int _mostUnsent = 256 << 10;

  /// Bytes given to the core since it last said that all is sent, at most,
  /// and those of them given since it was asked.
  int _unsent = 0;
  int _sinceAsked = 0;
  bool _asked = false;
  bool _isWriteClosed = false;
  bool _isFull = false;

  @override
  int write(List<int> buffer, [int offset = 0, int? count]) {
    if (count == null) {
      if (offset > buffer.length) throw RangeError.value(offset);
      count = buffer.length - offset;
    }
    if (offset < 0) throw RangeError.value(offset);
    if (count < 0) throw RangeError.value(count);
    if (offset + count > buffer.length) {
      throw RangeError.value(offset + count);
    }
    if (_isClosing || count == 0) return 0;
    if (_isWriteClosed || _failure != null) {
      // The system refuses it: the error comes as an event, after this, and
      // what is unread goes, as with dart:io.
      scheduleMicrotask(() {
        if (_isClosing) return;
        _fail(_failure ?? systemError(Platform.isWindows ? 10058 : 32));
      });
      return 0;
    }
    final room = _mostUnsent - _unsent;
    final n = count <= room ? count : room;
    if (n > 0) {
      buffer is Uint8List
          ? _core.writeSocket(_id, buffer, offset, n)
          : _core.writeSocket(_id, NativeCore.own(buffer, offset, n), 0, n);
      _unsent += n;
      if (_asked) _sinceAsked += n;
      if (_unsent > _mostUnsent ~/ 4 && !_asked) {
        _asked = true;
        _sinceAsked = 0;
        _core.tellSocket(_id);
      }
    }
    if (n < count) _isFull = true;
    return n;
  }

  void _written() {
    _unsent = _sinceAsked;
    _asked = false;
    _isFull = false;
    _tellWrite();
  }

  void _tellWrite() {
    if (_writeEvents && !_isFull && !_isWriteClosed && _listens) {
      // Once, until it is asked for again.
      _writeEvents = false;
      _events.add(RawSocketEvent.write);
    }
  }

  bool _writeEvents = true;
  @override
  bool get writeEventsEnabled => _writeEvents;
  @override
  set writeEventsEnabled(bool value) {
    if (value == _writeEvents) return;
    _writeEvents = value;
    if (value) _more();
  }

  // ---- the end ----

  @override
  Future<RawSocket> close() {
    if (_isClosing) return _closed.future;
    _isClosing = true;
    if (!_isGone) _core.closeSocket(_id);
    _chunks.clear();
    _available = 0;
    scheduleMicrotask(() {
      _closed.complete(this);
      _events.add(RawSocketEvent.closed);
      unawaited(_events.close());
    });
    return _closed.future;
  }

  @override
  void shutdown(SocketDirection direction) {
    if (_isClosing) return;
    if (direction == SocketDirection.both) {
      unawaited(close());
    } else if (direction == SocketDirection.send) {
      if (_toldReadClosed) {
        unawaited(close());
      } else if (_isDeaf && !_isGone) {
        // Nothing comes or goes any more: the core lets go of it. The
        // listener hears of the end when it reads, as with `dart:io`.
        _isGone = true;
        _core.closeSocket(_id);
      } else if (!_isWriteClosed) {
        _core.shutdownSocket(_id);
      }
      _isWriteClosed = true;
    } else {
      if (_isWriteClosed) {
        unawaited(close());
      } else {
        _isReadClosed = _isDeaf = true;
        _core.deafenSocket(_id);
        _more();
      }
    }
  }

  @override
  StreamSubscription<RawSocketEvent> listen(
    void Function(RawSocketEvent event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _events.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  void _checkOpen() {
    if (_isClosing) throw const SocketException.closed();
  }

  /// `TCP_NODELAY` is on from the start and stays on, whatever is asked. A
  /// Unix socket has no such thing.
  @override
  bool setOption(SocketOption option, bool enabled) {
    _checkOpen();
    return option == SocketOption.tcpNoDelay &&
        address.type != InternetAddressType.unix;
  }

  @override
  Uint8List getRawOption(RawSocketOption option) {
    _checkOpen();
    throw UnsupportedError('A socket of the native engine has no raw options');
  }

  @override
  void setRawOption(RawSocketOption option) => getRawOption(option);

  @override
  SocketMessage? readMessage([int? count]) =>
      throw UnsupportedError('A socket of the native engine has no messages');

  @override
  int sendMessage(
    List<SocketControlMessage> controlMessages,
    List<int> data, [
    int offset = 0,
    int? count,
  ]) => throw UnsupportedError('A socket of the native engine has no messages');
}
