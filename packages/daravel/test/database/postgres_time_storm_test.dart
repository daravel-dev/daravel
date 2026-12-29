import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:postgres/postgres.dart' as pg;

import 'support/fake_postgres.dart';
import 'support/time_storm.dart';

/// Work whose time runs out under many callers at once, on a fake server, with
/// Daravel's own client and with `package:postgres`; how to give a seed is in
/// `time_storm.dart`. The one of MySQL is `time_storm_test.dart` in
/// daravel_mysql.
void main() {
  for (final client in PostgresClient.values) {
    timeStorms('everybody is told one thing, once, when time cancels: '
        '${client.name}', (random, onClose) async {
      final connections = 1 + random.nextInt(4);
      final shared = client == PostgresClient.package
          ? 0
          : const [0, 4, 8, 8][random.nextInt(4)];
      final server = _Server(random);
      await server.start();
      onClose(server.stop);
      final driver = PostgresDriver(
        host: '127.0.0.1',
        port: server.port,
        database: 'd',
        username: 'u',
        maxConnections: connections,
        sharedReads: shared,
        connectTimeout: const Duration(seconds: 30),
        queryTimeout: const Duration(seconds: 20),
        client: client,
        sslMode: PostgresSslMode.disable,
      )..poolWaits = (_) {};
      onClose(driver.close);
      await driver.connect();
      String read(int kind) => '$_read LIMIT ${kind + 1}';
      // Only a statement that was short goes out with others.
      for (var round = 0; round < 2; round++) {
        for (var kind = 0; kind < 24; kind++) {
          await Future.wait([
            for (var i = 0; i < connections; i++)
              driver.select(read(kind), [i]),
          ]);
        }
      }
      server
        ..isSlow = true
        ..together = 0
        ..asked.clear();
      return (
        driver: driver,
        setup: '$connections connections, shared reads $shared',
        connections: connections,
        read: read,
        inFlight: () => switch (driver.poolUsage()) {
          final usage? => usage.waiting + usage.inUse,
          null => 0,
        },
        // Of a read under way Daravel's client says so with a TimeoutException;
        // the package gives the server's own error (57014) when that heeded the
        // cancel, which it sends for nothing but time. Of one that still waited
        // for a connection it is a PgException. Another text is another limit:
        // that of connecting, or of the pool, which has thirty seconds here.
        isTimeUp: (Object error) => switch (error) {
          pg.ServerException(:final code) => code == '57014',
          TimeoutException(:final message?) || pg.PgException(:final message) =>
            message.startsWith('Query timed out'),
          _ => false,
        },
        slow: server.slow,
        wasAsked: server.asked.contains,
        together: client == PostgresClient.package
            ? null
            : () => server.together,
      );
    });
  }
}

const String _read = r'SELECT $1::int8 AS n';

/// Answers [_read] with its value and everything else with nothing, one batch
/// after the other in each session.
final class _Server {
  _Server(this._random);

  final Random _random;
  late final FakePostgres _fake;

  /// Whether one answer in twenty takes a little.
  bool isSlow = false;

  int get port => _fake.port;
  Future<void> stop() => _fake.stop();

  /// The values whose answers take longer.
  final Set<int> slow = {};

  /// The values asked for, since it was cleared.
  final Set<int> asked = {};

  /// How many of them came while their session had another to answer.
  int together = 0;

  /// By the secret that a cancel request has.
  final List<_Session> _sessions = [];
  final Expando<_Session> _states = Expando();

  Future<void> start() async {
    _fake = await FakePostgres.start(
      // Of a read that takes longer. For any other it comes too late.
      onCancel: (request) =>
          _sessions[ByteData.sublistView(request).getInt32(12)].cancel?.call(),
      onBatch: (session, type) {
        final messages = [...session.messages];
        session.messages.clear();
        if (type == '') {
          session
            ..socket.done.ignore()
            ..send(Reply.trustedWith(_sessions.length));
          _sessions.add(_states[session] = _Session());
          return;
        }
        final state = _states[session]!;
        // At once, and not in its turn: it may have to wait for others.
        var reply = <int>[];
        // What it has confirmed by the time a statement runs: a cancel comes
        // behind that.
        var before = const <int>[];
        for (final (type, body) in messages) {
          if (type == 'E') {
            before = [...reply];
          }
          reply.addAll(state.answer(type, body));
        }
        final value = state.takeAsked();
        if (value != null) {
          asked.add(value);
          if (state.unanswered++ > 0) {
            together++;
          }
        }
        state.last = state.last.then((_) async {
          if (slow.contains(value)) {
            if (await state.isCancelled(const Duration(milliseconds: 40))) {
              reply = [
                ...before,
                ...Reply.error(
                  '57014',
                  'canceling statement due to user request',
                ),
                ...Reply.ready(),
              ];
            }
          }
          if (isSlow && _random.nextInt(20) == 0) {
            await Future<void>.delayed(
              Duration(milliseconds: _random.nextInt(8)),
            );
          }
          if (value != null) {
            state.unanswered--;
          }
          session.send(reply);
        });
      },
    );
  }
}

/// One session of the [_Server]: what it knows, and what it was asked last.
final class _Session {
  final Map<String, String> _names = {};
  Uint8List? _tag;
  bool _isIn = false;

  /// The statement of the portal, and its first value.
  String _sql = '';
  Uint8List? _value;

  /// The reads not answered yet, and when all before are.
  int unanswered = 0;
  Future<void> last = Future<void>.value();

  /// Stops what takes longer now.
  void Function()? cancel;

  /// Whether that happens within [time].
  Future<bool> isCancelled(Duration time) async {
    final stopped = Completer<bool>();
    void end({required bool isStopped}) {
      if (!stopped.isCompleted) {
        stopped.complete(isStopped);
      }
    }

    cancel = () => end(isStopped: true);
    final timer = Timer(time, () => end(isStopped: false));
    final isStopped = await stopped.future;
    cancel = null;
    timer.cancel();
    return isStopped;
  }

  int? _asked;

  /// The value of the read that the last messages asked for, if they did.
  int? takeAsked() {
    final asked = _asked;
    _asked = null;
    return asked;
  }

  /// That of the portal, which comes as a text the first time.
  int get _number => switch (_value!) {
    final bytes when bytes.length == 8 => ByteData.sublistView(
      bytes,
    ).getInt64(0),
    final text => int.parse(latin1.decode(text)),
  };

  Uint8List get _ready => Reply.ready(_isIn ? 'T' : 'I');

  Uint8List _done(String sql) {
    final word = sql.trim().split(RegExp('[ ;]')).first;
    if (word == 'BEGIN' || word == 'COMMIT' || word == 'ROLLBACK') {
      _isIn = word == 'BEGIN';
    }
    return Reply.done(word == 'SELECT' ? 'SELECT 1' : word);
  }

  List<int> answer(String type, Uint8List body) {
    switch (type) {
      case 'Q':
        final sql = latin1.decode(body).split('\x00').first;
        return [
          for (final one in sql.split(';'))
            if (one.trim().isNotEmpty) ..._done(one),
          ..._ready,
        ];
      case 'P':
        final [name, sql, ...] = latin1.decode(body).split('\x00');
        _names[name] = sql;
        return Reply.message('1');
      case 'B':
        _bind(body);
        if (_sql.contains("set_config('application_name'")) {
          _tag = _value!;
        }
        return Reply.message('2');
      case 'D':
        final isStatement = body.first == 0x53;
        final sql = isStatement
            ? _names[latin1.decode(body.sublist(1, body.length - 1))]!
            : _sql;
        final isRead = sql.startsWith(_read);
        return [
          if (isStatement) ...Reply.parameters([if (isRead) 20]),
          if (isRead)
            ...Reply.columns({'n': 20})
          else if (sql.startsWith('SELECT pid'))
            ...Reply.columns({'pid': 23, 'started': 25, 'name': 25})
          else
            ...Reply.message('n'),
        ];
      case 'E':
        final isRead = _sql.startsWith(_read);
        if (isRead) {
          _asked = _number;
        }
        return [
          if (isRead)
            ...Reply.row([Reply.int64(_number)])
          else if (_sql.startsWith('SELECT pid'))
            ...Reply.row([Reply.int32(4711), latin1.encode('1.0'), _tag]),
          ..._done(_sql),
        ];
      case 'C':
        return Reply.message('3');
      case 'S':
        return _ready;
      case _:
        return const [];
    }
  }

  void _bind(Uint8List bind) {
    final data = ByteData.sublistView(bind);
    final start = bind.indexOf(0) + 1;
    final end = bind.indexOf(0, start);
    // The formats, then the count and the values.
    final at = end + 1 + 2 + 2 * data.getInt16(end + 1) + 2;
    _sql = _names[latin1.decode(bind.sublist(start, end))]!;
    _value = data.getInt16(at - 2) == 0
        ? null
        : bind.sublist(at + 4, at + 4 + data.getInt32(at));
  }
}
