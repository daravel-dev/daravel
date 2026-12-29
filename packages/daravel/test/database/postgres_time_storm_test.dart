import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';

import 'support/fake_postgres.dart';
import 'support/time_storm.dart';

/// Work whose time runs out under many callers at once, on a fake server, with
/// Daravel's own client and with `package:postgres`; how to give a seed is in
/// `time_storm.dart`. The one of MySQL is `time_storm_test.dart` in
/// daravel_mysql.
void main() {
  for (final client in PostgresClient.values) {
    timeStorms('everybody is told one thing, once, when time cancels: '
        '${client.name}', (random) async {
      final connections = 1 + random.nextInt(4);
      final shared = client == PostgresClient.package
          ? 0
          : const [0, 4, 8, 8][random.nextInt(4)];
      final server = _Server(random);
      await server.start();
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
      server.isSlow = true;
      return (
        driver: driver,
        setup: '$connections connections, shared reads $shared',
        connections: connections,
        read: read,
        inFlight: () => switch (driver.poolUsage()) {
          final usage? => usage.waiting + usage.inUse,
          null => 0,
        },
        close: () async {
          await server.stop();
          await driver.close();
        },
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

  /// Whether one answer in a hundred takes a little.
  bool isSlow = false;

  int get port => _fake.port;
  Future<void> stop() => _fake.stop();

  final Expando<Map<String, String>> _names = Expando();
  final Expando<Uint8List> _tags = Expando();
  final Expando<Future<void>> _last = Expando();
  final Expando<bool> _isIn = Expando();

  Future<void> start() async {
    _fake = await FakePostgres.start(
      onCancel: (_) {}, // It always comes too late.
      onBatch: (session, type) {
        final messages = [...session.messages];
        session.messages.clear();
        if (type == '') {
          session
            ..socket.done.ignore()
            ..send(Reply.trusted);
          return;
        }
        final before = _last[session] ?? Future<void>.value();
        _last[session] = before.then((_) async {
          if (isSlow && _random.nextInt(100) == 0) {
            await Future<void>.delayed(
              Duration(milliseconds: _random.nextInt(3)),
            );
          }
          try {
            session.send([
              for (final (type, body) in messages)
                ..._answer(session, type, body),
            ]);
          } on Object {
            // The client has gone.
          }
        });
      },
    );
  }

  /// The statement of the portal, and its first value.
  String _sql = '';
  Uint8List? _value;

  /// That, which comes as a text the first time.
  int get _number => switch (_value!) {
    final bytes when bytes.length == 8 => ByteData.sublistView(
      bytes,
    ).getInt64(0),
    final text => int.parse(latin1.decode(text)),
  };

  Uint8List _ready(FakeSession session) =>
      Reply.ready(_isIn[session] ?? false ? 'T' : 'I');

  Uint8List _done(FakeSession session, String sql) {
    final word = sql.trim().split(RegExp('[ ;]')).first;
    if (word == 'BEGIN' || word == 'COMMIT' || word == 'ROLLBACK') {
      _isIn[session] = word == 'BEGIN';
    }
    return Reply.done(word == 'SELECT' ? 'SELECT 1' : word);
  }

  List<int> _answer(FakeSession session, String type, Uint8List body) {
    final names = _names[session] ??= {};
    switch (type) {
      case 'Q':
        final sql = latin1.decode(body).split('\x00').first;
        return [
          for (final one in sql.split(';'))
            if (one.trim().isNotEmpty) ..._done(session, one),
          ..._ready(session),
        ];
      case 'P':
        final [name, sql, ...] = latin1.decode(body).split('\x00');
        names[name] = sql;
        return Reply.message('1');
      case 'B':
        _bind(names, body);
        if (_sql.contains("set_config('application_name'")) {
          _tags[session] = _value!;
        }
        return Reply.message('2');
      case 'D':
        final isStatement = body.first == 0x53;
        final sql = isStatement
            ? names[latin1.decode(body.sublist(1, body.length - 1))]!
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
        return [
          if (_sql.startsWith(_read))
            ...Reply.row([Reply.int64(_number)])
          else if (_sql.startsWith('SELECT pid'))
            ...Reply.row([
              Reply.int32(4711),
              latin1.encode('1.0'),
              _tags[session],
            ]),
          ..._done(session, _sql),
        ];
      case 'C':
        return Reply.message('3');
      case 'S':
        return _ready(session);
      case _:
        return const [];
    }
  }

  void _bind(Map<String, String> names, Uint8List bind) {
    final data = ByteData.sublistView(bind);
    final start = bind.indexOf(0) + 1;
    final end = bind.indexOf(0, start);
    // The formats, then the count and the values.
    final at = end + 1 + 2 + 2 * data.getInt16(end + 1) + 2;
    _sql = names[latin1.decode(bind.sublist(start, end))] ?? '';
    _value = data.getInt16(at - 2) == 0
        ? null
        : bind.sublist(at + 4, at + 4 + data.getInt32(at));
  }
}
