import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:daravel/database_driver.dart' show SavepointExecutor, SeenEnds;
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart' hide addTearDown, printOnFailure;

import '../../daravel/test/support/side_by_side.dart';
import 'support/fake_mysql.dart';

/// A server for [driver], which has one connection and a second for a
/// statement.
Future<(FakeMySql, MySqlDriver)> _start({
  StatementTimeoutMode mode = StatementTimeoutMode.server,
  bool isMariaDb = false,
}) async {
  final server = await FakeMySql.start();
  final driver = MySqlDriver(
    host: '127.0.0.1',
    port: server.port,
    database: 'd',
    username: 'u',
    password: 'p',
    dialect: isMariaDb ? SqlDialect.mariadb : SqlDialect.mysql,
    maxConnections: 1,
    queryTimeout: const Duration(seconds: 1),
    statementTimeoutMode: mode,
  );
  addTearDown(() async {
    await server.close();
    await driver.close();
  });
  final version = isMariaDb ? '11.8.2-MariaDB' : '8.4.0';
  server.other = (_, text) =>
      text.contains('VERSION()') ? MySqlReply.texts({'v': version}) : null;
  await driver.connect();
  return (server, driver);
}

/// What [work] fails with; it has twice the time it may take.
Future<Object?> _errorOf(Future<Object?> work, {int seconds = 12}) => work
    .then<Object?>((_) => null, onError: (Object error) => error)
    .timeout(Duration(seconds: seconds), onTimeout: () => 'no end');

/// A server that stops answering without closing the connection.
void main() => sideBySide('a transaction that hangs', atOnce: 6, transactions);

void transactions(Cases cases) {
  final Cases(:test, :alone, :group) = cases;
  const query = 0x03, prepare = 0x16;

  // MySqlDriver.backstopGrace is five seconds: both ways at once.
  Future<void> inBothModes(
    Future<void> Function(FakeMySql server, MySqlDriver driver) body, {
    List<StatementTimeoutMode> modes = StatementTimeoutMode.values,
  }) => Future.wait([
    for (final mode in modes)
      _start(mode: mode).then((made) => body(made.$1, made.$2)),
  ]);

  test('no answer to START TRANSACTION: the server is gone, nothing has '
      'run, and the next statement has a connection', () async {
    await inBothModes((server, driver) async {
      server.mutes = (_, text) => text == 'START TRANSACTION';
      var runs = 0;
      final error = await _errorOf(driver.transaction((tx) async => runs++));
      expect(error, isA<TimeoutException>());
      expect('$error', contains('START TRANSACTION'));
      expect(driver.isUnreachable(error!), isTrue);
      expect(runs, 0);
      expect((await driver.select('SELECT ? AS n', [3])).single['n'], 3);
    });
  }, timeout: const Timeout(Duration(seconds: 25)));

  test('no answer to COMMIT: nobody knows whether it was saved, and the next '
      'statement has a connection', () async {
    await inBothModes((server, driver) async {
      server.mutes = (_, text) => text == 'COMMIT';
      final error = await _errorOf(
        driver.transaction((tx) => tx.select('SELECT ? AS n', [1])),
      );
      expect(error, isA<UnknownCommitException>());
      expect(driver.isUnreachable(error!), isFalse);
      expect(server.texts, isNot(contains('ROLLBACK')));
      expect((await driver.select('SELECT ? AS n', [3])).single['n'], 3);
    });
  }, timeout: const Timeout(Duration(seconds: 25)));

  test('no answer to a SELECT, which the server itself ends in time: it is '
      'gone, whatever the body waits for', () async {
    Future<void> lose({required bool isMariaDb, required bool isKept}) async {
      final (server, driver) = await _start(isMariaDb: isMariaDb);
      server.before = (value) async {
        if (value == 1) await Completer<void>().future;
      };
      Future<Object?> run(QueryExecutor tx, int value) =>
          tx.select('SELECT ? AS n', [value]);
      Object? then;
      final error = await _errorOf(
        driver.transaction((tx) async {
          if (isKept) await run(tx, 2);
          try {
            return await run(tx, 1);
          } finally {
            then = await _errorOf(run(tx, 2));
          }
        }),
      );
      expect(
        error,
        isA<StatementTimeoutException>()
            .having((e) => e.isUnanswered, 'isUnanswered', isTrue)
            .having((e) => e.timeout, 'timeout', const Duration(seconds: 1)),
      );
      expect('$then', contains('connection closed'));
      expect((await driver.select('SELECT ? AS n', [3])).single['n'], 3);
    }

    await Future.wait([
      for (final isMariaDb in [false, true])
        for (final isKept in [false, true])
          lose(isMariaDb: isMariaDb, isKept: isKept),
    ]);
  }, timeout: const Timeout(Duration(seconds: 25)));

  test('no answer where a server always has one at once, to a savepoint or '
      'when a SELECT is prepared: it is gone too', () async {
    Future<void> lose(
      bool Function(int command, String text) mutes,
      Future<Object?> Function(QueryExecutor tx) body, {
      List<StatementTimeoutMode> modes = StatementTimeoutMode.values,
    }) => inBothModes(modes: modes, (server, driver) async {
      server.mutes = mutes;
      expect(
        await _errorOf(driver.transaction(body)),
        isA<StatementTimeoutException>(),
      );
      expect((await driver.select('SELECT ? AS n', [3])).single['n'], 3);
    });

    await Future.wait([
      lose(
        (command, text) => command == query && text == 'SAVEPOINT s',
        (tx) => SavepointExecutor.set(tx, 's'),
      ),
      lose(
        (command, text) => command == query && text == 'RELEASE SAVEPOINT s',
        (tx) => SavepointExecutor.release(tx, 's'),
      ),
      // Which a server refuses to prepare, at once.
      lose(
        (command, text) =>
            command == prepare && text == 'ROLLBACK TO SAVEPOINT s',
        (tx) => SavepointExecutor.rollbackTo(tx, 's'),
      ),
      lose(
        (command, text) => command == prepare && text == 'SELECT 7',
        (tx) => tx.select('SELECT 7'),
      ),
      // With the timeouts of the client a write has its limit too.
      lose(
        modes: [StatementTimeoutMode.client],
        (command, text) => command == prepare && text.startsWith('UPDATE'),
        (tx) => tx.execute('UPDATE t SET n = 1'),
      ),
    ]);
  }, timeout: const Timeout(Duration(seconds: 25)));

  test('no answer when the server is asked whether an error has ended the '
      'transaction: it is gone too', () async {
    await inBothModes((server, driver) async {
      server
        ..fails.add(1)
        ..killError = (1205, 'Lock wait timeout exceeded')
        ..mutes = ((_, text) => text == 'DO 0')
        // One is open now, says the server.
        ..other = (_, text) =>
            text == 'START TRANSACTION' ? MySqlReply.ok(1, 3) : null;
      final error = await _errorOf(
        driver.transaction<void>((tx) async {
          await tx.execute('UPDATE t SET n = ?', [1]).catchError((_) => 0);
          await (tx as SeenEnds).settleEnds();
        }),
      );
      expect(server.texts, isNot(contains('COMMIT')));
      expect(error, isA<MySQLClientException>());
      expect(driver.isUnreachable(error!), isTrue);
      expect((await driver.select('SELECT ? AS n', [3])).single['n'], 3);
    });
  }, timeout: const Timeout(Duration(seconds: 25)));

  test('a write in a transaction on MySQL, which no server ends, has its '
      'time, and so has one that waits for its turn', () async {
    final (server, driver) = await _start();
    server.before = (value) async {
      if (value == 1) await Future<void>.delayed(const Duration(seconds: 7));
    };
    final rows = await driver
        .transaction(
          (tx) => Future.wait([
            tx.execute('UPDATE t SET n = ?', [1]).then((_) => const []),
            tx.select('SELECT ? AS n', [2]),
          ]),
        )
        .timeout(const Duration(seconds: 12));
    expect(rows.last.single, {'n': 2});
  }, timeout: const Timeout(Duration(seconds: 25)));

  test('a write that MariaDB stops is answered when what it wrote is undone: '
      'the transaction goes on', () async {
    final (server, driver) = await _start(isMariaDb: true);
    server
      ..fails.add(1)
      ..killError = (1969, 'Query execution was interrupted')
      ..before = (value) async {
        if (value == 1) await Future<void>.delayed(const Duration(seconds: 7));
      };
    Object? stopped;
    final written = await driver
        .transaction((tx) async {
          stopped = await _errorOf(tx.execute('UPDATE t SET n = ?', [1]));
          return tx.execute('UPDATE t SET n = ?', [2]);
        })
        .then<Object?>((rows) => rows, onError: (Object error) => error)
        .timeout(const Duration(seconds: 12));
    expect(
      stopped,
      isA<StatementTimeoutException>().having((e) => e.code, 'code', 1969),
    );
    expect(written, isA<int>());
    expect(server.texts, contains('COMMIT'));
  }, timeout: const Timeout(Duration(seconds: 25)));

  // Alone: who ends it first is a matter of half a second.
  alone('what may take longer in a transaction ends with the time of the work '
      'it belongs to: the undo of a nested transaction, and a write that is '
      'prepared first', () async {
    Future<void> lose(
      bool Function(int command, String text) mutes,
      Future<Object?> Function(QueryExecutor tx) body, {
      List<StatementTimeoutMode> modes = StatementTimeoutMode.values,
    }) => inBothModes(modes: modes, (server, driver) async {
      server.mutes = mutes;
      // More than DB_QUERY_TIMEOUT, which is not for these.
      final work = CancellationToken()
        // ignore: invalid_use_of_internal_member
        ..expireIn(const Duration(seconds: 2), 'too late');
      final error = await _errorOf(work.run(() => driver.transaction(body)));
      expect(error, isA<MySQLClientException>());
      expect('$error', contains('timed out'));
      expect((await driver.select('SELECT ? AS n', [3])).single['n'], 3);
    });

    await Future.wait([
      lose(
        (command, text) =>
            command == query && text == 'ROLLBACK TO SAVEPOINT s',
        (tx) async {
          await SavepointExecutor.set(tx, 's');
          await SavepointExecutor.rollbackTo(tx, 's');
          return null;
        },
      ),
      lose(
        modes: [StatementTimeoutMode.server],
        (command, text) => command == prepare && text.startsWith('UPDATE'),
        (tx) => tx.execute('UPDATE t SET n = 1'),
      ),
    ]);
  }, timeout: const Timeout(Duration(seconds: 25)));

  test('work with more time than that leaves it to a silent server no longer '
      'than others do', () async {
    Future<void> lose(
      bool Function(int command, String text) mutes,
      Future<Object?> Function(QueryExecutor tx) body,
    ) => inBothModes((server, driver) async {
      server
        ..mutes = mutes
        ..before = (value) async {
          if (value == 1) await Completer<void>().future;
        };
      final work = CancellationToken()
        // ignore: invalid_use_of_internal_member
        ..expireIn(const Duration(seconds: 20), 'too late');
      // ignore: invalid_use_of_internal_member
      addTearDown(work.disarm);
      expect(
        await _errorOf(work.run(() => driver.transaction(body)), seconds: 10),
        isA<StatementTimeoutException>(),
      );
      expect((await driver.select('SELECT ? AS n', [3])).single['n'], 3);
    });

    await Future.wait([
      lose((_, _) => false, (tx) => tx.select('SELECT ? AS n', [1])),
      lose(
        (command, text) => command == prepare && text == 'SELECT 7',
        (tx) => tx.select('SELECT 7'),
      ),
      lose(
        (command, text) => command == query && text == 'SAVEPOINT s',
        (tx) => SavepointExecutor.set(tx, 's'),
      ),
    ]);
  }, timeout: const Timeout(Duration(seconds: 25)));

  // Alone: its turn comes a tenth of a second before its limit would do.
  alone('a SELECT that has waited for its turn ends with the work it belongs '
      'to', () async {
    Future<void> lose(
      Future<Object?> Function(QueryExecutor tx) second, {
      bool Function(int command, String text)? mutes,
    }) => inBothModes((server, driver) async {
      server
        ..mutes = mutes ?? ((_, _) => false)
        ..before = (value) => value == 1
            ? Future<void>.delayed(const Duration(milliseconds: 900))
            : Completer<void>().future;
      // More than DB_QUERY_TIMEOUT when it is started, less at its turn.
      final work = CancellationToken()
        // ignore: invalid_use_of_internal_member
        ..expireIn(const Duration(milliseconds: 1500), 'too late');
      final since = Stopwatch()..start();
      final error = await _errorOf(
        work.run(
          () => driver.transaction(
            (tx) => Future.wait([
              tx.select('SELECT ? AS n', [1]),
              second(tx),
            ]),
          ),
        ),
      );
      expect(error, isA<MySQLClientException>());
      expect('$error', contains('timed out'));
      expect(since.elapsed, lessThan(const Duration(seconds: 5)));
    });

    await Future.wait([
      lose((tx) => tx.select('SELECT ? AS n', [2])),
      lose(
        (tx) => tx.select('SELECT 7'),
        mutes: (command, text) => command == prepare && text == 'SELECT 7',
      ),
    ]);
  }, timeout: const Timeout(Duration(seconds: 25)));

  test('a SELECT that work leaves behind which has ended in time ends as any '
      'other', () async {
    await inBothModes((server, driver) async {
      server.before = (value) async {
        if (value == 1) await Completer<void>().future;
      };
      // Less than DB_QUERY_TIMEOUT, so that it is the limit at first.
      final work = CancellationToken()
        // ignore: invalid_use_of_internal_member
        ..expireIn(const Duration(milliseconds: 800), 'too late');
      final error = _errorOf(
        work.run(
          () => driver.transaction((tx) => tx.select('SELECT ? AS n', [1])),
        ),
        seconds: 10,
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));
      // ignore: invalid_use_of_internal_member
      work.disarm();
      expect(await error, isA<StatementTimeoutException>());
      expect((await driver.select('SELECT ? AS n', [3])).single['n'], 3);
    });
  }, timeout: const Timeout(Duration(seconds: 25)));

  test('what work leaves behind that has ended in time has no limit of it any '
      'more', () async {
    Future<void> waits(
      StatementTimeoutMode mode,
      Future<Object?> Function(QueryExecutor tx) body,
    ) async {
      final (server, driver) = await _start(mode: mode);
      server
        ..mutes = ((command, text) =>
            command == query && text == 'ROLLBACK TO SAVEPOINT s')
        ..before = (value) => value == 1
            ? Future<void>.delayed(const Duration(milliseconds: 600))
            : Completer<void>().future;
      final work = CancellationToken()
        // ignore: invalid_use_of_internal_member
        ..expireIn(const Duration(seconds: 2), 'too late');
      final error = _errorOf(
        work.run(() => driver.transaction(body)),
        seconds: 8,
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));
      // ignore: invalid_use_of_internal_member
      work.disarm();
      expect(await error, 'no end');
    }

    await Future.wait([
      // Under way by then.
      waits(StatementTimeoutMode.client, (tx) async {
        await SavepointExecutor.set(tx, 's');
        await SavepointExecutor.rollbackTo(tx, 's');
        return null;
      }),
      // Still behind another statement.
      waits(
        StatementTimeoutMode.server,
        (tx) => Future.wait([
          tx.select('SELECT ? AS n', [1]),
          tx.execute('UPDATE t SET n = ?', [2]),
        ]),
      ),
    ]);
  }, timeout: const Timeout(Duration(seconds: 25)));

  test('what may take longer in a transaction is waited for: a script, of '
      'which MariaDB ends each statement, a SELECT that has a time of its own, '
      'the undo of a nested transaction, and a write that is prepared '
      'first', () async {
    Future<void> waits(
      Future<Object?> Function(QueryExecutor tx) body, {
      bool Function(int command, String text)? mutes,
      StatementTimeoutMode mode = StatementTimeoutMode.server,
      bool isMariaDb = false,
    }) async {
      final (server, driver) = await _start(mode: mode, isMariaDb: isMariaDb);
      server
        ..mutes = mutes ?? ((_, text) => text.startsWith('INSERT'))
        ..before = (_) => Completer<void>().future;
      final error = await _errorOf(driver.transaction(body), seconds: 8);
      expect(error, 'no end');
    }

    await Future.wait([
      // Cut, it would take the outer transaction with it: in both modes.
      for (final (mode, isMariaDb) in [
        (StatementTimeoutMode.server, false),
        (StatementTimeoutMode.server, true),
        (StatementTimeoutMode.client, false),
      ])
        waits(
          mode: mode,
          isMariaDb: isMariaDb,
          mutes: (command, text) =>
              command == query && text == 'ROLLBACK TO SAVEPOINT s',
          (tx) async {
            await SavepointExecutor.set(tx, 's');
            await SavepointExecutor.rollbackTo(tx, 's');
            return null;
          },
        ),
      // Behind an ALTER TABLE it is the PREPARE that waits.
      waits(
        mutes: (command, text) =>
            command == prepare && text.startsWith('UPDATE'),
        (tx) => tx.execute('UPDATE t SET n = 1'),
      ),
      waits(isMariaDb: true, (tx) async {
        await UnpreparedExecutor.run(tx, 'INSERT INTO t VALUES (1); SELECT 1');
        return null;
      }),
      waits(
        (tx) => tx.select('SELECT /*+ MAX_EXECUTION_TIME(9000) */ ? AS n', [1]),
      ),
      for (final (isMariaDb, sets) in [
        (false, 'SET SESSION max_execution_time = 0'),
        (true, 'SET SESSION MAX_STATEMENT_TIME = 0'),
        (false, '/*!50708 SET SESSION max_execution_time = 0 */'),
        // Whose text does not say it.
        (true, 'CALL gives_more_time()'),
      ])
        waits(isMariaDb: isMariaDb, (tx) async {
          await tx.execute(sets);
          return tx.select('SELECT ? AS n', [1]);
        }),
      waits((tx) async {
        await UnpreparedExecutor.run(
          tx,
          'SET SESSION max_execution_time = 0; SELECT 1',
        );
        return tx.select('SELECT ? AS n', [1]);
      }),
    ]);
  }, timeout: const Timeout(Duration(seconds: 25)));

  for (final mode in StatementTimeoutMode.values) {
    test('a transaction whose statement is never answered ends, and gives its '
        'place back (timeouts of the ${mode.name})', () async {
      final server = await FakeMySql.start();
      final driver = MySqlDriver(
        host: '127.0.0.1',
        port: server.port,
        database: 'd',
        username: 'u',
        password: 'p',
        maxConnections: 1,
        queryTimeout: const Duration(seconds: 1),
        statementTimeoutMode: mode,
      );
      addTearDown(() async {
        await server.close();
        await driver.close();
      });
      server.other = (_, text) =>
          text.contains('VERSION()') ? MySqlReply.texts({'v': '8.4.0'}) : null;
      await driver.connect();
      server.before = (value) async {
        if (value == 1) await Completer<void>().future;
      };

      final since = Stopwatch()..start();
      await expectLater(
        driver.transaction(
          // As `DB.transaction(timeout:)` gives its body up.
          (tx) => tx
              .select('SELECT ? AS n', [1])
              .timeout(const Duration(milliseconds: 500)),
        ),
        throwsA(isA<TimeoutException>()),
      ).timeout(const Duration(seconds: 12));
      expect(since.elapsed, lessThan(const Duration(seconds: 10)));
      expect((await driver.select('SELECT ? AS n', [3])).single['n'], 3);
    }, timeout: const Timeout(Duration(seconds: 25)));
  }
}
