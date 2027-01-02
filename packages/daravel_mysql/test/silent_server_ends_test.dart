// What waits for a server that has stopped answering ends, and so do the
// connections it was asked over: at the end of the pool, behind a commit, at a
// KILL.
import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:daravel_mysql/src/wire/exception.dart'
    show MySQLTimeoutException;
import 'package:daravel_mysql/src/wire/mysql_dart.dart' as my;
import 'package:test/test.dart' hide addTearDown, printOnFailure;

import '../../daravel/test/support/side_by_side.dart';
import 'support/fake_mysql.dart';

/// How [work] ended; it has [seconds] for it.
Future<Object?> _end(Future<Object?> work, {int seconds = 8}) => work
    .then<Object?>((value) => value, onError: (Object error) => error)
    .timeout(Duration(seconds: seconds), onTimeout: () => 'no end');

/// Sees the pool that a call waits for.
final class _Waits implements ConnectionWaits {
  my.MySQLConnectionPool? pool;

  @override
  void Function({required bool connected}) begin(Object pool, int connections) {
    this.pool = pool as my.MySQLConnectionPool;
    return ({required connected}) {};
  }
}

void main() => sideBySide('a server that says nothing', atOnce: 4, ends);

void ends(Cases cases) {
  final Cases(:test, :group) = cases;
  late FakeMySql server;

  MySqlDriver driver({
    int pool = 1,
    Duration? queryTimeout = const Duration(milliseconds: 300),
    StatementTimeoutMode mode = StatementTimeoutMode.client,
  }) => MySqlDriver(
    host: '127.0.0.1',
    port: server.port,
    database: 'd',
    username: 'u',
    password: 'p',
    maxConnections: pool,
    connectTimeout: const Duration(seconds: 2),
    queryTimeout: queryTimeout,
    statementTimeoutMode: mode,
    onWarning: (_) {},
  );

  Future<MySqlDriver> open({
    int pool = 1,
    Duration? queryTimeout = const Duration(milliseconds: 300),
    StatementTimeoutMode mode = StatementTimeoutMode.client,
  }) async {
    server = await FakeMySql.start();
    addTearDown(server.close);
    final db = driver(pool: pool, queryTimeout: queryTimeout, mode: mode);
    server.other = (_, text) =>
        text.contains('VERSION()') ? MySqlReply.texts({'v': '8.4.0'}) : null;
    await db.connect();
    return db;
  }

  /// The server sees a connection end a moment after the client ends it.
  Future<void> untilOpen(int count) async {
    for (var i = 0; i < 100 && server.open != count; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(server.open, count, reason: 'connections open');
  }

  my.MySQLConnectionPool wire({int max = 1}) => my.MySQLConnectionPool(
    host: '127.0.0.1',
    port: server.port,
    userName: 'u',
    password: 'p',
    maxConnections: max,
    secure: false,
  );

  test('a pool that is closed for good leaves no connection behind that waits '
      'for an answer, and nobody who waits for one', () async {
    server = await FakeMySql.start();
    addTearDown(server.close);
    final pool = wire();
    await pool.execute('SELECT 1');
    server.mutes = (_, text) => text == 'DO 7';
    final running = _end(pool.execute('DO 7'), seconds: 2);
    final waiting = _end(pool.execute('DO 8'), seconds: 2);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await pool.closeForGood();
    expect(await running, isA<Exception>());
    expect(await waiting, isA<Exception>());
    expect(server.texts, isNot(contains('DO 8')));
    await untilOpen(0);
  });

  test('a pool that is being closed for good lends nothing', () async {
    server = await FakeMySql.start();
    addTearDown(server.close);
    final pool = wire(max: 2);
    final held = await pool.lend();
    await pool.giveBack(await pool.lend());
    expect(pool.idleConnectionsQty, 1);
    final closing = pool.closeForGood();
    expect(pool.takeReady(), isNull);
    expect(await _end(pool.lend()), isA<Exception>());
    await closing;
    expect(held.connection.connected, isFalse);
  });

  test('a driver that is closed ends a statement the server does not answer, '
      'once the time to finish is up', () async {
    final db = await open(
      queryTimeout: const Duration(seconds: 1),
      mode: StatementTimeoutMode.server,
    );
    final transaction = _end(
      db.transaction((tx) async {
        server.mutes = (_, text) => text.startsWith('UPDATE');
        return tx.execute('UPDATE t SET n = 1');
      }),
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await db.close();
    expect(await transaction, isA<Exception>());
    await untilOpen(0);
  });

  test('those that have given up waiting for a connection are not kept until '
      'one is free', () async {
    server = await FakeMySql.start();
    addTearDown(server.close);
    final pool = wire();
    addTearDown(pool.close);
    final held = await pool.lend();
    final came = <int>[];
    Future<void> comes(int i) async {
      final lent = await pool.lend();
      came.add(i);
      await pool.giveBack(lent);
    }

    // Wherever they stand: behind one that still waits too.
    final next = [comes(1)];
    final leave = <void Function()>[];
    for (var i = 0; i < 100; i++) {
      unawaited(pool.lend(isOver: () => true, waits: leave.add));
    }
    next.add(comes(2));
    expect(pool.waitingQty, 102);
    for (final it in leave) {
      it();
    }
    expect(pool.waitingQty, 2);
    await pool.giveBack(held);
    await Future.wait(next);
    expect(came, [1, 2]);
    expect(pool.waitingQty, 0);
    // One that waits no more is no longer there to leave.
    leave.first();
  });

  test(
    'calls of the driver that give up their wait, or are cancelled, are gone '
    'at once, also behind one that still waits',
    () async {
      final db = await open(queryTimeout: null);
      addTearDown(db.close);
      final done = Completer<void>();
      final held = db.transaction((_) => done.future);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final waits = _Waits();
      await ConnectionWaits.run(waits, () async {
        final request = CancellationToken();
        final first = _end(db.execute('DO 1'));
        final cancelled = request.run(
          () => [for (var i = 0; i < 100; i++) _end(db.execute('DO 2'))],
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(waits.pool!.waitingQty, 101);
        request.cancel();
        expect(await Future.wait(cancelled), everyElement(isA<Exception>()));
        expect(waits.pool!.waitingQty, 1);
        // And that one, with nobody behind it.
        expect(await first, isA<PoolExhaustedException>());
        expect(waits.pool!.waitingQty, 0);
      });
      done.complete();
      await held;
    },
  );

  test('a KILL QUERY without an answer leaves no connection behind, and the '
      'statement ends', () async {
    // As a server that says who it is: else no KILL is sent.
    server = await FakeMySql.start();
    addTearDown(server.close);
    server.other = (_, text) => switch (text) {
      _ when text.contains('CONNECTION_ID() AS id') => MySqlReply.texts({
        'id': '1',
        'user': 'u',
      }),
      _ when text.contains('@@server_uuid') => MySqlReply.texts({'s': 'one'}),
      _ when text.contains('connect_attrs') => MySqlReply.error(1142, 'No'),
      _ => null,
    };
    final db = driver();
    addTearDown(db.close);
    await db.connect();
    var kills = 0;
    server
      ..before = (value) async {
        if (value == 1) await Completer<void>().future;
      }
      ..mutes = (_, text) {
        final isKill = text.startsWith('KILL QUERY');
        kills += isKill ? 1 : 0;
        return isKill;
      };
    expect(
      await _end(db.select('SELECT ? AS n', [1])),
      isA<StatementTimeoutException>(),
    );
    expect(kills, 1);
    expect((await db.select('SELECT ? AS n', [2])).single['n'], 2);
    await Future<void>.delayed(const Duration(seconds: 5));
    await untilOpen(1);
  }, timeout: const Timeout(Duration(seconds: 25)));

  test(
    'the client alone ends a statement whose KILL QUERY has no answer',
    () async {
      server = await FakeMySql.start();
      addTearDown(server.close);
      final connection = await my.MySQLConnection.createConnection(
        host: '127.0.0.1',
        port: server.port,
        userName: 'u',
        password: 'p',
        secure: false,
      );
      await connection.connect();
      // Both connections say nothing more.
      server.mutes = (_, text) =>
          text.startsWith('KILL QUERY') || text == 'SELECT SLEEP(60)';
      expect(
        await _end(
          connection.execute(
            'SELECT SLEEP(60)',
            null,
            false,
            const Duration(milliseconds: 100),
          ),
          seconds: 12,
        ),
        isA<MySQLTimeoutException>(),
      );
      await untilOpen(0);
    },
    timeout: const Timeout(Duration(seconds: 25)),
  );

  group('the lock of a migration', () {
    test('that is not given back in time takes nothing from a transaction that '
        'was committed', () async {
      final db = await open(queryTimeout: const Duration(seconds: 1));
      addTearDown(db.close);
      server.other = (_, text) => switch (text) {
        _ when text.contains('DATABASE()') => MySqlReply.texts({'name': 'd'}),
        _ when text.contains('GET_LOCK') => MySqlReply.texts({
          text.contains('taken') ? 'taken' : 'answer': '1',
        }),
        _ => null,
      };
      final lock = (await db.advisoryLock('migrate', wait: Duration.zero))!;
      addTearDown(lock.release);
      server.mutes = (_, text) => text.contains('RELEASE_LOCK');
      final result = await _end(
        db.transaction((tx) async {
          expect(await lock.join(tx), isTrue);
          return 42;
        }),
        seconds: 12,
      );
      expect(result, 42);
      expect(server.texts, contains('COMMIT'));
      expect((await db.select('SELECT ? AS n', [3])).single['n'], 3);
    }, timeout: const Timeout(Duration(seconds: 25)));

    test(
      'goes back from the connection that took it, and from no other: an '
      'answer to another may come when the lock has been taken again',
      () async {
        final db = await open(pool: 2, queryTimeout: null);
        addTearDown(db.close);
        server.other = (_, text) => switch (text) {
          _ when text.contains('DATABASE()') => MySqlReply.texts({'name': 'd'}),
          _ when text.contains('GET_LOCK') => MySqlReply.texts({
            text.contains('taken') ? 'taken' : 'answer': '1',
          }),
          _ when text.contains('RELEASE_LOCK') => MySqlReply.texts({
            'answer': '1',
          }),
          _ => null,
        };
        final locks = [
          for (final name in ['one', 'two'])
            (await db.advisoryLock(name, wait: Duration.zero))!,
        ];
        addTearDown(() => Future.wait([for (final it in locks) it.release()]));
        final joined = [Completer<void>(), Completer<void>()];
        List<String> sent(String what) => [
          for (final text in server.texts)
            if (text.contains(what)) text.split(':')[1],
        ];
        await Future.wait([
          for (final (i, lock) in locks.indexed)
            db.transaction((tx) async {
              expect(await lock.join(tx), isTrue);
              // The same again is the same lock, and is not taken twice.
              expect(await lock.join(tx), isTrue);
              joined[i].complete();
              await Future.wait([for (final it in joined) it.future]);
            }),
        ]);
        expect(sent(' AS taken')..sort(), ['one+', 'two+']);
        expect(sent('RELEASE_LOCK')..sort(), ['one+', 'two+']);
        // Taken anew by the next transaction.
        await db.transaction((tx) => locks.first.join(tx));
        expect(sent(' AS taken'), hasLength(3));
        expect(sent('RELEASE_LOCK'), hasLength(3));
      },
    );

    test('is not waited for without an end by the transaction that joins it, '
        'also without a limit for queries', () async {
      final db = await open(queryTimeout: null);
      addTearDown(db.close);
      server.other = (_, text) => switch (text) {
        _ when text.contains('DATABASE()') => MySqlReply.texts({'name': 'd'}),
        _ when text.contains('GET_LOCK') => MySqlReply.texts({
          text.contains('taken') ? 'taken' : 'answer': '1',
        }),
        _ => null,
      };
      final lock = (await db.advisoryLock('migrate', wait: Duration.zero))!;
      addTearDown(lock.release);
      for (final silent in ['DATABASE()', ' AS taken']) {
        server.mutes = (_, text) => text.contains(silent);
        expect(
          await _end(db.transaction((tx) => lock.join(tx)), seconds: 9),
          isA<TimeoutException>(),
          reason: silent,
        );
        server.mutes = (_, _) => false;
        // The one of the lock itself.
        await untilOpen(1);
      }
    }, timeout: const Timeout(Duration(seconds: 40)));

    test('that two ask for at once is taken once', () async {
      final db = await open(queryTimeout: const Duration(seconds: 1));
      addTearDown(db.close);
      server.other = (_, text) => switch (text) {
        _ when text.contains('DATABASE()') => MySqlReply.texts({'name': 'd'}),
        _ when text.contains('GET_LOCK') => MySqlReply.texts({
          text.contains('taken') ? 'taken' : 'answer': '1',
        }),
        _ when text.contains('RELEASE_LOCK') => MySqlReply.texts({
          'answer': '1',
        }),
        _ => null,
      };
      final lock = (await db.advisoryLock('migrate', wait: Duration.zero))!;
      addTearDown(lock.release);
      expect(
        await db.transaction(
          (tx) => Future.wait([lock.join(tx), lock.join(tx), lock.join(tx)]),
        ),
        [true, true, true],
      );
      int sent(String what) =>
          server.texts.where((text) => text.contains(what)).length;
      expect(sent('RELEASE_LOCK'), sent(' AS taken'));
    });

    test('has the limit for each answer, not for all together', () async {
      server = await FakeMySql.start();
      addTearDown(server.close);
      server
        ..other = ((_, text) => switch (text) {
          _ when text.contains('VERSION()') => MySqlReply.texts({'v': '8.4.0'}),
          _ when text.contains('DATABASE()') => MySqlReply.texts({'name': 'd'}),
          _ when text.contains('GET_LOCK') => MySqlReply.texts({'answer': '1'}),
          _ => null,
        })
        ..beforeText = (text) => Future<void>.delayed(
          text.startsWith('SET @step')
              ? const Duration(seconds: 3)
              : Duration.zero,
        );
      final db = MySqlDriver(
        host: '127.0.0.1',
        port: server.port,
        database: 'd',
        username: 'u',
        password: 'p',
        connectTimeout: const Duration(milliseconds: 500),
        initCommands: const ['SET @step = 1', 'SET @step = 2'],
        onWarning: (_) {},
      );
      final lock = await db.advisoryLock('migrate', wait: Duration.zero);
      expect(lock, isNotNull);
      await lock!.release();
    }, timeout: const Timeout(Duration(seconds: 25)));

    test('fails when the server does not answer to it', () async {
      final db = await open();
      addTearDown(db.close);
      for (final silent in ['wait_timeout', 'DATABASE()', 'GET_LOCK']) {
        server
          ..other = ((_, text) => text.contains('DATABASE()')
              ? MySqlReply.texts({'name': 'd'})
              : null)
          ..mutes = (_, text) => text.contains(silent);
        final before = server.open;
        expect(
          await _end(
            db.advisoryLock('migrate', wait: Duration.zero),
            seconds: 9,
          ),
          isA<TimeoutException>(),
          reason: silent,
        );
        await untilOpen(before);
      }
    }, timeout: const Timeout(Duration(seconds: 40)));
  });

  test('a SELECT behind a comment in a transaction ends as one without does, '
      'when the server says nothing more', () async {
    final db = await open(
      pool: 5,
      queryTimeout: const Duration(seconds: 1),
      mode: StatementTimeoutMode.server,
    );
    addTearDown(db.close);
    server.mutes = (_, text) => text.contains('SELECT 42');
    const reads = [
      '/* list */ SELECT 42',
      '-- list\nSELECT 42',
      '# list\n ( SELECT 42)',
      '(/* list */ SELECT 42)',
      '/* a */ ( -- b\n (/* c */(SELECT 42)))',
    ];
    final ends = await Future.wait([
      for (final sql in reads) _end(db.transaction((tx) => tx.select(sql))),
    ]);
    for (final (i, end) in ends.indexed) {
      expect(end, isA<StatementTimeoutException>(), reason: reads[i]);
    }
  }, timeout: const Timeout(Duration(seconds: 40)));
}
