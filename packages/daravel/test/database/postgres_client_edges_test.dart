@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/postgres/pg_client.dart';
import 'package:daravel/src/database/postgres/pg_connection.dart';
import 'package:daravel/src/database/postgres/pg_pool.dart';
import 'package:daravel/src/database/postgres/pg_statement.dart';
import 'package:postgres/postgres.dart' as pg;
import 'package:test/test.dart';

import 'support/chaos_client.dart';

/// Corners of Daravel's PostgreSQL client on a real server: which table a kept
/// statement reads, what a session leaves to the next one, savepoints set and
/// not sent yet, and time that runs out at an awkward moment. Runs when
/// `DARAVEL_TEST_PG` is set.
void main() {
  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url == null || url.isEmpty) {
    test(
      'postgres client edges (skipped: DARAVEL_TEST_PG not set)',
      () {},
      skip: true,
    );
    return;
  }
  final uri = Uri.parse(url);
  final [username, secret] = uri.userInfo.split(':');
  final password = Uri.decodeComponent(secret);
  final database = uri.path.substring(1);

  Future<PostgresDriver> open({
    ChaosProxy? through,
    int pool = 1,
    Duration connectTimeout = const Duration(seconds: 5),
    List<String> searchPath = const [],
  }) async {
    final driver = PostgresDriver(
      client: PostgresClient.daravel,
      host: through?.host ?? uri.host,
      port: through?.port ?? uri.port,
      database: database,
      username: username,
      password: password,
      maxConnections: pool,
      connectTimeout: connectTimeout,
      queryTimeout: const Duration(seconds: 10),
      searchPath: searchPath,
    );
    await driver.connect();
    addTearDown(driver.close);
    return driver;
  }

  Future<ChaosProxy> proxy() async {
    final proxy = await ChaosProxy.start(uri.host, uri.port);
    addTearDown(proxy.stop);
    return proxy;
  }

  Future<int> pidOf(QueryExecutor on) async =>
      (await on.select('SELECT pg_backend_pid() AS pid')).single['pid']! as int;

  Matcher code(String code) =>
      throwsA(isA<pg.ServerException>().having((e) => e.code, 'code', code));

  test('The code of a value (`toJson`) runs in the zone of its caller, also '
      'when the statement waited for others', () async {
    final driver = await open();
    const sql = r'SELECT $1::jsonb AS value';
    Future<Object?> who(QueryExecutor on, int n) => runZoned(
      () async => (await on.select(sql, [
        {'who': _Caller()},
      ])).single['value'],
      zoneValues: {#caller: n},
    );
    for (var round = 0; round < 3; round++) {
      final got = await driver.transaction(
        (tx) => Future.wait([for (var i = 0; i < 6; i++) who(tx, i)]),
      );
      expect(got, [
        for (var i = 0; i < 6; i++) {'who': i},
      ]);
    }
  });

  group('A kept statement', () {
    const schemas = ['edges_one', 'edges_two', 'edges_role'];
    const items = 'SELECT name FROM edges_items';
    const inOne = [
      {'name': 'edges_one'},
    ];
    late PostgresDriver driver;

    setUp(() async {
      driver = await open(searchPath: ['edges_one']);
      Future<void> clear() => driver.unprepared(
        '${[for (final s in schemas) 'DROP SCHEMA IF EXISTS $s CASCADE;'].join()}'
        'DROP ROLE IF EXISTS edges_role;',
      );
      await clear();
      await driver.unprepared('CREATE ROLE edges_role;');
      for (final schema in schemas) {
        await driver.unprepared(
          'CREATE SCHEMA $schema; GRANT USAGE ON SCHEMA $schema TO edges_role; '
          'CREATE TABLE $schema.edges_items (name text); '
          'GRANT ALL ON $schema.edges_items TO edges_role; '
          "INSERT INTO $schema.edges_items VALUES ('$schema');",
        );
      }
      addTearDown(clear);
    });

    /// When each was prepared, by its text.
    Future<Map<String, Object?>> prepared(QueryExecutor on) async => {
      for (final row in await on.select(
        'SELECT statement, prepare_time::text AS at FROM '
        "pg_prepared_statements WHERE name LIKE 'daravel_%'",
      ))
        '${row['statement']}': row['at'],
    };

    /// How often the server has planned those (PostgreSQL 14 counts them).
    Future<Object?> uses(QueryExecutor on) async => (await on.select(
      'SELECT sum(generic_plans + custom_plans)::int AS n FROM '
      "pg_prepared_statements WHERE statement = '$items'",
    )).single['n'];

    Future<void> keep(QueryExecutor on, [String sql = items]) async {
      for (var i = 0; i < 4; i++) {
        await on.select(sql);
      }
      expect(await prepared(on), contains(sql));
    }

    for (final (how, change) in [
      ('SET', 'SET search_path = edges_two'),
      ('SET LOCAL', 'SET LOCAL search_path = edges_two'),
      ('set_config', "SELECT set_config('search_path', 'edges_two', false)"),
      (
        'set_config of a transaction',
        "SELECT set_config('search_path', 'edges_two', true)",
      ),
    ]) {
      test('is not run where $how gives another search path: the table there '
          'may have other types', () async {
        await keep(driver);
        await driver.transaction((tx) async {
          expect(await tx.select(items), inOne);
          final before = {...await prepared(tx), 'uses': await uses(tx)};
          await tx.select(change);
          expect(await tx.select(items), [
            {'name': 'edges_two'},
          ]);
          // It is still there for later; what ran was sent as text.
          expect((await prepared(tx))[items], before[items]);
          expect(await uses(tx), before['uses']);
        });
        expect(await driver.select(items), inOne);
      });
    }

    test('is not run for the role that SET ROLE gives', () async {
      final driver = await open(searchPath: [r'$user', 'edges_one']);
      await keep(driver);
      await driver.transaction((tx) async {
        expect(await tx.select(items), inOne);
        final before = await uses(tx);
        await tx.execute('SET LOCAL ROLE edges_role');
        expect(await tx.select(items), [
          {'name': 'edges_role'},
        ]);
        await tx.execute('RESET ROLE');
        expect(await tx.select(items), inOne);
        expect(await uses(tx), before);
      });
      final before = await uses(driver);
      expect(await driver.select(items), inOne);
      expect(await uses(driver), isNot(before));
    });

    test('is there still after DISCARD PLANS', () async {
      await keep(driver);
      await driver.transaction((tx) async {
        final before = await prepared(tx);
        await tx.execute('DISCARD PLANS');
        expect(await tx.select(items), inOne);
        expect((await prepared(tx))[items], before[items]);
      });
    });

    for (final (how, create) in [
      (
        'CREATE TEMP TABLE',
        "CREATE TEMP TABLE edges_items ON COMMIT DROP AS SELECT 'temp' AS name",
      ),
      (
        'SELECT INTO pg_temp',
        "SELECT 'temp'::text AS name INTO pg_temp.edges_items",
      ),
    ]) {
      for (final exists in [false, true]) {
        test('reads the temporary table that $how puts in front of its own'
            '${exists ? ', in a session that had one before' : ''}', () async {
          await keep(driver);
          await driver.transaction((tx) async {
            if (exists) {
              await tx.execute('CREATE TEMP TABLE edges_other (a int)');
            }
            expect(await tx.select(items), inOne);
            await tx.execute(create);
            expect(await tx.select(items), [
              {'name': 'temp'},
            ]);
            await tx.execute('DROP TABLE pg_temp.edges_items');
            expect(await tx.select(items), inOne);
          });
          expect(await driver.select(items), inOne);
        });
      }
    }

    test('that ran while another connection changed what it uses is prepared '
        'again, also inside a transaction', () async {
      final driver = await open(pool: 2, searchPath: ['edges_one']);
      await driver.unprepared(
        'CREATE FUNCTION edges_one.edges_f() RETURNS int LANGUAGE sql '
        "AS 'SELECT 1'",
      );
      const slow = 'SELECT edges_f() AS f, pg_sleep(0.3)::text AS slept';
      final held = Completer<void>();
      // One connection keeps it, and runs it once more.
      final other = driver.transaction((tx) => held.future);
      for (var i = 0; i < 3; i++) {
        await driver.select(slow);
      }
      final running = driver.select(slow);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      held.complete();
      await other;
      // The other changes it meanwhile: nothing locks a function.
      await driver.unprepared(
        'DROP FUNCTION edges_one.edges_f(); '
        'CREATE FUNCTION edges_one.edges_f() RETURNS text LANGUAGE sql '
        "AS 'SELECT ''two''::text'",
      );
      expect((await running).single['f'], 1);
      // On both connections.
      await Future.wait([
        for (var i = 0; i < 2; i++)
          driver.transaction((tx) async {
            expect((await tx.select(slow)).single['f'], 'two');
          }),
      ]);
    });

    test('is kept when a value is refused', () async {
      const byNumber = r'SELECT name FROM edges_items WHERE length(name) = $1';
      for (var i = 0; i < 4; i++) {
        await driver.select(byNumber, [9]);
      }
      final before = await prepared(driver);
      for (var i = 0; i < 3; i++) {
        await expectLater(driver.select(byNumber, ['nine']), code('22P02'));
        expect(await driver.select(byNumber, [9]), inOne);
      }
      expect((await prepared(driver))[byNumber], before[byNumber]);
    });

    test('of a table that has changed takes a value that it could not have '
        'taken before', () async {
      const insert = r'INSERT INTO edges_items (n) VALUES ($1)';
      await driver.execute('ALTER TABLE edges_items ADD COLUMN n int');
      for (var i = 0; i < 4; i++) {
        await driver.execute(insert, [i]);
      }
      final before = await prepared(driver);
      // By somebody else, so that nothing here knows of it.
      final other = await open();
      await other.execute(
        'ALTER TABLE edges_one.edges_items ALTER COLUMN n TYPE text',
      );
      // A text never ran by the name of a statement for an int. The numbers
      // go on: they are the same texts.
      expect(await driver.execute(insert, ['04']), 1);
      expect(await driver.execute(insert, ['five']), 1);
      expect(await driver.execute(insert, [6]), 1);
      expect((await prepared(driver))[insert], before[insert]);
      expect(
        await driver.select('SELECT n FROM edges_items ORDER BY n'),
        containsAll([
          for (final n in ['04', 'five', '6']) {'n': n},
        ]),
      );
    });

    test('is kept, by every connection, when a privilege is missing', () async {
      const other = 'SELECT name FROM edges_two.edges_items';
      await keep(driver, other);
      await driver.unprepared(
        'REVOKE USAGE ON SCHEMA edges_two FROM edges_role',
      );
      final before = await prepared(driver);
      await expectLater(
        driver.transaction((tx) async {
          await tx.execute('SET LOCAL ROLE edges_role');
          // Another path: the server looks for the table again.
          await tx.execute('SET LOCAL search_path = public');
          await tx.select(other);
        }),
        code('42501'),
      );
      await driver.select(other);
      expect((await prepared(driver))[other], before[other]);
    });
  });

  group('The next to use a connection', () {
    test('does not find a temporary table, however it was made', () async {
      final driver = await open();
      final pid = await pidOf(driver);
      for (final create in [
        'CREATE TABLE pg_temp.edges_left (id int)',
        'SELECT 1 AS id INTO pg_temp.edges_left',
        'CREATE TEMP TABLE edges_left AS SELECT 1 AS id',
      ]) {
        await driver.execute(create);
        await expectLater(
          driver.select('SELECT * FROM edges_left'),
          code('42P01'),
        );
      }
      expect(await pidOf(driver), pid);
    });

    for (final (what, make) in [
      ('a table', 'CREATE TEMP TABLE edges_items (name text);'),
      (
        'a query',
        "CREATE TEMP TABLE edges_items AS SELECT 'mine'::text AS name;",
      ),
    ]) {
      test('does not see a temporary table that a DO block made of '
          '$what', () async {
        final driver = await open();
        await driver.execute(
          'CREATE TABLE IF NOT EXISTS public.edges_items (name text)',
        );
        addTearDown(() => driver.execute('DROP TABLE public.edges_items'));
        for (var i = 0; i < 4; i++) {
          await driver.select('SELECT name FROM edges_items');
        }
        await driver.execute(
          r'DO $$ BEGIN '
          '$make'
          r" INSERT INTO pg_temp.edges_items VALUES ('left'); END $$",
        );
        expect(await driver.select('SELECT name FROM edges_items'), isEmpty);
      });
    }

    test('a transaction reads the temporary table that its DO block made, with '
        'a statement that was kept before', () async {
      final driver = await open();
      await driver.execute(
        'CREATE TABLE IF NOT EXISTS public.edges_items (name text)',
      );
      addTearDown(() => driver.execute('DROP TABLE public.edges_items'));
      await driver.transaction((tx) async {
        // The schema of temporary tables is there already.
        await tx.execute(
          'CREATE TEMP TABLE edges_first (n int) ON COMMIT DROP',
        );
        for (var i = 0; i < 4; i++) {
          await tx.select('SELECT name FROM edges_items');
        }
        await tx.execute(
          r'DO $$ BEGIN CREATE TEMP TABLE edges_items ON COMMIT DROP AS '
          r"SELECT 'mine'::text AS name; END $$",
        );
        expect(await tx.select('SELECT name FROM edges_items'), hasLength(1));
      });
    });

    for (final (how, change) in [
      ('SET', 'SET search_path = pg_catalog;'),
      ('set_config', "PERFORM set_config('search_path', 'pg_catalog', false);"),
    ]) {
      test('has the settings of the connection after a $how in a DO '
          'block', () async {
        final driver = await open(searchPath: ['edges_nowhere', 'public']);
        await driver.execute(
          r'DO $$ BEGIN '
          '$change'
          r' END $$',
        );
        expect(
          (await driver.select("SELECT current_setting('search_path') AS path"))
              .single['path'],
          contains('edges_nowhere'),
        );
      });
    }

    test('and after a procedure that was called with a SET', () async {
      final driver = await open(searchPath: ['edges_nowhere', 'public']);
      await driver.unprepared(
        'CREATE OR REPLACE PROCEDURE public.edges_run(command text) '
        r'LANGUAGE plpgsql AS $$ BEGIN EXECUTE command; END $$',
      );
      addTearDown(
        () => driver.unprepared('DROP PROCEDURE public.edges_run(text)'),
      );
      await driver.execute("CALL edges_run('SET search_path = pg_catalog')");
      expect(
        (await driver.select("SELECT current_setting('search_path') AS path"))
            .single['path'],
        contains('edges_nowhere'),
      );
    });

    test('a DO block that hints at none of it costs no reset', () async {
      final driver = await open();
      const last =
          "SELECT count(*)::int AS n FROM pg_prepared_statements WHERE name LIKE 'daravel_%'";
      for (var i = 0; i < 4; i++) {
        await driver.select(last);
      }
      final before = (await driver.select(last)).single['n']! as int;
      expect(before, greaterThan(0));
      await driver.execute(r'DO $$ BEGIN PERFORM 1; END $$');
      expect(
        (await driver.select(last)).single['n'],
        greaterThanOrEqualTo(before),
      );
    });

    for (final reset in ['RESET ALL', 'RESET search_path', 'DISCARD ALL']) {
      test('has the settings of the connection after $reset', () async {
        final driver = await open(searchPath: ['edges_nowhere', 'public']);
        await driver.execute(reset);
        expect(
          (await driver.select("SELECT current_setting('search_path') AS path"))
              .single['path'],
          contains('edges_nowhere'),
        );
      });
    }
  });

  group('A savepoint that was gone back to', () {
    late PgWireConnection connection;
    setUp(() async {
      connection = PgWireConnection(
        PgSettings(
          endpoint: pg.Endpoint(
            host: uri.host,
            port: uri.port,
            database: database,
            username: username,
            password: password,
          ),
          sslMode: pg.SslMode.disable,
          securityContext: null,
          connectTimeout: const Duration(seconds: 5),
          queryTimeout: const Duration(seconds: 5),
          applicationName: 'edges',
          maxConnections: 1,
          onOpen: (_) async {},
        ),
        PgStatements(),
      );
      await connection.connect();
      addTearDown(() => connection.close(force: true));
      await connection.script(
        'DROP TABLE IF EXISTS edges_rows; CREATE TABLE edges_rows (n int)',
      );
      addTearDown(() => connection.script('DROP TABLE edges_rows'));
    });

    Future<Object?> rows() => connection.value(
      "SELECT string_agg(n::text, ',' ORDER BY n) FROM edges_rows",
      const [],
    );

    for (final isSent in [false, true]) {
      test('is there still${isSent ? '' : ', though it was never sent'}: it '
          'can be gone back to again, and released', () async {
        await connection.transaction((tx) async {
          Future<void> insert(int n) =>
              tx.execute('INSERT INTO edges_rows VALUES ($n)', const []);
          final points = tx as PgSavepoints;
          await points.savepoint('a');
          if (isSent) {
            await insert(1);
          }
          await points.rollbackTo('a');
          await points.rollbackTo('a');
          await insert(2);
          await points.rollbackTo('a');
          await insert(3);
          await points.release('a');
          await insert(4);
        });
        expect(await rows(), '3,4');
      });
    }

    test('and one that was never set is an error of the transaction', () async {
      await expectLater(
        connection.transaction(
          (tx) => (tx as PgSavepoints).rollbackTo('nowhere'),
        ),
        code('3B001'),
      );
      expect(connection.isIdle, isTrue);
    });
  });

  group('A connection whose statement ran out of time', () {
    /// [work] with 100 ms.
    Future<T> inTime<T>(Future<T> Function() work) =>
        (CancellationToken()
              ..expireIn(const Duration(milliseconds: 100), 'too late'))
            .run(work);

    test('stays when the cancel has stopped it', () async {
      final driver = await open();
      final pid = await pidOf(driver);
      await expectLater(
        inTime(() => driver.select('SELECT pg_sleep(5)')),
        throwsA(anything),
      );
      expect(await pidOf(driver), pid);
    });

    test('goes to nobody else when the answer was faster than the '
        'cancel', () async {
      final chaos = await proxy();
      final driver = await open(through: chaos);
      final pid = await pidOf(driver);
      // The cancel reaches the server when it may do harm.
      await chaos.arm(const Chaos(cancel: 'late', cancelMs: 300));
      final watch = Stopwatch()..start();
      final rows = await inTime(
        () => driver.select('SELECT 1 AS a, pg_sleep(0.2)::text AS b'),
      );
      expect(rows.single['a'], 1);
      expect((await chaos.stats())['cancels'], 1);
      // Nor does the answer wait for it.
      expect(watch.elapsedMilliseconds, lessThan(300));
      expect(await pidOf(driver), isNot(pid));
    });

    test('goes on when the cancel was not sent yet', () async {
      final chaos = await proxy();
      final driver = await open(through: chaos);
      final pid = await pidOf(driver);
      await chaos.arm(const Chaos());
      // The connection for the cancel opens after a second at the earliest.
      await chaos.shut();
      final watch = Stopwatch()..start();
      final rows = await inTime(
        () => driver.select('SELECT 1 AS a, pg_sleep(0.3)::text AS b'),
      );
      expect(rows.single['a'], 1);
      // Nor does the answer wait for that.
      expect(watch.elapsedMilliseconds, inInclusiveRange(300, 900));
      await chaos.heal();
      expect(await pidOf(driver), pid);
      // It is open by now, and nothing was sent on it.
      await driver.select('SELECT pg_sleep(2)::text AS b');
      expect((await chaos.stats())['cancels'], 0);
      expect(await pidOf(driver), pid);
    }, testOn: 'linux');

    group('and that the server stopped by itself', () {
      late PostgresDriver driver;
      late ChaosProxy chaos;
      late int pid;

      /// The server gives a statement 400 ms, the client 300, and its cancel
      /// goes [cancel]: the 57014 is the server's own.
      Future<void> begin(String cancel) async {
        final admin = await open();
        const role = 'edges_impatient';
        await admin.unprepared('DROP ROLE IF EXISTS $role');
        await admin.unprepared("CREATE ROLE $role LOGIN PASSWORD 'secret'");
        await admin.unprepared("ALTER ROLE $role SET statement_timeout = 400");
        chaos = await proxy();
        driver = PostgresDriver(
          client: PostgresClient.daravel,
          host: chaos.host,
          port: chaos.port,
          database: database,
          username: role,
          password: 'secret',
          maxConnections: 1,
          connectTimeout: const Duration(seconds: 1),
          queryTimeout: const Duration(milliseconds: 300),
        );
        await driver.connect();
        addTearDown(() async {
          await driver.close();
          await admin.unprepared('DROP ROLE $role');
        });
        pid = await pidOf(driver);
        await chaos.arm(Chaos(cancel: cancel, cancelMs: 500));
      }

      /// Longer than the cancel is on its way, in statements that have time.
      Future<void> goOn(QueryExecutor on) async {
        for (var i = 0; i < 10; i++) {
          await on.select('SELECT pg_sleep(0.1)::text AS b');
        }
      }

      Future<void> tooLong(QueryExecutor on) => expectLater(
        on.select('SELECT pg_sleep(5)'),
        throwsA(isA<TimeoutException>()),
      );

      test(
        'is not left to the next user before that cancel is through',
        () async {
          await begin('late');
          await tooLong(driver);
          await goOn(driver);
          expect((await chaos.stats())['cancels'], 1);
          expect(await pidOf(driver), pid);
        },
      );

      test('nor after its transaction', () async {
        await begin('late');
        await expectLater(
          driver.transaction((tx) => tx.select('SELECT pg_sleep(5)')),
          throwsA(isA<TimeoutException>()),
        );
        await goOn(driver);
        expect((await chaos.stats())['cancels'], 1);
        expect(await pidOf(driver), pid);
      });

      test('and its transaction goes on from a savepoint', () async {
        await begin('late');
        await driver.transaction((tx) async {
          await tx.execute('SAVEPOINT a');
          await tooLong(tx);
          await tx.execute('ROLLBACK TO SAVEPOINT a');
          await goOn(tx);
        });
        expect((await chaos.stats())['cancels'], 1);
        expect(await pidOf(driver), pid);
      });

      for (final inTransaction in [false, true]) {
        test('goes to nobody when that cancel never gets through'
            '${inTransaction ? ', after its transaction' : ''}', () async {
          await begin('swallow');
          await expectLater(
            inTransaction
                ? driver.transaction((tx) => tx.select('SELECT pg_sleep(5)'))
                : driver.select('SELECT pg_sleep(5)'),
            throwsA(isA<TimeoutException>()),
          );
          await goOn(driver);
          expect(await pidOf(driver), isNot(pid));
        });
      }
    });

    for (final cancel in ['late', 'swallow']) {
      final arrives = cancel == 'late';
      final name = arrives
          ? 'ends its transaction first, and well'
          : 'and whose cancel never gets through fails its transaction';
      test(name, () async {
        final chaos = await proxy();
        final driver = await open(
          through: chaos,
          connectTimeout: const Duration(seconds: 1),
        );
        final pid = await pidOf(driver);
        await chaos.arm(Chaos(cancel: cancel, cancelMs: 300));
        final seen = driver.transaction((tx) async {
          await inTime(() => tx.select('SELECT pg_sleep(0.2)::text AS a'));
          // Waits until it is known where the cancel went.
          await tx.select('SELECT pg_sleep(0.3)::text AS b');
          return pidOf(tx);
        });
        if (arrives) {
          expect(await seen, pid);
        } else {
          await expectLater(seen, throwsA(isA<pg.PgException>()));
        }
        expect(await pidOf(driver), isNot(pid));
      });
    }

    test('and whose cancel never gets through is the reason when COMMIT was '
        'still waiting for that', () async {
      final chaos = await proxy();
      final driver = await open(
        through: chaos,
        connectTimeout: const Duration(seconds: 1),
      );
      await chaos.arm(const Chaos(cancel: 'swallow'), trace: true);
      final error = await driver
          .transaction(
            (tx) => inTime(() => tx.select('SELECT pg_sleep(0.2)::text AS a')),
          )
          .then<Object?>((_) => null, onError: (Object error) => error);
      // COMMIT is the one simple query (`Q`) of these.
      final sent = [
        for (final message in (await chaos.stats())['messages']! as List)
          if ((message as List)[0] == 'up') message[1],
      ];
      expect(sent, contains('S'));
      expect(sent, isNot(contains('Q')));
      expect(error, isA<pg.PgException>());
      expect(error, isNot(isA<UnknownCommitException>()));
    });

    test('in front of a script says so, and not that it waited for a '
        'connection', () async {
      final chaos = await proxy();
      final driver = await open(through: chaos);
      await chaos.arm(const Chaos(act: 'stall', ms: 400));
      Object? told;
      Object? next;
      await driver
          .transaction((tx) async {
            try {
              await inTime(() => UnpreparedExecutor.run(tx, 'SELECT 1'));
            } catch (error) {
              told = error;
            }
            try {
              await tx.select('SELECT 1 AS a');
            } catch (error) {
              next = error;
            }
          })
          .catchError((Object _) {});
      expect(told, isNotNull);
      expect('$told', isNot(contains('waiting for the connection')));
      expect(next, isNull);
    });
  });

  group('A new connection whose first statements ran out of time', () {
    /// Opens connections of a pool of one through [chaos], and tells the
    /// process id of each before its settings, which take [seconds].
    Future<PgWirePool> slow(
      ChaosProxy chaos,
      List<Object?> pids,
      List<double> seconds,
    ) async {
      final pool = PgWirePool(
        PgSettings(
          endpoint: pg.Endpoint(
            host: chaos.host,
            port: chaos.port,
            database: database,
            username: username,
            password: password,
          ),
          sslMode: pg.SslMode.disable,
          securityContext: null,
          connectTimeout: const Duration(seconds: 2),
          queryTimeout: const Duration(milliseconds: 200),
          applicationName: 'edges',
          maxConnections: 1,
          onOpen: (connection) async {
            final time =
                seconds[pids.length < seconds.length
                    ? pids.length
                    : seconds.length - 1];
            pids.add(
              await connection.value('SELECT pg_backend_pid()', const []),
            );
            if (time.isInfinite) {
              await connection.closed; // The settings have no answer.
            }
            await connection.value('SELECT 1 AS a, pg_sleep($time)', const []);
          },
        ),
      );
      addTearDown(() => pool.close(force: true));
      return pool;
    }

    test('goes to nobody: another is opened', () async {
      final chaos = await proxy();
      await chaos.arm(const Chaos(cancel: 'late', cancelMs: 600));
      final pids = <Object?>[];
      final pool = await slow(chaos, pids, [0.3, 0]);
      final connection = await pool.acquire();
      expect(pids, hasLength(2));
      expect(
        await connection.value('SELECT pg_backend_pid()', const []),
        pids.last,
      );
      for (var i = 0; i < 8; i++) {
        await connection.value('SELECT 1 AS a, pg_sleep(0.1)', const []);
      }
      expect((await chaos.stats())['cancels'], 1);
    });

    test('and the one after it have the connect timeout together', () async {
      final chaos = await proxy();
      await chaos.arm(const Chaos(cancel: 'late', cancelMs: 600));
      final pids = <Object?>[];
      final pool = await slow(chaos, pids, [0.3, double.infinity]);
      final watch = Stopwatch()..start();
      await expectLater(pool.acquire(), throwsException);
      expect(pids, hasLength(2));
      expect(
        watch.elapsedMilliseconds,
        allOf(greaterThan(1900), lessThan(2300)),
      );
    });

    test('is not tried again for ever', () async {
      final chaos = await proxy();
      await chaos.arm(const Chaos(cancel: 'late', cancelMs: 600));
      final pids = <Object?>[];
      final pool = await slow(chaos, pids, [0.3]);
      final watch = Stopwatch()..start();
      await expectLater(pool.acquire(), throwsA(isA<TimeoutException>()));
      expect(watch.elapsedMilliseconds, lessThan(3500));
      expect(pids.length, greaterThan(1));
      // Its place is free again.
      final next = pool.acquire();
      await expectLater(next, throwsA(isA<TimeoutException>()));
    });
  });

  group('A session that is made good again', () {
    // Room for a slow machine to connect: what is tested is one of these, not
    // two.
    const limit = Duration(seconds: 3);

    test('and does not answer costs its user the connect timeout, not two of '
        'them', () async {
      final chaos = await proxy();
      final driver = await open(through: chaos, connectTimeout: limit);
      const lock = 'SELECT pg_advisory_lock(148)::text AS locked';
      await chaos.arm(const Chaos(), trace: true);
      await driver.select(lock);
      final messages = (await chaos.stats())['messages']! as List<Object?>;
      final ready =
          messages.cast<List<Object?>>().firstWhere(
                (m) => m[0] == 'down' && m[1] == 'Z',
              )[2]!
              as int;
      // Its answer arrives, and that to DISCARD ALL does not.
      await chaos.arm(Chaos(act: 'hole', at: ready + 6));
      final watch = Stopwatch()..start();
      await driver.select(lock);
      expect(
        watch.elapsed,
        allOf(greaterThan(limit * 0.9), lessThan(limit * 1.7)),
      );
      await chaos.heal();
    });

    test('for one who asks for a connection, and does not answer: that one is '
        'told in time', () async {
      final chaos = await proxy();
      final driver = await open(through: chaos, connectTimeout: limit);
      await driver.execute('SET work_mem = 100000');
      await chaos.arm(const Chaos(act: 'hole'));
      final watch = Stopwatch()..start();
      await expectLater(
        driver.select('SELECT 1 AS a'),
        throwsA(isA<PoolExhaustedException>()),
      );
      expect(watch.elapsed, lessThan(limit * 1.7));
      await chaos.heal();
      expect(await driver.select('SELECT 1 AS a'), hasLength(1));
    });

    test('while the pool closes is not used', () async {
      final chaos = await proxy();
      final driver = await open(through: chaos);
      await driver.execute('SET work_mem = 100000');
      await chaos.arm(const Chaos(act: 'stall', ms: 300));
      final late = expectLater(
        driver.transaction((tx) async => fail('The body has run.')),
        throwsA(
          isA<pg.PgException>().having(
            (e) => e.message,
            'message',
            contains('closing'),
          ),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await driver.close();
      await late;
    });
  });
}

/// A value that depends on who asks, such as one that hides a field.
final class _Caller {
  Object? toJson() => Zone.current[#caller];
}
