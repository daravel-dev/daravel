// ClientSockets, as the native engine, is experimental (#762).
// ignore_for_file: experimental_member_use

import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart' show ClientSockets;
import 'package:meta/meta.dart';

import 'config.dart';
import 'resp.dart';
import 'wire.dart';

/// One socket to Redis or Valkey (RESP2).
///
/// Commands are written as they come and replies matched in order, so
/// commands sent without awaiting each other share round trips
/// (pipelining). A command that finds the connection idle is written at the
/// end of its microtask; while replies are on their way, commands wait for
/// the event loop to come round, so that those of concurrent requests leave
/// in one write. A command that times out closes the connection, since the
/// replies after it could no longer be matched. The server may still run a
/// command that was written and got no reply: one sent with an `undo`
/// ([send]) is followed by that command when the connection is closed this
/// way.
///
/// A connection in subscriber mode ([subscriber]) hands every message to
/// [onMessage] instead.
final class RedisConnection {
  RedisConnection._(this._socket, this.config, {this.onMessage}) {
    _decoder = RespDecoder(_onValue);
    _subscription = _socket.listen(
      _onEvent,
      onError: (Object error) => _ended('Connection failed: $error'),
      onDone: () => _ended('Connection closed.'),
      cancelOnError: true,
    );
    try {
      _socket.setOption(SocketOption.tcpNoDelay, true);
    } on OSError {
      // macOS says so of a connection that was reset. The reset itself comes
      // as an event.
    }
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

  /// Opens the socket: raw, since a [SecureSocket] handshake under way cannot
  /// be ended (#854), and since a plain one may be an engine's
  /// ([ClientSockets]).
  static Future<RawSocket> _connect(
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
      final opener = ClientSockets.openerFor(
        config.host,
        client: 'Redis',
        secure: config.tls,
      );
      if (opener != null) {
        // It cannot be ended: a socket that comes too late is closed.
        return await _unless(
          opener(config.host, config.port, timeout: config.connectTimeout),
          givenUp.future,
          end: () {},
          discard: (raw) => raw.close(),
        );
      }
      final task = await RawSocket.startConnect(config.host, config.port);
      final raw = await _unless(
        task.socket,
        givenUp.future,
        end: task.cancel,
        discard: (raw) => raw.close(),
      );
      ClientSockets.keepAlive(raw);
      if (!config.tls) {
        return raw;
      }
      step = 'TLS handshake';
      // A handshake that fails closes the socket itself.
      return await _unless<RawSocket>(
        RawSecureSocket.secure(raw, host: config.host),
        givenUp.future,
        // Ends the handshake: the TLS layer holds this socket and reports
        // nothing more once it is closed.
        end: raw.close,
        discard: (secure) => secure.close(),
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

  final RawSocket _socket;

  /// The connection settings.
  final RedisConnectionConfig config;
  late final RespDecoder _decoder;
  late final StreamSubscription<RawSocketEvent> _subscription;

  /// Where the timers and the writes of this connection run, whichever
  /// request they serve.
  final Zone _zone = Zone.current;
  final ListQueue<RedisCommand<Object?>> _pending =
      ListQueue<RedisCommand<Object?>>();

  final CommandBuffer _out = CommandBuffer();

  /// How many bytes of [_out] are ready to be written: up to the command
  /// that was the last at the last [_flush].
  int _ready = 0;

  /// How many bytes of [_out] the socket has taken.
  int _taken = 0;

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
    final RedisArgs now;
    try {
      now = RedisArgs.of(args, atOnce: true);
    } on Object catch (error, stack) {
      return Future.error(error, stack);
    }
    final command = RedisCommand<Object?>(
      now,
      _asItIs,
      limit: timeout ?? config.commandTimeout,
      undo: undo,
    );
    enqueue(command);
    return command.future;
  }

  static Object? _asItIs(Object? reply) => reply;

  /// Sends [command] behind those sent before; what goes wrong is its result.
  @internal
  void enqueue(RedisCommand<Object?> command) {
    if (_closed) {
      command.fail(
        const RedisConnectionException('Connection closed.'),
        StackTrace.current,
      );
      return;
    }
    if (_pending.length >= config.maxInFlight) {
      command.fail(
        RedisOverloadedException(
          '${_pending.length} commands are waiting on ${config.redacted}.',
        ),
        StackTrace.current,
      );
      return;
    }
    try {
      _out.add(command.args);
    } on Object catch (error, stack) {
      command.fail(error, stack);
      return;
    }
    final now = _clock.elapsedMicroseconds;
    command._sent = now;
    _pending.add(command);
    _unwritten++;
    _scheduleFlush();
    final limit = command._left;
    if (limit > 0) {
      final deadline = command._deadline = now + limit;
      if (_timer == null || deadline < _wakeAt) {
        _wake(deadline, now);
      }
    }
  }

  /// Writes [args] without waiting for a reply (`SUBSCRIBE` on a
  /// subscriber connection).
  void write(List<Object?> args) {
    if (!_closed) {
      _out.add(RedisArgs.of(args, atOnce: true));
      _scheduleFlush();
    }
  }

  // ---- writing ----

  /// So much is written without waiting for the event loop.
  static const int _batch = 64 * 1024;

  void _scheduleFlush() {
    if (_flushScheduled) {
      return;
    }
    _flushScheduled = true;
    // Replies are on their way when more commands wait than were just
    // added. Commands that come within a turn of the loop, from requests
    // that go on one after the other, then leave together: a write costs
    // more than all else a command does. The turn is over at once when
    // nothing else is to be done.
    if (_pending.length > _unwritten && _out.length - _ready < _batch) {
      _zone.createTimer(Duration.zero, _flush);
    } else {
      _zone.scheduleMicrotask(_flush);
    }
  }

  void _flush() {
    _flushScheduled = false;
    if (_closed) {
      return;
    }
    if (_unwritten > 0) {
      final now = _clock.elapsedMicroseconds;
      final first = _pending.length - _unwritten;
      if (now - _pending.elementAt(first)._sent > _late) {
        // This isolate was busy in between. Their time begins now: the server
        // has not heard of them yet.
        for (final command in _pending.skip(first)) {
          if (command._deadline != 0) {
            command._deadline = now + command._left;
          }
        }
      }
    }
    _ready = _out.length;
    _unwritten = 0;
    _writeReady();
  }

  /// Writes what is ready, as far as the socket takes it; the rest when it
  /// has room.
  void _writeReady() {
    while (_taken < _ready) {
      final written = _socket.write(_out.bytes, _taken, _ready - _taken);
      if (written == 0) {
        _socket.writeEventsEnabled = true;
        break;
      }
      _taken += written;
    }
    // What is left moves to the front only when it is the smaller part: TLS
    // takes 8 KB at a time, of a value of any size.
    if (_taken > 0 && _taken * 2 >= _out.length) {
      _out.discard(_taken);
      _ready -= _taken;
      _taken = 0;
    }
    if (_ready == _taken && _undoing != null) {
      // The undo commands are out: this side has no more to say.
      _socket.shutdown(SocketDirection.send);
    }
  }

  // ---- reading ----

  void _onEvent(RawSocketEvent event) {
    switch (event) {
      case RawSocketEvent.read:
        final chunk = _socket.read();
        if (chunk == null || _undoing != null) {
          return;
        }
        try {
          _decoder.add(chunk);
        } on FormatException catch (error) {
          _ended('Malformed reply: ${error.message}');
        }
      case RawSocketEvent.write:
        if (_ready > _taken) {
          _writeReady();
        }
      case RawSocketEvent.readClosed:
      case RawSocketEvent.closed:
        _ended('Connection closed.');
    }
  }

  /// The server closed the connection, it failed, or its replies cannot be
  /// read: this side is closed too, or its socket keeps the process alive
  /// after the client has opened another one (#622). What waited has failed
  /// by then, so [close] has no undo to write.
  void _ended(String message) {
    if (_undoing case final undoing?) {
      if (!undoing.isCompleted) {
        undoing.complete();
      }
      return;
    }
    _fail(RedisConnectionException(message));
    unawaited(close());
  }

  void _onValue(Object? value) {
    // A subscriber connection only receives messages (commands go out with
    // [write]); a RESP3 push is never a reply either.
    if (subscriber || value is RespPush) {
      // The refusal of a SUBSCRIBE is handed on as the one item of a message.
      final items = switch (value) {
        RespPush() => value.items,
        RespError() => <Object?>[value],
        _ => value,
      };
      if (items is List<Object?>) {
        onMessage?.call(items);
      }
      return;
    }
    if (_pending.isEmpty) {
      return;
    }
    final command = _pending.removeFirst();
    if (value is RespError) {
      final error = RedisUnavailableException.ofReply(value.message);
      if (command.refused?.call(this, command, error) ?? false) {
        return;
      }
      command.fail(error);
    } else {
      command.answer(value);
    }
  }

  // ---- timeouts ----

  /// One timer for all commands: set for the first deadline when a command
  /// needs it, and looked at again only when it fires, so a command that is
  /// answered in time costs none.
  Timer? _timer;

  /// When [_timer] fires, on [_clock].
  int _wakeAt = 0;

  void _wake(int deadline, int now) {
    _timer?.cancel();
    _wakeAt = deadline;
    // Timers count in whole milliseconds, and may fire within the last one.
    final wait = deadline - now + 999;
    _timer = _zone.createTimer(
      Duration(microseconds: wait < 1000 ? 1000 : wait),
      _expire,
    );
  }

  /// Gives the connection up when a command has waited too long.
  void _expire() {
    _timer = null;
    if (_closed) {
      return;
    }
    if (_flushScheduled) {
      _flush();
    }
    final now = _clock.elapsedMicroseconds;
    var next = 0;
    var expired = false;
    for (final command in _pending) {
      final deadline = command._deadline;
      if (deadline == 0) {
        continue;
      }
      if (deadline <= now) {
        expired = true;
      } else if (next == 0 || deadline < next) {
        next = deadline;
      }
    }
    if (!expired) {
      _looked = false;
      if (next != 0) {
        _wake(next, now);
      }
      return;
    }
    if (now - _wakeAt > _late && !_looked) {
      // This isolate was busy, and what the server answered meanwhile waits
      // to be read: that comes first.
      _looked = true;
      _wakeAt = now;
      _timer = _zone.createTimer(
        config.tls ? _decrypting : Duration.zero,
        _expire,
      );
      return;
    }
    for (final command in _pending) {
      if (command._deadline != 0 && command._deadline <= now) {
        command._failure = RedisConnectionException(
          '${command.args.first} timed out after '
          '${command.limit.inMilliseconds}ms.',
        );
      }
    }
    // The replies after these could no longer be matched.
    unawaited(close());
  }

  /// A timer that fires so many microseconds late found the isolate busy.
  static const int _late = 5000;

  /// What TLS gets to hand over what has arrived: it decrypts on another
  /// thread, and tells of it some turns of the event loop later.
  static const Duration _decrypting = Duration(milliseconds: 20);
  bool _looked = false;

  // ---- the end ----

  void _fail(RedisConnectionException error) {
    _closed = true;
    _timer?.cancel();
    _timer = null;
    while (_pending.isNotEmpty) {
      final command = _pending.removeFirst();
      command.fail(command._failure ?? error);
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
    // What was not written yet is not written any more.
    _out.truncate(_ready);
    // The written commands still waiting: the server may run them after
    // this side has given up. (None when the server closed the connection:
    // they have failed already.)
    var written = _pending.length - _unwritten;
    for (final command in _pending) {
      if (written-- <= 0) {
        break;
      }
      if (command.undo case final build?) {
        try {
          final waited = _clock.elapsedMicroseconds - command._sent;
          _out.add(
            RedisArgs.of(build(Duration(microseconds: waited)), atOnce: true),
          );
        } on Object {
          // No command to undo with: the connection is closed all the
          // same.
        }
      }
    }
    final undoes = _out.length > _ready;
    _fail(const RedisConnectionException('Connection closed.'));
    if (undoes) {
      // The undo commands go out, then this side says it has finished
      // writing. What the server still sends is read and dropped until it
      // closes its side: a socket destroyed with replies it has not read
      // resets the connection, and a reset can take the bytes on their way
      // to the server with it.
      final undoing = _undoing = Completer<void>();
      _ready = _out.length;
      try {
        _writeReady();
      } on Object {
        // The socket takes no more bytes: nothing to undo with.
        _ended('');
      }
      await undoing.future.timeout(undoCloseTimeout, onTimeout: () {});
    }
    unawaited(_subscription.cancel());
    unawaited(_socket.close().then<void>((_) {}, onError: (Object _) {}));
  }

  /// Completes when the server has closed its side, or the socket has
  /// failed, after [close] wrote undo commands; null before that.
  Completer<void>? _undoing;

  /// How long [close] waits for the server to close its side after the
  /// undo commands of the commands that were waiting ([send]) went out.
  static const Duration undoCloseTimeout = Duration(seconds: 1);

  bool _destroyed = false;

  /// Measures how long a command has waited ([RedisCommand]).
  static final Stopwatch _clock = Stopwatch()..start();
}

/// The command to send behind one that got no reply before its connection
/// was given up ([RedisConnection.send]), from how long that command has
/// [waited] since it was sent.
typedef RedisUndo = List<Object?> Function(Duration waited);

/// Told that the server has refused [command] on [connection] with [error]:
/// whether it is taken over, to be sent again ([RedisConnection.enqueue]) or
/// ended ([RedisCommand.fail], [RedisCommand.answer]).
@internal
typedef RedisRefused = bool Function(
  RedisConnection connection,
  RedisCommand<Object?> command,
  RedisCommandException error,
);

/// A command on its way to its reply ([RedisConnection.enqueue]).
@internal
final class RedisCommand<T> {
  /// The command [args], whose result is what [read] makes of the reply.
  RedisCommand(
    this.args,
    this._read, {
    required this.limit,
    this.waited = Duration.zero,
    this.undo,
    this.refused,
  });

  /// What is sent. Each time it is sent again it is what this holds then.
  final RedisArgs args;

  /// Makes the result of the reply, as soon as that is read and in the zone
  /// of the connection: it must not ask for the current request.
  final T Function(Object? reply) _read;

  final Completer<T> _reply = Completer<T>();

  /// The result, or why there is none.
  Future<T> get future => _reply.future;

  /// How long the reply may take; zero is without limit.
  final Duration limit;

  /// How much of [limit] was over before it came to its connection.
  final Duration waited;

  /// What is left of [limit], in microseconds; 0 is without limit.
  int get _left => limit == Duration.zero
      ? 0
      : max(1, limit.inMicroseconds - waited.inMicroseconds);

  /// Gives what is sent behind the command when the connection is given
  /// up first.
  final RedisUndo? undo;

  /// Asked about an error reply before it is the result.
  RedisRefused? refused;

  /// When the command was sent and when its time is up (0: never), on
  /// [RedisConnection._clock].
  int _sent = 0;
  int _deadline = 0;

  /// The command's own error when the connection is given up for it.
  RedisConnectionException? _failure;

  /// Ends the command with [reply].
  void answer(Object? reply) {
    final T result;
    try {
      result = _read(reply);
    } on Object catch (error, stack) {
      _reply.completeError(error, stack);
      return;
    }
    _reply.complete(result);
  }

  /// Ends the command with [error].
  void fail(Object error, [StackTrace? stack]) =>
      _reply.completeError(error, stack);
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
