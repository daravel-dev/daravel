import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:meta/meta.dart' show visibleForTesting;
import 'package:postgres/postgres.dart' as pg;

import '../../foundation/cancellation.dart';
import '../body_ends.dart';
import '../column_rows.dart';
import '../postgres_driver.dart' show PostgresDriver;
import '../postgres_infinity.dart';
import '../query_executor.dart' show SqlDialect;
import '../query/sql_effect.dart';
import '../query/transaction_effect.dart';
import '../result_buffer.dart';
import '../row_buffer.dart';
import '../transaction_level.dart';
import 'pg_alarm.dart';
import 'pg_auth.dart';
import 'pg_client.dart';
import 'pg_errors.dart';
import 'pg_kept_types.dart';
import 'pg_login.dart';
import 'pg_plain_write.dart';
import 'pg_session_state.dart';
import 'pg_shared_reads.dart';
import 'pg_statement.dart';
import 'pg_transport.dart';
import 'pg_unsent.dart';
import 'pg_writer.dart';

/// What a call wants of the reply.
///
/// [cells]: rows for `ColumnSelect.selectColumns`.
enum _Want { rows, cells, value, count, nothing }

/// One statement on its way: queued, sent, or being answered.
abstract final class _Call<T> {
  _Call(
    this.statement,
    this.parameters,
    this.deadline,
    this.transaction, {
    bool simple = false,
    bool cancellable = true,
  }) : _flags = _isFirst | (simple ? _simple : 0) | (cancellable ? _able : 0);

  // One word for all that is yes or no: with one for each, a call is too large
  // for the short way to make an object, and takes one into the runtime that
  // costs over a thousand instructions.
  int _flags;
  static const int _frozen = 1 << 0;
  static const int _simple = 1 << 1;
  static const int _able = 1 << 2;
  static const int _cancelled = 1 << 3;
  static const int _cancelSent = 1 << 4;
  static const int _answered = 1 << 5;
  static const int _isFirst = 1 << 6;
  static const int _dropped = 1 << 7;
  static const int _parses = 1 << 8;
  static const int _named = 1 << 9;
  static const int _reused = 1 << 10;
  static const int _opens = 1 << 11;
  static const int _parsed = 1 << 12;
  static const int _bound = 1 << 13;
  static const int _described = 1 << 14;
  static const int _asks = 1 << 15;
  static const int _hasValue = 1 << 16;
  static const int _hasCaller = 1 << 17;
  static const int _isOwn = 1 << 18;
  static const int _hasForgotten = 1 << 19;
  static const int _empty = 1 << 20;

  bool _is(int flag) => _flags & flag != 0;

  void _set(int flag, bool value) =>
      _flags = value ? _flags | flag : _flags & ~flag;

  final PgStatement statement;

  /// Its values: the list of its caller, for one that is written within its
  /// call, and else what that held then ([PgWriter.frozen]).
  List<Object?> parameters;

  bool get isFrozen => _is(_frozen);
  set isFrozen(bool value) => _set(_frozen, value);

  /// Makes [parameters] its own; [values] are what they are sent as, if that is
  /// known.
  List<Object?> freeze([List<Object?>? values]) {
    if (!isFrozen) {
      parameters = PgWriter.frozen(parameters, values);
      isFrozen = true;
    }
    return parameters;
  }

  // Of its class, and no field: with one more it is over 240 bytes, which is
  // too large (see [_flags]).
  _Want get want;

  /// The work it belongs to, for one that shares its connection: cancelled
  /// before it is sent, it is not.
  CancellationToken? caller;

  /// For one outside the transactions of its connection, where to ask whether
  /// the `DB.transaction` on another connection it belongs to was given up:
  /// it may be sent from another zone, and then it is not.
  Zone? asker;

  /// When it is cancelled ([pgNow]).
  int deadline;

  /// The work whose time [deadline] is, and when the statement is cancelled at
  /// the latest, whatever that work has left.
  CancellationToken? work;
  int latest = never;

  /// Whether the time is not up at [now] after all: the work has ended in time
  /// meanwhile, and what it left behind runs on as any statement does.
  bool hasMoreTime(int now) {
    final work = this.work;
    if (work == null || work.isCancelled || cancelled) {
      return false;
    }
    final left = work.remaining;
    deadline = left == null ? latest : min(latest, now + left.inMicroseconds);
    return deadline > now;
  }

  final _WireTransaction? transaction;

  /// Whether it goes out with the simple protocol.
  bool get simple => _is(_simple);

  /// Whether the server is asked to cancel it past [deadline]; else the
  /// connection ends.
  bool get cancellable => _is(_able);

  /// Whether it is one of the body of a transaction, or goes in front of one,
  /// and not the COMMIT or ROLLBACK of the connection itself.
  bool get isOfBody => transaction != null && cancellable;

  /// Whether `DB.transaction` itself sets, releases or goes back to a savepoint
  /// with it. The text does not say so: that of the application may have the
  /// same.
  bool get isOwn => _is(_isOwn);
  set isOwn(bool value) => _set(_isOwn, value);

  TransactionEffect get effect =>
      simple ? statement.effectAsScript : statement.effect;

  // Completes as the last thing done with a reply, so nothing it wakes can
  // come between two messages of one.
  final Completer<T> done = Completer<T>.sync();

  /// What its caller gets, once the reply is read without an error.
  T get result;

  /// Completes with [done], never with an error, for others than its caller:
  /// an error does not reach a listener in another error zone, who would wait
  /// for ever.
  Future<void> get over => (_over ??= Completer<void>.sync()).future;
  Completer<void>? _over;

  bool get cancelled => _is(_cancelled);
  set cancelled(bool value) => _set(_cancelled, value);

  /// Whether the server was sent that cancel.
  bool get cancelSent => _is(_cancelSent);
  set cancelSent(bool value) => _set(_cancelSent, value);

  /// Whether the server is done with it.
  bool get answered => _is(_answered);
  set answered(bool value) => _set(_answered, value);

  /// The size of its rows, and, while reads may share connections, when the
  /// server could begin with it, and whether the way there is still to come.
  int size = 0;
  int begun = 0;
  bool get isFirst => _is(_isFirst);
  set isFirst(bool value) => _set(_isFirst, value);

  // Of a read that shares its connection ([_Reads]) only:

  /// Whether its caller was told that its time is up. Its answer still comes,
  /// and nobody gets it.
  bool get isDropped => _is(_dropped);
  set isDropped(bool value) => _set(_dropped, value);

  /// Its number on the line, how many statements and portals are closed in
  /// front of it, whether it is parsed and described, and how far its answer is
  /// ([PgWireConnection._follow]).
  int number = -1;
  int closes = 0;
  bool get parses => _is(_parses);
  set parses(bool value) => _set(_parses, value);
  int step = 0;

  /// Whether the statement is one the connection keeps by name, and whether
  /// it was there before this call.
  bool get named => _is(_named);
  set named(bool value) => _set(_named, value);
  bool get reused => _is(_reused);
  set reused(bool value) => _set(_reused, value);

  /// The statements that go in front of its own and have not been completed
  /// yet: those its transaction owed ([_WireTransaction.owed]), or outside of
  /// one what [PgPlainWrite.front] gave.
  List<PgStatement> paying = const <PgStatement>[];

  /// Whether the BEGIN of its transaction goes with it.
  bool get opens => _is(_opens);
  set opens(bool value) => _set(_opens, value);

  /// Whether the server has said once that it no longer has what goes in front
  /// of it.
  bool get hasForgotten => _is(_hasForgotten);
  set hasForgotten(bool value) => _set(_hasForgotten, value);

  /// The call that pays in front of this one, which goes out alone.
  _Call<Object?>? payer;

  /// Whether the server has parsed its statement for this call.
  bool get parsed => _is(_parsed);
  set parsed(bool value) => _set(_parsed, value);

  /// Whether the server has bound it: from then on it may have done its work.
  bool get bound => _is(_bound);
  set bound(bool value) => _set(_bound, value);

  /// Whether what the server describes now is the statement, which it does
  /// before it binds one that it prepares by name: only its [types] count.
  bool get isStatementDescribed => named && parses && !bound;

  /// Whether the server has said which columns it gives.
  bool get described => _is(_described);
  set described(bool value) => _set(_described, value);

  /// Whether it runs without its name, to find out whether the kept statement
  /// was why its values were refused.
  bool get asks => _is(_asks);
  set asks(bool value) => _set(_asks, value);

  /// The [PgStatements.generation] in which it was sent.
  int generation = 0;

  Object? error;

  /// The types of its parameters, when it was prepared by name for this call.
  List<int>? types;
  PgColumns? columns;
  List<Map<String, Object?>>? rows;

  /// The rows of [_Want.cells]: [buffer], or [cells] once that is too big.
  RowBuffer? buffer;
  List<List<Object?>>? cells;
  Object? value;
  bool get hasValue => _is(_hasValue);
  set hasValue(bool value) => _set(_hasValue, value);
  int affected = 0;
  String tag = '';

  /// Whether it has no tag of its own: the server found nothing in it to run,
  /// or it only carries those it is [paying].
  bool get isEmpty => _is(_empty);
  set isEmpty(bool value) => _set(_empty, value);

  /// Whether it is the COMMIT of a transaction and the server has said that it
  /// is done: all is kept, though the word that it is ready never arrives.
  bool get hasCommitted => !cancellable && error == null && tag == 'COMMIT';

  /// Whether its caller has [done]'s future. One that fails before is told by
  /// another: an error of this one that nobody listens to yet is uncaught.
  bool get hasCaller => _is(_hasCaller);
  set hasCaller(bool value) => _set(_hasCaller, value);

  /// Tells the caller, and those of [over].
  void complete() {
    final error = this.error;
    if (!hasCaller) {
      // `_enter` tells it.
    } else if (error != null) {
      done.completeError(error, StackTrace.empty);
    } else {
      done.complete(result);
    }
    _over?.complete();
  }
}

/// The rows as maps.
final class _RowsCall extends _Call<List<Map<String, Object?>>> {
  _RowsCall(
    super.statement,
    super.parameters,
    super.deadline,
    super.transaction,
  );

  @override
  _Want get want => _Want.rows;

  @override
  List<Map<String, Object?>> get result => rows ?? <Map<String, Object?>>[];
}

/// The rows as `ColumnSelect.selectColumns` gives them.
final class _CellsCall extends _Call<List<Map<String, Object?>>> {
  _CellsCall(
    super.statement,
    super.parameters,
    super.deadline,
    super.transaction,
  );

  @override
  _Want get want => _Want.cells;

  @override
  List<Map<String, Object?>> get result {
    final table = columns?.table;
    if (table == null) {
      return rows ?? <Map<String, Object?>>[];
    }
    return switch (cells) {
      final cells? => ColumnRows.of(table, cells),
      null => (buffer ?? RowBuffer(statement.size)).result(table),
    };
  }
}

/// The first value of the first row.
final class _ValueCall extends _Call<Object?> {
  _ValueCall(
    super.statement,
    super.parameters,
    super.deadline,
    super.transaction,
  );

  @override
  _Want get want => _Want.value;

  @override
  Object? get result => value;
}

/// The number of rows the command tag names.
final class _CountCall extends _Call<int> {
  _CountCall(
    super.statement,
    super.parameters,
    super.deadline,
    super.transaction,
  );

  @override
  _Want get want => _Want.count;

  /// One of `DB.transaction` itself.
  factory _CountCall.own(
    PgStatement statement,
    List<Object?> parameters,
    int deadline,
    _WireTransaction? transaction,
  ) => _CountCall(statement, parameters, deadline, transaction)..isOwn = true;

  @override
  int get result => affected;
}

/// A script in the simple protocol: the tag of its last statement.
final class _ScriptCall extends _Call<String> {
  _ScriptCall(
    PgStatement statement,
    int deadline,
    _WireTransaction? transaction, {
    super.cancellable,
  }) : super(statement, const <Object?>[], deadline, transaction, simple: true);

  @override
  _Want get want => _Want.nothing;

  @override
  String get result => tag;
}

/// A connection to PostgreSQL that serves the ordinary queries of the driver:
/// one statement at a time, its messages in one write, its reply read in one
/// pass where the socket put it.
///
/// `LISTEN`, the advisory locks and COPY are not for it: those stay with
/// `package:postgres`, whose rules for transactions, cancelling and ending it
/// follows.
final class PgWireConnection implements PgConnection {
  /// A connection as [_settings] says, which [connect] opens.
  PgWireConnection(this._settings, this._statements);

  final PgSettings _settings;
  final PgStatements _statements;

  /// Shared, for a batch is written without a pause.
  static final PgWriter _shared = PgWriter();

  /// Whether a batch is being written into [_shared]. The code of a value (its
  /// `toJson`) runs meanwhile, and may ask another connection for something.
  static bool _isWriting = false;

  static PgWriter get _writer => (_isWriting ? PgWriter() : _shared)..clear();

  static final pg.CodecContext _codecs = pg.CodecContext.withDefaults(
    typeRegistry: postgresTypes,
  );

  RawSocket? _socket;

  /// What waits for the socket; null when nothing does.
  PgUnsent? _unsent;

  // What has arrived and is not read: `_bytes[_at.._end)`.
  Uint8List _bytes = Uint8List(0);
  ByteData _data = ByteData(0);
  int _at = 0;
  int _end = 0;

  PgLogin? _login;
  Completer<void>? _loggingIn;

  /// The longest message a server may send before it has let the client in.
  static const int _maxLoginMessage = 64 * 1024;

  /// The process id and the secret for a CancelRequest, as they came.
  Uint8List? _cancelKey;

  bool _isClosed = false;

  /// Whether the other side has ended it, and only the rest is read.
  bool _hasEnded = false;
  Object? _closeError;
  final Completer<void> _closed = Completer<void>();

  /// Fails with what ended the connection while it opens.
  final Completer<void> _ended = Completer<void>();

  /// `I`, `T` or `E`, of the last ReadyForQuery.
  int _status = _idle;
  static const int _idle = 0x49, _failed = 0x45, _inTransaction = 0x54;

  _Call<Object?>? _active;
  final ListQueue<_Call<Object?>> _queue = ListQueue<_Call<Object?>>();
  _WireTransaction? _transaction;
  Future<void>? _cancelling;

  /// Set while several reads use the connection at once.
  _Reads? _reads;

  final SessionStateTracker _session = SessionStateTracker();

  /// The statements this connection keeps on the server, by their text, as
  /// their names are: the pool may forget a [PgStatement] and make another one
  /// for the same text.
  final Map<String, _Kept> _prepared = <String, _Kept>{};

  /// The statements that reads on their way prepare by name.
  final Set<String> _preparing = <String>{};

  /// The names of statements that the server may have and [_prepared] does
  /// not: closed with the next batch.
  final Set<String> _leftOver = <String>{};

  /// The runs of a statement, on any connection of the pool, before it is
  /// prepared by name: one that comes once is not worth it.
  static const int _usesBefore = 2;
  bool _isDirect = false;

  late final PgAlarm _alarm = PgAlarm(_deadlinePassed);

  /// The size of the buffer what arrives is read from.
  @visibleForTesting
  int get room => _bytes.length;

  /// How long it has been in use, in microseconds.
  int used = 0;

  /// Statements run so far.
  int queries = 0;

  /// When it was opened ([pgNow]).
  int openedAt = 0;

  /// Whether a statement may have left something in the session that the next
  /// user of the connection must not find.
  bool get isDirty => _session.isDirty;

  /// Whether a cancel that was sent may still hit a later statement: whoever
  /// has the connection may go on, but it goes to nobody else.
  bool isSpent = false;

  /// Whether a statement of this connection may be stopped by a cancel for
  /// others ([_cancel]), and how many of these the server has not said it
  /// passed on. It is spent then, so this ends with its use.
  bool _mayBeStopped = false;
  int _underWay = 0;

  /// How many cancels for others may still come here, and hit what runs then.
  int get cancelsUnderWay => _underWay;

  /// While nothing is sent, because the cancel of a statement that has its
  /// answer is on its way, and would hit the next one.
  Future<void>? _blocked;

  /// Whether it may hold an advisory lock of the session.
  bool get mayHoldLocks => _session.mayHoldLocks;

  /// Whether a statement is running or waiting to.
  bool get isBusy =>
      _active != null ||
      _queue.isNotEmpty ||
      (_reads?.waiting.isNotEmpty ?? false);

  @override
  bool get isOpen => !_isClosed && !_hasEnded;

  @override
  Future<void> get closed => _closed.future;

  @override
  bool get isIdle => _status == _idle;

  /// Whether the server has said that the last transaction is open.
  bool _hasBegun = false;

  @override
  bool get mayHaveSaved => _hasEndedTransaction || _isInDoubt;

  @override
  bool get hasEndedTransaction =>
      _hasEndedTransaction || _isInDoubt && _isOfCommit;

  /// Whether a statement of its body has ended the transaction, also when
  /// another one is open by now.
  bool _hasEndedTransaction = false;

  /// Whether a statement that may commit was sent, and the server has not said
  /// yet what became of it; and whether its text says that it commits.
  bool _isInDoubt = false;
  bool _isOfCommit = false;

  /// What the server answered to the statements of the body that end it.
  @override
  final BodyEnds ends = BodyEnds(SqlDialect.postgres);

  /// How many statements of the script that runs have been answered, and what
  /// its text says of them, once that is asked.
  int _scriptAt = 0;
  EndSteps? _steps;

  // --- Opening ------------------------------------------------------------

  /// Connects, logs in and prepares the session, within the connect timeout,
  /// or until [deadline]. [close] with `force` ends it early.
  Future<void> connect({int? deadline}) async {
    openedAt = pgNow();
    final timer = Zone.root.createTimer(
      deadline == null
          ? _settings.connectTimeout
          // Not less than is left: a timer counts whole milliseconds.
          : Duration(microseconds: deadline - openedAt + 999),
      () => _shut(
        _socket == null
            ? SocketException(
                'Connection timed out, host: ${_settings.endpoint.host}, '
                'port: ${_settings.endpoint.port}',
              )
            : TimeoutException(pgConnectTimeout, _settings.connectTimeout),
      ),
    );
    final loggedIn = _loggingIn = Completer<void>();
    // Its error is told below, or by whoever waits.
    loggedIn.future.ignore();
    try {
      // The socket belongs to the connection, not to the request that
      // happens to need it.
      Zone.root.run(() => unawaited(_dial(loggedIn)));
      await loggedIn.future;
      _loggingIn = null;
      _login = null;
      // It may wait for something else than this connection, which then ends
      // without a word to it.
      await Future.any([_settings.onOpen(this), _ended.future]);
      _session.clear();
    } catch (error) {
      _shut(error);
      rethrow;
    } finally {
      timer.cancel();
    }
  }

  Future<void> _dial(Completer<void> loggedIn) async {
    try {
      final socket = await _open((raw) {
        if (_isClosed) {
          unawaited(closePgSocket(raw));
          throw StateError('Closed while it connected.');
        }
        _socket = raw;
      });
      _socket = socket;
      if (_isClosed) {
        unawaited(closePgSocket(socket));
        return;
      }
      socket.writeEventsEnabled = false;
      socket.listen(_event, onError: _gone, onDone: _gone);
      final endpoint = _settings.endpoint;
      _login = PgLogin(
        username: endpoint.username ?? '',
        password: endpoint.password,
        policy: PgAuthPolicy.of(
          endpoint,
          _settings.sslMode,
          _settings.requireAuth,
        ),
      );
      _flush(
        _writer..startup({
          'client_encoding': 'UTF8',
          'database': endpoint.database,
          'TimeZone': 'UTC',
          'user': ?endpoint.username,
          'application_name': _settings.applicationName,
        }),
      );
    } catch (error, stack) {
      if (!loggedIn.isCompleted) {
        loggedIn.completeError(error, stack);
      }
      _shut(error);
    }
  }

  Future<RawSocket> _open(void Function(RawSocket raw) opened) => openPgSocket(
    _settings.endpoint,
    sslMode: _settings.sslMode,
    securityContext: _settings.securityContext,
    timeout: _settings.connectTimeout,
    opened: opened,
  );

  /// A message before the session is open.
  void _loginMessage(int type, int start, int end) {
    switch (type) {
      case 0x52: // R, Authentication
        switch (_login!.answer(_bytes, start, end)) {
          case null:
            break;
          case final Uint8List answer:
            _sendPassword(answer);
          case final Future<Uint8List> answer:
            unawaited(
              answer.then(_sendPassword, onError: (Object e) => _shut(e)),
            );
        }
      case 0x4B: // K, BackendKeyData
        if (end - start < 8) {
          throw const FormatException(
            'A key for cancelling that is too short.',
          );
        }
        _cancelKey = Uint8List.fromList(
          Uint8List.sublistView(_bytes, start, end),
        );
      case 0x5A: // Z, ReadyForQuery
        if (!_login!.isDone) {
          throw const FormatException('It is ready without a login.');
        }
        _loggingIn!.complete();
      case 0x45: // E, ErrorResponse
        _shut(PgServerError.read(_bytes, start, end));
      case 0x53 || 0x4E || 0x76: // S, N, v: settings, notices, the version
        break;
      default:
        throw FormatException('Message $type during the login.');
    }
  }

  void _sendPassword(Uint8List answer) {
    if (_isClosed) {
      return;
    }
    _flush(_writer..password(answer));
  }

  // --- The socket ---------------------------------------------------------

  void _event(RawSocketEvent event) {
    switch (event) {
      case RawSocketEvent.read:
        final data = _socket?.read();
        if (data != null) {
          _arrived(data);
        }
      case RawSocketEvent.write:
        if (_unsent case final waiting?) {
          _writeMore(waiting);
        }
      case RawSocketEvent.readClosed:
      case RawSocketEvent.closed:
        _gone();
    }
  }

  /// The other side has ended the connection, or reset it.
  ///
  /// A server process that ends while something it was sent waits unread, as
  /// with reads that share the connection, makes its system reset it. The
  /// socket is closed after this, with what is not read by then.
  void _gone([Object? error]) {
    final isReading = _hasEnded;
    _hasEnded = true;
    final socket = _socket;
    // Why may still be waiting to be read.
    while (!_isClosed && !isReading) {
      final Uint8List? data;
      try {
        // With a length: without one, it asserts that a read event has come,
        // and a write that failed may be what tells of the reset.
        data = socket?.read(64 * 1024);
      } on SocketException {
        break; // TLS has given out all it had.
      }
      if (data == null || data.isEmpty) {
        break;
      }
      _arrived(data);
    }
    error ??= pgSocketError(socket);
    _shut(
      pg.PgException(
        error == null
            ? 'The underlying socket to Postgres has been closed unexpectedly.'
            : 'Socket error: $error',
      ),
    );
  }

  void _flush(PgWriter writer) => _write(writer.written);

  /// Sends [bytes], which the caller may use again.
  void _write(Uint8List bytes) {
    final waiting = _unsent;
    if (waiting != null) {
      waiting.add(bytes);
      return;
    }
    final socket = _socket;
    if (socket == null || _isClosed) {
      return;
    }
    final sent = socket.write(bytes, 0, bytes.length);
    if (sent < bytes.length && !_isClosed) {
      _unsent = PgUnsent()..add(bytes, sent);
      socket.writeEventsEnabled = true;
    }
  }

  /// The socket has room again.
  void _writeMore(PgUnsent waiting) {
    final socket = _socket!;
    if (waiting.sendTo(socket)) {
      _unsent = null;
    } else if (!_isClosed) {
      socket.writeEventsEnabled = true;
    }
  }

  void _arrived(Uint8List chunk) {
    if (_at == _end) {
      // The usual case: nothing left over, so the chunk is read where it is.
      _bytes = chunk;
      _data = ByteData.sublistView(chunk);
      _at = 0;
      _end = chunk.length;
    } else {
      final left = _end - _at;
      final needed = left + chunk.length;
      if (_bytes.length - _end < chunk.length) {
        // Room for the whole message when it says how long it is, but never
        // more than twice what has come: the length is only a claim.
        var size = needed;
        if (left >= 5) {
          final whole = 1 + _data.getInt32(_at + 1);
          size = whole <= needed ? needed : min(whole, 2 * needed);
        }
        final joined = Uint8List(size)..setRange(0, left, _bytes, _at);
        _bytes = joined;
        _data = ByteData.sublistView(joined);
        _at = 0;
        _end = left;
      }
      _bytes.setRange(_end, _end + chunk.length, chunk);
      _end += chunk.length;
    }
    _isReading = true;
    try {
      _read();
    } on _Broken catch (error) {
      _shut(error.reason);
    } on pg.PgException catch (error) {
      _shut(error);
    } catch (error) {
      _shut(
        isPoolerWithin(_bytes, _from, _end)
            ? lostByPooler('its error stands in the middle of an answer')
            : _unreadable(error),
      );
    } finally {
      _isReading = false;
    }
    if (_reads case final reads?) {
      _tellReads(reads);
      return;
    }
    if (_answered case final call?) {
      _answered = null;
      _next();
      call.complete();
    }
  }

  /// All that wait on this connection are told, so it says nothing of what was
  /// read: that may be the answer of another. A [FormatException] shows its
  /// source.
  static pg.PgException _unreadable(Object error) => pg.PgException(
    'The server sent something that is not the PostgreSQL protocol, and the '
    'connection was closed: '
    '${error is FormatException ? error.message : error.runtimeType}',
    severity: pg.Severity.fatal,
  );

  /// Where the message before the one being read begins, or that one itself.
  /// The words of a pooler may have filled up the last of a cut answer, and go
  /// on behind it; what is before that is of others, or was read rightly.
  int _from = 0;

  /// Reads the messages that are complete.
  void _read() {
    var before = _at;
    while (!_isClosed && _end - _at >= 5) {
      _from = before;
      before = _at;
      final length = _data.getInt32(_at + 1);
      if (length < 4 || _loggingIn != null && length > _maxLoginMessage) {
        throw FormatException('A message of $length bytes.');
      }
      final next = _at + 1 + length;
      if (next > _end) {
        return;
      }
      final type = _bytes[_at];
      final start = _at + 5;
      _at = next;
      if (_loggingIn case final waiting? when !waiting.isCompleted) {
        _loginMessage(type, start, next);
      } else {
        _message(type, start, next);
      }
    }
  }

  // --- Reading a reply ----------------------------------------------------

  void _message(int type, int start, int end) {
    final call = _active;
    // An error first says whether it ends the session: then it may come at any
    // time.
    if (_reads != null && call != null && type != 0x45) {
      _follow(call, type);
    }
    switch (type) {
      case 0x44: // D, DataRow
        _expected(call).size += end - start;
        _row(call!, start, end);
      case 0x32: // 2, BindComplete
        if (_expected(call).paying.isEmpty) {
          call!.bound = true;
        }
      case 0x31: // 1, ParseComplete
        if (_expected(call).paying.isEmpty) {
          call!.parsed = true;
        }
      case 0x33: // 3, CloseComplete
        _expected(call);
      case 0x74: // t, ParameterDescription
        _expected(call).types = _typesAt(start, end);
      case 0x54: // T, RowDescription
        if (!_expected(call).isStatementDescribed) {
          call!
            ..columns = _described(call, start, end)
            ..described = true;
        }
      case 0x6E: // n, NoData
        if (!_expected(call).isStatementDescribed) {
          call!
            ..columns = null
            ..described = true;
        }
      case 0x43: // C, CommandComplete
        _commandComplete(_expected(call), start, end);
      case 0x49: // I, EmptyQueryResponse
        _expected(call).isEmpty = true;
      case 0x5A: // Z, ReadyForQuery
        if (end - start != 1) {
          throw const FormatException('It is ready, but not how.');
        }
        _ready(_expected(call), _bytes[start]);
      case 0x45: // E, ErrorResponse
        final error = PgServerError.read(_bytes, start, end);
        final isInDoubt = isPoolerInDoubt(error);
        // Up to 1.12 a pooler hangs up after an ERROR too.
        if (call == null || isInDoubt || endsConnection(error)) {
          if (call != null &&
              call.transaction == null &&
              call.tag.isNotEmpty &&
              !call.statement.isRead) {
            // It was done when the server went, and may have been saved: that
            // word of the server is none about this statement.
            call.error ??= pg.PgException(
              'The underlying socket to Postgres has been closed unexpectedly '
              'behind a statement that was done: $error',
            );
          }
          _shut(isInDoubt ? lostByPooler(error) : error);
          return;
        }
        if (_reads != null) {
          _follow(call, type);
        }
        _session.failed(
          call.statement.hints,
          isFirst: !call.simple || _scriptAt == 0,
        );
        call.error ??= error;
        _transaction?.failure = error;
      case 0x4E || 0x53 || 0x41: // N, S, A: a notice, a setting, a message
        break;
      case 0x47 || 0x48 || 0x57: // G, H, W: a COPY has begun
        throw _Broken(
          pg.PgException('COPY is not supported; the connection was closed.'),
        );
      default:
        throw FormatException('Message $type.');
    }
  }

  static _Call<Object?> _expected(_Call<Object?>? call) =>
      call ?? (throw const FormatException('A reply to no statement.'));

  /// Reads a ParameterDescription.
  List<int> _typesAt(int start, int end) {
    if (end - start < 2 || end - start != 2 + 4 * _data.getUint16(start)) {
      throw const FormatException(
        'Parameters that are not as many as it says.',
      );
    }
    final types = List<int>.filled(_data.getUint16(start), 0);
    for (var i = 0; i < types.length; i++) {
      types[i] = _data.getUint32(start + 2 + 4 * i);
    }
    return types;
  }

  PgColumns _described(_Call<Object?> call, int start, int end) {
    final known = call.statement.columns;
    if (known != null && known.isSame(_data, start, end)) {
      return known;
    }
    final read = PgColumns.read(_bytes, start, end);
    if (!call.simple) {
      call.statement.columns = read;
    }
    return read;
  }

  void _row(_Call<Object?> call, int start, int end) {
    if (call.want.index > _Want.value.index || call.hasValue) {
      return;
    }
    final columns = call.columns;
    if (columns == null ||
        end - start < 2 ||
        _data.getUint16(start) != columns.kinds.length) {
      throw const FormatException('A row that is not as it was described.');
    }
    if (call.want == _Want.cells && call.cells == null) {
      if (columns.table case final table?) {
        final rows = call.buffer ??= RowBuffer(call.statement.size);
        if (rows.takes(end - start)) {
          _copyRow(call, columns, rows, start + 2, end);
          return;
        }
        call.cells = rows.lists(table);
      }
    }
    final kinds = columns.kinds;
    final names = columns.names;
    final bytes = _bytes;
    final data = _data;
    // A row after the first starts as a copy of it, in one block, and every
    // value is written over, so no hash table grows (#750).
    final first = call.rows?.first;
    final wantsValue = call.want == _Want.value;
    final cells = call.want == _Want.cells && columns.table != null
        ? List<Object?>.filled(kinds.length, null)
        : null;
    final Map<String, Object?> map = wantsValue || cells != null
        ? const {}
        : first == null
        ? <String, Object?>{}
        : Map<String, Object?>.of(first);
    var at = start + 2;
    for (var i = 0; i < kinds.length; i++) {
      if (at + 4 > end) {
        throw const FormatException('A row that ends too early.');
      }
      final length = data.getInt32(at);
      at += 4;
      Object? value;
      if (length >= 0) {
        final stop = at + length;
        final kind = kinds[i];
        if (stop > end) {
          throw const FormatException('A value that is longer than its row.');
        }
        if (kind == CellKind.boxed) {
          value = _decoded(call, columns.oids[i], at, stop);
        } else {
          final width = PgColumns.widthOf(kind);
          if (width != 0 && width != length) {
            throw FormatException('A value of $length bytes, not $width.');
          }
          value = readCell(kind, bytes, data, at, stop);
        }
        at = stop;
      } else if (length != -1) {
        throw FormatException('A value of $length bytes.');
      }
      if (wantsValue) {
        call
          ..value = value
          ..hasValue = true;
        return;
      }
      if (cells != null) {
        cells[i] = value;
      } else {
        map[names[i]] = value;
      }
    }
    if (at != end) {
      throw const FormatException('A row that is longer than its values.');
    }
    if (wantsValue) {
      return;
    }
    if (cells != null) {
      (call.cells ??= <List<Object?>>[]).add(cells);
      return;
    }
    (call.rows ??= <Map<String, Object?>>[]).add(map);
  }

  /// Copies the values of a row and notes where each is.
  void _copyRow(
    _Call<Object?> call,
    PgColumns columns,
    RowBuffer rows,
    int start,
    int end,
  ) {
    final kinds = columns.kinds;
    final data = _data;
    final cells = rows.roomFor(end - start, kinds.length);
    rows.bytes.setRange(rows.size, rows.size + end - start, _bytes, start);
    final move = rows.size - start;
    var cell = 2 * rows.length * kinds.length;
    var at = start;
    for (var i = 0; i < kinds.length; i++, cell += 2) {
      if (at + 4 > end) {
        throw const FormatException('A row that ends too early.');
      }
      final length = data.getInt32(at);
      at += 4;
      if (length < 0) {
        if (length != -1) {
          throw FormatException('A value of $length bytes.');
        }
        cells[cell] = -1;
        continue;
      }
      final stop = at + length;
      if (stop > end) {
        throw const FormatException('A value that is longer than its row.');
      }
      final kind = kinds[i];
      if (kind == CellKind.boxed) {
        cells[cell] = rows.boxed.length;
        rows.boxed.add(_decoded(call, columns.oids[i], at, stop));
      } else {
        final width = PgColumns.widthOf(kind);
        if (width != 0 && width != length) {
          throw FormatException('A value of $length bytes, not $width.');
        }
        cells[cell] = at + move;
        cells[cell + 1] = stop + move;
      }
      at = stop;
    }
    if (at != end) {
      throw const FormatException('A row that is longer than its values.');
    }
    rows
      ..size += end - start
      ..length += 1;
  }

  /// A value of a type that is not read in place.
  Object? _decoded(_Call<Object?> call, int oid, int start, int end) {
    final bytes = Uint8List.fromList(Uint8List.sublistView(_bytes, start, end));
    try {
      switch (oid) {
        case PgOid.inet:
        case PgOid.cidr:
        case PgOid.macaddr:
        case PgOid.macaddr8:
          return pgNetworkText(bytes, oid);
      }
      final value = postgresTypes.decode(
        pg.EncodedValue.binary(bytes, typeOid: oid),
        _codecs,
      );
      if (value is Future) {
        throw UnsupportedError('A codec that needs to wait.');
      }
      return value;
    } catch (error) {
      // The value is at fault, not the connection.
      call.error ??= pg.PgException('A value of type $oid: $error');
      return null;
    }
  }

  /// Whether the open transaction has changed a table, or has made one.
  bool _hasChangedTables = false;

  /// Whether it has made a temporary one, which only this connection sees.
  bool _hasMadeTemporary = false;

  /// Has what this connection keeps prepared again when it comes again.
  void _prepareAgain() {
    for (final kept in _prepared.values) {
      kept.generation = -1;
    }
  }

  void _commandComplete(_Call<Object?> call, int start, int end) {
    var stop = start;
    while (stop < end && _bytes[stop] != 0) {
      stop++;
    }
    final tag = String.fromCharCodes(_bytes, start, stop);
    if (call.paying case [final paid, ...final rest]) {
      call.paying = rest;
      if (call.transaction != null) {
        _session.commandComplete(tag, paid.hints);
      } else if (identical(paid, pgPlanAsUsual)) {
        _hasPlanAsUsual = true;
      } else {
        call
          ..hasValue = false
          ..statement.plainWrite!.checked(
            call.generation,
            isByKey: tag == 'SELECT 1',
          );
      }
      return;
    }
    // The digits at its end: `INSERT 0 3`, `SELECT 12`.
    var affected = 0;
    var unit = 1;
    for (var i = stop - 1; i >= start; i--) {
      final digit = _bytes[i] - 0x30;
      if (digit < 0 || digit > 9) {
        break;
      }
      affected += digit * unit;
      unit *= 10;
    }
    call
      ..affected += affected
      ..tag = tag;
    // Nearly all: with a number at its end, none of the tags below.
    final isOfRows =
        unit > 1 &&
        stop - start > 6 &&
        isOnlyRows(_data.getUint32(start), call.statement.hints);
    if (call.isOfBody && !isOfRows) {
      _noteTag(call, tag);
    }
    _scriptAt++;
    if (isOfRows) {
      // It has changed no table, and made none.
    } else if (tag == 'DISCARD ALL' || tag == 'DEALLOCATE ALL') {
      _prepared.clear();
      _leftOver.clear();
      _hasPlanAsUsual = false;
    } else if (call.statement.hints.makesTemporary(tag)) {
      // The server looks for the tables of a kept statement again when the
      // search path changes, but not when a temporary table comes to hide one.
      _prepareAgain();
      _hasMadeTemporary = true;
    } else if (tag.startsWith('ALTER') ||
        tag.startsWith('DROP') ||
        tag.startsWith('CREATE') ||
        tag.startsWith('SELECT') && call.statement.hints.into) {
      // A new table too: it hides one of a schema later in the search path.
      _statements.changed();
      _hasChangedTables = true;
    } else if (_hasChangedTables && (tag == 'COMMIT' || tag == 'ROLLBACK')) {
      // What was prepared since then saw them as they are not, here before a
      // rollback, also one to a savepoint, or elsewhere before the commit.
      _statements.changed();
    } else if (_hasMadeTemporary && (tag == 'COMMIT' || tag == 'ROLLBACK')) {
      // It may be gone, and what was prepared since then has its types.
      _prepareAgain();
    }
    if (call.transaction case final transaction?
        when !transaction.mayRename && call.statement.mayRename) {
      transaction.mayRename = true;
    }
    isOfRows
        ? _session.rowsComplete()
        : _session.commandComplete(tag, call.statement.hints);
  }

  /// Notes what the [tag] of a statement of the body says of its transaction:
  /// between two statements of a script no state tells it.
  void _noteTag(_Call<Object?> call, String tag) {
    switch (tag) {
      case 'COMMIT' || 'PREPARE TRANSACTION':
        _hasEndedTransaction = true;
        final step = _stepOf(call);
        if (ends.isOpen) {
          ends.ended(BodyEnd.saved, step?.name ?? tag);
        } // Else it did nothing, and the end before it stays the last.
        ends.isOpen = step?.kind == EndStepKind.savesAndBegins;
      case 'BEGIN' || 'START TRANSACTION':
        ends.isOpen = true;
      case 'ROLLBACK' || 'RELEASE':
        if (!call.isOwn) {
          // One of the application takes the savepoints set after its own
          // along.
          call.transaction!.mayHaveEnded = true;
        }
        if (tag == 'ROLLBACK' && call.effect != TransactionEffect.none) {
          _noteRollback(call);
        }
    }
  }

  /// Notes the tag of a `ROLLBACK`, which one to a savepoint and a `COMMIT` that
  /// was refused have as well.
  void _noteRollback(_Call<Object?> call) {
    final step = _stepOf(call);
    final isTo = _steps!.isRollbackTo(call.simple ? _scriptAt : 0);
    if (isTo ?? false) {
      return;
    }
    final isCommit =
        step?.kind == EndStepKind.saves ||
        step?.kind == EndStepKind.savesAndBegins;
    ends
      ..ended(
        isTo == null ? BodyEnd.unknown : BodyEnd.rolledBack,
        step?.name ?? 'ROLLBACK',
        isRefused: isCommit,
      )
      ..isOpen =
          step?.kind == EndStepKind.savesAndBegins ||
          step?.kind == EndStepKind.rollsBackAndBegins;
  }

  /// What the text says of the statement of [call] that was answered now.
  EndStep? _stepOf(_Call<Object?> call) => (_steps ??= SqlEffect.endSteps(
    call.statement.sql,
    SqlDialect.postgres,
    isScript: call.simple,
  )).at(call.simple ? _scriptAt : 0);

  void _ready(_Call<Object?> call, int status) {
    if (status != _idle && status != _inTransaction && status != _failed) {
      throw FormatException('It is ready in a state $status.');
    }
    if (status == _failed && _status != _failed && call.error == null) {
      // The `E` that begins the error of a pooler, for one.
      throw const FormatException('A transaction has failed without an error.');
    }
    if (call.error == null &&
        (call.cancellable
            ? call.paying.isNotEmpty || call.tag.isEmpty && !call.isEmpty
            : call.tag != 'COMMIT' && call.tag != 'ROLLBACK')) {
      // Ready, and not a word of what became of it: it may be done or not, and
      // the rows may not be all.
      throw _Broken(pg.PgException('$pgNoAnswer; the connection was closed.'));
    }
    _status = status;
    if (status == _idle) {
      _hasChangedTables = false;
      _hasMadeTemporary = false;
    }
    if (call.isOfBody) {
      if (status != _idle) {
        _hasBegun = true;
        // Every COMMIT in between has told its tag.
        _isInDoubt = false;
      } else if (_hasBegun || call.error == null) {
        _hasEndedTransaction = true;
        if (ends.isOpen) {
          // No tag has told it: a COMMIT that failed.
          ends.ended(BodyEnd.rolledBack, _stepOf(call)?.name);
        }
      }
      ends.isOpen = status != _idle;
    }
    call.answered = true;
    _session.readyForQuery(inTransaction: status != _idle);
    if (status == _inTransaction) {
      // Healthy, after a ROLLBACK TO SAVEPOINT for one.
      _transaction?.failure = null;
    }
    if (call.error != null &&
        (call.paying.isNotEmpty || (call.opens && status == _idle))) {
      if (call.transaction case final transaction?) {
        transaction.refused = call.error;
      } else if (_runsWithoutFront(call)) {
        return;
      }
    }
    if (call.named) {
      if (_preparing.isNotEmpty) {
        _preparing.remove(call.statement.sql);
      }
      if (call.error == null || call.described) {
        // Also when it failed as it ran: the server keeps it all the same. One
        // that was there before is known, unless a read sent after it has
        // closed it meanwhile.
        if (!call.reused) {
          call.statement.types = call.types;
          _prepared[call.statement.sql] = _Kept(
            call.statement.name,
            call.types ?? const <int>[],
            call.columns,
            call.generation,
          );
          // A read before it on the same line may have left it there.
          _leftOver.remove(call.statement.name);
        }
      } else if (!call.bound) {
        final code = _staleCode(call);
        final isValue = code != null && code.startsWith('22');
        // A value refused: by the type a parameter had when the statement was
        // prepared, or by the one it still has. Run once without a name, that
        // comes out, and only the first is the statement's fault. A transaction
        // cannot ask: the error has ended it.
        final asks = isValue && status == _idle;
        if ((!call.reused || code != null) && !asks) {
          _prepared.remove(call.statement.sql);
          if (call.reused || call.parsed) {
            _leftOver.add(call.statement.name);
          }
        }
        if (code != null && !isValue) {
          // Its table has changed, or the server no longer has it: then what
          // the other connections keep is old too. Not only `cached plan must
          // not change result type`: the types of its parameters are those
          // from when it was prepared.
          _statements.changed();
        }
        if (code != null && status == _idle) {
          // Nothing has run, so it is prepared again and runs now. Inside a
          // transaction the error has ended that, and is the caller's.
          call
            ..asks = asks
            ..error = null
            ..answered = false
            ..named = false
            ..reused = false;
          if (_reads case final reads?) {
            // Those behind it are with the server already.
            call
              ..closes = 0
              ..parses = false
              ..step = 0
              ..size = 0;
            reads.waiting.insert(0, call);
            _nextRead(reads);
            return;
          }
          if (_isSentAgain(call)) {
            return;
          }
        }
      }
    } else if (call.asks && call.error == null) {
      _statements.changed();
    }
    final cancelling = _cancelling;
    _cancelling = null;
    if (cancelling != null && call.cancelSent) {
      // The cancel may still be on its way, also when the server stopped it: a
      // `statement_timeout` and an administrator give the same 57014. What
      // follows waits until the server has passed it on.
      if (_isStopped(call)) {
        unawaited(
          cancelling.whenComplete(() {
            if (identical(_active, call)) {
              _finished(call);
            }
          }),
        );
        return;
      }
      // An answer does not wait for it, so nobody else gets this connection.
      isSpent = true;
      _blocked = cancelling.whenComplete(() {
        _blocked = null;
        _next();
      });
    }
    _finished(call);
  }

  /// Sends [call], of which nothing has run, once more, unless its time is up
  /// or nobody asks for it any more: then that is its answer.
  bool _isSentAgain(_Call<Object?> call) {
    try {
      if (_isLate(call)) {
        // The answer was read before [_alarm] could ring.
        throw TimeoutException('Query timed out.');
      }
      call.asker?.run(TransactionLevel.throwIfGivenUp);
    } catch (error) {
      call
        ..error = error
        ..answered = true;
      return false;
    }
    _send(call);
    return true;
  }

  /// Whether [call] is sent again, since what went in front of it failed
  /// ([PgPlainWrite.front]): the server came to nothing of [call] itself then,
  /// and that error is none of its caller's. Not one that was stopped.
  bool _runsWithoutFront(_Call<Object?> call) {
    if (call.cancelled || _isStopped(call) || _status != _idle) {
      return false;
    }
    if (call.error case PgServerError(code: '26000') when !call.hasForgotten) {
      // The server has it no more: `DEALLOCATE ALL` in a function, for one. Told
      // again it has it, so the same answer to that comes from something in
      // between, and may come for ever.
      call.hasForgotten = true;
      _hasPlanAsUsual = false;
    } else {
      _plansEachTime = false;
    }
    call
      ..paying = const <PgStatement>[]
      ..hasValue = false
      ..error = null
      ..answered = false
      ..named = false
      ..reused = false;
    return _isSentAgain(call);
  }

  /// Whether [call], outside a transaction, was refused for what this client
  /// keeps on the server or sends in front of it, and would be sent again once
  /// the server is ready. A value that was refused may be at fault itself.
  bool _wouldRunAgain(_Call<Object?> call) =>
      call.transaction == null &&
      !call.cancelled &&
      call.error is PgServerError &&
      !_isStopped(call) &&
      (call.paying.isNotEmpty ||
          !call.bound && !(_staleCode(call) ?? '22').startsWith('22'));

  /// The error of [call] when the connection ended with [cause] before the
  /// server was ready again: what it was refused with stays, unless that is
  /// none of its own.
  Object _errorOfLost(_Call<Object?> call, Object cause) {
    final error = call.error;
    return error == null
        ? cause
        : _wouldRunAgain(call)
        ? pg.PgException('$pgNotSentAgain: $cause')
        : error;
  }

  /// Whether the server stopped [call], for its cancel or for another reason.
  static bool _isStopped(_Call<Object?> call) => switch (call.error) {
    PgServerError(code: '57014') => true,
    _ => false,
  };

  /// The SQLSTATE of [call] when it may have failed only because the server
  /// prepared its statement before: gone (26000), of a table that has changed
  /// (0A000, class 42), or with a value that is none of the type a parameter
  /// had then ([PostgresDriver.refusedValueCodes]). Not one that was
  /// cancelled, or refused for a lock or a privilege, and not the error of a
  /// statement in front of it.
  static String? _staleCode(_Call<Object?> call) {
    final error = call.error;
    if (!call.reused ||
        call.cancelled ||
        call.paying.isNotEmpty ||
        error is! PgServerError) {
      return null;
    }
    final code = error.code ?? '';
    return code == '0A000' ||
            code == '26000' ||
            code.startsWith('42') && code != '42501' ||
            PostgresDriver.refusedValueCodes.contains(code)
        ? code
        : null;
  }

  void _finished(_Call<Object?> call) {
    final now = _settings.sharedReads > 1 ? _noteRun(call) : null;
    if (_reads case final reads?) {
      _readFinished(reads, call, now);
      return;
    }
    _active = null;
    if (_wasStopped(call)) {
      call.error = PgNotRun.stopped(call.error!);
    }
    // Before the next one is sent.
    _noteLost(call);
    if (!call.cancellable && call.transaction != null && call.error == null) {
      // It is over as its caller is about to be told: committed stays
      // committed, though the server ends the session in the same breath.
      _transaction = null;
    }
    if (_at == _end && _bytes.length > _largeChunk) {
      _bytes = Uint8List(0);
      _data = ByteData.sublistView(_bytes);
      _at = _end = 0;
    }
    if (_isReading && _at < _end) {
      // The server had more to say, and it may be that the session is over:
      // then nothing must go out on it, and its next user is told so.
      _answered = call;
      return;
    }
    _next();
    call.complete();
  }

  /// Whether what has arrived is being read, and a call whose caller is told
  /// once that is done.
  bool _isReading = false;
  _Call<Object?>? _answered;

  /// What is not kept while the connection waits.
  static const int _largeChunk = 256 * 1024;

  // --- Sending ------------------------------------------------------------

  /// The latest end of what [until] sends.
  int _latest = never;

  /// Lets [send] send a statement that ends at [latest] ([pgNow]) at the
  /// latest, however much time its work has left or is given: one that has had
  /// a part of its time already. [send] has to come to [_run] at once: the
  /// limit is gone after its first `await`.
  Future<T> until<T>(int latest, Future<T> Function() send) {
    _latest = latest;
    try {
      return send();
    } finally {
      _latest = never;
    }
  }

  /// Sends a statement when its turn comes: what [make] makes of [sql]. An
  /// error of any kind is that of the future.
  Future<T> _run<T>(
    _Call<T> Function(PgStatement, List<Object?>, int, _WireTransaction?) make,
    String sql,
    List<Object?> parameters,
    Duration? timeout,
    CancellationToken? work,
    _WireTransaction? transaction,
  ) {
    try {
      _check(transaction, isLast: false);
      final limit = timeout ?? _settings.queryTimeout;
      final now = pgNow();
      final call = make(
        _statements.of(sql),
        parameters,
        now + limit.inMicroseconds,
        transaction,
      );
      if (work != null) {
        call
          ..work = work
          ..latest = min(_latest, now + _settings.queryTimeout.inMicroseconds);
      }
      return _enter(call, isLate: limit <= Duration.zero, now: now);
    } catch (error, stack) {
      return _failedAtOnce(transaction, error, stack);
    }
  }

  /// The future of a statement that failed within its own call. In a
  /// transaction it is told at the next event: a body that waits for the
  /// statement cannot have returned by then, and one that has returned did not
  /// wait, so the error is the transaction's.
  static Future<T> _failedAtOnce<T>(
    _WireTransaction? transaction,
    Object error,
    StackTrace stack,
  ) {
    if (transaction == null || transaction.isOver) {
      return Future<T>.error(error, stack);
    }
    final told = Completer<T>();
    final settled = Completer<void>();
    // Each comes after those before it, so the last one is enough.
    transaction.settled = settled.future;
    Zone.root.createTimer(Duration.zero, () {
      if (transaction.isOver) {
        transaction.lost ??= error;
      }
      settled.complete();
      told.completeError(error, stack);
    });
    return told.future;
  }

  /// [call] was made [now] ([pgNow]), if that was looked up.
  Future<T> _enter<T>(_Call<T> call, {required bool isLate, int? now}) {
    queries++;
    if (call.transaction == null) {
      call.asker = TransactionLevel.zoneToAsk;
    }
    if (_reads case final reads?) {
      if (isLate) {
        _tooLate(call);
        return _failedAtOnce(null, call.error!, StackTrace.empty);
      }
      call.freeze();
      _checkOpen(); // The code of a value may have closed it.
      call
        ..hasCaller = true
        ..caller = CancellationToken.current;
      reads.waiting.add(call);
      _alarm.by(call.deadline);
      if (_active case final active?) {
        _alarm.by(active.begun + PgReadHistory.longPatience);
      }
      _planReads(reads);
      return call.done.future;
    }
    // Not ahead of those that wait: one that fails before it is sent tells its
    // caller at once, with the others still in the queue. A ROLLBACK that
    // overtook them would leave them to run outside the transaction.
    if (_active == null && _queue.isEmpty && _blocked == null) {
      isLate ? _tooLate(call) : _start(call, now);
    } else {
      call.freeze();
      _checkOpen(); // The code of a value may have closed it.
      _queue.add(call);
      _alarm.by(call.deadline);
    }
    if (call.error case final error?) {
      // It was never sent. The code of its values may have asked for more.
      _next();
      return _failedAtOnce(call.transaction, error, StackTrace.empty);
    }
    call.hasCaller = true;
    return call.done.future;
  }

  /// Refuses a statement that is not for the connection as it is now;
  /// [isLast] for the COMMIT or ROLLBACK of [transaction].
  void _check(_WireTransaction? transaction, {required bool isLast}) {
    if (transaction != null && transaction.isOver && !isLast) {
      throw _closeError ?? pg.PgException(_transactionOver);
    }
    _checkOpen();
    if (!identical(transaction, _transaction)) {
      throw pg.PgException(
        transaction == null
            ? 'Attempting to execute query on connection while inside a '
                  '`runTx` call: use the session passed to the callback.'
            : _transactionOver,
      );
    }
    if (transaction != null && !transaction.isOfMigration) {
      // Asked here, in the call: a statement that waits is written elsewhere.
      transaction.isOfMigration = Zone.current[#daravelMigration] != null;
    }
  }

  void _checkOpen() {
    if (_isClosed) {
      throw _reads == null ? _whyClosed : PgNotRun(_whyClosed);
    }
  }

  Object get _whyClosed =>
      _closeError ?? pg.PgException('Connection is closing down');

  static const String _transactionOver =
      'Session or transaction has already finished, did you forget to await a '
      'statement?';

  static const String _endedItself =
      'The body of the transaction has ended it with a statement of its own '
      '(COMMIT, ROLLBACK or the like), and nothing more of it is sent: that '
      'would be saved alone. Return from the body to commit, and throw to '
      'roll back.';

  void _next() {
    while (_active == null && _queue.isNotEmpty && _blocked == null) {
      final call = _queue.removeFirst();
      if (call.transaction case final transaction?
          when call.cancellable &&
              transaction.isOver &&
              (transaction.failure ?? transaction.lost) != null) {
        // One of those the body left behind has failed: ROLLBACK is next.
        _refuse(call);
      } else if (call.payer?.error == null &&
          call.deadline != never &&
          _isLate(call)) {
        _tooLate(call);
      } else {
        _start(call);
      }
    }
  }

  void _start(_Call<Object?> call, [int? now]) {
    final transaction = call.transaction;
    if (transaction != null && call.cancellable) {
      if (call.payer?.error ?? transaction.refused case final error?) {
        call.error = error;
        _unsentOf(call);
        return;
      }
      if (transaction.begun && _status == _idle && !transaction.isOfMigration) {
        // Asked here, for it may have waited behind the one that ended it. The
        // transaction fails too, though its body catches this.
        call.error = transaction.lost ??= pg.PgException(_endedItself);
        _unsentOf(call);
        return;
      }
      if (call.simple && call.paying.isEmpty && transaction.owed.isNotEmpty) {
        // A script is parsed as a whole: a mistake in it would also stop a
        // BEGIN in front of it. So what is owed goes alone, and it is next.
        // A script may run without a limit; what goes in front of it may not.
        final latest = pgDeadline(_settings.queryTimeout);
        if (latest <= pgNow()) {
          _tooLate(call);
          return;
        }
        final owed = transaction.owed.toList();
        final payer =
            _ScriptCall(
                _statements.of('${owed.map((one) => one.sql).join(';')};'),
                min(call.deadline, latest),
                transaction,
              )
              ..paying = owed
              ..isEmpty = true
              ..work = call.work
              ..latest = latest;
        // Nothing can fail from here on: the script would wait for ever.
        call.payer = payer;
        _queue.addFirst(call);
        call = payer;
      }
    }
    _active = call;
    if (!call.cancellable) {
      transaction?.isEndSent = true;
    }
    if (_settings.sharedReads > 1) {
      call.begun = now ?? pgNow();
    }
    final wasInDoubt = _isInDoubt;
    final wasOfCommit = _isOfCommit;
    _scriptAt = 0;
    _steps = null;
    if (call.isOfBody && call.effect != TransactionEffect.none) {
      call.transaction!.mayHaveEnded = true;
    }
    // Now, for its answer may be lost.
    if (call.isOfBody && call.effect.maySave) {
      _isOfCommit = _isInDoubt && _isOfCommit || call.effect.commits;
      _isInDoubt = true;
    }
    try {
      _send(call);
    } catch (error) {
      // A value that cannot be sent: nothing was.
      _isInDoubt = wasInDoubt;
      _isOfCommit = wasOfCommit;
      _active = null;
      call.error = error;
      _unsentOf(call);
      if (_queue.firstOrNull?.payer == call) {
        _next(); // Nobody else tells the script behind it.
      }
      return;
    }
    _alarm.by(call.deadline);
  }

  static bool _isLate(_Call<Object?> call) {
    final now = pgNow();
    return call.deadline <= now && !call.hasMoreTime(now);
  }

  static void _tooLate(_Call<Object?> call) {
    call.error = call.payer == null
        ? pg.PgException(
            'Query timed out while waiting for the connection to become '
            'available.',
          )
        : TimeoutException('Query timed out with what goes in front of it.');
    _unsentOf(call);
  }

  /// Completes [call], whose transaction has failed while it waited.
  static void _refuse(_Call<Object?> call) {
    call.error = pg.PgException(
      'The transaction has ended, and this statement of it, which waited for '
      'the one before, was never sent.',
    );
    call.complete();
  }

  /// Completes [call], which failed before it was sent.
  static void _unsentOf(_Call<Object?> call) {
    _noteLost(call);
    call.complete();
  }

  /// When [call] has failed after the body of its transaction returned, then
  /// that can no longer do something about it: the transaction has failed.
  static void _noteLost(_Call<Object?> call) {
    if (call.transaction case final transaction? when transaction.isOver) {
      transaction.lost ??= call.error;
    }
  }

  void _send(_Call<Object?> call) {
    final writer = _writer;
    final isOuter = !_isWriting;
    _isWriting = true;
    try {
      _writeTo(writer, call);
      _flush(writer);
    } finally {
      if (isOuter) {
        _isWriting = false;
      }
    }
  }

  void _writeTo(PgWriter writer, _Call<Object?> call) {
    final statement = call.statement;
    final transaction = call.transaction;
    if (call.simple) {
      writer.query(statement.text);
      if (call.paying.isNotEmpty) {
        call.opens = !transaction!.begun;
        transaction.paid();
      }
      return;
    }
    final owed = transaction == null || transaction.owed.isEmpty
        ? const <PgStatement>[]
        : transaction.owed.toList(growable: false);
    var parameters = call.isFrozen
        ? call.parameters
        : PgWriter.parametersOf(call.parameters);
    final kept = _prepared[statement.sql];
    // Those on their way take a place too.
    final isFull =
        kept == null &&
        _prepared.length + _preparing.length >= _settings.keptStatements &&
        !_preparing.contains(statement.sql);
    final keeps =
        _keeps(call, parameters, kept) && !(isFull && _prepared.isEmpty);
    if (_leftOver.isNotEmpty) {
      for (final name in _leftOver) {
        // Its own is closed below.
        if (!keeps || name != statement.name) {
          writer.closeStatement(name);
          call.closes++;
        }
      }
    }
    if (keeps) {
      final since = transaction?.since ?? _statements.now();
      call
        ..named = true
        ..generation = _statements.generation;
      String? oldest;
      if (kept != null && _statements.isGood(kept.generation, since)) {
        // It is written again when the server has it no more ([_ready]).
        parameters = call.freeze(parameters);
        if (_prepared.length >= _settings.keptStatements) {
          // The one used longest ago goes first when another needs room.
          _prepared.remove(statement.sql);
          _prepared[statement.sql] = kept;
        }
        call
          ..reused = true
          ..columns = kept.columns;
        _mark(writer, call);
        final List<PgStatement> front;
        if (transaction == null && _plansEachTime) {
          front = _frontOf(statement);
          _payFront(writer, call, front);
        } else {
          front = owed;
          _pay(writer, owed);
        }
        writer
          ..bind(statement.nameText, parameters)
          ..executeAndSync();
        _leftOver.clear();
        call
          ..paying = front
          ..opens = transaction != null && !transaction.begun;
        transaction?.paid();
        return;
      }
      if (isFull) {
        // Forgotten only once the values are written too: one that cannot be
        // sent throws, and then the server is told nothing.
        oldest = _prepared.keys.first;
        writer.closeStatement(_prepared[oldest]!.name);
        call.closes++;
      }
      // One with this name whose table has changed.
      writer.closeStatement(statement.name);
      call.closes++;
      _mark(writer, call);
      _pay(writer, owed);
      writer
        ..parse(statement.name, statement.text, parameters)
        ..describeStatement(statement.nameText)
        ..bind(statement.nameText, parameters);
      // Both are closed. This one is known again with its answer: until then no
      // read behind it may take it for one that is there.
      _prepared
        ..remove(oldest)
        ..remove(statement.sql);
      if (_reads != null) {
        _preparing.add(statement.sql);
      }
    } else {
      _mark(writer, call);
      _pay(writer, owed);
      writer
        ..parse('', statement.text, parameters)
        ..bind(_unnamed, parameters);
    }
    writer.describeExecuteAndSync();
    _leftOver.clear();
    call
      ..parses = true
      ..paying = owed
      ..opens = transaction != null && !transaction.begun;
    transaction?.paid();
  }

  /// Gives [call], when it shares the connection, its number: it closes the
  /// empty portal as often as it takes for the count of all it closes to leave
  /// that number ([_follow]).
  static void _mark(PgWriter writer, _Call<Object?> call) {
    final number = call.number;
    if (number < 0) {
      return;
    }
    while (call.closes % _numbers != number) {
      writer.closePortal();
      call.closes++;
    }
  }

  static final Uint8List _unnamed = Uint8List(1);

  /// Writes [owed] in front of a statement and before its one Sync, up to
  /// which the server skips everything after an error: a statement never runs
  /// without the BEGIN or SAVEPOINT it belongs to.
  static void _pay(PgWriter writer, List<PgStatement> owed) {
    for (var i = 0; i < owed.length; i++) {
      writer
        ..parse('', owed[i].text, const <Object?>[])
        ..bind(_unnamed, const <Object?>[])
        ..execute();
    }
  }

  /// Whether the session has every statement planned for its values because the
  /// driver set it so ([plansEachTime]), and whether it keeps [pgPlanAsUsual].
  bool _plansEachTime = false;
  bool _hasPlanAsUsual = false;

  @override
  void plansEachTime() => _plansEachTime = true;

  /// What goes in front of [statement], which is kept and runs outside a
  /// transaction: inside one [pgPlanAsUsual] would last to its end, and reach
  /// the reads behind it. In a session that has been changed the application
  /// may have set the same.
  List<PgStatement> _frontOf(PgStatement statement) =>
      _status == _idle && _reads == null && !_session.isDirty
      ? statement.plainWrite?.front(_statements.generation) ??
            const <PgStatement>[]
      : const <PgStatement>[];

  void _payFront(
    PgWriter writer,
    _Call<Object?> call,
    List<PgStatement> front,
  ) {
    if (front.isEmpty) {
      return;
    }
    if (!identical(front.first, pgPlanAsUsual)) {
      // The row it gives is not for the caller.
      call.hasValue = true;
      _pay(writer, front);
      return;
    }
    if (!_hasPlanAsUsual) {
      writer
        ..closeStatement(pgPlanAsUsual.name)
        ..parse(pgPlanAsUsual.name, pgPlanAsUsual.text, const <Object?>[]);
    }
    writer
      ..bind(pgPlanAsUsual.nameText, const <Object?>[])
      ..execute();
  }

  /// Whether the statement of [call] is prepared by name, or runs as the one
  /// that was, [kept]: one that comes again and again, on a connection that has
  /// its backend to itself, with values that lose nothing by it ([pgMayKeep]).
  bool _keeps(_Call<Object?> call, List<Object?> parameters, _Kept? kept) {
    if (!keepsStatements || call.asks) {
      return false;
    }
    final statement = call.statement;
    if (statement.hasMoment) {
      return false;
    }
    if (call.transaction case final transaction?) {
      // When a table has changed, the statement that finds out fails. Alone it
      // is run again; inside a transaction it would end that. And where a name
      // may stand for another table, that is so each time.
      if (statement.hasStar || transaction.mayRename) {
        return false;
      }
    }
    if (statement.uses < _usesBefore) {
      statement.uses++;
      return false;
    }
    if (statement.namesTwice) {
      return false;
    }
    final types = kept?.types ?? statement.types;
    if (types != null) {
      return pgMayKeep(types, parameters);
    }
    // The server tells them as it prepares it for this very run, which takes
    // the columns as they are.
    for (var i = 0; i < parameters.length; i++) {
      if (PgWriter.isTyped(parameters[i])) {
        return false;
      }
    }
    return true;
  }

  @override
  Object get identity => this;

  @override
  void backendIs(int pid) {
    final key = _cancelKey;
    _isDirect = key != null && ByteData.sublistView(key).getInt32(0) == pid;
  }

  @override
  bool get keepsStatements => _settings.keptStatements > 0 && _isDirect;

  // --- Time limits --------------------------------------------------------

  int _deadlinePassed(int now) {
    var next = never;
    void consider(int deadline) => next = min(next, deadline);
    if (_reads case final reads?) {
      consider(_readsHeldUp(reads, now));
      consider(_readsLate(reads, now));
      if (reads.sent.isNotEmpty || _isClosed) {
        return next;
      }
      // One alone is cancelled like any other.
    }

    final late = <_Call<Object?>>[];
    for (final call in _queue) {
      if (call.payer != null) {
        // What it owes is with the server, and has the same limit.
      } else if (call.deadline <= now && !call.hasMoreTime(now)) {
        late.add(call);
      } else {
        consider(call.deadline);
      }
    }
    for (final call in late) {
      // The caller of the one before may have ended the transaction.
      if (_queue.remove(call)) {
        _tooLate(call);
      }
    }
    final call = _active;
    if (call == null || call.answered || call.deadline == never) {
      // Answered: it only waits for its cancel, which has a limit of its own.
      return next;
    }
    if (now < call.deadline || call.hasMoreTime(now)) {
      consider(call.deadline);
      return next;
    }
    final last = call.cancellable ? _givenUp(call) : call.deadline;
    if (now >= last) {
      // The server did not answer the cancel either, or must not be asked.
      // A COMMIT that was refused stays refused.
      if (call.cancellable || call.error == null && !call.hasCommitted) {
        call.error = TimeoutException(pgNotCancelled);
      }
      _shut(pg.PgException(pgNotCancelled));
      return never;
    }
    if (!call.cancelled) {
      call.cancelled = true;
      if (_reads case final reads?) {
        _takeNoMore(reads, 'a read before it is being cancelled');
      }
      _cancelling = _cancel(call);
    }
    consider(last);
    return next;
  }

  /// When the server has had its time to answer the cancel of [call], too.
  int _givenUp(_Call<Object?> call) =>
      max(call.deadline, call.begun) + _settings.connectTimeout.inMicroseconds;

  /// Asks the server to cancel [call], on a connection of its own. With
  /// [isForOthers], for the reads sent after it: then they are not to suffer
  /// when that fails.
  Future<void> _cancel(
    _Call<Object?> call, {
    bool isForOthers = false,
  }) => Zone.root.run(() async {
    final key = _cancelKey;
    RawSocket? socket;
    var gaveUp = false;
    try {
      if (key == null) {
        throw StateError('The server gave no key for cancelling.');
      }
      final limit = _settings.connectTimeout;
      await () async {
        final opened = socket = await _open((raw) {
          if (gaveUp) {
            unawaited(closePgSocket(raw));
            throw StateError('Too late.');
          }
          socket = raw;
        });
        if (_isClosed || call.answered || !identical(call, _active)) {
          // Not even when it is to be sent again: that would hit another.
          return;
        }
        final request = Uint8List(8 + key.length);
        ByteData.sublistView(request)
          ..setInt32(0, request.length)
          ..setInt32(4, 80877102);
        request.setAll(8, key);
        call.cancelSent = true;
        if (isForOthers) {
          // It may come late, and hit whatever runs by then.
          isSpent = true;
          _mayBeStopped = true;
          _underWay++;
        }
        opened.write(request);
        // The server closes it once it has passed the cancel on.
        final ended = Completer<void>();
        void end([Object? _]) {
          if (!ended.isCompleted) {
            ended.complete();
          }
        }

        final events = opened.listen(
          (event) {
            if (event == RawSocketEvent.read) {
              opened.read();
            } else if (event != RawSocketEvent.write) {
              end();
            }
          },
          onError: end,
          onDone: end,
        );
        await ended.future;
        if (isForOthers && !gaveUp) {
          _underWay--;
        }
        await events.cancel();
      }().timeout(limit);
    } catch (_) {
      if (!isForOthers && (!call.answered || call.cancelSent)) {
        // The statement may still be running, or the cancel may still come and
        // hit another: the connection cannot be used again.
        isSpent = true;
        _shut(pg.PgException('Query cancellation failed; connection closed.'));
      }
    } finally {
      gaveUp = true;
      if (socket case final socket?) {
        unawaited(closePgSocket(socket));
      }
    }
  });

  // --- Reads that share the connection ------------------------------------

  // The reads that come while the server is at work wait here, and go out in
  // one write once all of those before them are answered. So what waits was
  // never sent, for certain, and may go to another connection.

  /// From now on several reads may use the connection at once, until
  /// [endSharing]. [hasRoom] says whether those behind a slow one would get on
  /// elsewhere, and [endSooner] whether statements end there in less than a
  /// time.
  void beginSharing({
    bool Function(int now)? hasRoom,
    bool Function(int time, int now)? endSooner,
  }) {
    assert(!isBusy && _transaction == null && !isDirty, 'It has a user.');
    _reads = _Reads(hasRoom ?? (_) => false, endSooner ?? (_, _) => false);
  }

  /// The connection has one user at a time again. Nothing may be on its way.
  void endSharing() {
    assert(!isBusy, 'Reads are on their way.');
    final reads = _reads;
    _reads = null;
    // The caller of the last one may end it before the others are told.
    reads?.quiet?.complete();
    reads?.quiet = null;
  }

  /// Whether another read may join those that share it.
  bool get takesReads =>
      isOpen && !isSpent && !isDirty && !(_reads?.takesNoMore ?? true);

  /// Whether its reads get on at [now]: the one whose turn it is has not taken
  /// long yet.
  bool moves(int now) {
    final active = _active;
    return active == null ||
        now - active.begun <
            PgReadHistory.doubtfulTime + _statements.roundTrip.time;
  }

  /// When the last statement outside a transaction ended here, and how long the
  /// server had it.
  int _lastEnd = -PgReadHistory.restTime;
  int _lastTime = 0;

  /// Whether the last one ended lately, and took less than [time].
  bool endsWithin(int time, int now) =>
      _lastTime < time && now - _lastEnd < PgReadHistory.restTime;

  /// Runs [send], a read that was stopped for those behind it, once more: after
  /// them and alone, by [deadline] and in the time of its work. Nobody else
  /// gets this connection, so neither a full pool, nor one that closes, nor a
  /// server that lets nobody in keeps the read from it.
  Future<T> again<T>(int deadline, Future<T> Function() send) async {
    final work = CancellationToken.current;
    var hasWaited = false;
    while (true) {
      var left = deadline - pgNow();
      if (work?.remaining case final time?) {
        left = min(left, time.inMicroseconds);
      }
      if (left < 1000) {
        // Less than a timer can wait.
        throw TimeoutException('Query timed out.');
      }
      if (isBusy) {
        // Another one that was stopped may run already.
        final before = _reads == null ? (_active ?? _queue.last).over : quiet;
        await before.timeout(Duration(microseconds: left), onTimeout: () {});
      } else if (_blocked case final blocked?) {
        // If the server does not answer that cancel, the connection ends.
        await blocked.timeout(Duration(microseconds: left), onTimeout: () {});
      } else if (_reads?.stopping case final stopping? when !hasWaited) {
        // The server says at once that it has passed the cancel on. If not,
        // the cancel may hit this one, and then it runs once more.
        hasWaited = true;
        await stopping.timeout(
          Duration(microseconds: min(left, PgReadHistory.longPatience)),
          onTimeout: () {},
        );
      } else {
        break;
      }
    }
    if (!isOpen) {
      throw PgNotRun(_whyClosed, wasSent: true);
    }
    if (_reads != null) {
      endSharing();
    }
    if (_underWay == 0) {
      // It was passed on before this is sent, and finds nothing.
      _mayBeStopped = false;
    }
    return send();
  }

  /// Completes once no answer is on its way any more.
  Future<void> get quiet {
    final reads = _reads;
    return reads == null || !isBusy
        ? Future<void>.value()
        : (reads.quiet ??= Completer<void>()).future;
  }

  /// The number of the next one, below [_numbers] ([_follow]).
  int _number = 0;
  static const int _numbers = 3;

  void _planReads(_Reads reads) {
    if (_active == null && reads.waiting.isNotEmpty && !reads.isPlanned) {
      reads.isPlanned = true;
      // Those that come in the same turn go along.
      Zone.root.scheduleMicrotask(() => _sendReads(reads));
    }
  }

  void _sendReads(_Reads reads) {
    reads.isPlanned = false;
    if (_active != null || _isClosed || reads.waiting.isEmpty) {
      return;
    }
    if (isSpent || isDirty) {
      _takeNoMore(reads, 'the connection takes nothing new');
      return;
    }
    final calls = reads.waiting;
    reads.waiting = <_Call<Object?>>[];
    final unsent = <_Call<Object?>>[];
    final now = pgNow();
    final writer = _writer;
    final isOuter = !_isWriting;
    _isWriting = true;
    try {
      for (final call in calls) {
        if (call.deadline <= now && !call.hasMoreTime(now)) {
          unsent.add(call);
          continue;
        }
        final before = writer.length;
        try {
          call.caller?.throwIfCancelled();
          call.asker?.run(TransactionLevel.throwIfGivenUp);
          call
            ..closes = 0
            ..number = _number;
          _writeTo(writer, call);
          _number = (_number + 1) % _numbers;
        } catch (error) {
          // Given up, or a value that cannot be sent: nothing of this one is.
          writer.goBack(before);
          call.error = error;
          unsent.add(call);
          continue;
        }
        call.begun = now;
        if (_active == null) {
          _active = call;
        } else {
          call.isFirst = false;
          reads.sent.add(call);
        }
        _alarm.by(call.deadline);
      }
      if (_active != null) {
        _flush(writer);
        if (reads.sent.isNotEmpty) {
          _alarm.by(now + PgReadHistory.longPatience);
        }
      }
    } finally {
      if (isOuter) {
        _isWriting = false;
      }
    }
    for (final call in unsent) {
      call.error == null ? _tooLate(call) : call.complete();
    }
    if (unsent.isNotEmpty) {
      _settleReads(reads);
    }
  }

  /// Holds the message [type] against what [call], whose turn it is, has asked
  /// for: closed statements, ParseComplete, the parameters and columns of one
  /// that is kept from now on, BindComplete, its columns, its rows,
  /// that it is done, its portal closed, or an error at any of these, and one
  /// ReadyForQuery. Were the answers ever one off, somebody would get the rows of
  /// somebody else. So the first message out of place ends the connection.
  ///
  /// Answers look alike, so one too many or too few would not show in that. For
  /// this the statements are numbered 0, 1, 2, 0 and so on, and what each closes
  /// in front, counted, leaves its number when divided by 3 ([_mark]). So its
  /// answer never begins with as many confirmations as that of the next one or
  /// two do. Were three answers in a row lost, it would not show.
  static void _follow(_Call<Object?> call, int type) {
    final step = call.step;
    const parsed = 1, typed = 2, shown = 3, bound = 4, described = 5;
    const ran = 6, done = 7, failed = 8;
    final isRunning = step == (call.parses ? described : bound);
    if (type == 0x33 && step == 0 && call.closes > 0) {
      call.closes--;
      return;
    }
    call.step = switch (type) {
      0x31 when step == 0 && call.closes == 0 && call.parses => parsed,
      // One that it keeps from now on, it describes before it binds.
      0x74 when step == parsed && call.named => typed,
      0x54 || 0x6E when step == typed => shown,
      0x32
          when call.closes == 0 &&
              step ==
                  (!call.parses
                      ? 0
                      : call.named
                      ? shown
                      : parsed) =>
        bound,
      0x54 || 0x6E when step == bound && call.parses => described,
      0x44 when isRunning => step,
      0x43 || 0x49 when isRunning => ran,
      0x33 when step == ran => done,
      // Also after its end, at its Sync. But nothing that it closes can fail: it
      // comes first, right behind a Sync, and PostgreSQL looks for a cancel or
      // a time limit at no Close.
      0x45 when call.closes == 0 && step < failed => failed,
      0x5A when step >= done => step,
      // A notice, a setting, a message for a listener: at any time.
      0x4E || 0x53 || 0x41 => step,
      _ => throw FormatException('Message $type where it has no place.'),
    };
  }

  /// The next one of those sent is the one that is answered, from [now] on.
  void _nextRead(_Reads reads, [int? now]) {
    final next = _active = reads.sent.isEmpty ? null : reads.sent.removeFirst();
    if (next != null) {
      next.begun = now ?? pgNow();
      _alarm.by(next.deadline);
    }
  }

  /// Keeps what the run of [call] says about the next one of its statement.
  /// Gives the time ([pgNow]) if it had to look.
  int? _noteRun(_Call<Object?> call) {
    final statement = call.statement;
    if (call.simple || call.transaction != null) {
      return null;
    }
    final now = pgNow();
    final time = now - call.begun;
    if (!statement.isRead) {
      _lastEnd = now;
      _lastTime = time - _statements.roundTrip.time;
      return now;
    }
    _statements.cancels.ended();
    if (call.cancelled) {
      statement.history.wasLong(now);
    } else if (call.error == null) {
      final onServer = call.isFirst
          ? _statements.roundTrip.without(time)
          : time;
      _lastEnd = now;
      _lastTime = onServer;
      statement.history.ran(onServer, call.size, call.begun, now);
    }
    return now;
  }

  /// Whether [call] was stopped by a cancel for others, or may as well have
  /// been: that undid it.
  bool _wasStopped(_Call<Object?> call) =>
      _mayBeStopped && !call.cancelled && _isStopped(call);

  void _readFinished(_Reads reads, _Call<Object?> call, int? now) {
    if (_wasStopped(call)) {
      call.error = PgNotRun.stopped(call.error!);
    }
    _nextRead(reads, now);
    if (!call.isDropped) {
      reads.told.add(call);
    }
    if (!_isReading) {
      _tellReads(reads);
    }
  }

  /// Tells the callers of what has been answered, now that everything that
  /// arrived is read.
  void _tellReads(_Reads reads) {
    if (_active == null && _bytes.length > _largeChunk && _at == _end) {
      _bytes = Uint8List(0);
      _data = ByteData.sublistView(_bytes);
      _at = _end = 0;
    }
    if (reads.told.isNotEmpty) {
      final told = reads.told;
      reads.told = <_Call<Object?>>[];
      for (final call in told) {
        call.complete();
      }
    }
    _settleReads(reads);
  }

  /// After a caller of [reads] was told, who may have done anything meanwhile.
  void _settleReads(_Reads reads) {
    if (!identical(reads, _reads)) {
      return;
    }
    if (_active == null) {
      reads.takesNoMore = false;
      _planReads(reads);
    }
    _tellQuiet(reads);
  }

  void _tellQuiet(_Reads reads) {
    if (!isBusy) {
      reads.quiet?.complete();
      reads.quiet = null;
    }
  }

  /// Sends those that wait to another connection, for [why].
  void _takeNoMore(_Reads reads, String why) {
    reads.takesNoMore = true;
    final waiting = reads.waiting;
    reads.waiting = <_Call<Object?>>[];
    for (final call in waiting) {
      call
        ..error = PgNotRun(pg.PgException(why))
        ..complete();
    }
    _tellQuiet(reads);
  }

  /// Sees to it that nobody waits long behind the read whose turn it is while
  /// there is room elsewhere; gives the time of the next look. What was not
  /// sent goes there. Behind what was sent, the server is asked to cancel that
  /// read: this undoes it, and it runs once more, alone ([again]). But not when
  /// statements elsewhere take as long, or when too many were cancelled.
  int _readsHeldUp(_Reads reads, int now) {
    final active = _active;
    if (active == null ||
        active.answered ||
        reads.stopping != null ||
        reads.sent.isEmpty && reads.waiting.isEmpty) {
      return never;
    }
    final due =
        active.begun +
        active.statement.history.patience +
        _statements.roundTrip.time;
    if (now < due) {
      return due;
    }
    if (!identical(reads.suspect, active)) {
      // Perhaps this process was held up, and its answer is there unread.
      reads.suspect = active;
      return now + 1000;
    }
    if (identical(active, reads.stopped)) {
      // Its last answer is still to come, and then the next one's turn.
      return now + PgReadHistory.doubtfulTime;
    }
    final ran =
        now - active.begun - (active.isFirst ? _statements.roundTrip.time : 0);
    final endSooner = reads.endSooner(ran ~/ 2, now);
    if (!endSooner && !reads.hasRoom(now)) {
      return now + PgReadHistory.doubtfulTime;
    }
    active.statement.history.wasLong(now);
    _takeNoMore(reads, 'a read before it takes long');
    if (reads.sent.isEmpty || !identical(active, _active)) {
      return never;
    }
    if (!endSooner || _statements.cancels.isSpent) {
      // To cancel it would only give a slow server more to do.
      return now + PgReadHistory.doubtfulTime;
    }
    _statements.cancels.spend();
    reads
      ..stopped = active
      ..stopping = _cancel(active, isForOthers: true).then((_) {
        reads.stopping = null;
        // The next one may take as long.
        _alarm.by(pgNow());
      });
    return never;
  }

  /// Tells those whose time is up, and gives the next deadline.
  int _readsLate(_Reads reads, int now) {
    var next = never;
    bool isLate(_Call<Object?> call) {
      if (call.deadline <= now && !call.hasMoreTime(now)) {
        return true;
      }
      next = min(next, call.deadline);
      return false;
    }

    final late = [
      for (final call in reads.waiting)
        if (isLate(call)) call,
    ];
    for (final call in late) {
      if (reads.waiting.remove(call)) {
        _tooLate(call);
      }
    }
    if (late.isNotEmpty) {
      _tellQuiet(reads);
    }
    final active = _active;
    if (active == null || reads.sent.isEmpty) {
      return next;
    }
    // A cancel may arrive late and hit one behind it. So the server goes on,
    // and only the caller is told.
    final dropped = [
      for (final call in [active, ...reads.sent])
        if (!call.isDropped && isLate(call)) call,
    ];
    if (dropped.isNotEmpty) {
      _takeNoMore(reads, 'a read before it takes too long');
    }
    for (final call in dropped) {
      call
        ..isDropped = true
        ..statement.history.wasLong(now)
        ..error = TimeoutException(pgNotAsked)
        ..complete();
    }
    if (!identical(active, _active) || !active.isDropped) {
      return next;
    }
    final last = _givenUp(active);
    if (now >= last) {
      _shut(
        pg.PgException(
          'The connection was closed: a read that shared it was not answered '
          'in time.',
        ),
      );
      return never;
    }
    return min(next, last);
  }

  /// The connection has ended with [cause]: [active] and what was sent after
  /// it is lost, the rest was never sent.
  void _readsLost(_Reads reads, _Call<Object?>? active, Object cause) {
    final lost = [?active, ...reads.sent];
    final waiting = reads.waiting;
    reads
      ..sent.clear()
      ..waiting = <_Call<Object?>>[]
      ..takesNoMore = true;
    // Everything the server had to say came before its last word, and
    // BindComplete comes before a statement is executed. So without one it was
    // never executed. That is all it proves: it may have been planned, and its
    // values read by the input functions of their types. A connection that just
    // ends proves nothing: the answer may be lost.
    final isLastWord = cause is PgServerError && cause.isEndOfSession;
    for (final call in lost) {
      if (!call.isDropped) {
        final runsAgain = !call.answered && _wouldRunAgain(call);
        if (!call.answered) {
          call.error = _errorOfLost(call, cause);
        }
        if (runsAgain ||
            _wasStopped(call) ||
            isLastWord && !call.bound && identical(call.error, cause)) {
          call.error = PgNotRun(cause, wasSent: true);
        }
        call.complete();
      }
    }
    for (final call in waiting) {
      call
        ..error = PgNotRun(cause)
        ..complete();
    }
    reads.quiet?.complete();
    reads.quiet = null;
  }

  // --- Ending -------------------------------------------------------------

  /// Ends the connection, once its statements are done, or at once with
  /// [force].
  Future<void> close({bool force = false}) async {
    if (!force) {
      while (!_isClosed && (_active != null || _queue.isNotEmpty)) {
        // One whose caller was told before its answer came is over already.
        await (_reads == null ? (_active ?? _queue.last).over : quiet);
      }
      if (!_isClosed && _socket != null && _unsent == null) {
        _flush(_writer..terminate());
      }
    }
    _shut(pg.PgException('Connection closed.'));
    await closed;
  }

  void _shut(Object cause) {
    if (_isClosed) {
      return;
    }
    _isClosed = true;
    if (cause is PgServerError) {
      // What the next to use it is told, rather than that it is closed.
      _closeError = cause;
    }
    _alarm.stop();
    _unsent = null;
    _prepared.clear();
    final socket = _socket;
    if (socket == null) {
      _closed.complete();
    } else {
      unawaited(closePgSocket(socket).whenComplete(_closed.complete));
    }
    if (_loggingIn case final waiting? when !waiting.isCompleted) {
      waiting.completeError(cause, StackTrace.current);
    }
    _ended
      ..future.ignore()
      ..completeError(cause, StackTrace.empty);
    final active = _active;
    _active = null;
    if (active == null || !active.hasCommitted) {
      _transaction?.failure ??= cause;
      // One that only waits for its cancel has its answer, and that stays.
      // [_readsLost] sees to one that shares the connection.
      if (active != null && !active.answered && _reads == null) {
        active.error = _errorOfLost(active, cause);
      }
    }
    final waiting = _queue.toList();
    _queue.clear();
    if (_reads case final reads?) {
      _readsLost(reads, active, cause);
      return;
    }
    if (active != null && _wasStopped(active)) {
      active.error = PgNotRun(cause, wasSent: true);
    }
    active?.complete();
    for (final call in waiting) {
      call.error = cause;
      call.complete();
    }
  }

  // --- The session --------------------------------------------------------

  @override
  Future<List<Map<String, Object?>>> select(
    String sql,
    List<Object?> parameters, {
    Duration? timeout,
    CancellationToken? work,
  }) => _run(_RowsCall.new, sql, parameters, timeout, work, null);

  @override
  Future<List<Map<String, Object?>>> selectColumns(
    String sql,
    List<Object?> parameters, {
    Duration? timeout,
    CancellationToken? work,
  }) => _run(_CellsCall.new, sql, parameters, timeout, work, null);

  @override
  Future<int> execute(
    String sql,
    List<Object?> parameters, {
    Duration? timeout,
    CancellationToken? work,
  }) => _run(_CountCall.new, sql, parameters, timeout, work, null);

  @override
  Future<Object?> value(
    String sql,
    List<Object?> parameters, {
    Duration? timeout,
    CancellationToken? work,
  }) => _run(_ValueCall.new, sql, parameters, timeout, work, null);

  @override
  Future<void> script(
    String sql, {
    Duration? timeout,
    CancellationToken? work,
  }) => _script(sql, timeout, null, work: work);

  /// The tag of the last statement of [sql].
  Future<String> _script(
    String sql,
    Duration? timeout,
    _WireTransaction? transaction, {
    bool isLast = false,
    CancellationToken? work,
  }) {
    try {
      _check(transaction, isLast: isLast);
      return _enter(
        _ScriptCall(
          _statements.of(sql),
          pgDeadline(timeout),
          transaction,
          cancellable: !isLast,
        )..work = work,
        isLate: timeout != null && timeout <= Duration.zero,
      );
    } catch (error, stack) {
      return _failedAtOnce(transaction, error, stack);
    }
  }

  /// Puts the session back to what it was when it opened.
  Future<void> reset() async {
    _plansEachTime = false;
    await _script('DISCARD ALL', _settings.connectTimeout, null);
    _session.clear();
    await _settings.onOpen(this);
    _session.clear();
  }

  // --- Transactions -------------------------------------------------------

  // BEGIN goes with the first statement, so it costs no round trip. A
  // transaction without a statement sends nothing.
  @override
  Future<T> transaction<T>(Future<T> Function(PgSession tx) body) async {
    if (_transaction != null || _status != _idle || isBusy) {
      throw pg.PgException(
        'Attempting to call `runTx` on a connection that already has an open '
        'or failed transaction, or a statement running.',
      );
    }
    final transaction = _transaction = _WireTransaction(this);
    _hasBegun = false;
    _hasEndedTransaction = false;
    ends.begin();
    _isInDoubt = false;
    // The end of a transaction is not cancelled halfway: past this the
    // connection is closed.
    final limit = _settings.queryTimeout + _settings.connectTimeout;
    var ended = false;
    Future<String> end(String sql) {
      ended = true;
      transaction
        ..isOver = true
        // COMMIT and ROLLBACK end every savepoint.
        ..owed.clear();
      return _script(sql, limit, transaction, isLast: true);
    }

    try {
      final result = await body(transaction);
      // Success has everything, failure has nothing: what the body did not
      // wait for runs first, and more is refused.
      transaction.isOver = true;
      await _drained();
      if (transaction.settled case final settled?) {
        await settled;
      }
      final hadFailed = _status == _failed;
      if ((transaction.failure ?? transaction.lost) != null || hadFailed) {
        if (!_isClosed) {
          await _rollback(end);
        }
        throw transaction.failure ?? transaction.lost ?? _failedState();
      }
      if (!transaction.isOpen) {
        return result;
      }
      final String commit;
      try {
        commit = await end('COMMIT;');
      } catch (error) {
        if (error is PgServerError && !endsConnection(error)) {
          rethrow; // The server has refused it.
        }
        if (!transaction.isEndSent) {
          rethrow; // It waited for a cancel, and the connection ended first.
        }
        throw unknownCommit(error);
      }
      if (transaction.failure case final failure?) {
        throw failure;
      }
      if (commit == 'ROLLBACK') {
        throw _failedState();
      }
      return result;
    } catch (_) {
      if (!ended) {
        try {
          await _rollback(end);
        } catch (_) {
          // The connection is closed; what went wrong first is what counts.
        }
      }
      rethrow;
    } finally {
      transaction.isOver = true;
      _transaction = null;
    }
  }

  /// Waits until every statement given to the connection has its answer.
  Future<void> _drained() async {
    while (_active != null || _queue.isNotEmpty) {
      await (_queue.isEmpty ? _active! : _queue.last).over;
    }
  }

  /// Rolls back, or closes the connection when that fails: nobody knows then
  /// what the server has. What still waits for its turn is not sent.
  Future<void> _rollback(Future<String> Function(String sql) end) async {
    final waiting = _queue.toList();
    _queue.clear();
    if (!_transaction!.isOpen) {
      // The server has begun nothing, or refused to.
      waiting.forEach(_refuse);
      return;
    }
    try {
      final rolledBack = end('ROLLBACK;');
      waiting.forEach(_refuse);
      await rolledBack;
    } catch (error) {
      _shut(error);
      rethrow;
    }
  }

  static const String _begin = 'BEGIN';

  /// Whether a statement of [transaction] that gives no result can wait for
  /// the next one: the connection is at rest and the transaction healthy, so
  /// it can neither be overtaken nor fail for what is known already.
  bool _mayOwe(_WireTransaction transaction) =>
      identical(transaction, _transaction) &&
      !_isClosed &&
      !isBusy &&
      transaction.failure == null &&
      !transaction.mayHaveEnded &&
      (!transaction.begun || _status == _inTransaction);

  static pg.PgException _failedState() => pg.PgException(
    'The transaction was in a failed state and has been rolled back.',
  );
}

/// The reads that use a connection at once.
final class _Reads {
  _Reads(this.hasRoom, this.endSooner);

  /// Whether those that wait would get on elsewhere, and whether statements
  /// end there ([PgWireConnection.beginSharing]).
  final bool Function(int now) hasRoom;
  final bool Function(int time, int now) endSooner;

  /// The one that took long when it was last looked at.
  _Call<Object?>? suspect;

  /// While the server is asked to cancel one for those behind it.
  Future<void>? stopping;

  /// The last one for which it was asked, once at most.
  _Call<Object?>? stopped;

  /// Sent, after the one that is being answered, in the order of the answers.
  final ListQueue<_Call<Object?>> sent = ListQueue<_Call<Object?>>();

  /// Not sent.
  List<_Call<Object?>> waiting = <_Call<Object?>>[];

  /// Answered, and to be told once everything that arrived is read.
  List<_Call<Object?>> told = <_Call<Object?>>[];

  /// Whether [waiting] is about to be sent.
  bool isPlanned = false;

  /// Whether one of them takes too long: until all is answered no other joins.
  bool takesNoMore = false;

  Completer<void>? quiet;
}

/// A failure that the caller is told as it is.
final class _Broken implements Exception {
  _Broken(this.reason);
  final pg.PgException reason;
}

/// The statements of one transaction.
final class _WireTransaction implements PgSession, PgSavepoints {
  _WireTransaction(this._connection);

  final PgWireConnection _connection;

  /// What has not been sent yet, in order: BEGIN, savepoints set and released.
  /// The next statement takes it along.
  /// Made here, so a name that cannot be sent fails in the call it came with.
  late final List<PgStatement> owed = <PgStatement>[
    _statement(PgWireConnection._begin),
  ];

  PgStatement _statement(String sql) => _connection._statements.of(sql);

  /// Whether BEGIN was sent.
  bool begun = false;

  /// Whether a name may stand for another table in it than outside, since a
  /// `SET LOCAL search_path` for one: then it keeps and uses nothing by name.
  bool mayRename = false;

  /// The [PgStatements.generation] of its first statement that is kept. None is
  /// prepared again for its age after its first run in here: a table that
  /// somebody else has created meanwhile would take the name of the one that
  /// this transaction has written to. At its first run it is, or one that runs
  /// in transactions only would never be.
  late final int since = _connection._statements.now();

  /// Whether a statement of its body may have ended it and begun another, or
  /// gone back to a savepoint of its own: those set by `DB.transaction` may be
  /// gone with that. What ends one must be sent then, for the server to say so.
  bool mayHaveEnded = false;

  /// Whether its body is a migration's: one whose script ends the transaction,
  /// as a dump with a COMMIT in it does, goes on, or it would have run and not
  /// be recorded.
  bool isOfMigration = false;

  /// The error of something that was owed. Only the ROLLBACK of the whole
  /// transaction is sent after it. Without its BEGIN every statement would
  /// commit by itself; without a SAVEPOINT or RELEASE that its caller believes
  /// done, ROLLBACK TO would go back to an older savepoint of the same name
  /// (they are used again and again) and take rows along that were reported
  /// as written.
  Object? refused;

  /// Whether the server may have the transaction open: what it said last, and
  /// while it has not answered yet, that BEGIN was sent.
  bool get isOpen =>
      begun && (_connection._active != null || !_connection.isIdle);

  /// What was owed is on its way.
  void paid() {
    begun = true;
    owed.clear();
  }

  @override
  Future<void> savepoint(String name) async {
    _connection._check(this, isLast: false);
    if (_connection._mayOwe(this)) {
      owed.add(_statement('SAVEPOINT $name'));
    } else {
      await _own('SAVEPOINT $name');
    }
  }

  @override
  Future<void> release(String name) async {
    _connection._check(this, isLast: false);
    if (!_connection._mayOwe(this)) {
      await _own('RELEASE SAVEPOINT $name');
    } else if (_owedAt(name) case final at when at >= 0) {
      // Nothing was done in it, nor in what was set inside it.
      owed.length = at;
    } else {
      owed.add(_statement('RELEASE SAVEPOINT $name'));
    }
  }

  /// Where in [owed] the savepoint is that [name] means now, or -1 when the
  /// server has it. A RELEASE that is owed comes after it: that one ended a
  /// savepoint of the server, and all that were set inside.
  int _owedAt(String name) {
    for (var i = owed.length - 1; i >= 0; i--) {
      if (owed[i].sql == 'SAVEPOINT $name') {
        return i;
      }
      if (owed[i].sql.startsWith('RELEASE ')) {
        break;
      }
    }
    return -1;
  }

  @override
  Future<void> rollbackTo(String name, {bool isDone = false}) async {
    _connection._check(this, isLast: false);
    final at = _owedAt(name);
    if (at >= 0) {
      // The server has not heard of it, nor of what came after.
      owed.length = isDone ? at : at + 1;
      return;
    }
    // What is owed goes in front: without the RELEASE of an inner savepoint of
    // the same name, the server would go back to that one.
    await _own('ROLLBACK TO SAVEPOINT $name');
  }

  Future<void> _own(String sql) => _connection._run(
    _CountCall.own,
    sql,
    const <Object?>[],
    null,
    null,
    this,
  );

  /// The error that has failed it, until a savepoint heals it.
  Object? failure;

  /// The error of a statement that failed after the body had returned, also
  /// one that the server knows nothing of: a value that cannot be sent or
  /// read. Or that a statement came after the body had ended the transaction
  /// itself.
  Object? lost;

  /// Completes once it is known whether the body waits for the statements that
  /// failed at once.
  Future<void>? settled;

  /// Whether it takes no more statements: its body is done, or a COMMIT or
  /// ROLLBACK is on its way.
  bool isOver = false;

  /// Whether that COMMIT or ROLLBACK was given to the socket, and does not
  /// wait for its turn any more.
  bool isEndSent = false;

  @override
  Future<List<Map<String, Object?>>> select(
    String sql,
    List<Object?> parameters, {
    Duration? timeout,
    CancellationToken? work,
  }) => _connection._run(_RowsCall.new, sql, parameters, timeout, work, this);

  @override
  Future<List<Map<String, Object?>>> selectColumns(
    String sql,
    List<Object?> parameters, {
    Duration? timeout,
    CancellationToken? work,
  }) => _connection._run(_CellsCall.new, sql, parameters, timeout, work, this);

  @override
  Future<int> execute(
    String sql,
    List<Object?> parameters, {
    Duration? timeout,
    CancellationToken? work,
  }) => _connection._run(_CountCall.new, sql, parameters, timeout, work, this);

  @override
  Future<Object?> value(
    String sql,
    List<Object?> parameters, {
    Duration? timeout,
    CancellationToken? work,
  }) => _connection._run(_ValueCall.new, sql, parameters, timeout, work, this);

  @override
  Future<void> script(
    String sql, {
    Duration? timeout,
    CancellationToken? work,
  }) => _connection._script(sql, timeout, this, work: work);
}

/// A statement that the server keeps for a connection: its name there, the
/// types of its parameters, its columns, and the [PgStatements.generation] in
/// which it was prepared.
final class _Kept {
  _Kept(this.name, this.types, this.columns, this.generation);

  final String name;
  final List<int> types;
  final PgColumns? columns;
  int generation;
}
