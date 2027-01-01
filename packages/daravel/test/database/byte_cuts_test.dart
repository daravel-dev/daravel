@Tags(['integration', 'resilience'])
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// One conversation with the server, ended at one byte after the other of what
/// each side sends: the login, a read, a write, a script, a transaction, a
/// statement that fails.
///
/// `DARAVEL_TEST_BYTES` is how far apart the bytes are (61 by default), 1 for
/// every one of them.
void main() {
  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url == null || url.isEmpty) {
    test('cut at every byte (DARAVEL_TEST_PG not set)', () {}, skip: true);
    return;
  }
  for (final client in ['daravel', 'package']) {
    group(
      'PostgreSQL, client $client,',
      () => byteCutTests(
        url,
        options: {'client': client},
        // The other client waits without end for the answer to a BEGIN.
        endings: client == 'package'
            ? [Ending.closed, Ending.reset]
            : Ending.values,
        table: 'byte_cuts_$client',
      ),
    );
  }
}

/// How the proxy ends a connection.
enum Ending { closed, reset, silent }

/// The tests, for the server at [url]; `daravel_mysql/test/byte_cuts_test.dart`
/// runs them on MySQL and MariaDB.
void byteCutTests(
  String url, {
  required String table,
  Map<String, Object?> options = const {},
  List<Ending> endings = Ending.values,
  Map<String, DatabaseDriverFactory> drivers = const {},
}) {
  final step = int.parse(Platform.environment['DARAVEL_TEST_BYTES'] ?? '61');
  final server = ConnectionConfig.fromUrl(url);

  DatabaseManager open(int? port) => DatabaseManager(
    DatabaseConfig(
      defaultConnection: server.driver,
      connections: {
        server.driver: ConnectionConfig(
          driver: server.driver,
          database: server.database,
          host: port == null ? server.host : '127.0.0.1',
          port: port ?? server.port,
          username: server.username,
          password: server.password,
          options: {
            ...server.options,
            ...options,
            'pool': port == null ? 2 : 1,
            'connect_timeout': 2,
            'query_timeout': 2,
          },
        ),
      },
    ),
    drivers: drivers,
  );

  late DatabaseManager admin;
  setUpAll(() async {
    admin = open(null);
    await admin.unprepared('DROP TABLE IF EXISTS $table');
    await admin.unprepared('CREATE TABLE $table (id INT PRIMARY KEY)');
    await admin.unprepared('INSERT INTO $table VALUES (-1)');
  });
  tearDownAll(() async {
    await admin.unprepared('DROP TABLE IF EXISTS $table');
    await admin.closeAll();
  });

  for (final (which, ending) in endings.indexed) {
    test('${ending.name} at any byte: an answer is right, a write is told as '
        'it is, and the next one works', () async {
      final whole = await _Case(
        open,
        table,
        (which + 1) * 10000000,
        server, //
        ending: ending,
        ofServer: true,
        at: 1 << 30,
      ).run();
      expect(whole.faults, isEmpty);
      expect(whole.told.values.toSet(), {'done'});
      final cases = [
        for (final ofServer in [true, false])
          for (
            var at = 0;
            at < (ofServer ? whole.ofServer : whole.ofClient);
            at += step
          )
            (ofServer: ofServer, at: at),
      ];
      final ran = <_Case>[];
      var next = 0;
      Future<void> work() async {
        while (next < cases.length) {
          final i = next++;
          final one = _Case(
            open,
            table,
            (which + 1) * 10000000 + (i + 1) * 10,
            server, //
            ending: ending,
            ofServer: cases[i].ofServer,
            at: cases[i].at,
          );
          ran.add(await one.run());
        }
      }

      final watch = Stopwatch()..start();
      await Future.wait([
        for (var i = 0; i < (ending == .silent ? 48 : 8); i++) work(),
      ]);
      // The server may still be busy with what it got last.
      await Future<void>.delayed(const Duration(seconds: 1));
      final rows = {
        for (final row in await admin.select('SELECT id FROM $table'))
          (row['id']! as num).toInt(),
      };
      for (final one in ran) {
        one.judge(rows);
      }
      final told = <String, int>{};
      for (final one in ran) {
        for (final MapEntry(:key, :value) in one.told.entries) {
          told.update('$key $value', (n) => n + 1, ifAbsent: () => 1);
        }
      }
      // For whoever hunts with it.
      // ignore: avoid_print
      print(
        '${ran.length} cases, ${ran.where((one) => one.wasCut).length} cut, '
        'of ${whole.ofServer} and ${whole.ofClient} bytes, '
        '${watch.elapsed.inSeconds} s: '
        '${(told.entries.map((e) => '${e.key}: ${e.value}').toList()..sort()).join(', ')}',
      );
      final faults = [
        for (final one in ran)
          for (final fault in one.faults) '$one: $fault',
      ];
      expect(faults, isEmpty, reason: '${faults.length} faults');
    }, timeout: const Timeout(Duration(minutes: 9)));
  }
}

final class _Case {
  _Case(
    this._open,
    this._table,
    this._id,
    this._server, {
    required this.ending,
    required bool ofServer,
    required this.at,
  }) : _cutsServer = ofServer;

  final DatabaseManager Function(int? port) _open;
  final String _table;
  final int _id;
  final ConnectionConfig _server;
  final Ending ending;
  final bool _cutsServer;
  final int at;

  /// What was said of each step: `done`, `doubt`, `not done`, or an error of
  /// another kind.
  final Map<String, String> told = {};
  final List<String> faults = [];
  int ofServer = 0, ofClient = 0;
  bool wasCut = false;

  /// The rows of each write.
  Map<String, List<int>> get _writes => {
    'insert': [_id + 1],
    'script': [_id + 2, _id + 3],
    'transaction': [_id + 4, _id + 5],
    'last': [_id + 6],
  };

  @override
  String toString() =>
      '${ending.name} at $at of the ${_cutsServer ? 'server' : 'client'}, '
      '$told';

  void judge(Set<int> rows) {
    for (final MapEntry(key: write, value: ids) in _writes.entries) {
      final there = ids.where(rows.contains).length;
      final isFine = switch (told[write]) {
        'done' => there == ids.length,
        'not done' => there == 0,
        // One transaction is saved as a whole, or not at all.
        'doubt' ||
        'late' => write != 'transaction' || there == 0 || there == ids.length,
        _ => false,
      };
      if (!isFine) {
        faults.add('$write was told as ${told[write]}, with $there rows');
      }
    }
    if (told.values.where((it) => it != 'done').length > 1) {
      faults.add('more than one of them failed');
    }
  }

  Future<_Case> run() async {
    final ended = Completer<void>();
    unawaited(
      runZonedGuarded(
            () async {
              final listener = await ServerSocket.bind(
                InternetAddress.loopbackIPv4,
                0,
              );
              // Not in this zone: what its sockets say is not said by the client.
              Zone.root.run(
                () => listener.listen(
                  (client) => runZonedGuarded(() => _serve(client), (_, _) {}),
                ),
              );
              final db = _open(listener.port);
              try {
                await _talk(db);
              } on Object catch (error) {
                faults.add('it ended with $error');
              }
              await db
                  .closeAll()
                  .timeout(const Duration(seconds: 8))
                  .onError((error, _) => faults.add('closeAll: $error'));
              await listener.close();
              for (final socket in _sockets) {
                socket.destroy();
              }
              // An error nobody listens to comes a moment later.
              await Future<void>.delayed(const Duration(milliseconds: 20));
              ended.complete();
            },
            (error, _) => faults.add(
              'unhandled ${'$error'.replaceAll(RegExp(r'port = \d+'), 'port')}',
            ),
          ) ??
          Future<void>.value(),
    );
    await ended.future;
    return this;
  }

  Future<void> _talk(DatabaseManager db) async {
    QueryBuilder rows() => db.table(_table);
    await _step('read', () async {
      final row = await db.select('SELECT ? AS a, ? AS b', ['$_id', 'é']);
      return '${row.single}' == '{a: $_id, b: é}' ? null : '$row';
    });
    await _step('insert', () async {
      await rows().insert({'id': _id + 1});
      return null;
    });
    await _step('script', () async {
      if (ending == .silent) {
        // A script has no limit of time: the server may be long at one.
        await rows().insert([
          {'id': _id + 2},
          {'id': _id + 3},
        ]);
        return null;
      }
      await db.unprepared(
        'INSERT INTO $_table VALUES (${_id + 2}); '
        'INSERT INTO $_table VALUES (${_id + 3})',
      );
      return null;
    });
    await _step('transaction', () async {
      return db.transaction(() async {
        await rows().insert({'id': _id + 4});
        final n = await rows().where('id', _id + 4).count();
        await rows().insert({'id': _id + 5});
        return n == 1 ? null : 'it sees $n rows of its own';
        // MySQL and MariaDB hold a statement in a transaction to no other limit.
      }, timeout: ending == .silent ? const Duration(seconds: 3) : null);
    });
    await _step('refused', () async {
      try {
        await rows().insert({'id': -1});
      } on UniqueConstraintViolationException {
        return null;
      }
      return 'a second row with one key';
    });
    await _step('count', () async {
      final ids = [
        for (final row
            in await rows()
                .where('id', '>', _id)
                .where('id', '<', _id + 10)
                .get())
          (row['id']! as num).toInt(),
      ];
      for (final MapEntry(key: write, value: its) in _writes.entries) {
        if (told[write] == 'done' && !its.every(ids.contains) ||
            told[write] == 'not done' && its.any(ids.contains)) {
          return '$write is ${told[write]}, and the rows are $ids';
        }
      }
      return null;
    });
    await _step('last', () async {
      await rows().insert({'id': _id + 6});
      return null;
    });
  }

  /// Runs [body], which answers what is wrong with its result.
  Future<void> _step(String name, Future<String?> Function() body) async {
    final watch = Stopwatch()..start();
    try {
      // Opening a connection and a statement have 2 s each, a transaction 3 s
      // and its ROLLBACK 7 s more.
      final wrong = await body().timeout(const Duration(seconds: 13));
      told[name] = 'done';
      if (wrong != null) {
        faults.add('$name: $wrong');
      }
    } on Object catch (error) {
      told[name] = switch (error) {
        _ when DatabaseManager.isUnknownCommit(error) => 'doubt',
        UnknownWriteException() => 'doubt',
        DatabaseUnreachableException() => 'not done',
        TransactionTimeoutException() => 'late',
        // Its time was up, and nobody says more: the server may still run it.
        PoolExhaustedException() => 'no connection',
        QueryException(:final previous)
            when previous is TimeoutException ||
                '$previous'.contains('TimeoutException') ||
                // So says `package:postgres`, when it could not stop it either.
                '$previous'.contains('Query cancellation failed') =>
          'late',
        QueryException(:final previous) =>
          '${error.runtimeType} of ${previous.runtimeType}',
        _ => '${error.runtimeType}',
      };
      if (watch.elapsed > const Duration(seconds: 12)) {
        faults.add('$name hangs');
      }
    }
  }

  final List<Socket> _sockets = [];
  bool _isFirst = true;

  Future<void> _serve(Socket client) async {
    final isCut = _isFirst;
    _isFirst = false;
    final server = await Socket.connect(_server.host!, _server.port!);
    for (final socket in [client, server]) {
      socket
        ..setOption(SocketOption.tcpNoDelay, true)
        ..done.ignore();
      _sockets.add(socket);
    }
    var isOver = false;
    void end() {
      isOver = true;
      for (final socket in [client, server]) {
        if (ending == .reset && wasCut) {
          // SO_LINGER of no time: the other side reads a reset, not an end.
          if (Platform.isLinux) {
            socket.setRawOption(
              RawSocketOption(1, 13, Uint8List(8)..first = 1),
            );
          }
        }
        socket.destroy();
      }
    }

    void pass(Socket from, Socket to, {required bool isServer}) {
      from.listen(
        (bytes) async {
          if (isOver) {
            return;
          }
          final before = isServer ? ofServer : ofClient;
          if (isCut) {
            isServer ? ofServer += bytes.length : ofClient += bytes.length;
          }
          if (!isCut ||
              isServer != _cutsServer ||
              before + bytes.length <= at) {
            to.add(bytes);
            return;
          }
          wasCut = true;
          isOver = true;
          to.add(Uint8List.sublistView(bytes, 0, at - before));
          if (ending == .silent) {
            return;
          }
          try {
            await to.flush();
          } on Object {
            // It has ended by itself.
          }
          end();
        },
        onError: (_) {},
        onDone: () {
          if (!isOver || ending == .silent) {
            end();
          }
        },
      );
    }

    pass(client, server, isServer: false);
    pass(server, client, isServer: true);
  }
}
