import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math' as math;
import 'dart:math';
import 'dart:typed_data';

import 'package:meta/meta.dart' show visibleForTesting;
import 'package:postgres/postgres.dart' as pg;

import '../column_rows.dart';
import '../postgres_infinity.dart';
import '../result_buffer.dart';
import 'pg_alarm.dart';
import 'pg_auth.dart';
import 'pg_client.dart';
import 'pg_errors.dart';
import 'pg_login.dart';
import 'pg_session_state.dart';
import 'pg_statement.dart';
import 'pg_transport.dart';
import 'pg_writer.dart';

/// What a call wants of the reply.
///
/// [cells]: rows for `ColumnSelect.selectColumns`.
enum _Want { rows, cells, value, count, nothing }

/// One statement on its way: queued, sent, or being answered.
final class _Call {
  _Call(
    this.statement,
    this.parameters,
    this.want, {
    required this.deadline,
    this.transaction,
    this.simple = false,
    this.cancellable = true,
  }) {
    // Told to whoever awaits it, who may come only after it has failed.
    done.future.ignore();
  }

  final PgStatement statement;
  final List<Object?> parameters;
  final _Want want;

  /// When it is cancelled ([pgNow]).
  final int deadline;
  final _WireTransaction? transaction;

  /// Whether it goes out with the simple protocol.
  final bool simple;

  /// Whether the server is asked to cancel it past [deadline]; else the
  /// connection ends.
  final bool cancellable;

  // Completes as the last thing done with a reply, so nothing it wakes can
  // come between two messages of one.
  final Completer<void> done = Completer<void>.sync();

  /// Completes with [done], never with an error, for others than its caller:
  /// an error does not reach a listener in another error zone, who would wait
  /// for ever.
  Future<void> get over => (_over ??= Completer<void>.sync()).future;
  Completer<void>? _over;

  bool cancelled = false;

  /// Whether the server is done with it.
  bool answered = false;

  /// Whether the statement is one the connection keeps by name, and whether
  /// it was there before this call.
  bool named = false;
  bool reused = false;

  /// The statements its transaction owed, which go in front of its own and
  /// have not been completed yet ([_WireTransaction.owed]).
  List<PgStatement> paying = const <PgStatement>[];

  /// Whether the BEGIN of its transaction goes with it.
  bool opens = false;

  /// The call that pays in front of this one, which goes out alone.
  _Call? payer;

  /// Whether the server has parsed its statement for this call.
  bool parsed = false;

  /// Whether the server has bound it: from then on it may have done its work.
  bool bound = false;

  Object? error;
  PgColumns? columns;
  Map<String, Object?>? firstRow;
  List<Map<String, Object?>> rows = <Map<String, Object?>>[];

  /// The rows of [_Want.cells]: [buffer], or [cells] once that is too big.
  _RowBuffer? buffer;
  List<List<Object?>> cells = <List<Object?>>[];
  Object? value;
  bool hasValue = false;
  int affected = 0;
  String tag = '';
}

/// The rows of a reply on their way to a [ResultBuffer].
final class _RowBuffer {
  /// As big as what [_statement] gave the last time.
  _RowBuffer(this._statement)
    : bytes = Uint8List(_statement.bytes),
      cells = Int32List(_statement.cells);

  final PgStatement _statement;
  Uint8List bytes;
  Int32List cells;
  final List<Object?> boxed = <Object?>[];

  /// The bytes and the rows in it.
  int size = 0;
  int length = 0;

  /// Makes room for a row of [columns] cells in [count] bytes; [cells].
  Int32List roomFor(int count, int columns) {
    if (size + count > bytes.length) {
      bytes = Uint8List(max(2 * bytes.length, size + count))
        ..setRange(0, size, bytes);
    }
    final places = 2 * (length + 1) * columns;
    if (places > cells.length) {
      cells = Int32List(max(2 * cells.length, places))
        ..setRange(0, places - 2 * columns, cells);
    }
    return cells;
  }

  ResultBuffer result(ColumnTable table) {
    _statement
      ..bytes = size
      ..cells = 2 * length * table.names.length;
    // A model may keep it for long: not with room for as much again.
    return ResultBuffer(
      table,
      length,
      bytes.length > size + size ~/ 4 ? bytes.sublist(0, size) : bytes,
      cells,
      boxed: boxed,
    );
  }

  /// The rows so far as lists of values.
  List<List<Object?>> lists(ColumnTable table) {
    final rows = result(table);
    return [for (var i = 0; i < length; i++) rows.values(i)];
  }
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
  static final PgWriter _writer = PgWriter();

  static final pg.CodecContext _codecs = pg.CodecContext.withDefaults(
    typeRegistry: postgresTypes,
  );

  RawSocket? _socket;
  Uint8List? _unsent;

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
  Object? _closeError;
  final Completer<void> _closed = Completer<void>();

  /// `I`, `T` or `E`, of the last ReadyForQuery.
  int _status = _idle;
  static const int _idle = 0x49, _failed = 0x45, _inTransaction = 0x54;

  _Call? _active;
  final ListQueue<_Call> _queue = ListQueue<_Call>();
  _WireTransaction? _transaction;
  Future<void>? _cancelling;

  final SessionStateTracker _session = SessionStateTracker();

  /// The statements this connection keeps on the server, by their text, as
  /// their names are: the pool may forget a [PgStatement] and make another one
  /// for the same text.
  final Map<String, _Kept> _prepared = <String, _Kept>{};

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

  /// Whether it may hold an advisory lock of the session.
  bool get mayHoldLocks => _session.mayHoldLocks;

  /// Whether a statement is running or waiting to.
  bool get isBusy => _active != null || _queue.isNotEmpty;

  @override
  bool get isOpen => !_isClosed;

  @override
  Future<void> get closed => _closed.future;

  @override
  bool get isIdle => _status == _idle;

  // --- Opening ------------------------------------------------------------

  /// Connects, logs in and prepares the session, within the connect timeout.
  /// [close] with `force` ends it early.
  Future<void> connect() async {
    openedAt = pgNow();
    final timer = Zone.root.createTimer(
      _settings.connectTimeout,
      () => _shut(
        _socket == null
            ? SocketException(
                'Connection timed out, host: ${_settings.endpoint.host}, '
                'port: ${_settings.endpoint.port}',
              )
            : TimeoutException(
                'Failed to acquire connection.',
                _settings.connectTimeout,
              ),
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
      await _settings.onOpen(this);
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
          unawaited(_closeSocket(raw));
          throw StateError('Closed while it connected.');
        }
        _socket = raw;
      });
      _socket = socket;
      if (_isClosed) {
        unawaited(_closeSocket(socket));
        return;
      }
      socket.writeEventsEnabled = false;
      socket.listen(
        _event,
        onError: (Object error) =>
            _shut(pg.PgException('Socket error: $error')),
        onDone: _gone,
      );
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
      _writer
        ..clear()
        ..startup({
          'client_encoding': 'UTF8',
          'database': endpoint.database,
          'TimeZone': 'UTC',
          'user': ?endpoint.username,
          'application_name': _settings.applicationName,
        });
      _flush();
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
    _writer
      ..clear()
      ..password(answer);
    _flush();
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
        final rest = _unsent;
        if (rest != null) {
          _unsent = null;
          _write(rest);
        }
      case RawSocketEvent.readClosed:
      case RawSocketEvent.closed:
        _gone();
    }
  }

  /// The other side has ended the connection.
  void _gone() {
    // Why may still be waiting to be read.
    while (!_isClosed) {
      final data = _socket?.read();
      if (data == null) {
        break;
      }
      _arrived(data);
    }
    _shut(
      pg.PgException(
        'The underlying socket to Postgres has been closed unexpectedly.',
      ),
    );
  }

  void _flush() => _write(_writer.written);

  /// Sends [bytes], which the caller may use again.
  void _write(Uint8List bytes) {
    final waiting = _unsent;
    if (waiting != null) {
      _unsent = Uint8List(waiting.length + bytes.length)
        ..setAll(0, waiting)
        ..setAll(waiting.length, bytes);
      return;
    }
    final socket = _socket;
    if (socket == null || _isClosed) {
      return;
    }
    final sent = socket.write(bytes, 0, bytes.length);
    if (sent < bytes.length) {
      _unsent = Uint8List.fromList(Uint8List.sublistView(bytes, sent));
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
    try {
      _read();
    } on _Broken catch (error) {
      _shut(error.reason);
    } on pg.PgException catch (error) {
      _shut(error);
    } catch (error) {
      _shut(_unreadable('$error'));
    }
  }

  static pg.PgException _unreadable(String why) => pg.PgException(
    'The server sent something that is not the PostgreSQL protocol, and the '
    'connection was closed: $why',
    severity: pg.Severity.fatal,
  );

  /// Reads the messages that are complete.
  void _read() {
    while (!_isClosed && _end - _at >= 5) {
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
    switch (type) {
      case 0x44: // D, DataRow
        _row(_expected(call), start, end);
      case 0x32: // 2, BindComplete
        if (_expected(call).paying.isEmpty) {
          call!.bound = true;
        }
      case 0x31: // 1, ParseComplete
        if (_expected(call).paying.isEmpty) {
          call!.parsed = true;
        }
      case 0x33 || 0x74: // 3, t: closed, its parameters
        _expected(call);
      case 0x54: // T, RowDescription
        _expected(call).columns = _described(call!, start, end);
      case 0x6E: // n, NoData
        _expected(call).columns = null;
      case 0x43: // C, CommandComplete
        _commandComplete(_expected(call), start, end);
      case 0x49: // I, EmptyQueryResponse
        _expected(call);
      case 0x5A: // Z, ReadyForQuery
        if (end - start != 1) {
          throw const FormatException('It is ready, but not how.');
        }
        _ready(_expected(call), _bytes[start]);
      case 0x45: // E, ErrorResponse
        final error = PgServerError.read(_bytes, start, end);
        if (call == null || endsConnection(error)) {
          _shut(error);
          return;
        }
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

  static _Call _expected(_Call? call) =>
      call ?? (throw const FormatException('A reply to no statement.'));

  PgColumns _described(_Call call, int start, int end) {
    final known = call.statement.columns;
    if (known != null && known.isSame(_bytes, start, end)) {
      return known;
    }
    final read = PgColumns.read(_bytes, start, end);
    if (!call.simple) {
      call.statement.columns = read;
    }
    return read;
  }

  void _row(_Call call, int start, int end) {
    if (call.want.index > _Want.value.index || call.hasValue) {
      return;
    }
    final columns = call.columns;
    if (columns == null ||
        end - start < 2 ||
        _data.getUint16(start) != columns.kinds.length) {
      throw const FormatException('A row that is not as it was described.');
    }
    if (call.want == _Want.cells && call.cells.isEmpty) {
      if (columns.table case final table?) {
        final rows = call.buffer ??= _RowBuffer(call.statement);
        if (rows.size + end - start <= ResultBuffer.mostBytes) {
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
    final first = call.firstRow;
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
      call.cells.add(cells);
      return;
    }
    call.firstRow ??= map;
    call.rows.add(map);
  }

  /// Copies the values of a row and notes where each is.
  void _copyRow(
    _Call call,
    PgColumns columns,
    _RowBuffer rows,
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
  Object? _decoded(_Call call, int oid, int start, int end) {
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

  void _commandComplete(_Call call, int start, int end) {
    var stop = start;
    while (stop < end && _bytes[stop] != 0) {
      stop++;
    }
    final tag = String.fromCharCodes(_bytes, start, stop);
    if (call.paying case [final paid, ...final rest]) {
      call.paying = rest;
      _session.commandComplete(tag, paid.hints);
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
    if (tag == 'DISCARD ALL' || tag == 'DEALLOCATE ALL') {
      _prepared.clear();
      _leftOver.clear();
    } else if (tag.startsWith('ALTER') || tag.startsWith('DROP')) {
      _statements.generation++;
    }
    _session.commandComplete(tag, call.statement.hints);
  }

  void _ready(_Call call, int status) {
    if (status != _idle && status != _inTransaction && status != _failed) {
      throw FormatException('It is ready in a state $status.');
    }
    _status = status;
    call.answered = true;
    _session.readyForQuery(inTransaction: status != _idle);
    if (status == _inTransaction) {
      // Healthy, after a ROLLBACK TO SAVEPOINT for one.
      _transaction?.failure = null;
    }
    if (call.error != null &&
        (call.paying.isNotEmpty || (call.opens && status == _idle))) {
      call.transaction!.refused = call.error;
    }
    if (call.named) {
      if (call.error == null) {
        _prepared[call.statement.sql] = _Kept(
          call.statement.name,
          call.columns,
          _statements.generation,
        );
      } else if (!call.bound) {
        final code = _staleCode(call);
        if (!call.reused || code != null) {
          _prepared.remove(call.statement.sql);
          if (call.reused || call.parsed) {
            _leftOver.add(call.statement.name);
          }
        }
        if (code != null && !code.startsWith('22')) {
          // Its table has changed, or the server no longer has it: then what
          // the other connections keep is old too. Not only `cached plan must
          // not change result type`: the types of its parameters are those
          // from when it was prepared.
          _statements.generation++;
        }
        if (code != null && status == _idle) {
          // Nothing has run, so it is prepared again and runs now. Inside a
          // transaction the error has ended that, and is the caller's.
          call
            ..error = null
            ..answered = false
            ..named = false
            ..reused = false;
          _send(call);
          return;
        }
      }
    }
    final cancelling = _cancelling;
    if (cancelling != null) {
      // The cancel must not hit the next statement: wait until the server
      // has taken it.
      unawaited(
        cancelling.whenComplete(() {
          _cancelling = null;
          if (identical(_active, call)) {
            _finished(call);
          }
        }),
      );
      return;
    }
    _finished(call);
  }

  /// The SQLSTATE of [call] when it may have failed only because the server
  /// prepared its statement before: gone (26000), of a table that has changed
  /// (0A000, class 42), or with a parameter of the type from then (class 22).
  /// Not one that was cancelled, or refused for a lock, and not the error of a
  /// statement in front of it.
  static String? _staleCode(_Call call) {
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
            code.startsWith('42') ||
            code.startsWith('22')
        ? code
        : null;
  }

  void _finished(_Call call) {
    _active = null;
    // Before the next one is sent.
    _noteLost(call);
    if (_at == _end && _bytes.length > _largeChunk) {
      _bytes = Uint8List(0);
      _data = ByteData.sublistView(_bytes);
      _at = _end = 0;
    }
    _next();
    _complete(call);
  }

  /// What is not kept while the connection waits.
  static const int _largeChunk = 256 * 1024;

  static void _complete(_Call call) {
    final error = call.error;
    if (error != null) {
      call.done.completeError(error, StackTrace.empty);
    } else {
      call.done.complete();
    }
    call._over?.complete();
  }

  // --- Sending ------------------------------------------------------------

  Future<void> _run(_Call call) {
    _check(call);
    queries++;
    final transaction = call.transaction;
    if (call.simple && transaction != null && transaction.owed.isNotEmpty) {
      // A script is parsed as a whole: a mistake in it would also stop a BEGIN
      // in front of it. So what is owed goes alone, and the script after it.
      final payer = _Call(
        _statementOf('${transaction.owed.join(';')};'),
        const <Object?>[],
        _Want.nothing,
        // A script may run without a limit; what goes in front of it may not.
        deadline: math.min(call.deadline, pgDeadline(_settings.queryTimeout)),
        transaction: transaction,
        simple: true,
      )..paying = _owedBy(transaction);
      call.payer = payer;
      _enqueue(payer);
    }
    return _enqueue(call);
  }

  Future<void> _enqueue(_Call call) {
    // Not ahead of those that wait: one that fails before it is sent tells its
    // caller at once, with the others still in the queue. A ROLLBACK that
    // overtook them would leave them to run outside the transaction.
    if (_active == null && _queue.isEmpty) {
      _start(call);
    } else {
      _queue.add(call);
      _alarm.by(call.deadline);
    }
    return call.done.future;
  }

  void _check(_Call call) {
    if (_isClosed) {
      throw _closeError ?? pg.PgException('Connection is closing down');
    }
    final transaction = call.transaction;
    if (!identical(transaction, _transaction)) {
      throw pg.PgException(
        transaction == null
            ? 'Attempting to execute query on connection while inside a '
                  '`runTx` call: use the session passed to the callback.'
            : _transactionOver,
      );
    }
  }

  static const String _transactionOver =
      'Session or transaction has already finished, did you forget to await a '
      'statement?';

  void _next() {
    while (_active == null && _queue.isNotEmpty) {
      final call = _queue.removeFirst();
      if (call.transaction case final transaction?
          when call.cancellable &&
              transaction.isOver &&
              (transaction.failure ?? transaction.lost) != null) {
        // One of those the body left behind has failed: ROLLBACK is next.
        _refuse(call);
      } else {
        _start(call);
      }
    }
  }

  void _start(_Call call) {
    final refused = call.cancellable ? call.transaction?.refused : null;
    if (call.payer?.error ?? refused case final error?) {
      call.error = error;
      _unsentOf(call);
      return;
    }
    if (call.deadline != never && call.deadline <= pgNow()) {
      _tooLate(call);
      return;
    }
    _active = call;
    try {
      _send(call);
    } catch (error) {
      // A value that cannot be sent: nothing was.
      _active = null;
      call.error = error;
      _unsentOf(call);
      return;
    }
    _alarm.by(call.deadline);
  }

  static void _tooLate(_Call call) {
    call.error = pg.PgException(
      'Query timed out while waiting for the connection to become available.',
    );
    _unsentOf(call);
  }

  /// Completes [call], whose transaction has failed while it waited.
  static void _refuse(_Call call) {
    call.error = pg.PgException(
      'The transaction has ended, and this statement of it, which waited for '
      'the one before, was never sent.',
    );
    _complete(call);
  }

  /// Completes [call], which failed before it was sent.
  static void _unsentOf(_Call call) {
    _noteLost(call);
    _complete(call);
  }

  /// When [call] has failed after the body of its transaction returned, then
  /// that can no longer do something about it: the transaction has failed.
  static void _noteLost(_Call call) {
    if (call.transaction case final transaction? when transaction.isOver) {
      transaction.lost ??= call.error;
    }
  }

  void _send(_Call call) {
    final statement = call.statement;
    final writer = _writer..clear();
    final transaction = call.transaction;
    if (call.simple) {
      writer.query(statement.text);
      if (call.paying.isNotEmpty) {
        call.opens = !transaction!.begun;
        transaction.paid();
      }
      _flush();
      return;
    }
    final owed = transaction == null || transaction.owed.isEmpty
        ? const <PgStatement>[]
        : _owedBy(transaction);
    final parameters = PgWriter.parametersOf(call.parameters);
    final keeps = _keeps(call, parameters);
    for (final name in _leftOver) {
      // Its own is closed below.
      if (!keeps || name != statement.name) {
        writer.closeStatement(name);
      }
    }
    if (keeps) {
      call.named = true;
      String? oldest;
      final kept = _prepared[statement.sql];
      if (kept != null && kept.generation == _statements.generation) {
        if (_prepared.length >= _settings.keptStatements) {
          // The one used longest ago goes first when another needs room.
          _prepared.remove(statement.sql);
          _prepared[statement.sql] = kept;
        }
        call
          ..reused = true
          ..columns = kept.columns;
        _pay(writer, owed);
        writer
          ..bind(statement.name, parameters)
          ..execute()
          ..sync();
        _leftOver.clear();
        call
          ..paying = owed
          ..opens = transaction != null && !transaction.begun;
        transaction?.paid();
        _flush();
        return;
      }
      if (kept == null && _prepared.length >= _settings.keptStatements) {
        // Forgotten only once the values are written too: one that cannot be
        // sent throws, and then the server is told nothing.
        oldest = _prepared.keys.first;
        writer.closeStatement(_prepared[oldest]!.name);
      }
      // One with this name whose table has changed.
      writer.closeStatement(statement.name);
      _pay(writer, owed);
      writer
        ..parse(statement.name, statement.text, parameters)
        ..bind(statement.name, parameters);
      _prepared.remove(oldest);
    } else {
      _pay(writer, owed);
      writer
        ..parse('', statement.text, parameters)
        ..bind('', parameters);
    }
    writer
      ..describe()
      ..execute()
      ..sync();
    _leftOver.clear();
    call
      ..paying = owed
      ..opens = transaction != null && !transaction.begun;
    transaction?.paid();
    _flush();
  }

  /// Writes [owed] in front of a statement and before its one Sync, up to
  /// which the server skips everything after an error: a statement never runs
  /// without the BEGIN or SAVEPOINT it belongs to.
  static void _pay(PgWriter writer, List<PgStatement> owed) {
    for (final statement in owed) {
      writer
        ..parse('', statement.text, const <Object?>[])
        ..bind('', const <Object?>[])
        ..execute();
    }
  }

  List<PgStatement> _owedBy(_WireTransaction transaction) => [
    for (final sql in transaction.owed) _statementOf(sql),
  ];

  /// Whether the statement of [call] is prepared by name: one that comes
  /// again and again, on a connection that has its backend to itself.
  bool _keeps(_Call call, List<Object?> parameters) {
    if (!keepsStatements) {
      return false;
    }
    final statement = call.statement;
    if (call.transaction != null && statement.hasStar) {
      // When a table has changed, the statement that finds out fails. Alone it
      // is run again; inside a transaction it would end that.
      return false;
    }
    if (statement.uses < _usesBefore) {
      statement.uses++;
      return false;
    }
    for (final value in parameters) {
      if (value is pg.TypedValue) {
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

    final late = <_Call>[];
    for (final call in _queue) {
      if (call.deadline <= now) {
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
    if (call == null || call.deadline == never) {
      return next;
    }
    if (now < call.deadline) {
      consider(call.deadline);
      return next;
    }
    final last = call.cancellable
        ? call.deadline + _settings.connectTimeout.inMicroseconds
        : call.deadline;
    if (now >= last) {
      // The server did not answer the cancel either, or must not be asked.
      call.error = TimeoutException(
        'Query timed out and could not be canceled.',
      );
      _shut(pg.PgException('Query timed out and could not be canceled.'));
      return never;
    }
    if (!call.cancelled) {
      call.cancelled = true;
      _cancelling = _cancel(call);
    }
    consider(last);
    return next;
  }

  /// Asks the server to cancel [call], on a connection of its own.
  Future<void> _cancel(_Call call) => Zone.root.run(() async {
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
            unawaited(_closeSocket(raw));
            throw StateError('Too late.');
          }
          socket = raw;
        });
        if (_isClosed || call.answered) {
          return;
        }
        final request = Uint8List(8 + key.length);
        ByteData.sublistView(request)
          ..setInt32(0, request.length)
          ..setInt32(4, 80877102);
        request.setAll(8, key);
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
        await events.cancel();
      }().timeout(limit);
    } catch (_) {
      // The statement may still be running, and a cancel may still come: the
      // connection cannot be used again.
      _shut(pg.PgException('Query cancellation failed; connection closed.'));
    } finally {
      gaveUp = true;
      if (socket case final socket?) {
        unawaited(_closeSocket(socket));
      }
    }
  });

  // --- Ending -------------------------------------------------------------

  /// Ends the connection, once its statements are done, or at once with
  /// [force].
  Future<void> close({bool force = false}) async {
    if (!force) {
      while (!_isClosed && _active != null) {
        await _active!.over;
      }
      if (!_isClosed && _socket != null && _unsent == null) {
        _writer
          ..clear()
          ..terminate();
        _flush();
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
      unawaited(_closeSocket(socket).whenComplete(_closed.complete));
    }
    if (_loggingIn case final waiting? when !waiting.isCompleted) {
      waiting.completeError(cause, StackTrace.current);
    }
    final active = _active;
    _active = null;
    _transaction?.failure ??= cause;
    final waiting = _queue.toList();
    _queue.clear();
    if (active != null) {
      active.error ??= cause;
      _complete(active);
    }
    for (final call in waiting) {
      call.error = cause;
      _complete(call);
    }
  }

  static Future<void> _closeSocket(RawSocket socket) =>
      socket.close().then<void>((_) {}, onError: (_) {});

  // --- The session --------------------------------------------------------

  @override
  Future<List<Map<String, Object?>>> select(
    String sql,
    List<Object?> parameters, {
    Duration? timeout,
  }) => _select(sql, parameters, timeout, null);

  @override
  Future<List<Map<String, Object?>>> selectColumns(
    String sql,
    List<Object?> parameters, {
    Duration? timeout,
  }) => _selectColumns(sql, parameters, timeout, null);

  Future<List<Map<String, Object?>>> _selectColumns(
    String sql,
    List<Object?> parameters,
    Duration? timeout,
    _WireTransaction? transaction,
  ) async {
    final call = _call(sql, parameters, _Want.cells, timeout, transaction);
    await _run(call);
    final table = call.columns?.table;
    if (table == null) {
      return call.rows;
    }
    if (call.cells.isNotEmpty) {
      return ColumnRows.of(table, call.cells);
    }
    return (call.buffer ?? _RowBuffer(call.statement)).result(table);
  }

  Future<List<Map<String, Object?>>> _select(
    String sql,
    List<Object?> parameters,
    Duration? timeout,
    _WireTransaction? transaction,
  ) async {
    final call = _call(sql, parameters, _Want.rows, timeout, transaction);
    await _run(call);
    return call.rows;
  }

  _Call _call(
    String sql,
    List<Object?> parameters,
    _Want want,
    Duration? timeout,
    _WireTransaction? transaction,
  ) => _Call(
    _statementOf(sql),
    parameters,
    want,
    deadline: pgDeadline(timeout ?? _settings.queryTimeout),
    transaction: transaction,
  );

  PgStatement _statementOf(String sql) {
    if (sql.contains('\x00')) {
      throw pg.PgException('The statement holds a NUL character.');
    }
    return _statements.of(sql);
  }

  @override
  Future<int> execute(
    String sql,
    List<Object?> parameters, {
    Duration? timeout,
  }) => _execute(sql, parameters, timeout, null);

  Future<int> _execute(
    String sql,
    List<Object?> parameters,
    Duration? timeout,
    _WireTransaction? transaction,
  ) async {
    final call = _call(sql, parameters, _Want.count, timeout, transaction);
    await _run(call);
    return call.affected;
  }

  @override
  Future<Object?> value(
    String sql,
    List<Object?> parameters, {
    Duration? timeout,
  }) => _value(sql, parameters, timeout, null);

  Future<Object?> _value(
    String sql,
    List<Object?> parameters,
    Duration? timeout,
    _WireTransaction? transaction,
  ) async {
    final call = _call(sql, parameters, _Want.value, timeout, transaction);
    await _run(call);
    return call.value;
  }

  @override
  Future<void> script(String sql, {Duration? timeout}) =>
      _script(sql, pgDeadline(timeout), null);

  Future<_Call> _script(
    String sql,
    int deadline,
    _WireTransaction? transaction, {
    bool cancellable = true,
  }) async {
    final call = _Call(
      _statementOf(sql),
      const <Object?>[],
      _Want.nothing,
      deadline: deadline,
      transaction: transaction,
      simple: true,
      cancellable: cancellable,
    );
    await _run(call);
    return call;
  }

  /// Puts the session back to what it was when it opened.
  Future<void> reset() async {
    await _script('DISCARD ALL', pgDeadline(_settings.connectTimeout), null);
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
    // The end of a transaction is not cancelled halfway: past this the
    // connection is closed.
    int limit() =>
        pgDeadline(_settings.queryTimeout + _settings.connectTimeout);
    var ended = false;
    Future<_Call> end(String sql) {
      ended = true;
      transaction
        ..isOver = true
        // COMMIT and ROLLBACK end every savepoint.
        ..owed.clear();
      return _script(sql, limit(), transaction, cancellable: false);
    }

    try {
      final result = await body(transaction);
      // Success has everything, failure has nothing: what the body did not
      // wait for runs first, and more is refused.
      transaction.isOver = true;
      await _drained();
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
      final commit = await end('COMMIT;');
      if (transaction.failure case final failure?) {
        throw failure;
      }
      if (commit.tag == 'ROLLBACK') {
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
  Future<void> _rollback(Future<_Call> Function(String sql) end) async {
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
      (!transaction.begun || _status == _inTransaction);

  static pg.PgException _failedState() => pg.PgException(
    'The transaction was in a failed state and has been rolled back.',
  );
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
  final List<String> owed = <String>[PgWireConnection._begin];

  /// Whether BEGIN was sent.
  bool begun = false;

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
    _check();
    if (_connection._mayOwe(this)) {
      owed.add('SAVEPOINT $name');
    } else {
      await execute('SAVEPOINT $name', const <Object?>[]);
    }
  }

  @override
  Future<void> release(String name) async {
    _check();
    if (!_connection._mayOwe(this)) {
      await execute('RELEASE SAVEPOINT $name', const <Object?>[]);
    } else if (owed.isNotEmpty && owed.last == 'SAVEPOINT $name') {
      // Nothing was done in it.
      owed.removeLast();
    } else {
      owed.add('RELEASE SAVEPOINT $name');
    }
  }

  @override
  Future<void> rollbackTo(String name) async {
    _check();
    final at = owed.lastIndexOf('SAVEPOINT $name');
    if (at >= 0) {
      // The server has not heard of it, nor of what came after.
      owed.length = at;
      return;
    }
    // Savepoints released inside it: they go with it.
    owed.clear();
    await execute('ROLLBACK TO SAVEPOINT $name', const <Object?>[]);
  }

  /// The error that has failed it, until a savepoint heals it.
  Object? failure;

  /// The error of a statement that failed after the body had returned, also
  /// one that the server knows nothing of: a value that cannot be sent or
  /// read.
  Object? lost;

  /// Whether it takes no more statements: its body is done, or a COMMIT or
  /// ROLLBACK is on its way.
  bool isOver = false;

  void _check() {
    if (isOver) {
      throw _connection._closeError ??
          pg.PgException(PgWireConnection._transactionOver);
    }
  }

  @override
  Future<List<Map<String, Object?>>> select(
    String sql,
    List<Object?> parameters, {
    Duration? timeout,
  }) async {
    _check();
    return _connection._select(sql, parameters, timeout, this);
  }

  @override
  Future<List<Map<String, Object?>>> selectColumns(
    String sql,
    List<Object?> parameters, {
    Duration? timeout,
  }) async {
    _check();
    return _connection._selectColumns(sql, parameters, timeout, this);
  }

  @override
  Future<int> execute(
    String sql,
    List<Object?> parameters, {
    Duration? timeout,
  }) async {
    _check();
    return _connection._execute(sql, parameters, timeout, this);
  }

  @override
  Future<Object?> value(
    String sql,
    List<Object?> parameters, {
    Duration? timeout,
  }) async {
    _check();
    return _connection._value(sql, parameters, timeout, this);
  }

  @override
  Future<void> script(String sql, {Duration? timeout}) async {
    _check();
    await _connection._script(sql, pgDeadline(timeout), this);
  }
}

/// A statement that the server keeps for a connection: its name there, its
/// columns, and the [PgStatements.generation] in which it was prepared.
final class _Kept {
  _Kept(this.name, this.columns, this.generation);

  final String name;
  final PgColumns? columns;
  final int generation;
}
