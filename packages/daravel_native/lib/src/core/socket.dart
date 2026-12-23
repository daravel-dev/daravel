import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'core.dart';

/// A TCP socket on the native loop, for a client written in Dart: it reads
/// and writes on the isolate's own thread, together with HTTP, and a batch
/// of events crosses into Dart at once.
///
/// What a `RawSocket` of `dart:io` does, as far as a database client uses
/// it. [write] always takes everything: what the peer does not read yet
/// waits in the core, so a caller has the same bytes in memory once.
final class CoreSocket extends Stream<RawSocketEvent> implements RawSocket {
  CoreSocket._(this._core, this._id, this.remoteAddress, this.remotePort) {
    _events
      ..onListen = _more
      ..onResume = _more;
  }

  /// Connects as `RawSocket.connect` does, trying the addresses of a name in
  /// turn.
  static Future<CoreSocket> connect(
    NativeCore core,
    Object host,
    int port, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final addresses = switch (host) {
      final InternetAddress address => [address],
      final String name => switch (InternetAddress.tryParse(name)) {
        final address? => [address],
        null => await InternetAddress.lookup(name),
      },
      _ => throw ArgumentError.value(host, 'host'),
    };
    final watch = Stopwatch()..start();
    Object? failure;
    for (final address in addresses) {
      final left = timeout - watch.elapsed;
      if (left <= Duration.zero) break;
      try {
        return await _connect(core, address, port, left);
      } on SocketException catch (error) {
        failure ??= error;
      }
    }
    throw failure ??
        SocketException(
          'Connection timed out',
          address: addresses.firstOrNull,
          port: port,
        );
  }

  static Future<CoreSocket> _connect(
    NativeCore core,
    InternetAddress address,
    int port,
    Duration timeout,
  ) {
    late final CoreSocket socket;
    final done = Completer<CoreSocket>();
    final id = core.connectSocket(
      address,
      port,
      timeout,
      CoreSocketEvents(
        opened: (error, localPort) {
          if (error != 0) {
            socket._isDone = true;
            done.completeError(
              SocketException(
                'Connection failed',
                osError: OSError('', error),
                address: address,
                port: port,
              ),
              StackTrace.current,
            );
          } else {
            socket._port = localPort;
            done.complete(socket);
          }
        },
        data: (bytes) => socket._arrived(bytes),
        closed: (error) => socket._ended(error),
      ),
    );
    socket = CoreSocket._(core, id, address, port);
    return done.future;
  }

  final NativeCore _core;
  final int _id;
  final StreamController<RawSocketEvent> _events =
      StreamController<RawSocketEvent>(sync: true);

  @override
  final InternetAddress remoteAddress;
  @override
  final int remotePort;
  int _port = 0;
  @override
  int get port => _port;
  @override
  InternetAddress get address => remoteAddress.type == InternetAddressType.IPv6
      ? InternetAddress.anyIPv6
      : InternetAddress.anyIPv4;

  final ListQueue<Uint8List> _chunks = ListQueue<Uint8List>();
  int _first = 0;
  int _available = 0;
  bool _isPaused = false;
  bool _isDone = false;
  bool _isEnded = false;
  int _error = 0;
  bool _scheduled = false;

  /// Above this much unread, the kernel keeps the rest.
  static const int _mostUnread = 1 << 20;

  void _arrived(Uint8List bytes) {
    _chunks.add(bytes);
    _available += bytes.length;
    if (_available > _mostUnread && !_isPaused) {
      _isPaused = true;
      _core.pauseSocket(_id, paused: true);
    }
    _tell();
  }

  void _ended(int error) {
    _isEnded = true;
    _error = error;
    _tell();
  }

  bool get _listens => _events.hasListener && !_events.isPaused;

  void _tell() {
    // An event for each chunk, as the listener may read one per event.
    while (_listens && _readEvents && _available > 0) {
      final before = _available;
      _events.add(RawSocketEvent.read);
      if (_available >= before) break;
    }
    if (_isEnded && _available == 0 && _listens && !_events.isClosed) {
      if (_error != 0) {
        _events.addError(
          SocketException(
            'The connection failed',
            osError: OSError('', _error),
            address: remoteAddress,
            port: remotePort,
          ),
        );
      } else if (_readEvents) {
        _events.add(RawSocketEvent.readClosed);
      }
      unawaited(close());
    }
  }

  /// Tells, soon, what waits; not within the caller's own work.
  void _more() {
    if (_scheduled) return;
    _scheduled = true;
    scheduleMicrotask(() {
      _scheduled = false;
      if (_writeEvents && _listens && !_isDone) {
        _writeEvents = false;
        _events.add(RawSocketEvent.write);
      }
      _tell();
    });
  }

  bool _readEvents = true;
  @override
  bool get readEventsEnabled => _readEvents;
  @override
  set readEventsEnabled(bool value) {
    _readEvents = value;
    if (value) _more();
  }

  bool _writeEvents = true;
  @override
  bool get writeEventsEnabled => _writeEvents;
  @override
  set writeEventsEnabled(bool value) {
    _writeEvents = value;
    if (value) _more();
  }

  @override
  int available() => _available;

  @override
  Uint8List? read([int? len]) {
    if (_available == 0) return null;
    final chunk = _chunks.first;
    final rest = chunk.length - _first;
    final Uint8List out;
    if (len == null || len >= rest) {
      _chunks.removeFirst();
      out = _first == 0 ? chunk : Uint8List.sublistView(chunk, _first);
      _first = 0;
    } else {
      out = Uint8List.sublistView(chunk, _first, _first + len);
      _first += len;
    }
    _available -= out.length;
    if (_isPaused && _available < _mostUnread ~/ 2) {
      _isPaused = false;
      _core.pauseSocket(_id, paused: false);
    }
    return out;
  }

  @override
  int write(List<int> buffer, [int offset = 0, int? count]) {
    final n = count ?? buffer.length - offset;
    if (_isDone || _isEnded || n == 0) return 0;
    _core.writeSocket(_id, buffer, offset, n);
    return n;
  }

  @override
  Future<RawSocket> close() async {
    if (!_isDone) {
      _isDone = true;
      _core.closeSocket(_id);
      _chunks.clear();
      _available = 0;
      if (_events.hasListener) {
        if (!_events.isClosed) {
          _events.add(RawSocketEvent.closed);
          unawaited(_events.close());
        }
      } else {
        unawaited(_events.close());
      }
    }
    return this;
  }

  @override
  void shutdown(SocketDirection direction) {
    if (direction != SocketDirection.receive) unawaited(close());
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

  /// TCP_NODELAY is on already, and nothing else is offered.
  @override
  bool setOption(SocketOption option, bool enabled) =>
      option == SocketOption.tcpNoDelay && enabled;

  @override
  Uint8List getRawOption(RawSocketOption option) =>
      throw UnsupportedError('Raw options of a native socket');

  @override
  void setRawOption(RawSocketOption option) =>
      throw UnsupportedError('Raw options of a native socket');

  @override
  SocketMessage? readMessage([int? count]) =>
      throw UnsupportedError('Messages of a native socket');

  @override
  int sendMessage(
    List<SocketControlMessage> controlMessages,
    List<int> data, [
    int offset = 0,
    int? count,
  ]) => throw UnsupportedError('Messages of a native socket');
}
