import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

import 'support/fake_mysql.dart';

/// A server started with `innodb_rollback_on_timeout` ends the whole
/// transaction at a lock wait timeout (1205), and its error does not say so.
/// What the body sent after it would be saved at once, statement by statement.
void main() {
  late FakeMySql server;
  late bool rollsBack;

  /// How many of the next questions (`DO 0`) the server answers with an error.
  late int refuses;

  /// Whether the server has a transaction open, and what it has saved.
  late bool isOpen;
  late List<String> pending;
  late List<String> saved;

  Future<MySqlDriver> open(StatementTimeoutMode mode) async {
    server = await FakeMySql.start();
    addTearDown(server.close);
    isOpen = false;
    refuses = 0;
    pending = [];
    saved = [];
    server.other = (command, text) {
      if (command != 0x03) {
        return null;
      }
      if (text.contains('VERSION()')) {
        return MySqlReply.texts({'v': '8.4.0'});
      }
      if (text.startsWith('UPDATE')) {
        if (rollsBack) {
          isOpen = false;
          pending.clear();
        }
        return MySqlReply.error(1205, 'Lock wait timeout exceeded');
      }
      if (text == 'DO 0' && refuses > 0) {
        refuses--;
        return MySqlReply.error(1317, 'Query execution was interrupted');
      }
      if (text == 'START TRANSACTION') {
        isOpen = true;
      } else if (text == 'COMMIT' || text == 'ROLLBACK') {
        if (text == 'COMMIT') saved.addAll(pending);
        pending.clear();
        isOpen = false;
      } else if (text.startsWith('INSERT')) {
        (isOpen ? pending : saved).add(text);
      }
      return MySqlReply.ok(1, isOpen ? 3 : 2);
    };
    final db = MySqlDriver(
      host: '127.0.0.1',
      port: server.port,
      database: 'd',
      username: 'u',
      password: 'p',
      maxConnections: 1,
      statementTimeoutMode: mode,
      onWarning: (_) {},
    );
    addTearDown(db.close);
    await db.connect();
    return db;
  }

  /// Fails with the lock wait timeout, which the body catches.
  Future<void> waitInVain(QueryExecutor tx) => expectLater(
    tx.execute('UPDATE t SET n = 1'),
    throwsA(isA<MySQLServerException>()),
  );
  final isEnded = isA<MySQLServerException>()
      .having((e) => e.errorCode, 'errorCode', 1205)
      .having((e) => e.message, 'message', contains('rolled back by'));

  for (final mode in StatementTimeoutMode.values) {
    test('nothing more of a transaction is sent that the server has rolled '
        'back at a lock wait timeout, $mode', () async {
      rollsBack = true;
      final db = await open(mode);
      Object? second;
      await expectLater(
        db.transaction((tx) async {
          await tx.execute('INSERT INTO t VALUES (1)');
          await waitInVain(tx);
          await tx.execute('INSERT INTO t VALUES (2)').catchError((Object e) {
            second = e;
            return 0;
          });
          // Whatever catches that too.
          await Future.wait([
            for (var i = 3; i < 5; i++)
              tx.execute('INSERT INTO t VALUES ($i)').catchError((_) => 0),
          ]);
        }),
        throwsA(isEnded),
      );
      expect(second, isEnded);
      expect(saved, isEmpty);
      expect(server.texts, isNot(contains('COMMIT')));
      // The connection goes on.
      await db.transaction((tx) => tx.execute('INSERT INTO t VALUES (9)'));
      expect(saved, ['INSERT INTO t VALUES (9)']);
    });

    for (final (moment, first) in [('after it', true), ('with it', false)]) {
      test('also when the body sends several at once $moment, $mode', () async {
        rollsBack = true;
        final db = await open(mode);
        await expectLater(
          db.transaction((tx) async {
            final waits = waitInVain(tx);
            if (first) await waits;
            await Future.wait([
              waits,
              for (var i = 2; i < 6; i++)
                tx.execute('INSERT INTO t VALUES ($i)').catchError((_) => 0),
            ]);
          }),
          throwsA(isEnded),
        );
        expect(saved, isEmpty);
      });
    }

    test(
      'nor when the question about it fails: it is asked again, $mode',
      () async {
        rollsBack = true;
        final db = await open(mode);
        Future<Object?> insert(QueryExecutor tx, int i) => tx
            .execute('INSERT INTO t VALUES ($i)')
            .then<Object?>((n) => n, onError: (Object e) => e);
        final told = <Object?>[];
        await expectLater(
          db.transaction((tx) async {
            await tx.execute('INSERT INTO t VALUES (1)');
            await waitInVain(tx);
            refuses = 2;
            for (var i = 2; i < 6; i++) {
              told.add(await insert(tx, i));
            }
          }),
          throwsA(isEnded),
        );
        final interrupted = isA<MySQLServerException>().having(
          (e) => e.errorCode,
          'errorCode',
          1317,
        );
        expect(told, [interrupted, interrupted, isEnded, isEnded]);
        expect(saved, isEmpty);

        // Nor is one saved whose last question has no answer.
        await expectLater(
          db.transaction((tx) async {
            await waitInVain(tx);
            refuses = 1;
          }),
          throwsA(interrupted),
        );
        expect(server.texts, isNot(contains('COMMIT')));
        expect(saved, isEmpty);
      },
    );

    test('a transaction whose statement alone was undone goes on, and is asked '
        'about once, $mode', () async {
      rollsBack = false;
      final db = await open(mode);
      await db.transaction((tx) async {
        await tx.execute('INSERT INTO t VALUES (1)');
        await waitInVain(tx);
        await tx.execute('INSERT INTO t VALUES (2)');
        await tx.execute('INSERT INTO t VALUES (3)');
      });
      expect(saved, [for (var i = 1; i < 4; i++) 'INSERT INTO t VALUES ($i)']);
      expect(server.texts.where((text) => text == 'DO 0'), hasLength(1));
    });
  }

  test('a body that catches the lock wait timeout and sends nothing more is '
      'not reported as saved', () async {
    rollsBack = true;
    final db = await open(StatementTimeoutMode.server);
    await expectLater(
      db.transaction((tx) async {
        await tx.execute('INSERT INTO t VALUES (1)');
        await waitInVain(tx);
      }),
      throwsA(isEnded),
    );
    expect(saved, isEmpty);
  });

  test('DB.transaction runs again what was rolled back whole', () async {
    rollsBack = true;
    await (await open(StatementTimeoutMode.server)).close();
    final manager = DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'mysql',
        connections: {
          'mysql': ConnectionConfig(
            driver: 'mysql',
            database: 'd',
            host: '127.0.0.1',
            port: server.port,
            username: 'u',
            password: 'p',
            options: const {'pool': 1},
          ),
        },
      ),
      drivers: const {'mysql': MySqlDriver.fromConfig},
    );
    addTearDown(manager.closeAll);
    var runs = 0;
    await manager.transaction(() async {
      runs++;
      await manager.statement('INSERT INTO t VALUES ($runs)');
      if (runs == 1) {
        try {
          await manager.statement('UPDATE t SET n = 1');
        } on QueryException {
          // Tries something else.
        }
        await manager.statement('INSERT INTO t VALUES (7)');
      }
    }, attempts: 2);
    expect(runs, 2);
    expect(saved, ['INSERT INTO t VALUES (2)']);
  });
}
