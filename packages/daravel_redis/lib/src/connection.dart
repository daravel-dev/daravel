import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'config.dart';
import 'resp.dart';

/// One socket to Redis or Valkey (RESP2).
///
/// Commands are written as they come and replies matched in order, so
/// commands sent without awaiting each other share round trips
/// (pipelining); writes made in the same microtask leave in one packet. A
/// command that times out closes the connection, since the replies after
/// it could no longer be matched. The server may still run a command that
/// was written and got no reply: one sent with an `undo` ([send]) is
/// followed by that command when the connection is closed this way.
///
/// A connection in subscriber mode ([subscriber]) hands every message to
/// [onMessage] instead.
final class RedisConnection {
  RedisConnection._(this._socket, this.config, {this.onMessage}) {
    _decoder = RespDecoder(_onValue);
    _subscription = _socket.listen(
      (chunk) {
        try {
          _decoder.add(chunk);
        } on FormatException catch (error) {
          _fail(RedisConnectionException('Malformed reply: ${error.message}'));
          unawaited(close());
        }
      },
      // The server closed the connection, or it failed: this side is
      // closed too, or its socket keeps the process alive after the client
      // has opened another one (#622). What waited has failed by then, so
      // [close] has no undo to write.
      onError: (Object error) {
        _fail(RedisConnectionException('Connection failed: $error'));
        unawaited(close());
      },
      onDone: () {
        _fail(const RedisConnectionException('Connection closed.'));
        unawaited(close());
      },
      cancelOnError: true,
    );
  }

  /// Opens a connection and authenticates (`AUTH`), then selects the
  /// database (`SELECT`).
  ///
  /// [connected] gets the connection as soon as its socket is open, before
  /// `AUTH` and `SELECT`: closing it then ends the handshake at once, even
  /// one without a command timeout. If [connected] throws, the connection
  /// is closed and open() fails with that error; a connection closed before
  /// open() returns fails it with [RedisConnectionException].
  ///
  /// [RedisConnectionConfig.connectTimeout] bounds the TCP connect and the
  /// TLS handshake together. When [cancel] completes while the socket is
  /// still opening, the connect or the handshake ends at once and open()
  /// fails with [RedisConnectionException] (`Connection closed.`); once
  /// the socket is open, close the connection [connected] got.
  static Future<RedisConnection> open(
    RedisConnectionConfig config, {
    void Function(List<Object?> message)? onMessage,
    void Function(RedisConnection connection)? connected,
    Future<void>? cancel,
  }) async {
    final connection = RedisConnection._(
      await _connect(config, cancel),
      config,
      onMessage: onMessage,
    );
    try {
      connected?.call(connection);
      final password = config.password;
      if (password != null && password.isNotEmpty) {
        await connection.send([
          'AUTH',
          if (config.username case final String user when user.isNotEmpty) user,
          password,
        ]);
      }
      if (config.database != 0) {
        await connection.send(['SELECT', config.database]);
      }
    } on Object {
      await connection.close();
      rethrow;
    }
    if (connection.isClosed) {
      // Closed by [connected] or by its owner, with no AUTH or SELECT to
      // notice: not a connection to hand out.
      throw const RedisConnectionException('Connection closed.');
    }
    return connection;
  }

  /// Opens the socket: a TLS one is read and written raw, since a
  /// [SecureSocket] handshake under way cannot be ended (#854).
  static Future<_Transport> _connect(
    RedisConnectionConfig config,
    Future<void>? cancel,
  ) async {
    // Completes with why the connect gives up: the connect timeout, which
    // covers the handshake too, or [cancel].
    final givenUp = Completer<RedisConnectionException>();
    var step = 'TCP connect';
    final timer = Timer(config.connectTimeout, () {
      if (!givenUp.isCompleted) {
        givenUp.complete(
          RedisConnectionException(
            'Cannot connect to ${config.redacted}: the $step did not finish '
            'within ${config.connectTimeout.inMilliseconds}ms.',
          ),
        );
      }
    });
    unawaited(
      cancel?.then((_) {
        if (!givenUp.isCompleted) {
          givenUp.complete(
            const RedisConnectionException('Connection closed.'),
          );
        }
      }),
    );
    try {
      if (!config.tls) {
        final task = await Socket.startConnect(config.host, config.port);
        return _SocketTransport(
          await _unless(
            task.socket,
            givenUp.future,
            end: task.cancel,
            discard: (socket) => socket.destroy(),
          ),
        );
      }
      final task = await RawSocket.startConnect(config.host, config.port);
      final raw = await _unless(
        task.socket,
        givenUp.future,
        end: task.cancel,
        discard: (raw) => raw.close(),
      );
      step = 'TLS handshake';
      // A handshake that fails closes the socket itself.
      return _SecureTransport(
        await _unless(
          RawSecureSocket.secure(raw, host: config.host),
          givenUp.future,
          // Ends the handshake: the TLS layer holds this socket and reports
          // nothing more once it is closed.
          end: raw.close,
          discard: (secure) => secure.close(),
        ),
      );
    } on RedisConnectionException {
      rethrow;
    } on Object catch (error) {
      throw RedisConnectionException(
        'Cannot connect to ${config.redacted}: $error',
      );
    } finally {
      timer.cancel();
    }
  }

  final _Transport _socket;

  /// The connection settings.
  final RedisConnectionConfig config;
  late final RespDecoder _decoder;
  late final StreamSubscription<Uint8List> _subscription;
  final Queue<_Pending> _pending = Queue<_Pending>();
  final BytesBuilder _out = BytesBuilder(copy: false);

  /// How many commands at the end of [_pending] are not written yet.
  int _unwritten = 0;
  bool _flushScheduled = false;
  bool _closed = false;

  /// Messages of a subscriber connection (`message`, `pmessage`,
  /// `subscribe` confirmations, ...).
  final void Function(List<Object?> message)? onMessage;

  /// Whether replies go to [onMessage] (after `SUBSCRIBE`).
  bool subscriber = false;

  final Completer<void> _done = Completer<void>();

  /// Completes when the connection closes, for whatever reason.
  Future<void> get done => _done.future;

  /// Whether the connection is closed.
  bool get isClosed => _closed;

  /// Commands waiting for their replies.
  int get inFlight => _pending.length;

  /// Sends [args] and returns the reply; an error reply throws
  /// [RedisCommandException] ([RedisUnavailableException] when the server
  /// cannot serve now). [timeout] defaults to the connection's
  /// command timeout; `Duration.zero` waits without limit (blocking
  /// commands).
  ///
  /// [undo] gives a command to send behind [args] when this connection is
  /// closed while the reply of [args] has not come (a timeout of this
  /// command or of another one on the connection, or [close]): the server
  /// may run [args] all the same, and it then runs [undo] after it, behind
  /// the commands that were written before the close, since it runs the
  /// commands of one connection in their order. It is given how long
  /// [args] has waited by then, and its reply is not read. It
  /// is not sent when [args] was not written yet, nor when the connection
  /// ended another way: the server closed it, the socket failed, or a
  /// reply could not be read. An [undo] that throws sends nothing, and
  /// the connection is closed all the same.
  Future<Object?> send(
    List<Object?> args, {
    Duration? timeout,
    RedisUndo? undo,
  }) {
    if (_closed) {
      return Future<Object?>.error(
        const RedisConnectionException('Connection closed.'),
      );
    }
    if (_pending.length >= config.maxInFlight) {
      return Future<Object?>.error(
        RedisOverloadedException(
          '${_pending.length} commands are waiting on ${config.redacted}.',
        ),
      );
    }
    final reply = Completer<Object?>();
    _pending.add(_Pending(reply, undo, _clock.elapsed));
    _unwritten++;
    _write(encodeCommand(args));
    final limit = timeout ?? config.commandTimeout;
    if (limit == Duration.zero) {
      return reply.future;
    }
    return reply.future.timeout(
      limit,
      onTimeout: () {
        // The replies after this one could no longer be matched.
        unawaited(close());
        throw RedisConnectionException(
          '${args.first} timed out after ${limit.inMilliseconds}ms.',
        );
      },
    );
  }

  /// Writes [args] without waiting for a reply (`SUBSCRIBE` on a
  /// subscriber connection).
  void write(List<Object?> args) {
    if (!_closed) {
      _write(encodeCommand(args));
    }
  }

  void _write(Uint8List bytes) {
    _out.add(bytes);
    if (!_flushScheduled) {
      _flushScheduled = true;
      scheduleMicrotask(() {
        _flushScheduled = false;
        if (!_closed && _out.isNotEmpty) {
          _socket.add(_out.takeBytes());
          _unwritten = 0;
        }
      });
    }
  }

  void _onValue(Object? value) {
    // A subscriber connection only receives messages (commands go out with
    // [write]); a RESP3 push is never a reply either.
    if (subscriber || value is RespPush) {
      final items = value is RespPush ? value.items : value;
      if (items is List<Object?>) {
        onMessage?.call(items);
      }
      return;
    }
    if (_pending.isEmpty) {
      return;
    }
    final reply = _pending.removeFirst().reply;
    if (value is RespError) {
      reply.completeError(RedisUnavailableException.ofReply(value.message));
    } else {
      reply.complete(value);
    }
  }

  void _fail(RedisConnectionException error) {
    _closed = true;
    while (_pending.isNotEmpty) {
      final reply = _pending.removeFirst().reply;
      if (!reply.isCompleted) {
        reply.completeError(error);
      }
    }
    if (!_done.isCompleted) {
      _done.complete();
    }
  }

  /// Closes the connection. A command that was written and has no reply
  /// yet fails, and the `undo` it was sent with ([send]) is written behind
  /// it first.
  Future<void> close() async {
    if (_destroyed) {
      return;
    }
    _destroyed = true;
    // The written commands still waiting: the server may run them after
    // this side has given up. (None when the server closed the connection:
    // they have failed already.)
    final undo = BytesBuilder(copy: false);
    var written = _pending.length - _unwritten;
    for (final command in _pending) {
      if (written-- <= 0) {
        break;
      }
      if (command.undo case final build?) {
        try {
          undo.add(encodeCommand(build(_clock.elapsed - command.sent)));
        } on Object {
          // No command to undo with: the connection is closed all the
          // same.
        }
      }
    }
    _fail(const RedisConnectionException('Connection closed.'));
    if (undo.isEmpty) {
      await _subscription.cancel();
      _socket.destroy();
      return;
    }
    // The undo commands go out, then this side says it has finished
    // writing. What the server still sends is read and dropped until it
    // closes its side: a socket destroyed with replies it has not read
    // resets the connection, and a reset can take the bytes on their way
    // to the server with it.
    final ended = Completer<void>();
    void end() {
      if (!ended.isCompleted) {
        ended.complete();
      }
    }

    _subscription
      ..onData((_) {})
      ..onError((Object _) => end())
      ..onDone(end);
    try {
      _socket.add(undo.takeBytes());
      unawaited(_socket.close().then<void>((_) {}, onError: (Object _) {}));
    } on Object {
      // The socket takes no more bytes: nothing to undo with.
      end();
    }
    await ended.future.timeout(undoCloseTimeout, onTimeout: () {});
    await _subscription.cancel();
    _socket.destroy();
  }

  /// How long [close] waits for the server to close its side after the
  /// undo commands of the commands that were waiting ([send]) went out.
  static const Duration undoCloseTimeout = Duration(seconds: 1);

  bool _destroyed = false;

  /// Measures how long a command has waited ([_Pending.sent]).
  static final Stopwatch _clock = Stopwatch()..start();
}

/// The command to send behind one that got no reply before its connection
/// was given up ([RedisConnection.send]), from how long that command has
/// [waited] since it was sent.
typedef RedisUndo = List<Object?> Function(Duration waited);

/// A command waiting for its reply.
final class _Pending {
  _Pending(this.reply, this.undo, this.sent);

  final Completer<Object?> reply;

  /// Gives what is sent behind the command when the connection is given
  /// up first.
  final RedisUndo? undo;

  /// When the command was sent, on [RedisConnection._clock].
  final Duration sent;
}

/// What [step] gives, unless [givenUp] completes first: then [end] ends the
/// step, the future fails with the reason [givenUp] gives, and [discard]
/// lets go of what the step gives after all.
Future<T> _unless<T>(
  Future<T> step,
  Future<RedisConnectionException> givenUp, {
  required void Function() end,
  required void Function(T value) discard,
}) {
  final result = Completer<T>();
  step.then(
    (value) => result.isCompleted ? discard(value) : result.complete(value),
    onError: (Object error, StackTrace stack) {
      if (!result.isCompleted) {
        result.completeError(error, stack);
      }
    },
  );
  givenUp.then((reason) {
    if (!result.isCompleted) {
      end();
      result.completeError(reason);
    }
  });
  return result.future;
}

/// The socket a [RedisConnection] reads and writes.
sealed class _Transport {
  /// Listens to what the server sends.
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List chunk) onData, {
    required void Function(Object error) onError,
    required void Function() onDone,
    required bool cancelOnError,
  });

  /// Writes [bytes] after what was added before.
  void add(Uint8List bytes);

  /// Ends the writing side once what was added is written; the server
  /// still sends what it has to.
  Future<void> close();

  /// Closes the socket at once.
  void destroy();
}

final class _SocketTransport implements _Transport {
  _SocketTransport(this._socket) {
    _socket.setOption(SocketOption.tcpNoDelay, true);
    // Once the socket has written, a reset or a failed write completes its
    // `done` with the error, while the listener is told of it too (or of
    // the end of the socket that failed to write): what waited fails
    // there. Unheard, `done` would carry the error out of the zone as an
    // uncaught one (#893).
    unawaited(_socket.done.then<void>((_) {}, onError: (Object _) {}));
  }

  final Socket _socket;

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List chunk) onData, {
    required void Function(Object error) onError,
    required void Function() onDone,
    required bool cancelOnError,
  }) => _socket.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  void add(Uint8List bytes) => _socket.add(bytes);

  @override
  Future<void> close() => _socket.close();

  @override
  void destroy() => _socket.destroy();
}

/// A TLS socket, read and written as [Socket] would do it over the raw
/// socket. (`dart:io` makes no [Socket] of a [RawSecureSocket], and a
/// [SecureSocket] handshake cannot be ended, #854.)
final class _SecureTransport implements _Transport {
  _SecureTransport(this._socket) {
    _socket.setOption(SocketOption.tcpNoDelay, true);
    _events = _socket.listen(
      _onEvent,
      onError: (Object error, StackTrace stack) {
        if (!_input.isClosed) {
          _input
            ..addError(error, stack)
            ..close();
        }
      },
      onDone: _endInput,
      cancelOnError: true,
    );
  }

  final RawSecureSocket _socket;
  late final StreamSubscription<RawSocketEvent> _events;
  final StreamController<Uint8List> _input = StreamController(sync: true);

  /// What is added and not written yet; [_offset] bytes of the first are.
  final Queue<Uint8List> _output = Queue<Uint8List>();
  int _offset = 0;
  bool _closing = false;
  bool _destroyed = false;

  void _onEvent(RawSocketEvent event) {
    switch (event) {
      case RawSocketEvent.read:
        if (_socket.read() case final chunk? when !_input.isClosed) {
          _input.add(chunk);
        }
      case RawSocketEvent.write:
        _flush();
      case RawSocketEvent.readClosed:
      case RawSocketEvent.closed:
        _endInput();
    }
  }

  void _endInput() {
    if (!_input.isClosed) {
      unawaited(_input.close());
    }
  }

  void _flush() {
    while (_output.isNotEmpty) {
      final chunk = _output.first;
      _offset += _socket.write(chunk, _offset);
      if (_offset < chunk.length) {
        // The rest when the TLS layer has room.
        _socket.writeEventsEnabled = true;
        return;
      }
      _output.removeFirst();
      _offset = 0;
    }
    if (_closing) {
      _socket.shutdown(SocketDirection.send);
    }
  }

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List chunk) onData, {
    required void Function(Object error) onError,
    required void Function() onDone,
    required bool cancelOnError,
  }) => _input.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  void add(Uint8List bytes) {
    if (_closing || _destroyed) {
      return;
    }
    _output.add(bytes);
    if (_output.length == 1) {
      _flush();
    }
  }

  @override
  Future<void> close() async {
    if (_closing || _destroyed) {
      return;
    }
    _closing = true;
    if (_output.isEmpty) {
      _flush();
    }
  }

  @override
  void destroy() {
    if (_destroyed) {
      return;
    }
    _destroyed = true;
    _output.clear();
    unawaited(_events.cancel());
    unawaited(_socket.close().then<void>((_) {}, onError: (Object _) {}));
    _endInput();
  }
}
