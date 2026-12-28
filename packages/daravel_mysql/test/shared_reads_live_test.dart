@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel/database_driver.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

import 'support/given_up.dart';
import 'support/trusted_makers.dart';

/// Short reads that share a connection (`DB_MYSQL_SHARED_READS`) on a real
/// server, with more of them at once than connections. Every read asks for a
/// value of its own and looks at what it got. Runs when `DARAVEL_TEST_MYSQL`
/// is set (one test needs `DARAVEL_TEST_MYSQL_ROOT` too, where the server
/// writes a binary log); `DARAVEL_SHARED_SECONDS=900` makes the random part
/// longer, and `DARAVEL_SHARED_SEED` repeats one.
void main() {
  final environment = Platform.environment;
  final url = environment['DARAVEL_TEST_MYSQL'];
  if (url == null || url.isEmpty) {
    test('skipped: DARAVEL_TEST_MYSQL not set', () {}, skip: true);
    return;
  }
  final uri = Uri.parse(url);
  final [username, secret] = uri.userInfo.split(':');
  const table = 'shared_reads_rows';

  Future<MySqlDriver> open({
    int pool = 2,
    int shared = 8,
    int kept = MySqlDriver.defaultStatementCacheSize,
    Duration queryTimeout = const Duration(seconds: 10),
    StatementTimeoutMode mode = StatementTimeoutMode.server,
  }) async {
    final driver = MySqlDriver(
      host: uri.host,
      port: uri.port,
      database: uri.path.substring(1),
      username: username,
      password: Uri.decodeComponent(secret),
      allowPublicKeyRetrieval: true,
      maxConnections: pool,
      sharedReads: shared,
      statementCacheSize: kept,
      queryTimeout: queryTimeout,
      statementTimeoutMode: mode,
      dialect: SqlDialect.mysql,
      metrics: MetricsRegistry(),
    );
    await driver.connect();
    addTearDown(driver.close);
    return driver;
  }

  late MySqlDriver admin;
  setUpAll(() async {
    admin = MySqlDriver(
      host: uri.host,
      port: uri.port,
      database: uri.path.substring(1),
      username: username,
      password: Uri.decodeComponent(secret),
      allowPublicKeyRetrieval: true,
    );
    await admin.connect();
    await admin.execute('DROP TABLE IF EXISTS $table');
    await admin.execute(
      'CREATE TABLE $table (id INT PRIMARY KEY, big BIGINT UNSIGNED, '
      'name VARCHAR(80), at DATETIME(6), body TEXT, n INT NOT NULL '
      'DEFAULT 0) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4',
    );
    for (var id = 0; id < 200; id++) {
      await admin.execute(
        'INSERT INTO $table (id, big, name, at, body) VALUES (?, ?, ?, ?, ?)',
        [
          id,
          0x7fffffffffff0000 + id,
          'ñämé 🎈 $id',
          '2026-12-23 10:00:00.${'$id'.padLeft(6, '0')}',
          // Some in several packets of TCP, none too big to share.
          id % 20 == 0 ? 'x$id' * 4000 : 'x$id',
        ],
      );
    }
  });
  tearDownAll(() async {
    await admin.execute('DROP TABLE IF EXISTS $table');
    await admin.close();
  });

  /// The commands besides statements that the server has had: a PING goes
  /// behind each batch.
  Future<int> pings() async => int.parse(
    '${(await admin.select("SHOW GLOBAL STATUS LIKE 'Com_admin_commands'")).single['Value']}',
  );

  /// How many texts [isOwn] has. One that took long twice, as every one does on
  /// a busy machine, goes alone for a second: with so many, others still share.
  /// A connection has to keep them all, for it takes none along that it has not
  /// prepared.
  const kinds = 5 * 20;

  /// Reads the row [id] with the statement [kind], and checks that it is that
  /// row: false when it is another.
  Future<bool> isOwn(QueryExecutor db, int id, int kind) async {
    // Never fewer rows: it only gives each kind a text of its own.
    final most = 'LIMIT ${2 + kind ~/ 5}';
    switch (kind % 5) {
      case 0:
        final row = (await db.select(
          'SELECT * FROM $table WHERE id = ? $most',
          [id],
        )).single;
        return row['id'] == id &&
            '${row['big']}' == '${0x7fffffffffff0000 + id}' &&
            row['name'] == 'ñämé 🎈 $id' &&
            '${row['at']}'.endsWith('$id') &&
            row['body'] == (id % 20 == 0 ? 'x$id' * 4000 : 'x$id');
      case 1:
        final rows = await db.select(
          'SELECT `id`, `name` FROM `$table` WHERE `id` IN (?, ?) '
          'ORDER BY `id` ASC $most',
          [id, id + 1],
        );
        return rows.first['id'] == id &&
            (id == 199 || rows[1]['name'] == 'ñämé 🎈 ${id + 1}');
      case 2:
        final rows = await (db as ColumnSelect).selectColumns(
          'SELECT id, ? AS mine FROM $table WHERE id = ? $most',
          ['of $id', id],
        );
        return rows.single['id'] == id && rows.single['mine'] == 'of $id';
      case 3:
        return (await db.select('SELECT id FROM $table WHERE id = ? $most', [
          1000 + id,
        ])).isEmpty;
      case _:
        final row = (await db.select(
          'SELECT count(*) AS n, ? AS id FROM $table WHERE id < ? $most',
          [id, id],
        )).single;
        return row['n'] == id && row['id'] == id;
    }
  }

  test('64 readers at a time each get their own rows', () async {
    final db = await open(kept: 2 * kinds);
    for (var kind = 0; kind < kinds; kind++) {
      await Future.wait([for (var i = 0; i < 4; i++) isOwn(db, i, kind)]);
    }
    final random = Random(1);
    final answers = _Answers(2);
    await Future.wait([
      for (var reader = 0; reader < 64; reader++)
        () async {
          for (var i = 0; i < 100; i++) {
            final id = random.nextInt(200);
            final kind = random.nextInt(kinds);
            expect(await isOwn(db, id, kind), isTrue, reason: '$id $kind');
            answers.add();
          }
        }(),
    ]);
    print('$answers');
    expect(answers.together, greaterThan(answers.all ~/ 2));
    // Of the eight that may.
    expect(answers.together / answers.batches, greaterThan(5));
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('an error of the server is that of its own read', () async {
    final db = await open(pool: 1);
    const one =
        'SELECT ? % 2 AS odd, (SELECT id FROM $table WHERE id < ?) AS x';
    await db.select(one, [1, 1]);
    await db.select(one, [1, 1]);
    final got = await Future.wait([
      for (var i = 0; i < 40; i++)
        // Two rows and more from 2 on: error 1242.
        db
            .select(one, [i, i % 4])
            .then<Object?>(
              (rows) => rows.single['x'],
              onError: (Object error) =>
                  (error as MySQLServerException).errorCode,
            ),
    ]);
    expect(got, [
      for (var i = 0; i < 40; i++) [null, 0, 1242, 1242][i % 4],
    ]);
  });

  test('a value beyond max_allowed_packet costs at most its batch', () async {
    final size =
        (await admin.select('SELECT @@max_allowed_packet AS n')).single['n']!
            as int;
    final db = await open(pool: 1);
    const sql = 'SELECT ? AS id, LENGTH(?) AS n';
    await db.select(sql, [0, 'x']);
    await db.select(sql, [0, 'x']);
    final got = await Future.wait([
      for (var i = 0; i < 24; i++)
        db
            .select(sql, [i, i == 5 ? 'x' * (size + 1024) : 'x'])
            .then<Object?>(
              (rows) => rows.single['id'],
              onError: (Object error) => error,
            ),
    ]);
    expect(got[5], isA<Exception>());
    var lost = 0;
    for (var i = 0; i < 24; i++) {
      if (got[i] is Exception) {
        lost++;
      } else {
        expect(got[i], i);
      }
    }
    expect(lost, lessThanOrEqualTo(8));
    expect((await db.select(sql, [99, 'x'])).single['id'], 99);
  });

  test('a changed table costs at most one batch for each connection', () async {
    final db = await open();
    const sql = 'SELECT * FROM shared_reads_changed WHERE id = ?';
    await admin.execute('DROP TABLE IF EXISTS shared_reads_changed');
    await admin.execute(
      'CREATE TABLE shared_reads_changed (id INT PRIMARY KEY, a INT)',
    );
    addTearDown(
      () => admin.execute('DROP TABLE IF EXISTS shared_reads_changed'),
    );
    await admin.execute('INSERT INTO shared_reads_changed VALUES (1, 5)');
    for (final (change, column) in [
      ('ADD COLUMN b INT NOT NULL DEFAULT 7', 'b'),
      ('DROP COLUMN b', 'a'),
      // The server does not say anything about these.
      ('RENAME COLUMN a TO c', 'c'),
      ('MODIFY COLUMN c VARCHAR(20)', 'c'),
    ]) {
      await Future.wait([
        for (var i = 0; i < 40; i++) db.select(sql, [1]),
      ]);
      try {
        await admin.execute('ALTER TABLE shared_reads_changed $change');
      } on MySQLServerException {
        continue; // MySQL 5.7 has no RENAME COLUMN.
      }
      var lost = 0;
      await Future.wait([
        for (var i = 0; i < 40; i++)
          db
              .select(sql, [1])
              .then<void>(
                (rows) => expect(
                  '${rows.single[column]}',
                  column == 'b' ? '7' : '5',
                  reason: change,
                ),
                onError: (Object error) {
                  expect(error, isA<MySQLClientException>(), reason: '$error');
                  lost++;
                },
              ),
      ]);
      expect(lost, lessThanOrEqualTo(2 * 8), reason: change);
      expect((await db.select(sql, [1])).single, contains(column));
    }
  });

  test('nobody waits long for a read that is slow this time: it is undone, and '
      'runs once more, alone', () async {
    await trustMakersOfFunctions();
    for (final sql in [
      'DROP VIEW IF EXISTS ${table}_naps',
      'DROP FUNCTION IF EXISTS ${table}_nap',
      'DROP TABLE IF EXISTS ${table}_ran',
      'CREATE TABLE ${table}_ran (id INT) ENGINE=InnoDB',
      'CREATE FUNCTION ${table}_nap(id INT) RETURNS INT DETERMINISTIC '
          'MODIFIES SQL DATA BEGIN DECLARE slept INT; '
          'IF id = 0 THEN INSERT INTO ${table}_ran VALUES (id); '
          'SET slept = SLEEP(1.5); END IF; RETURN id; END',
      'CREATE VIEW ${table}_naps AS SELECT id, ${table}_nap(id) AS slept '
          'FROM $table',
    ]) {
      await admin.unprepared(sql);
    }
    addTearDown(() async {
      await admin.unprepared('DROP VIEW ${table}_naps');
      await admin.unprepared('DROP FUNCTION ${table}_nap');
      await admin.unprepared('DROP TABLE ${table}_ran');
    });
    const sql = 'SELECT slept FROM ${table}_naps WHERE id = ?';
    for (final mode in StatementTimeoutMode.values) {
      final db = await open(mode: mode);
      Future<int> nap(int id) async {
        final watch = Stopwatch()..start();
        expect((await db.select(sql, [id])).single['slept'], id);
        return watch.elapsedMilliseconds;
      }

      while (db.poolUsage()!.readsSentAgain == 0) {
        await admin.unprepared('TRUNCATE ${table}_ran');
        // Prepared on both, known as short, and long enough ago.
        for (var i = 0; i < 20; i++) {
          await Future.wait([nap(1), nap(2)]);
        }
        final first = [nap(1), nap(2)];
        final slow = nap(0);
        final waits = await Future.wait([
          ...first,
          for (var i = 1; i <= 7; i++) nap(i),
        ]);
        expect(await slow, greaterThan(1400));
        expect(waits.reduce(max), lessThan(1000), reason: '$mode');
        expect(
          (await admin.select('SELECT id FROM ${table}_ran')),
          hasLength(1),
          reason: 'what the first run wrote is undone',
        );
        await Future<void>.delayed(const Duration(milliseconds: 1100));
      }
    }
  });

  test('a read behind a lock is told at its time, and so are those with it, '
      'and then all is well', () async {
    for (final mode in StatementTimeoutMode.values) {
      final db = await open(
        pool: 1,
        queryTimeout: const Duration(seconds: 1),
        mode: mode,
      );
      await Future.wait([for (var i = 0; i < 20; i++) isOwn(db, i, 0)]);
      final free = Completer<void>();
      final isLocked = Completer<void>();
      final locking = admin
          .transaction((tx) async {
            await tx.execute('LOCK TABLES $table WRITE');
            isLocked.complete();
            await free.future;
            await tx.execute('UNLOCK TABLES');
          })
          .then<void>((_) {}, onError: (_) {});
      await isLocked.future;
      final watch = Stopwatch()..start();
      final got = await Future.wait([
        for (var i = 0; i < 9; i++)
          isOwn(db, i, 0).then<Object?>((is_) => is_, onError: (Object e) => e),
      ]);
      expect(
        got,
        everyElement(isA<StatementTimeoutException>()),
        reason: '$mode',
      );
      free.complete();
      await locking;
      expect(watch.elapsed, lessThan(const Duration(seconds: 25)));
      expect(await isOwn(db, 5, 0), isTrue);
    }
  }, timeout: const Timeout(Duration(seconds: 90)));

  for (final mustDo in [false, true]) {
    test('a read of a body on another connection that was given up while it '
        'waited ${mustDo ? 'is sent when the body must still do it' : 'is not '
                  'sent, and those beside it get theirs'}', () async {
      final driver = await open(pool: 1);
      Future<Object?> read(int id) async => (await driver.select(
        'SELECT id FROM $table WHERE id = ?',
        [id],
      )).single['id'];
      Future<int> sent() async => int.parse(
        '${(await driver.select("SHOW SESSION STATUS LIKE 'Com_stmt_execute'")).single['Value']}',
      );
      // Until it is known to be short.
      for (var id = 0; id < 5; id++) {
        await read(id);
      }
      final (sentBefore, pingsBefore) = (await sent(), await pings());
      final end = Completer<void>();
      final alone = driver.transaction((_) => end.future);
      final before = read(1);
      final given = await givenUp(
        () => mustDo ? CancellationToken.uncancellable(() => read(2)) : read(2),
      );
      final after = read(3);
      end.complete();
      await alone;
      await expectLater(
        given,
        mustDo ? completion(2) : throwsA(isA<TransactionTimeoutException>()),
      );
      expect(await Future.wait([before, after]), [1, 3]);
      expect(await sent() - sentBefore, mustDo ? 3 : 2);
      expect(await pings() - pingsBefore, 1, reason: 'in one batch');
      // A read that the machine held up for long is no short one for a while,
      // and goes alone: right, but then nothing can be said of the batch.
    }, retry: 2);
  }

  test('whatever happens, nobody gets the answer of another', () async {
    final seconds =
        int.tryParse(environment['DARAVEL_SHARED_SECONDS'] ?? '') ?? 6;
    final seed =
        int.tryParse(environment['DARAVEL_SHARED_SEED'] ?? '') ??
        Random().nextInt(1 << 32);
    print('DARAVEL_SHARED_SEED=$seed');
    final random = Random(seed);
    // MariaDB now and then answers a SELECT that a KILL QUERY stops while it is
    // planned as if it had found nothing, and an UPDATE as if no row matched.
    // Only who sent the KILL can know that: there, connections are ended.
    final version = await admin.select('SELECT VERSION() AS v');
    final isMariaDb = '${version.single['v']}'.contains('MariaDB');
    final db = await open(pool: 4, kept: 2 * kinds);
    final end = DateTime.now().add(Duration(seconds: seconds));
    final answers = _Answers(4);
    // Until it has read enough, for which a busy machine takes longer.
    final last = end.add(Duration(seconds: 9 * seconds));
    bool isOn() {
      final now = DateTime.now();
      return now.isBefore(end) ||
          answers.all < 500 * seconds && now.isBefore(last);
    }

    final errors = <String, int>{};
    void note(Object error) {
      final name = error is MySQLServerException
          ? 'server ${error.errorCode}'
          : '${error.runtimeType}';
      errors[name] = (errors[name] ?? 0) + 1;
    }

    var written = 0;
    var kills = 0;
    await Future.wait([
      for (var reader = 0; reader < 48; reader++)
        () async {
          while (isOn()) {
            final id = random.nextInt(200);
            final kind = random.nextInt(kinds);
            try {
              final token = CancellationToken();
              if (random.nextInt(50) == 0) {
                // ignore: invalid_use_of_internal_member
                token.expireIn(
                  Duration(microseconds: random.nextInt(3000)),
                  'time is up',
                );
              }
              expect(
                await token.run(() => isOwn(db, id, kind)),
                isTrue,
                reason: 'seed $seed: $id $kind',
              );
              answers.add();
            } on TestFailure {
              rethrow;
            } on Object catch (error) {
              note(error);
            }
          }
        }(),
      for (var writer = 0; writer < 4; writer++)
        () async {
          while (isOn()) {
            try {
              final isUndone = random.nextInt(3) == 0;
              await db.transaction((tx) async {
                await tx.execute('UPDATE $table SET n = n + 1 WHERE id = ?', [
                  writer,
                ]);
                expect(await isOwn(tx, random.nextInt(200), 0), isTrue);
                if (isUndone) {
                  throw const _Undo();
                }
              });
              written++;
            } on _Undo {
              // As it was.
            } on TestFailure {
              rethrow;
            } on Object catch (error) {
              note(error);
              if (error is UnknownCommitException) {
                written = -1 << 40; // Nobody knows.
              }
            }
          }
        }(),
      () async {
        while (isOn()) {
          await Future<void>.delayed(
            Duration(milliseconds: 20 + random.nextInt(150)),
          );
          final ids = db.sessionIds();
          if (ids.isEmpty) {
            continue;
          }
          final id = ids[random.nextInt(ids.length)].split(':').first;
          try {
            await admin.execute(
              random.nextBool() || isMariaDb ? 'KILL $id' : 'KILL QUERY $id',
            );
            kills++;
          } on MySQLServerException {
            // Gone already.
          }
        }
      }(),
    ]);
    print('$answers, $kills kills, errors: $errors');
    expect(answers.all, greaterThanOrEqualTo(500 * seconds));
    expect(answers.together, greaterThan(answers.all ~/ 4));
    if (written >= 0) {
      final sum = (await admin.select(
        'SELECT sum(n) AS n FROM $table WHERE id < 4',
      )).single['n'];
      expect('$sum', '$written');
    }
  }, timeout: const Timeout(Duration(hours: 1)));
}

final class _Undo implements Exception {
  const _Undo();
}

/// The reads of a test, and how many of them went together.
final class _Answers {
  _Answers(this.connections);

  final int connections;
  int all = 0, together = 0, batches = 0;
  int _atOnce = 0;

  /// One has its answer. Those of a batch have theirs in one turn of the event
  /// loop, and only they are more at once than there are [connections].
  void add() {
    all++;
    if (_atOnce++ == 0) {
      Timer.run(() {
        if (_atOnce > connections) {
          together += _atOnce;
          batches++;
        }
        _atOnce = 0;
      });
    }
  }

  @override
  String toString() => '$together of $all reads in $batches batches';
}
