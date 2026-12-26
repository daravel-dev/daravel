import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../../support/no_delay.dart';

/// Messages as a PostgreSQL server writes them.
abstract final class Reply {
  static Uint8List message(String type, [List<int> body = const []]) =>
      Uint8List.fromList([
        type.codeUnitAt(0),
        ...int32(body.length + 4),
        ...body,
      ]);

  static List<int> int16(int value) => [value >> 8 & 255, value & 255];

  static List<int> int32(int value) =>
      (ByteData(4)..setInt32(0, value)).buffer.asUint8List();

  static List<int> int64(int value) =>
      (ByteData(8)..setInt64(0, value)).buffer.asUint8List();

  static List<int> text(String value) => [...utf8.encode(value), 0];

  static Uint8List authentication(int kind, [List<int> body = const []]) =>
      message('R', [...int32(kind), ...body]);

  static Uint8List key(int pid, int secret) =>
      message('K', [...int32(pid), ...int32(secret)]);

  static Uint8List ready([String status = 'I']) =>
      message('Z', [status.codeUnitAt(0)]);

  /// What a server that trusts everybody says first.
  static List<int> get trusted => trustedWith(42);

  /// [trusted], with the [secret] that a cancel request for the session names.
  static List<int> trustedWith(int secret) => [
    ...authentication(0),
    ...message('S', [...text('server_version'), ...text('17.0')]),
    ...key(4711, secret),
    ...ready(),
  ];

  static Uint8List columns(Map<String, int> types) => message('T', [
    ...int16(types.length),
    for (final MapEntry(:key, :value) in types.entries) ...[
      ...text(key),
      ...int32(0),
      ...int16(0),
      ...int32(value),
      ...int16(-1),
      ...int32(-1),
      ...int16(1),
    ],
  ]);

  /// The types of the parameters of a statement.
  static Uint8List parameters(List<int> types) => message('t', [
    ...int16(types.length),
    for (final type in types) ...int32(type),
  ]);

  static Uint8List row(List<List<int>?> values) => message('D', [
    ...int16(values.length),
    for (final value in values)
      if (value == null)
        ...int32(-1)
      else ...[
        ...int32(value.length),
        ...value,
      ],
  ]);

  static Uint8List error(
    String code,
    String text, {
    String severity = 'ERROR',
    String? routine,
  }) => message('E', [
    ...Reply.text('S$severity'),
    ...Reply.text('V$severity'),
    ...Reply.text('C$code'),
    ...Reply.text('M$text'),
    if (routine != null) ...Reply.text('R$routine'),
    0,
  ]);

  /// An error of PgBouncer itself, which has no other fields.
  static Uint8List pooler(String text, {String severity = 'FATAL'}) =>
      message('E', [
        ...Reply.text('S$severity'),
        ...Reply.text('C08P01'),
        ...Reply.text('M$text'),
        0,
      ]);

  static Uint8List done(String tag) => message('C', text(tag));

  /// The reply to Parse, Bind, Describe, Execute, Close, Sync.
  static List<int> result(
    Map<String, int> types,
    List<List<List<int>?>> rows, {
    String status = 'I',
  }) => [
    ...message('1'),
    ...message('2'),
    ...columns(types),
    for (final values in rows) ...row(values),
    ...done('SELECT ${rows.length}'),
    ...message('3'),
    ...ready(status),
  ];
}

/// One client of a [FakePostgres].
final class FakeSession {
  FakeSession(this.socket);

  final Completer<void> _left = Completer<void>();

  /// Completes once the client has closed its side.
  Future<void> get left => _left.future;

  final Socket socket;

  /// The messages read, as their type and body; the startup message, which has
  /// no type, is ''.
  final List<(String, Uint8List)> messages = [];

  /// As a [Uint8List]: Windows takes 64 KiB with each write, and `dart:io`
  /// copies all that is left of any other list for each of them. 40 MB took
  /// longer than the client that is tested waits.
  void send(List<int> bytes) => socket.add(Uint8List.fromList(bytes));
}

/// A server that answers as a test tells it: the startup message, and every
/// batch that ends in Sync or is a Query or a password.
final class FakePostgres {
  FakePostgres._(this.port, this._close);

  static Future<FakePostgres> start({
    required FutureOr<void> Function(FakeSession session, String last) onBatch,
    FutureOr<void> Function(Uint8List request)? onCancel,
    SecurityContext? tls,
  }) async {
    final address = InternetAddress.loopbackIPv4;
    final FakePostgres fake;
    final Stream<Socket> clients;
    if (tls != null) {
      // From the first byte: whoever is in front has answered the SSLRequest.
      final server = await SecureServerSocket.bind(address, 0, tls);
      fake = FakePostgres._(server.port, server.close);
      clients = server;
    } else {
      final server = await ServerSocket.bind(address, 0);
      fake = FakePostgres._(server.port, server.close);
      clients = server;
    }
    clients.listen((socket) {
      noDelay(socket);
      fake.sessions++;
      final session = FakeSession(socket);
      fake._sockets.add(socket);
      final pending = BytesBuilder();
      var isOpen = false;
      socket.done.ignore();
      socket.listen(
        (chunk) async {
          pending.add(chunk);
          var bytes = pending.takeBytes();
          while (bytes.length >= (isOpen ? 5 : 8)) {
            final data = ByteData.sublistView(bytes);
            final length = isOpen ? 1 + data.getInt32(1) : data.getInt32(0);
            if (bytes.length < length) {
              break;
            }
            final message = Uint8List.sublistView(bytes, 0, length);
            bytes = Uint8List.sublistView(bytes, length);
            if (!isOpen && data.getInt32(4) == 80877102) {
              await onCancel?.call(message);
              socket.destroy();
              return;
            }
            final type = isOpen ? String.fromCharCode(message[0]) : '';
            session.messages.add((
              type,
              Uint8List.sublistView(message, isOpen ? 5 : 8),
            ));
            isOpen = true;
            if (const {'', 'S', 'Q', 'p'}.contains(type)) {
              await onBatch(session, type);
            }
          }
          pending.add(bytes);
        },
        onDone: () {
          session._left.complete();
          // Else each client that left keeps a file here until [stop].
          socket.destroy();
        },
        onError: (_) {},
        cancelOnError: true,
      );
    });
    return fake;
  }

  final int port;
  final Future<void> Function() _close;
  final List<Socket> _sockets = [];

  /// The connections that came, cancel requests too.
  int sessions = 0;

  Future<void> stop() async {
    await _close();
    for (final socket in _sockets) {
      socket.destroy();
    }
  }
}

/// Answers the batches of one connection as PostgreSQL does: statement by
/// statement, after an error nothing more up to the Sync, and with the state
/// of the transaction in every ReadyForQuery.
final class FakeTransactions {
  /// [errors] by the statement they answer; [tags] other than its first word.
  FakeTransactions({
    Map<String, FutureOr<List<int>?> Function()>? errors,
    this.tags = const {},
    this.replies = const {},
  }) : errors = errors ?? {};

  /// Awaited before a statement is answered; what it gives is an error to
  /// answer with, null for none.
  final Map<String, FutureOr<List<int>?> Function()> errors;
  final Map<String, String> tags;

  /// Everything up to the ReadyForQuery, in place of a plain reply.
  final Map<String, List<int>> replies;

  /// What the server says on its own right after a batch that ends with this
  /// statement, in the same write.
  final Map<String, List<int>> after = {};

  /// `I`, `T` or `E`.
  String status = 'I';

  /// The rows of the statements `INSERT n` that a COMMIT has kept.
  final List<int> committed = [];
  final List<int> _rows = [];
  final List<(String, int)> _savepoints = [];

  /// Fails the statement of this number, counted from 1 with every one that
  /// runs, but for a ROLLBACK.
  int? failAt;

  /// How many ran since this was set to 0.
  int ran = 0;

  /// Every statement that ran or failed, with the state before it.
  final List<String> seen = [];

  /// The statements of each batch, sent and skipped ones.
  final List<List<String>> batches = [];

  /// The statements by the name they were prepared with.
  final Map<String, String> _named = {};

  /// How many times a statement was parsed, by its text.
  final Map<String, int> parsed = {};

  List<String> _read(FakeSession session) {
    final batch = <String>[];
    for (final (type, body) in session.messages) {
      // As text only as far as the names and the statement go.
      final words = latin1.decode(body).split('\x00');
      switch (type) {
        case 'P':
          _named[words[0]] = words[1];
          parsed[words[1]] = (parsed[words[1]] ?? 0) + 1;
        case 'B':
          batch.add(_named[words[1]]!);
        case 'Q':
          batch.addAll([
            for (final part in words[0].split(';'))
              if (part.trim().isNotEmpty) part.trim(),
          ]);
      }
    }
    return batch;
  }

  Future<void> answer(FakeSession session, String last) async {
    final batch = _read(session);
    batches.add(batch);
    session.messages.clear();
    final reply = <int>[];
    for (final sql in batch) {
      seen.add('$status $sql');
      final ends =
          sql == 'COMMIT' ||
          sql == 'ROLLBACK' ||
          sql.startsWith('PREPARE TRANSACTION');
      final heals = sql.startsWith('ROLLBACK TO');
      if (sql != 'ROLLBACK') {
        ran++;
      }
      final error =
          await errors[sql]?.call() ??
          (ran == failAt && sql != 'ROLLBACK'
              ? Reply.error('57014', 'statement $ran canceled')
              : null) ??
          (status == 'E' && !ends && !heals
              ? Reply.error('25P02', 'aborted')
              : null) ??
          _apply(sql);
      if (error != null) {
        status = status == 'I' || ends ? 'I' : 'E';
        if (ends) {
          _end();
        }
        reply.addAll(error);
        break;
      }
      final failed = status == 'E' && sql == 'COMMIT';
      reply.addAll([
        ...Reply.message('1'),
        ...Reply.message('2'),
        ...replies[sql] ??
            Reply.done(
              tags[sql] ?? (failed ? 'ROLLBACK' : sql.split(' ').first),
            ),
        ...Reply.message('3'),
      ]);
      if (ends) {
        if (sql == 'COMMIT' && !failed) {
          committed.addAll(_rows);
        }
        _end();
        status = 'I';
      } else if (sql == 'BEGIN' || heals) {
        status = 'T';
      }
    }
    session.send([...reply, ...Reply.ready(status), ...?after[batch.last]]);
  }

  void _end() {
    _rows.clear();
    _savepoints.clear();
  }

  /// Rows and savepoints; what it gives is an error.
  List<int>? _apply(String sql) {
    switch (sql.split(' ')) {
      case ['INSERT', final row]:
        (status == 'I' ? committed : _rows).add(int.parse(row));
      case ['SAVEPOINT', final name]:
        _savepoints.add((name, _rows.length));
      case ['RELEASE', 'SAVEPOINT', final name] ||
          ['ROLLBACK', 'TO', 'SAVEPOINT', final name]:
        final at = _savepoints.lastIndexWhere((one) => one.$1 == name);
        if (at < 0) {
          return Reply.error('3B001', 'savepoint "$name" does not exist');
        }
        if (sql.startsWith('RELEASE')) {
          _savepoints.length = at;
        } else {
          _savepoints.length = at + 1;
          _rows.length = _savepoints[at].$2;
        }
    }
    return null;
  }
}
