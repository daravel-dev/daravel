@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/column_rows.dart';
import 'package:daravel/src/database/result_buffer.dart';
import 'package:postgres/postgres.dart' as pg;
import 'package:test/test.dart';

import 'support/chaos_client.dart';

/// Both clients of the PostgreSQL driver, Daravel's own and
/// `package:postgres`, against one server: they give the same values and the
/// same errors, and keep the same rules for sessions and transactions. Runs
/// when `DARAVEL_TEST_PG` is set; with `DARAVEL_TEST_PGBOUNCER`, the same
/// database through a PgBouncer in transaction mode, that is tested too.
void main() {
  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url == null || url.isEmpty) {
    test(
      'postgres clients (skipped: DARAVEL_TEST_PG not set)',
      () {},
      skip: true,
    );
    return;
  }

  Future<PostgresDriver> open(
    PostgresClient client, {
    String? through,
    int pool = 1,
    int kept = 0,
    Duration queryTimeout = const Duration(seconds: 20),
    Duration connectTimeout = const Duration(seconds: 10),
    List<String> searchPath = const [],
  }) async {
    final uri = Uri.parse(through ?? url);
    final driver = PostgresDriver(
      host: uri.host,
      port: uri.port,
      database: uri.path.substring(1),
      username: uri.userInfo.split(':').first,
      password: Uri.decodeComponent(uri.userInfo.split(':').last),
      maxConnections: pool,
      queryTimeout: queryTimeout,
      connectTimeout: connectTimeout,
      searchPath: searchPath,
      client: client,
      statementCacheSize: kept,
    );
    await driver.connect();
    addTearDown(driver.close);
    return driver;
  }

  String shown(Object? value) => switch (value) {
    final DatabaseDateTime date =>
      'date ${date.text} ${date.toIso8601String()} ${date.isUtc}',
    final Uint8List bytes => 'bytes $bytes',
    final Map<Object?, Object?> map =>
      '{${map.entries.map((e) => '${e.key}: ${shown(e.value)}').join(', ')}}',
    final List<Object?> list =>
      '${list.runtimeType} [${list.map(shown).join(', ')}]',
    _ => '${value.runtimeType} $value',
  };

  for (final client in PostgresClient.values) {
    test('the id of an insert is what a select gives for it '
        '(${client.name})', () async {
      final driver = await open(client);
      await driver.execute('DROP TABLE IF EXISTS clients_ids');
      // A name of its own: another's type is not this test's to drop.
      final mood =
          'clients_mood_${pid}_${DateTime.now().microsecondsSinceEpoch}';
      await driver.execute("CREATE TYPE $mood AS ENUM ('happy')");
      addTearDown(() => driver.execute('DROP TYPE $mood'));
      await driver.execute(
        'CREATE TABLE clients_ids (id bigserial, u uuid, d date, '
        't timestamp, z timestamptz, a inet, n numeric(8,2), w text, '
        "m $mood DEFAULT 'happy', r int4range DEFAULT '[1,3)', "
        "b bit(3) DEFAULT '101')",
      );
      addTearDown(() => driver.execute('DROP TABLE clients_ids'));
      const columns = ['id', 'u', 'd', 't', 'z', 'a', 'n', 'w', 'm', 'r', 'b'];
      for (final column in columns) {
        await driver.execute('TRUNCATE clients_ids RESTART IDENTITY');
        final given = await driver.insertGetId(
          'INSERT INTO clients_ids (u, d, t, z, a, n, w) VALUES '
          "('6f1c1f5e-0a54-4a3c-9d53-0d6a4c1f0f11', '2026-12-31', "
          "'2026-12-31 14:00:00.5', '2026-12-31 14:00:00+00', '10.0.0.1/8', "
          "1.50, 'x') RETURNING $column",
        );
        final row = (await driver.select('SELECT $column FROM clients_ids'))
            .single;
        expect(shown(given), shown(row[column]), reason: column);
      }
      // A trigger that keeps the row out: no row, and no id.
      expect(
        await driver.insertGetId(
          'INSERT INTO clients_ids (w) SELECT 1 WHERE false RETURNING id',
        ),
        isNull,
      );
    });

    test('a COMMIT without an answer is unknown, and nothing else is '
        '(${client.name})', () async {
      final uri = Uri.parse(url);
      final proxy = await ChaosProxy.start(uri.host, uri.port);
      addTearDown(proxy.stop);
      final driver = await open(
        client,
        through: uri.replace(host: '127.0.0.1', port: proxy.port).toString(),
        queryTimeout: const Duration(seconds: 1),
        // Also how long a ROLLBACK into a hole is waited for.
        connectTimeout: const Duration(seconds: 3),
      );
      final eye = await open(client);
      const table = 'clients_commit';
      await eye.execute('DROP TABLE IF EXISTS $table');
      await eye.execute(
        'CREATE TABLE $table (id int PRIMARY KEY, '
        'other int REFERENCES $table DEFERRABLE INITIALLY DEFERRED)',
      );
      addTearDown(() => eye.execute('DROP TABLE $table'));
      Future<bool> isThere(int id) async =>
          (await eye.select('SELECT id FROM $table WHERE id = $id')).isNotEmpty;

      Future<void> insert(
        int id, {
        String other = 'NULL',
        Future<void> Function(QueryExecutor tx)? then,
      }) => driver.transaction((tx) async {
        await tx.execute('INSERT INTO $table VALUES ($id, $other)');
        await then?.call(tx);
      });
      Future<Object> errorOf(Future<void> work) =>
          work.then((_) => 'none', onError: (Object error) => error);

      // `C` of COMMIT has 12 bytes and `Z` 6: the first of them arrives.
      for (final (id, act) in [(10, 'cut'), (20, 'hole')]) {
        await insert(id);
        await proxy.arm(const Chaos());
        await insert(id + 1);
        final down = (await proxy.stats())['down']! as int;
        await proxy.arm(Chaos(act: act, at: down - 17));
        final error = await errorOf(insert(id + 2));
        await proxy.heal();
        expect(error, isA<UnknownCommitException>(), reason: act);
        expect(
          error,
          act == 'cut' ? isA<pg.PgException>() : isA<TimeoutException>(),
        );
        expect(await isThere(id + 2), isTrue);
      }

      // The server refuses the COMMIT.
      final refused = await errorOf(insert(30, other: '999'));
      expect(refused, isA<pg.ServerException>());
      expect(refused, isNot(isA<UnknownCommitException>()));
      // It was sent a ROLLBACK, after an error that the body caught.
      final failed = await errorOf(
        insert(40, then: (tx) => errorOf(tx.execute('SELECT 1 / 0'))),
      );
      expect(failed, isNot(anyOf('none', isA<UnknownCommitException>())));
      // The same without the rest of the answer: a refusal is one, and what
      // was sent a ROLLBACK is not there. `Z` has 6 bytes, and `C` of
      // ROLLBACK 14.
      Future<Object> failing(int id) => errorOf(
        insert(id, then: (tx) => errorOf(tx.execute('SELECT 1 / 0'))),
      );
      for (final (act, id) in [('cut', 60), ('hole', 70)]) {
        for (final (index, (run, first)) in [
          ((int id) => errorOf(insert(id, other: '999')), 5),
          (failing, 19),
        ].indexed) {
          await run(id + index);
          await proxy.arm(const Chaos());
          await run(id + index);
          final down = (await proxy.stats())['down']! as int;
          await proxy.arm(Chaos(act: act, at: down - first));
          final error = await run(id + index);
          await proxy.heal();
          // The package has read the refusal, and tells of its timeout only.
          final isHidden =
              client == PostgresClient.package && act == 'hole' && index == 0;
          expect(
            error,
            isHidden
                ? isA<UnknownCommitException>()
                : isNot(anyOf('none', isA<UnknownCommitException>())),
            reason: '$act $index',
          );
          expect(await isThere(id + index), isFalse);
        }
      }
      // Lost before the COMMIT, which was never sent.
      final lost = await errorOf(insert(50, then: (_) => proxy.drop()));
      expect(lost, isNot(anyOf('none', isA<UnknownCommitException>())));
      for (final id in [30, 40, 50]) {
        expect(await isThere(id), isFalse, reason: '$id');
      }
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('a transaction has everything or nothing of what its body did not '
        'wait for (${client.name})', () async {
      final driver = await open(client);
      const table = 'clients_unawaited';
      await driver.execute('DROP TABLE IF EXISTS $table');
      await driver.execute('CREATE TABLE $table (id int PRIMARY KEY)');
      addTearDown(() => driver.execute('DROP TABLE $table'));
      Future<List<Object?>> left() async {
        final rows = await driver.select('SELECT id FROM $table ORDER BY id');
        await driver.execute('DELETE FROM $table');
        return [for (final row in rows) row['id']];
      }

      const insert = 'INSERT INTO $table VALUES (\$1)';
      await driver.transaction((tx) async {
        for (var i = 0; i < 3; i++) {
          unawaited(tx.execute(insert, [i]));
        }
      });
      expect(await left(), [0, 1, 2]);

      // One of them fails, on the server or before it.
      for (final wrong in <Object>[1, _Unsendable()]) {
        // The package commits the others when one cannot be sent.
        if (wrong is int || client == PostgresClient.daravel) {
          final failed = <Object>[];
          await expectLater(
            driver.transaction((tx) async {
              for (final value in [1, wrong, 2]) {
                unawaited(
                  tx
                      .execute(insert, [value])
                      .then<void>((_) {}, onError: failed.add),
                );
              }
            }),
            throwsA(anything),
            reason: '$wrong',
          );
          expect(failed, isNotEmpty);
          expect(await left(), isEmpty);
        }

        // The body leaves at it, with others still waiting for their turn.
        await expectLater(
          driver.transaction(
            (tx) => Future.wait([
              tx.execute(insert, [1]),
              tx.execute(insert, [wrong]),
              for (var i = 2; i < 6; i++) tx.execute(insert, [i]),
            ], eagerError: true),
          ),
          throwsA(anything),
        );
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(await left(), isEmpty);
      }
    });
  }

  test('rows by position are the reply itself, up to 64 KB', () async {
    final driver = await open(PostgresClient.daravel);
    const sql =
        "SELECT n AS id, repeat('é', 10) AS name, NULL::text AS nothing, "
        "1.10::numeric AS price, timestamp '2024-01-01 10:00' AS at "
        r'FROM generate_series(1, $1::int4) n';
    Future<List<int>> json(List<Map<String, Object?>> rows) async =>
        Response.json({'data': rows}).bodyBytes();
    for (final (count, isBuffer) in [
      (0, true),
      (1, true),
      (50, true),
      (5000, false),
      (50, true),
    ]) {
      final rows = await ColumnSelect.run(driver, sql, [count]);
      expect(rows, isBuffer ? isA<ResultBuffer>() : isA<ColumnRows>());
      final maps = await driver.select(sql, [count]);
      expect(rows, hasLength(count));
      expect(rows, maps);
      expect(await json(rows), await json(maps));
    }
  });

  test('give the same value for every type', () async {
    final clients = [
      for (final client in PostgresClient.values) await open(client),
    ];
    const values = <String>[
      '1::int2',
      '-32768::int2',
      '2147483647::int4',
      '-1::int4',
      '9223372036854775807::int8',
      '-9223372036854775808::int8',
      '9007199254740993::int8',
      '1.5::float4',
      '0.1::float4',
      '0.1::float8',
      "'NaN'::float8",
      "'-Infinity'::float8",
      "'Infinity'::float4",
      '1e300::float8',
      '12345678901234567890.123456789::numeric',
      '0::numeric',
      '-0.00010::numeric',
      '1.10::numeric(10,2)',
      "'NaN'::numeric",
      'true',
      'false',
      "''::text",
      "'Zoë 🎉 \"q\" \\ /'::text",
      "'ab'::char(5)",
      "'v'::varchar(3)",
      "'n'::name",
      "'c'::\"char\"",
      r"'\x00ff10'::bytea",
      "''::bytea",
      "'2024-02-29'::date",
      "'0044-03-15 BC'::date",
      "'infinity'::date",
      "'5874897-01-01'::date",
      "'0001-01-01'::date",
      "'9999-12-31'::date",
      "'2024-01-01 10:00:00.5'::timestamp",
      "'1969-12-31 23:59:59.999999'::timestamp",
      "'-infinity'::timestamp",
      "'294276-01-01'::timestamp",
      "'2024-07-01 10:00:00.000001+07'::timestamptz",
      "'infinity'::timestamptz",
      "'10:11:12.5'::time",
      "'10:11:12+07'::timetz",
      "'1 year 2 days 03:04:05.6'::interval",
      "'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11'::uuid",
      "'{\"a\": [1, null, \"x\"]}'::json",
      "'{\"a\": 1.5, \"b\": {}}'::jsonb",
      "'null'::jsonb",
      "'[]'::jsonb",
      "'\"s\"'::json",
      "'{1,2,NULL}'::int4[]",
      "'{1,2}'::int8[]",
      "'{a,\"b c\",NULL}'::text[]",
      "'{}'::text[]",
      "'{{1,2},{3,4}}'::int4[]",
      "'{1.5}'::float8[]",
      "'{t,f}'::bool[]",
      "'{2024-01-01,infinity}'::date[]",
      "'{2024-01-01 10:00}'::timestamp[]",
      "'{1.10}'::numeric[]",
      "'10.0.0.1'::inet",
      "'10.0.0.0/8'::cidr",
      "'2001:db8::1/64'::inet",
      "'08:00:2b:01:02:03'::macaddr",
      "'08:00:2b:01:02:03:04:05'::macaddr8",
      "'[1,5)'::int4range",
      "'[2024-01-01,infinity)'::daterange",
      "'(1,2)'::point",
      "'<(1,2),3>'::circle",
      "'101'::bit(3)",
      "'101'::varbit",
      "'12.34'::money",
      "'a & b'::tsquery",
      "'a:1 b:2'::tsvector",
      "'pg_class'::regclass",
      '17::oid',
      "'<a/>'::xml",
      'row(1, 2)',
      "'x'::unknown",
      'NULL::int4',
      'NULL::text',
      'NULL::timestamp',
      'NULL::jsonb',
      'NULL',
    ];
    for (final value in values) {
      final results = <String>[];
      for (final driver in clients) {
        try {
          results.add(
            shown((await driver.select('SELECT $value AS v')).single['v']),
          );
        } on Exception catch (error) {
          results.add('error ${PostgresDriver.errorCode(error)}');
        }
      }
      expect(results[0], results[1], reason: value);
    }
    // Names given twice, and none.
    for (final sql in [
      'SELECT 1 AS a, 2 AS b, 3 AS a',
      'SELECT 1, 2',
      'SELECT',
      '',
      'SELECT 1 AS "Ünï", 2 AS "with ""quotes"""',
    ]) {
      expect(
        shown(await clients[0].select(sql)),
        shown(await clients[1].select(sql)),
        reason: sql,
      );
    }
  });

  test('take the same parameters', () async {
    final clients = [
      for (final client in PostgresClient.values) await open(client),
    ];
    final parameters = <(String, Object?)>[
      (r'$1::int4', 5),
      (r'$1::int8', -9223372036854775808),
      (r'$1::text', 7),
      (r'$1::text', ''),
      (r'$1::text', 'Zoë 🎉 \' " \\ \n'),
      (r'$1::text', true),
      (r'$1::bool', false),
      (r'$1::float8', 1.5),
      (r'$1::float8', double.nan),
      (r'$1::float8', double.infinity),
      (r'$1::float8', 1e300),
      (r'$1::numeric', 0.1),
      (r'$1::text', 1e21),
      (r'$1::text', DateTime.utc(2024, 2, 29, 1, 2, 3, 4, 5)),
      (r'$1::timestamp', DateTime(2024, 2, 29, 1, 2, 3)),
      (r'$1::timestamptz', DateTime.utc(-43, 3, 15)),
      (r'$1::bytea', Uint8List.fromList([0, 255, 16])),
      (r'octet_length($1)', Uint8List(0)),
      (r'$1::int4[]', [1, 2, null]),
      (r'$1::text[]', ['a', 'b "c"', null]),
      (r'$1::timestamp[]', [DateTime.utc(2024), null]),
      (
        r'$1::jsonb',
        {
          'a': 1,
          'b': [true, null],
        },
      ),
      (r'$1::text', PostgresClient.daravel),
      (r'$1::text', null),
      (r'$1::int4', null),
      (r'$1::jsonb', pg.TypedValue(pg.Type.jsonb, [1, 'x'])),
      (r'$1', pg.TypedValue(pg.Type.integer, 5)),
      (r'$1::int4', 'abc'),
      (r'$1::text', 'a\x00b'),
      (r'$1::int2', 99999),
      (r'$1::text', Object()),
    ];
    for (final (expression, value) in parameters) {
      final results = <String>[];
      for (final driver in clients) {
        try {
          results.add(
            shown(
              (await driver.select('SELECT $expression AS v', [
                value,
              ])).single['v'],
            ),
          );
        } on pg.ServerException catch (error) {
          results.add('${error.code} ${error.message} ${error.severity}');
        } on Exception catch (error) {
          results.add('$error'.split('\n').first);
        }
      }
      expect(results[0], results[1], reason: '$expression with $value');
    }
  });

  for (final client in PostgresClient.values) {
    group(client.name, () {
      test('counts rows as the server does', () async {
        final driver = await open(client);
        await driver.unprepared(
          'DROP TABLE IF EXISTS clients_count; '
          'CREATE TABLE clients_count (id serial primary key, n int unique)',
        );
        addTearDown(() => driver.execute('DROP TABLE clients_count'));
        expect(
          await driver.execute(
            'INSERT INTO clients_count (n) SELECT generate_series(1, 12)',
          ),
          12,
        );
        expect(
          await driver.execute(
            r'UPDATE clients_count SET n = n + 100 '
            r'WHERE n > $1',
            [5],
          ),
          7,
        );
        expect(await driver.execute('DELETE FROM clients_count WHERE n=0'), 0);
        expect(
          await driver.insertGetId(
            r'INSERT INTO clients_count (n) VALUES ($1) RETURNING id',
            [1000],
          ),
          13,
        );
        await expectLater(
          driver.execute(r'INSERT INTO clients_count (n) VALUES ($1)', [1000]),
          throwsA(
            isA<pg.UniqueViolationException>()
                .having((e) => e.code, 'code', '23505')
                .having((e) => e.tableName, 'table', 'clients_count')
                .having(
                  (e) => e.constraintName,
                  'constraint',
                  'clients_count_n_key',
                )
                .having((e) => e.detail, 'detail', contains('1000')),
          ),
        );
      });

      test(
        'a statement past its time is cancelled, the connection stays',
        () async {
          final driver = await open(
            client,
            queryTimeout: const Duration(milliseconds: 300),
          );
          Future<Object?> pid() async =>
              (await driver.select('SELECT pg_backend_pid() AS p')).single['p'];
          final before = await pid();
          final watch = Stopwatch()..start();
          await expectLater(
            driver.select('SELECT pg_sleep(20)'),
            throwsA(isA<TimeoutException>()),
          );
          expect(watch.elapsedMilliseconds, lessThan(3000));
          expect(await pid(), before);
          // None is left over to hit the next.
          for (var i = 0; i < 20; i++) {
            await driver.select('SELECT 1');
          }
        },
      );

      test(
        'a backend that is ended fails its statement; the next works',
        () async {
          final driver = await open(client);
          final other = await open(client);
          final pid = (await driver.select('SELECT pg_backend_pid() AS p'))
              .single['p'];
          final running = expectLater(
            driver.select('SELECT pg_sleep(20)'),
            throwsA(
              isA<pg.ServerException>().having((e) => e.code, 'code', '57P01'),
            ),
          );
          await Future<void>.delayed(const Duration(milliseconds: 100));
          await other.select(r'SELECT pg_terminate_backend($1::int)', [pid]);
          await running;
          expect(await driver.select('SELECT 1 AS a'), [
            {'a': 1},
          ]);
        },
      );

      test('nothing of a session reaches the next to use it', () async {
        final driver = await open(client, searchPath: ['public']);
        for (final sql in [
          "SET work_mem = '5MB'",
          'CREATE TEMP TABLE left_over (a int)',
          "SELECT set_config('my.setting', 'left', false)",
          'SELECT pg_advisory_lock(77)',
          'PREPARE left_over_plan AS SELECT 1',
        ]) {
          await driver.unprepared(sql);
        }
        expect(
          (await driver.select(
            "SELECT current_setting('work_mem') AS mem, "
            "to_regclass('left_over') IS NULL AS gone, "
            "coalesce(current_setting('my.setting', true), '') AS mine, "
            "(SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND "
            'pid = pg_backend_pid())::int AS locks, '
            '(SELECT count(*) FROM pg_prepared_statements)::int AS plans, '
            "current_setting('search_path') AS path",
          )).single,
          {
            'mem': '4MB',
            'gone': true,
            'mine': '',
            'locks': 0,
            'plans': 0,
            'path': 'public',
          },
        );
        await expectLater(
          driver.unprepared('BEGIN'),
          throwsA(isA<pg.PgException>()),
        );
        expect(await driver.select('SELECT 1 AS a'), hasLength(1));
      });

      test('two deadlocked transactions: one gets 40P01', () async {
        final driver = await open(client, pool: 2);
        await driver.unprepared(
          'DROP TABLE IF EXISTS clients_lock; '
          'CREATE TABLE clients_lock (id int primary key, n int); '
          'INSERT INTO clients_lock VALUES (1, 0), (2, 0)',
        );
        addTearDown(() => driver.execute('DROP TABLE clients_lock'));
        final both = Completer<void>();
        var ready = 0;
        Future<Object?> run(int first, int second) async {
          try {
            await driver.transaction((tx) async {
              const sql = r'UPDATE clients_lock SET n = n + 1 WHERE id = $1';
              await tx.execute(sql, [first]);
              if (++ready == 2) {
                both.complete();
              }
              await both.future;
              await tx.execute(sql, [second]);
            });
            return null;
          } on Exception catch (error) {
            return error;
          }
        }

        final errors = await Future.wait([run(1, 2), run(2, 1)]);
        final failed = errors.whereType<Object>().single;
        expect(PostgresDriver.isRetryable(failed), isTrue);
        expect(
          (await driver.select('SELECT sum(n)::int AS n FROM clients_lock'))
              .single['n'],
          2,
        );
      });

      test('many at once, large and small', () async {
        final driver = await open(client, pool: 4);
        final results = await Future.wait([
          for (var i = 0; i < 200; i++)
            driver.select(
              r"SELECT $1::int AS i, repeat('x', $2::int) AS t "
              r'FROM generate_series(1, $3::int)',
              [i, i.isEven ? 10 : 20000, i % 7],
            ),
        ]);
        for (final (i, rows) in results.indexed) {
          expect(rows, hasLength(i % 7));
          for (final row in rows) {
            expect(row['i'], i);
            expect('${row['t']}'.length, i.isEven ? 10 : 20000);
          }
        }
      });

      test('a value of 30 MB goes there and back', () async {
        final driver = await open(client);
        final bytes = Uint8List(30 << 20);
        for (var i = 0; i < bytes.length; i += 4099) {
          bytes[i] = i & 255;
        }
        final back =
            (await driver.select(r'SELECT $1 AS b', [bytes])).single['b']!
                as Uint8List;
        expect(back.length, bytes.length);
        for (var i = 0; i < bytes.length; i += 4099) {
          if (back[i] != bytes[i]) {
            fail('Byte $i differs.');
          }
        }
      });
    });
  }

  group('Kept statements', () {
    const table = 'clients_kept';

    Future<int> kept(QueryExecutor on) async =>
        (await on.select(
              'SELECT count(*)::int AS n FROM pg_prepared_statements '
              "WHERE name LIKE 'daravel_%' AND statement LIKE '%$table%' "
              "AND statement NOT LIKE '%pg_prepared%'",
            )).single['n']!
            as int;

    Future<PostgresDriver> prepared({int size = 10}) async {
      final driver = await open(PostgresClient.daravel, kept: size);
      await driver.unprepared(
        'DROP TABLE IF EXISTS $table; CREATE TABLE $table (a int, b text); '
        "INSERT INTO $table VALUES (1, 'x')",
      );
      addTearDown(() => driver.execute('DROP TABLE IF EXISTS $table'));
      return driver;
    }

    const sql = 'SELECT * FROM $table WHERE a = \$1';

    test('are none unless asked for', () async {
      final driver = await prepared(size: 0);
      for (var i = 0; i < 5; i++) {
        await driver.select(sql, [1]);
      }
      expect(await kept(driver), 0);
    });

    test('give the same rows, and survive a changed table', () async {
      final driver = await prepared();
      for (var i = 0; i < 6; i++) {
        expect(await driver.select(sql, [1]), [
          {'a': 1, 'b': 'x'},
        ]);
      }
      expect(await kept(driver), 1);
      // By somebody else, so that nothing here knows of it.
      final other = await open(PostgresClient.package);
      await other.execute('ALTER TABLE $table ADD COLUMN c int DEFAULT 7');
      for (var i = 0; i < 6; i++) {
        expect(await driver.select(sql, [1]), [
          {'a': 1, 'b': 'x', 'c': 7},
        ]);
      }
      await other.execute('ALTER TABLE $table ALTER COLUMN a TYPE text');
      for (var i = 0; i < 6; i++) {
        expect((await driver.select(sql, ['1'])).single['a'], '1');
      }
      await other.execute('DROP TABLE $table');
      await expectLater(
        driver.select(sql, ['1']),
        throwsA(
          isA<pg.ServerException>().having((e) => e.code, 'code', '42P01'),
        ),
      );
    });

    test('inside a transaction a new column does no harm', () async {
      final driver = await prepared();
      const insert = 'INSERT INTO $table (a, b) VALUES (\$1, \$2)';
      Future<int> count() => driver.transaction((tx) async {
        await tx.execute(insert, [2, 'y']);
        return (await tx.select(sql, [1])).single.length;
      });
      for (var i = 0; i < 6; i++) {
        await driver.select(sql, [1]);
        expect(await count(), 2);
      }
      expect(await kept(driver), 2);
      final other = await open(PostgresClient.package);
      await other.execute('ALTER TABLE $table ADD COLUMN c int');
      expect(await count(), 3);
      // A type that changes is found out by one transaction, which fails.
      await other.execute('ALTER TABLE $table ALTER COLUMN b TYPE int USING 0');
      await expectLater(count(), throwsA(isA<pg.ServerException>()));
      await expectLater(
        count(),
        throwsA(
          isA<pg.ServerException>().having((e) => e.code, 'code', '22P02'),
        ),
      );
    });

    test('are gone after DISCARD ALL and DEALLOCATE ALL', () async {
      final driver = await prepared();
      for (final reset in ['SET work_mem = 100000', 'DEALLOCATE ALL']) {
        for (var i = 0; i < 6; i++) {
          await driver.select(sql, [1]);
        }
        expect(await kept(driver), 1);
        await driver.unprepared(reset);
        expect(await kept(driver), 0);
        expect(await driver.select(sql, [1]), hasLength(1));
      }
      // Behind the back of the client.
      for (var i = 0; i < 6; i++) {
        await driver.select(sql, [1]);
      }
      await driver.unprepared(r"DO $$ BEGIN EXECUTE 'DEALLOCATE ALL'; END $$");
      expect(await driver.select(sql, [1]), hasLength(1));
    });

    test('are as many as the setting says', () async {
      final driver = await prepared(size: 3);
      for (var i = 0; i < 4; i++) {
        for (var j = 0; j < 8; j++) {
          expect(
            (await driver.select('SELECT a + $j AS n FROM $table')).single,
            {'n': j + 1},
          );
        }
      }
      expect(await kept(driver), lessThanOrEqualTo(3));
    });

    test('that fail on a row are tried again as they are', () async {
      final driver = await prepared();
      await driver.execute('CREATE UNIQUE INDEX ON $table (a)');
      const insert = 'INSERT INTO $table (a) VALUES (\$1)';
      for (var i = 10; i < 16; i++) {
        await driver.execute(insert, [i]);
        await expectLater(
          driver.execute(insert, [i]),
          throwsA(isA<pg.UniqueViolationException>()),
        );
      }
      expect(await kept(driver), 1);
    });

    Future<Object?> planMode(QueryExecutor on) async =>
        (await on.select("SELECT current_setting('plan_cache_mode') AS mode"))
            .single['mode'];

    test('are planned for the values at hand, each time', () async {
      final driver = await prepared();
      for (var i = 0; i < 20; i++) {
        await driver.select('SELECT b FROM $table WHERE a = \$1', [i]);
      }
      Future<Map<String, Object?>> plans() async => (await driver.select(
        'SELECT generic_plans::int AS generic, custom_plans::int AS custom '
        "FROM pg_prepared_statements WHERE statement LIKE 'SELECT b FROM%'",
      )).single;
      expect(await plans(), {'generic': 0, 'custom': 18});
      // Also after a session was reset for a SET of the application.
      await driver.unprepared("SET lock_timeout = '1s'");
      expect(await planMode(driver), 'force_custom_plan');
    });

    test('leave the planning alone where there are none, or a role '
        'says how', () async {
      expect(await planMode(await open(PostgresClient.daravel)), 'auto');
      expect(
        await planMode(await open(PostgresClient.package, kept: 10)),
        'auto',
      );
      final driver = await prepared();
      await driver.execute('DROP ROLE IF EXISTS clients_plans');
      await driver.execute(
        "CREATE ROLE clients_plans LOGIN SUPERUSER PASSWORD 'secret'",
      );
      addTearDown(() => driver.execute('DROP ROLE clients_plans'));
      await driver.execute(
        'ALTER ROLE clients_plans SET plan_cache_mode = force_generic_plan',
      );
      final other = await open(
        PostgresClient.daravel,
        kept: 10,
        through: Uri.parse(url)
            .replace(userInfo: 'clients_plans:secret')
            .toString(),
      );
      expect(await planMode(other), 'force_generic_plan');
      await other.close();
    });
  });

  final bouncer = Platform.environment['DARAVEL_TEST_PGBOUNCER'];
  if (bouncer != null && bouncer.isNotEmpty) {
    test('Behind a PgBouncer in transaction mode nothing is kept', () async {
      final drivers = [
        for (var i = 0; i < 3; i++)
          await open(
            PostgresClient.daravel,
            through: bouncer,
            pool: 4,
            kept: 10,
          ),
      ];
      await Future.wait([
        for (var i = 0; i < 600; i++)
          () async {
            final driver = drivers[i % 3];
            final rows = i % 5 == 0
                ? await driver.transaction((tx) async {
                    await tx.select(r'SELECT $1::int AS a', [i]);
                    return tx.select(r'SELECT $1::int AS b', [i]);
                  })
                : await driver.select('SELECT \$1::int AS b, ${i % 9} AS c', [
                    i,
                  ]);
            expect(rows.single['b'], i);
          }(),
      ]);
      expect(
        (await drivers.first.select(
          'SELECT count(*)::int AS n FROM pg_prepared_statements '
          "WHERE name LIKE 'daravel_%'",
        )).single['n'],
        0,
      );
      // And nothing is set on a backend that others get too.
      for (var i = 0; i < 6; i++) {
        expect(
          (await drivers.first.select(
            "SELECT current_setting('plan_cache_mode') AS mode",
          )).single['mode'],
          'auto',
        );
      }
    });
  }
}

/// A value that no type of PostgreSQL takes.
final class _Unsendable {}
