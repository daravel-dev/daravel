@Tags(['integration'])
@Timeout(Duration(minutes: 2))
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/postgres/pg_client.dart';
import 'package:daravel/src/database/postgres/pg_connection.dart';
import 'package:daravel/src/database/postgres/pg_statement.dart';
import 'package:postgres/postgres.dart' as pg;
import 'package:test/test.dart';

import 'support/chaos_client.dart';

/// Short reads that share a connection (`DB_PGSQL_SHARED_READS`) on a real
/// server, with more of them at once than connections. Every read asks for a
/// value of its own and looks at what it got. Runs when `DARAVEL_TEST_PG` is
/// set.
void main() {
  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url == null || url.isEmpty) {
    test(
      'postgres shared reads (skipped: DARAVEL_TEST_PG not set)',
      () {},
      skip: true,
    );
    return;
  }
  final uri = Uri.parse(url);
  final [username, secret] = uri.userInfo.split(':');
  const table = 'shared_reads_rows';
  const read = 'SELECT id, tenant, body FROM $table WHERE id = \$1';

  Future<PostgresDriver> open({
    ChaosProxy? through,
    int pool = 2,
    int shared = 8,
    String? as,
    int kept = 100,
    Duration connectTimeout = const Duration(seconds: 10),
    Duration queryTimeout = const Duration(seconds: 10),
  }) async {
    final driver = PostgresDriver(
      host: through?.host ?? uri.host,
      port: through?.port ?? uri.port,
      database: uri.path.substring(1),
      username: as ?? username,
      password: Uri.decodeComponent(secret),
      maxConnections: pool,
      sharedReads: shared,
      queryTimeout: queryTimeout,
      connectTimeout: connectTimeout,
      statementCacheSize: kept,
      client: PostgresClient.daravel,
    );
    await driver.connect();
    addTearDown(driver.close);
    return driver;
  }

  late PostgresDriver admin;
  setUpAll(() async {
    admin = PostgresDriver(
      host: uri.host,
      port: uri.port,
      database: uri.path.substring(1),
      username: username,
      password: Uri.decodeComponent(secret),
      maxConnections: 2,
    );
    await admin.connect();
    await admin.unprepared(
      'DROP TABLE IF EXISTS $table; '
      'CREATE TABLE $table (id bigint PRIMARY KEY, tenant text, body text); '
      "INSERT INTO $table SELECT n, 't' || n % 2, 'row ' || n "
      'FROM generate_series(1, 1000) n; '
      "INSERT INTO $table VALUES (5000, 't0', repeat('x', 1000000));",
    );
  });
  tearDownAll(() async {
    await admin.unprepared('DROP TABLE IF EXISTS $table');
    await admin.close();
  });

  /// Reads row [n] of its own; what it gives is an error or true.
  Future<Object> own(QueryExecutor on, int n, [String sql = read]) async {
    try {
      final rows = await on.select(sql, [n]);
      if (rows.length != 1 || rows.single['id'] != n) {
        fail('Read $n got $rows');
      }
      return true;
    } on TestFailure {
      rethrow;
    } catch (error) {
      return error;
    }
  }

  Future<List<Object>> many(QueryExecutor on, int count, {int from = 1}) =>
      Future.wait([for (var i = 0; i < count; i++) own(on, from + i)]);

  Future<Set<Object?>> backends(PostgresDriver on) async => {
    for (final row in await admin.select(
      'SELECT pid FROM pg_stat_activity WHERE query LIKE \$1',
      ['SELECT id, tenant%'],
    ))
      row['pid'],
  };

  test('64 readers at a time each get their own rows, with statements that '
      'come for the first time among them', () async {
    final driver = await open();
    for (var round = 0; round < 40; round++) {
      final got = await Future.wait([
        for (var i = 0; i < 64; i++)
          own(
            driver,
            1 + (round * 64 + i) % 1000,
            i % 8 == 0 ? '$read AND $round = $round' : read,
          ),
      ]);
      expect(got, everyElement(true));
    }
  });

  test('An error is that of its own read', () async {
    final driver = await open();
    const divide = r'SELECT 10 / $1::int8 AS id';
    await driver.select(divide, [1]);
    await many(driver, 4);
    for (var round = 0; round < 20; round++) {
      final got = await Future.wait([
        for (var i = 0; i < 48; i++)
          if (i % 5 == 2)
            driver
                .select(divide, [0])
                .then<Object>((rows) => rows, onError: (Object e) => e)
          else
            own(driver, i + 1),
      ]);
      for (final (i, value) in got.indexed) {
        expect(
          value,
          i % 5 == 2
              ? isA<pg.ServerException>().having((e) => e.code, 'code', '22012')
              : isTrue,
        );
      }
    }
  });

  test(
    'The code of a value (`toJson`) runs in the zone of its caller',
    () async {
      final driver = await open(pool: 1);
      const sql = r'SELECT $1::jsonb AS value';
      Future<Object?> who(int n) => runZoned(
        () async => (await driver.select(sql, [
          {'who': _Caller()},
        ])).single['value'],
        zoneValues: {#caller: n},
      );
      for (var round = 0; round < 5; round++) {
        expect(await Future.wait([for (var i = 0; i < 30; i++) who(i)]), [
          for (var i = 0; i < 30; i++) {'who': i},
        ]);
      }
    },
  );

  test('Reads that go out together keep no more statements than allowed', () async {
    final driver = await open(pool: 1, kept: 2);
    final sqls = [for (var i = 0; i < 7; i++) '$read AND $i = $i'];
    for (var i = 0; i < 2; i++) {
      for (final sql in sqls) {
        await own(driver, 1, sql);
      }
    }
    await own(driver, 1);
    for (var round = 0; round < 6; round++) {
      final head = own(driver, 3);
      await Future<void>.delayed(Duration.zero);
      final behind = [
        for (var i = 0; i < 7; i++) own(driver, 5, sqls[(i + round) % 7]),
      ];
      expect(await head, isTrue);
      expect(await Future.wait(behind), everyElement(isTrue));
      // Of no name itself, being new each time.
      final kept = await driver.select(
        'SELECT count(*) AS n FROM pg_prepared_statements WHERE $round = $round',
      );
      expect(kept.single['n'], lessThanOrEqualTo(2));
    }
  });

  group('A transaction after reads that shared its connection finds the '
      'statements it knows', () {
    const named = 'SELECT id, tenant FROM $table WHERE id = \$1';
    const other = 'SELECT id, body FROM $table WHERE id = \$1';

    /// [reads] in one line, behind another read; then [named] in a
    /// transaction, not as its first statement.
    Future<void> check(
      PostgresDriver driver,
      List<Future<Object?>> Function() reads,
    ) async {
      final head = own(driver, 3);
      await Future<void>.delayed(Duration.zero);
      final behind = reads();
      expect(await head, isTrue);
      await Future.wait(behind);
      await driver.transaction((tx) async {
        await tx.execute('UPDATE $table SET body = body WHERE false');
        expect(await own(tx, 5, named), isTrue);
      });
    }

    test('when one had a value that is refused', () async {
      final driver = await open(pool: 1);
      for (var i = 0; i < 5; i++) {
        await own(driver, 1, named);
        await own(driver, 1);
      }
      for (var round = 0; round < 5; round++) {
        // What is kept is old from here on.
        await driver.unprepared(
          'ALTER TABLE $table ALTER COLUMN tenant SET STATISTICS 100',
        );
        await check(
          driver,
          () => [
            expectLater(
              driver.select(named, ['abc']),
              throwsA(isA<pg.ServerException>()),
            ),
            expectLater(own(driver, 5, named), completion(isTrue)),
          ],
        );
      }
    });

    test('when one took the place of another', () async {
      final driver = await open(pool: 1, kept: 1);
      for (var i = 0; i < 5; i++) {
        for (final sql in [named, other]) {
          await own(driver, 1, sql);
        }
      }
      for (var round = 0; round < 8; round++) {
        final sqls = round.isEven ? [named, other] : [other, named];
        // Of no name yet, so that the first of the two is the one kept.
        final head = '$read AND $round = $round';
        await own(driver, 1, head);
        await own(driver, 5, sqls.first);
        if (round > 3) {
          // Then it is prepared again, just before it has to go.
          await driver.unprepared(
            'ALTER TABLE $table ALTER COLUMN tenant SET STATISTICS 100',
          );
        }
        final first = own(driver, 3, head);
        await Future<void>.delayed(Duration.zero);
        final behind = [for (final sql in sqls) own(driver, 5, sql)];
        expect([await first, ...await Future.wait(behind)], [true, true, true]);
        for (final sql in sqls) {
          await driver.transaction((tx) async {
            // Of no name either: it would take the place of one.
            await tx.execute('UPDATE $table SET body = body WHERE $round = -1');
            expect(await own(tx, 5, sql), isTrue, reason: sql);
          });
        }
      }
    });
  });

  test(
    'A table that changes while its reads share: all are answered',
    () async {
      final driver = await open();
      const sql = 'SELECT * FROM $table WHERE id = \$1';
      for (var i = 0; i < 6; i++) {
        await Future.wait([for (var n = 1; n < 30; n++) own(driver, n, sql)]);
      }
      addTearDown(
        () => admin.unprepared('ALTER TABLE $table DROP COLUMN IF EXISTS more'),
      );
      final reads = <Future<Object>>[];
      for (var i = 0; i < 6; i++) {
        reads.addAll([for (var n = 1; n < 60; n++) own(driver, n, sql)]);
        await admin.unprepared(
          i.isEven
              ? 'ALTER TABLE $table ADD COLUMN more int'
              : 'ALTER TABLE $table DROP COLUMN more',
        );
        reads.addAll([for (var n = 1; n < 60; n++) own(driver, n, sql)]);
      }
      expect(await Future.wait(reads), everyElement(true));
    },
  );

  test('A killed backend fails at most the read it was at, and the next ones '
      'work', () async {
    final driver = await open(pool: 3);
    await many(driver, 60);
    var failed = 0;
    for (var round = 0; round < 10; round++) {
      final reads = [
        for (var i = 0; i < 40; i++)
          Future<void>.delayed(Duration(microseconds: 100 * i))
              .then((_) => own(driver, 1 + round * 40 + i)),
      ];
      await Future<void>.delayed(const Duration(milliseconds: 2));
      final killed = (await backends(driver)).take(1).toList();
      for (final pid in killed) {
        await admin.select('SELECT pg_terminate_backend(\$1::int)', [pid]);
      }
      // The server has only sent the signal: the backend may end now, or with
      // the reads that come next. It is at most the one that was running.
      final got = [...await Future.wait(reads), ...await many(driver, 30)];
      final errors = got.where((value) => value != true).toList();
      expect(errors.length, lessThanOrEqualTo(1), reason: '$errors');
      failed += errors.length;
      final watch = Stopwatch()..start();
      while ((await backends(driver)).intersection({...killed}).isNotEmpty) {
        if (watch.elapsed > const Duration(seconds: 5)) {
          fail('The backend does not end.');
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(await many(driver, 30), everyElement(true));
    }
    print('$failed reads failed with 10 backends');
  });

  // A backend that ends with reads unread makes its system reset the
  // connection: its last words are in the socket then, and have to be read
  // first. Docker's proxy on 127.0.0.1 passes no reset on, so without the fix
  // this was red with the address of the server itself.
  final tls = Platform.environment['DARAVEL_TEST_PG_TLS'] ?? '';
  for (final (name, address) in [('', url), (', with TLS', tls)]) {
    test('A read whose backend is ended runs once, also when it is sent again: '
        'each run draws a number, and none is missing$name', () async {
      final isSecure = address == tls;
      final uri = Uri.parse(address);
      Future<PostgresDriver> connected(int pool, {int shared = 0}) async {
        final [username, secret] = uri.userInfo.split(':');
        final driver = PostgresDriver(
          host: uri.host,
          port: uri.port,
          database: uri.path.substring(1),
          username: username,
          password: Uri.decodeComponent(secret),
          maxConnections: pool,
          sharedReads: shared,
          client: PostgresClient.daravel,
          sslMode: isSecure ? PostgresSslMode.require : PostgresSslMode.disable,
        );
        await driver.connect();
        addTearDown(driver.close);
        return driver;
      }

      final admin = await connected(2);
      // Looks like a plain read, and leaves a trace that no rollback takes away,
      // and another when it is cancelled: the driver stops one that takes long
      // for those behind it, and sends it again. Some take longer, so that a
      // backend also ends while one runs.
      const drop =
          'DROP VIEW IF EXISTS ${table}_runs; '
          'DROP FUNCTION IF EXISTS ${table}_run(); '
          'DROP SEQUENCE IF EXISTS ${table}_seq, ${table}_stopped;';
      await admin.unprepared(
        '$drop CREATE SEQUENCE ${table}_seq; CREATE SEQUENCE ${table}_stopped; '
        'CREATE FUNCTION ${table}_run() RETURNS bigint LANGUAGE plpgsql AS '
        "\$\$ DECLARE run bigint := nextval('${table}_seq'); BEGIN "
        'IF random() < 0.1 THEN PERFORM pg_sleep(0.02); END IF; RETURN run; '
        'EXCEPTION WHEN query_canceled THEN '
        "PERFORM nextval('${table}_stopped'); RAISE; END \$\$; "
        'CREATE VIEW ${table}_runs AS SELECT ${table}_run() AS run;',
      );
      addTearDown(() => admin.unprepared(drop));
      final driver = await connected(3, shared: 8);
      driver.poolWaits = (_) {}; // So that poolUsage() counts.
      // A statement goes alone for a second when it takes long twice, as every
      // one does on a busy machine: with many of them, others still share.
      String drawn(String id) =>
          'SELECT run, \$1::bigint AS $id FROM ${table}_runs';
      final runs = <Object?>[];
      var failed = 0;
      var goesOn = true;
      var next = 0;
      Future<void> reader() async {
        while (goesOn) {
          final id = ++next;
          final name = 'id${id % 100}';
          try {
            final row = (await driver.select(drawn(name), [id])).single;
            expect(row[name], id);
            runs.add(row['run']);
          } on Exception catch (error) {
            // Said by the driver when it shared its connection, which it did
            // not always.
            final cause = error is DatabaseUnreachableException
                ? error.previous
                : error;
            expect(
              cause,
              isA<pg.ServerException>().having((e) => e.code, 'code', '57P01'),
            );
            failed++;
          }
        }
      }

      final readers = [for (var i = 0; i < 40; i++) reader()];
      var killed = 0;
      int again() => driver.poolUsage()!.readsSentAgain!;
      final watch = Stopwatch()..start();
      // Only while they share does it say anything.
      while (again() < 50 && watch.elapsed < const Duration(minutes: 1)) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
        if (driver.poolUsage()!.waiting > 30) {
          continue; // Of the 40, more than 10 have a place when they share.
        }
        final rows = await admin.select(
          'SELECT count(pg_terminate_backend(pid)) AS n FROM (SELECT pid FROM '
          'pg_stat_activity WHERE datname = current_database() '
          "AND query LIKE 'SELECT run,%' LIMIT 1) AS one",
        );
        killed += rows.single['n']! as int;
      }
      goesOn = false;
      await Future.wait(readers);
      // Before the first, its last value is 1 too.
      Future<int> drawnFrom(String name) async =>
          (await admin.select(
                'SELECT CASE WHEN is_called THEN last_value ELSE 0 END AS n '
                'FROM ${table}_$name',
              )).single['n']!
              as int;
      final last = await drawnFrom('seq');
      final stopped = await drawnFrom('stopped');
      print(
        '$killed backends ended: ${runs.length} answers, $failed errors, '
        '${again()} sent again, $last runs, $stopped of them stopped',
      );
      expect(runs.toSet(), hasLength(runs.length));
      expect(last - stopped - runs.length, inInclusiveRange(0, failed));
      expect(again(), greaterThanOrEqualTo(50));
      // Not more than without sharing: the one that ran.
      expect(failed, lessThanOrEqualTo(killed));
    }, skip: address.isEmpty ? 'DARAVEL_TEST_PG_TLS is not set' : null);
  }

  test('What a request sets for its session or transaction reaches no shared '
      'read: row-level security', () async {
    const role = 'shared_reads_tenant';
    await admin.unprepared(
      'DROP ROLE IF EXISTS $role; '
      "CREATE ROLE $role LOGIN PASSWORD '${Uri.decodeComponent(secret)}'; "
      'GRANT SELECT ON $table TO $role; '
      'ALTER TABLE $table ENABLE ROW LEVEL SECURITY; '
      'CREATE POLICY of_tenant ON $table TO $role '
      "USING (tenant = current_setting('app.tenant', true));",
    );
    addTearDown(
      () => admin.unprepared(
        'DROP POLICY of_tenant ON $table; '
        'ALTER TABLE $table DISABLE ROW LEVEL SECURITY; '
        'REVOKE ALL ON $table FROM $role; DROP ROLE $role;',
      ),
    );
    final driver = await open(pool: 3, as: role);
    const count = 'SELECT count(*) AS n FROM $table';
    // Proved short, so that it shares.
    await driver.select(count);
    var ofTenants = 0;
    Future<void> tenant(int number) async {
      final sees = await driver.transaction((tx) async {
        await tx.select("SELECT set_config('app.tenant', \$1, true)", [
          't$number',
        ]);
        return tx.select('SELECT DISTINCT tenant FROM $table');
      });
      expect(sees, [
        {'tenant': 't$number'},
      ]);
      ofTenants++;
    }

    Future<void> session(int number) => driver.select(
      "SELECT set_config('app.tenant', \$1, false)",
      ['t$number'],
    );
    for (var round = 0; round < 30; round++) {
      final nobody = [for (var i = 0; i < 20; i++) driver.select(count)];
      final work = [
        tenant(round % 2),
        session(round % 2),
        tenant(1 - round % 2),
      ];
      nobody.addAll([for (var i = 0; i < 20; i++) driver.select(count)]);
      for (final rows in await Future.wait(nobody)) {
        expect(rows.single['n'], 0, reason: 'round $round');
      }
      await Future.wait(work);
    }
    expect(ofTenants, 60);
  });

  test('A read behind a lock is stopped by the server\'s own time limit: the '
      'others with it are answered, and none is lost', () async {
    const role = 'shared_reads_limited';
    await admin.unprepared(
      'DROP ROLE IF EXISTS $role; '
      "CREATE ROLE $role LOGIN PASSWORD '${Uri.decodeComponent(secret)}'; "
      "ALTER ROLE $role SET statement_timeout = '300ms'; "
      'GRANT SELECT ON $table TO $role; '
      'CREATE TABLE ${table}_locked (id bigint); '
      'GRANT SELECT ON ${table}_locked TO $role;',
    );
    addTearDown(
      () => admin.unprepared(
        'DROP TABLE ${table}_locked; '
        'REVOKE ALL ON $table FROM $role; DROP ROLE $role;',
      ),
    );
    final driver = await open(pool: 1, as: role);
    const locked = 'SELECT id FROM ${table}_locked WHERE id > \$1';
    await many(driver, 10);
    await driver.select(locked, [0]);
    await admin.transaction((tx) async {
      await tx.execute('LOCK TABLE ${table}_locked');
      final before = many(driver, 4);
      final stopped = driver
          .select(locked, [0])
          .then<Object>((rows) => rows, onError: (Object e) => e);
      final behind = many(driver, 5, from: 100);
      expect(await before, everyElement(true));
      expect(
        await stopped,
        isA<pg.ServerException>().having((e) => e.code, 'code', '57014'),
      );
      expect(await behind, everyElement(true));
      // It was long: from now on it has its connection alone, and is stopped
      // there.
      expect(
        await driver
            .select(locked, [0])
            .then<Object>((rows) => rows, onError: (Object e) => e),
        isA<pg.ServerException>(),
      );
    });
    expect(await driver.select(locked, [0]), isEmpty);
    expect(await many(driver, 20), everyElement(true));
  });

  test('Nobody waits long behind a read that is slow this time: it is undone, '
      'and runs once more on a connection of its own', () async {
    await admin.unprepared(
      'CREATE TABLE ${table}_ran (id bigint); '
      'CREATE FUNCTION ${table}_nap(id bigint) RETURNS bigint '
      'LANGUAGE plpgsql AS \$\$ BEGIN '
      'IF id = 0 THEN INSERT INTO ${table}_ran VALUES (id); '
      'PERFORM pg_sleep(1.5); END IF; RETURN id; END \$\$; '
      'CREATE VIEW ${table}_naps AS SELECT id, ${table}_nap(id) AS slept '
      'FROM (SELECT 0::bigint AS id UNION ALL SELECT id FROM $table) AS a;',
    );
    addTearDown(
      () => admin.unprepared(
        'DROP VIEW ${table}_naps; DROP FUNCTION ${table}_nap(bigint); '
        'DROP TABLE ${table}_ran;',
      ),
    );
    const sql = 'SELECT slept FROM ${table}_naps WHERE id = \$1';
    final driver = await open(pool: 2)
      ..poolWaits = (_) {};
    Future<int> nap(int id) async {
      final watch = Stopwatch()..start();
      expect((await driver.select(sql, [id])).single['slept'], id);
      return watch.elapsedMilliseconds;
    }

    while (driver.poolUsage()!.readsSentAgain == 0) {
      // Known as short, and long enough ago.
      await nap(1);
      final first = [for (var i = 1; i <= 2; i++) nap(i)];
      final slow = nap(0);
      final waits = await Future.wait([
        ...first,
        for (var i = 1; i <= 7; i++) nap(i),
      ]);
      expect(await slow, greaterThan(1400));
      expect(waits.reduce(max), lessThan(1000));
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      expect(
        (await admin.select('SELECT count(*) AS n FROM ${table}_ran')).single,
        {'n': 1},
        reason: 'what the first run wrote is undone',
      );
      await admin.unprepared('TRUNCATE ${table}_ran');
    }
  });

  test('A cancel that comes when its read has ended, and hits the one behind '
      'it: that one runs once more, and nobody is told', () async {
    // The reads 0 and 901 wait for a lock each, so nothing here depends on
    // how fast anything is.
    const locks = 7340, patience = Duration(seconds: 2);
    await admin.unprepared(
      'CREATE FUNCTION ${table}_nap(id bigint) RETURNS bigint '
      'LANGUAGE plpgsql AS \$\$ BEGIN IF id IN (0, 901) THEN '
      'PERFORM pg_advisory_xact_lock_shared($locks, id::int); END IF; '
      'RETURN id; END \$\$; '
      'CREATE VIEW ${table}_naps AS SELECT id, ${table}_nap(id) AS slept '
      'FROM (SELECT 0::bigint AS id UNION ALL SELECT id FROM $table) AS a;',
    );
    addTearDown(
      () => admin.unprepared(
        'DROP VIEW ${table}_naps; DROP FUNCTION ${table}_nap(bigint);',
      ),
    );
    final gate = await pg.Connection.open(
      pg.Endpoint(
        host: uri.host,
        port: uri.port,
        database: uri.path.substring(1),
        username: username,
        password: Uri.decodeComponent(secret),
      ),
      settings: const pg.ConnectionSettings(sslMode: pg.SslMode.disable),
    );
    addTearDown(gate.close);

    /// The backend in which read [id] waits for its lock.
    Future<int> waiting(int id) async {
      final watch = Stopwatch()..start();
      while (watch.elapsed < const Duration(seconds: 20)) {
        final rows = await gate.execute(
          "SELECT pid FROM pg_locks WHERE locktype = 'advisory' "
          'AND classid = $locks AND objid = $id AND NOT granted',
        );
        if (rows.isNotEmpty) {
          return rows.single.single! as int;
        }
        await Future<void>.delayed(const Duration(milliseconds: 2));
      }
      fail('Read $id does not wait for its lock');
    }

    final chaos = await ChaosProxy.start(uri.host, uri.port);
    addTearDown(chaos.stop);
    final driver = await open(through: chaos)
      ..poolWaits = (_) {};
    const sql = 'SELECT slept FROM ${table}_naps WHERE id = \$1';
    Future<Object?> nap(int id) async =>
        (await driver.select(sql, [id])).single['slept'];
    // Short by now, and both connections are open.
    for (var i = 0; i < 5; i++) {
      await Future.wait([nap(1), nap(2)]);
    }
    var isBehind = false;
    for (var round = 0; round < 20 && !isBehind; round++) {
      await gate.execute('SELECT pg_advisory_lock($locks, 0)');
      await gate.execute('SELECT pg_advisory_lock($locks, 901)');
      await chaos.arm(const Chaos(cancel: 'held'));
      final before = driver.poolUsage()!.readsSentAgain!;
      // A read joins the connection with the fewest: 0 comes behind 1, and 901
      // behind 0, unless 1 or 2 has ended by then.
      final others = [nap(1), nap(2)];
      final slow = nap(0);
      others.add(nap(3));
      final behind = nap(901);
      final backend = await waiting(0);
      // The other connection goes on, so 0 is given up for those behind it.
      final watch = Stopwatch()..start();
      while ((await chaos.stats())['cancels'] == 0 &&
          watch.elapsed < patience) {
        others.add(nap(4));
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      final isGivenUp = (await chaos.stats())['cancels'] != 0;
      await gate.execute('SELECT pg_advisory_unlock($locks, 0)');
      expect(await slow, 0);
      isBehind = await waiting(901) == backend && isGivenUp;
      // Only now the cancel goes on to the server.
      await chaos.heal();
      while (isBehind && driver.poolUsage()!.readsSentAgain! == before) {
        expect(watch.elapsed, lessThan(const Duration(seconds: 20)));
        await Future<void>.delayed(const Duration(milliseconds: 2));
      }
      await gate.execute('SELECT pg_advisory_unlock($locks, 901)');
      expect(await behind, 901);
      await Future.wait(others);
      if (!isBehind) {
        // The statement was long just now: it does not share for a second.
        await Future<void>.delayed(const Duration(milliseconds: 1100));
        await nap(1);
      }
    }
    expect(isBehind, isTrue);
  });

  test('A big answer that nobody looks at holds up no other read', () async {
    final driver = await open(pool: 1);
    await many(driver, 20);
    final reads = [
      own(driver, 1),
      // A megabyte, dropped by its caller.
      driver.select(read, [5000]),
      for (var i = 2; i < 8; i++) own(driver, i),
    ];
    unawaited(reads[1]);
    final watch = Stopwatch()..start();
    expect(await Future.wait([reads[0], ...reads.skip(2)]), everyElement(true));
    expect(watch.elapsed, lessThan(const Duration(seconds: 3)));
    expect(await many(driver, 20), everyElement(true));
  });

  test('A transaction behind 200 reads waits for those of one connection, '
      'though more keep coming', () async {
    final driver = await open(pool: 4);
    // A statement rests for a second when this process, still cold, holds it
    // up.
    final watch = Stopwatch()..start();
    while (watch.elapsed < const Duration(milliseconds: 2500)) {
      await many(driver, 200);
    }
    driver.poolWaits = (_) {}; // So that poolUsage() counts.
    // 32 have a place when they share, 4 when their statement rests, and then
    // the transaction has its turn behind all 200: that says nothing here.
    bool isSharing() => driver.poolUsage()!.waiting < 180;
    final waits = <int>[];
    watch.reset();
    while (waits.length < 20 && watch.elapsed < const Duration(seconds: 40)) {
      var goesOn = true;
      var answered = 0;
      final readers = [
        for (var i = 0; i < 200; i++)
          () async {
            while (goesOn) {
              expect(await own(driver, 1 + i), isTrue);
              answered++;
            }
          }(),
      ];
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final before = answered;
      var shared = isSharing();
      late int during;
      await driver.transaction((tx) async {
        during = answered - before;
        shared = shared && isSharing();
        expect(await own(tx, 7), isTrue);
      });
      goesOn = false;
      await Future.wait(readers);
      if (shared) {
        waits.add(during);
      }
    }
    waits.sort();
    print('reads answered while a transaction waited: $waits');
    expect(waits, hasLength(greaterThan(4)), reason: 'they hardly shared');
    // Four connections with eight reads each: with the batch before it, that
    // is 64 at most; the median, for a busy machine may hold one up.
    expect(waits[waits.length ~/ 2], lessThan(120));
  }, timeout: const Timeout(Duration(minutes: 1)));

  for (final transactions in [1, 2, 3]) {
    test('A read that hangs on a lock keeps $transactions '
        'transaction${transactions == 1 ? '' : 's'} waiting no longer than '
        'other reads do', () async {
      await admin.unprepared(
        'CREATE TABLE IF NOT EXISTS ${table}_locked (id bigint)',
      );
      addTearDown(() => admin.unprepared('DROP TABLE ${table}_locked'));
      const locked = 'SELECT id FROM ${table}_locked WHERE id > \$1';
      final driver = await open(connectTimeout: const Duration(seconds: 3));
      // Known to be short, and warm.
      await driver.select(locked, [0]);
      final watch = Stopwatch()..start();
      while (watch.elapsed < const Duration(milliseconds: 1500)) {
        await many(driver, 60);
      }
      final waits = <int>[];
      for (var round = 0; round < 4; round++) {
        final unlock = Completer<void>();
        final isLocked = Completer<void>();
        final holding = admin.transaction((tx) async {
          await tx.execute('LOCK TABLE ${table}_locked');
          isLocked.complete();
          await unlock.future;
        });
        await isLocked.future;
        // On the first line there is; the second comes after it.
        final hangs = driver.select(locked, [0]);
        var goesOn = true;
        final readers = [
          for (var i = 0; i < 40; i++)
            () async {
              while (goesOn) {
                expect(await own(driver, 1 + i), isTrue);
              }
            }(),
        ];
        await Future<void>.delayed(const Duration(milliseconds: 100));
        final asked = Stopwatch()..start();
        try {
          await Future.wait([
            for (var i = 0; i < transactions; i++)
              driver
                  .transaction((tx) => own(tx, 7))
                  .then((_) => waits.add(asked.elapsedMilliseconds)),
          ]);
        } finally {
          goesOn = false;
          unlock.complete();
          await holding;
        }
        expect(await hangs, isEmpty);
        await Future.wait(readers);
        // It has been slow, and shares again only after a rest.
        await Future<void>.delayed(const Duration(milliseconds: 1100));
        await driver.select(locked, [0]);
      }
      print('$transactions waited (ms): $waits');
      expect(waits.reduce((a, b) => a > b ? a : b), lessThan(1000));
    });
  }

  test('Transactions without an end do not keep the reads waiting for ever, '
      'on one connection', () async {
    final driver = await open(pool: 1);
    await many(driver, 10);
    var goesOn = true;
    var written = 0;
    final writers = [
      for (var i = 0; i < 20; i++)
        () async {
          while (goesOn) {
            await driver.transaction((tx) => own(tx, 1 + i));
            written++;
          }
        }(),
    ];
    for (var round = 0; round < 10; round++) {
      final before = written;
      expect(await many(driver, 40), everyElement(true));
      expect(written - before, lessThan(400));
    }
    goesOn = false;
    await Future.wait(writers);
  });

  test('A connection closed in a transaction, with megabytes nobody has read, '
      'leaves nothing: no last word has to arrive', () async {
    for (var round = 0; round < 20; round++) {
      final connection = PgWireConnection(
        PgSettings(
          endpoint: pg.Endpoint(
            host: uri.host,
            port: uri.port,
            database: uri.path.substring(1),
            username: username,
            password: Uri.decodeComponent(secret),
          ),
          sslMode: pg.SslMode.disable,
          securityContext: null,
          // Longer than the test has: a close that waits for a word of the
          // server until then is found, and a busy server is not.
          connectTimeout: const Duration(minutes: 5),
          queryTimeout: const Duration(minutes: 5),
          applicationName: 'last word',
          maxConnections: 1,
          onOpen: (_) async {},
        ),
        PgStatements(),
      );
      await connection.connect();
      final id = 9000 + round;
      final pid = Completer<int>();
      final work = connection
          .transaction((tx) async {
            final rows = await tx.select(
              'SELECT pg_backend_pid() AS pid',
              const [],
            );
            await tx.execute("INSERT INTO $table VALUES (\$1, 't0', 'never')", [
              id,
            ]);
            pid.complete(rows.single['pid']! as int);
            await tx.select(
              "SELECT repeat('x', 1000000) AS big "
              'FROM generate_series(1, 40)',
              const [],
            );
            // All read before the close: a ROLLBACK is on its way.
            throw StateError('undone');
          })
          .then<Object?>((_) => null, onError: (Object e) => e);
      final backend = await pid.future;
      // Before anything that may wait for ever: a session that goes on is ended
      // for the others then. One that is gone is not found.
      addTearDown(
        () => admin.select(
          'SELECT pg_terminate_backend(pid) FROM pg_stat_activity '
          "WHERE pid = \$1::int AND application_name = 'last word'",
          [backend],
        ),
      );
      await Future<void>.delayed(Duration(milliseconds: round));
      await connection.close(force: true);
      expect(await work, isNotNull);
      // Until the session is gone, however busy the server is: one that goes
      // on keeps the test from its end.
      while ((await admin.select(
        'SELECT 1 FROM pg_stat_activity WHERE pid = \$1::int',
        [backend],
      )).isNotEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(await admin.select(read, [id]), isEmpty);
    }
  });
}

/// A value that depends on who asks, such as one that hides a field.
final class _Caller {
  Object? toJson() => Zone.current[#caller];
}
