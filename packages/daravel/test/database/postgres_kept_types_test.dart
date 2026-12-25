@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/postgres/pg_statement.dart';
import 'package:postgres/postgres.dart' show ServerException;
import 'package:test/test.dart';

/// What a kept statement does when the types of its columns are others by now:
/// another process has migrated the table, or the transaction reads the schema
/// of another tenant. The server keeps the types a parameter had when the
/// statement was prepared. Runs when `DARAVEL_TEST_PG` is set.
void main() {
  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url == null || url.isEmpty) {
    test('kept types (skipped: DARAVEL_TEST_PG not set)', () {}, skip: true);
    return;
  }
  final uri = Uri.parse(url);
  final [username, secret] = uri.userInfo.split(':');

  Future<PostgresDriver> open({
    int keep = 100,
    int pool = 1,
    int sharedReads = 0,
    List<String> path = const ['kept_types'],
  }) async {
    final driver = PostgresDriver(
      client: PostgresClient.daravel,
      host: uri.host,
      port: uri.port,
      database: uri.path.substring(1),
      username: username,
      password: Uri.decodeComponent(secret),
      maxConnections: pool,
      statementCacheSize: keep,
      sharedReads: sharedReads,
      queryTimeout: const Duration(seconds: 10),
      searchPath: path,
    );
    await driver.connect();
    addTearDown(driver.close);
    return driver;
  }

  late PostgresDriver app;

  /// Another process, which keeps nothing.
  late PostgresDriver other;

  setUp(() async {
    other = await open(keep: 0);
    Future<void> clear() => other.unprepared(
      'DROP SCHEMA IF EXISTS kept_types CASCADE; '
      'DROP SCHEMA IF EXISTS kept_a CASCADE; '
      'DROP SCHEMA IF EXISTS kept_b CASCADE;',
    );
    await clear();
    addTearDown(clear);
    await other.unprepared('CREATE SCHEMA kept_types');
    app = await open();
  });

  Future<Set<String>> prepared(QueryExecutor on) async => {
    for (final row in await on.select(
      "SELECT statement FROM pg_prepared_statements WHERE name LIKE 'daravel_%'",
    ))
      '${row['statement']}',
  };

  final at = DateTime.utc(2026, 1, 2, 15, 30, 1, 250);
  const uuid = 'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11';

  group('A value is stored as an unkept statement stores it, after another '
      'process has changed the column', () {
    for (final (before, after, first, values)
        in <(String, String, Object, List<Object>)>[
          ('int', 'varchar(10)', '361', ['0361', '+7', ' 8']),
          ('int', 'varchar(10)', 361, [362, -1]),
          ('int', 'bigint', 1, [2, 3000000000]),
          ('int', 'numeric', 1, [2, 3000000000]),
          ('smallint', 'int', 1, [2, 70000]),
          ('bigint', 'numeric', 1, [9007199254740993]),
          ('bigint', 'varchar(30)', '12', ['0012']),
          ('real', 'double precision', 0.5, [0.1, 16777217]),
          ('real', 'numeric', 0.5, [0.1, 1234567.891]),
          ('real', 'numeric', 5, [16777217]),
          ('double precision', 'numeric', 0.5, [0.30000000000000004]),
          ('double precision', 'numeric', 5, [9007199254740993]),
          (
            'double precision',
            'numeric(12,2)',
            '0.5',
            ['1234567890.12', '1.10'],
          ),
          ('numeric', 'varchar(20)', '1.5', ['0361', '1.10']),
          ('numeric(10,2)', 'numeric(12,4)', '1.5', ['1.2345']),
          ('numeric', 'double precision', 0.5, [0.1]),
          ('date', 'timestamp', DateTime.utc(2026), [at]),
          ('date', 'timestamptz', DateTime.utc(2026), [at]),
          (
            'date',
            'timestamp',
            '2026-01-01',
            ['2026-01-03', '2026-01-02 15:30'],
          ),
          ('timestamp', 'timestamptz', DateTime.utc(2026), [at, at.toLocal()]),
          (
            'timestamp',
            'timestamptz',
            '2026-01-01 00:00:00',
            [
              '2026-01-02 15:30:00',
              '2026-01-02 15:30:00+08',
              '2026-01-02 15:30+08',
              // As long as one without an offset.
              '2026-01-02 15:30:+8',
            ],
          ),
          ('timestamptz', 'timestamp', DateTime.utc(2026), [at]),
          (
            'timestamptz',
            'timestamp',
            '2026-01-01 00:00:00',
            ['2026-01-02 15:30:00', '2026-01-02 15:30:00+08'],
          ),
          ('time', 'interval', '10:00:00', ['24:00:00', '12:30:00.5']),
          ('time', 'timestamp', '10:00:00', ['2026-01-02 15:30:00']),
          ('char(5)', 'varchar(10)', 'abc', ['ab   ', 'ab']),
          ('varchar(5)', 'text', 'abc', ['ab   ', 'a longer one']),
          ('varchar(5)', 'char(10)', 'abc', ['ab ']),
          ('text', 'int', '5', [6]),
          ('uuid', 'text', uuid, [uuid, uuid.toUpperCase(), '{$uuid}']),
          ('jsonb', 'json', '{"b":1}', ['{"b": 1, "a": 2, "a": 3}']),
          ('jsonb', 'text', '{"b":1}', ['{"b": 1, "a": 2}']),
          ('json', 'jsonb', '{"b":1}', ['{"b": 1, "a": 2}']),
          ('json', 'text', '{"b":1}', ['{"b": 1, "a": 2, "a": 3}']),
          ('boolean', 'boolean', true, [false]),
          ('inet', 'text', '10.0.0.1', ['10.0.0.1/32']),
          ('bit(4)', 'text', '1010', ['1']),
          ('money', 'text', '1', ['1.5']),
        ]) {
      test('$before to $after, ${first.runtimeType} $values', () async {
        const insert = r'INSERT INTO items (id, value) VALUES ($1, $2)';
        const update = r'UPDATE items SET value = $1 WHERE id = $2';
        await other.unprepared('CREATE TABLE items (id int, value $before)');
        for (var i = 0; i < 5; i++) {
          await app.execute(insert, [-i, first]);
          await app.execute(update, [first, -i]);
        }
        await other.unprepared(
          'ALTER TABLE items ALTER value TYPE $after USING NULL',
        );
        var id = 0;
        for (final value in values) {
          id += 10;
          // The insert of one that keeps nothing, then of one that does:
          // alone, and in a transaction.
          await other.execute(insert, [id, value]);
          await app.execute(insert, [id + 1, value]);
          await app.transaction((tx) => tx.execute(insert, [id + 2, value]));
          for (final i in [3, 4]) {
            await other.execute(insert, [id + i, null]);
          }
          await app.execute(update, [value, id + 3]);
          await app.transaction((tx) => tx.execute(update, [value, id + 4]));
          final stored = await other.select(
            'SELECT DISTINCT value::text AS v FROM items '
            'WHERE id BETWEEN $id AND ${id + 4}',
          );
          expect(stored, hasLength(1), reason: '$value: $stored');
          expect(stored.single['v'], isNotNull);
        }
      });
    }
  });

  for (final shared in [0, 8]) {
    test('A condition finds the rows an unkept one finds'
        '${shared == 0 ? '' : ', also for reads that share'}', () async {
      final app = await open(sharedReads: shared);
      const sql = r'SELECT id FROM items WHERE at < $1 ORDER BY id';
      await other.unprepared(
        'CREATE TABLE items (id int, at date); '
        "INSERT INTO items VALUES (1, '2026-01-01');",
      );
      for (var i = 0; i < 8; i++) {
        await Future.wait([
          for (var n = 0; n < 6; n++) app.select(sql, [at]),
        ]);
      }
      await other.unprepared(
        'ALTER TABLE items ALTER at TYPE timestamp; '
        "INSERT INTO items VALUES (2, '2026-01-02 12:00');",
      );
      final found = await Future.wait([
        for (var n = 0; n < 6; n++) app.select(sql, [at]),
      ]);
      for (final rows in found) {
        expect([for (final row in rows) row['id']], [1, 2]);
      }
    });
  }

  test('A parameter that is named twice has the type of the column in both '
      'places', () async {
    const half = r'SELECT CASE WHEN v > $1 THEN $1 / 2 END AS half FROM items';
    const both = r'SELECT v + $1 AS more, v - $2 AS less FROM items';
    await other.unprepared(
      'CREATE TABLE items (v int); INSERT INTO items VALUES (9);',
    );
    for (var i = 0; i < 6; i++) {
      expect(await app.select(half, [5]), [
        {'half': 2},
      ]);
      await app.select(both, [5, 5]);
    }
    expect(await prepared(app), allOf(contains(both), isNot(contains(half))));
    await other.unprepared('ALTER TABLE items ALTER v TYPE numeric');
    expect(await app.select(half, [5]), await other.select(half, [5]));
  });

  test('A result whose type has changed is read as the new one', () async {
    final app = await open(sharedReads: 8);
    const sql = 'SELECT value FROM items';
    await other.unprepared(
      'CREATE TABLE items (value int); INSERT INTO items VALUES (7);',
    );
    for (var i = 0; i < 6; i++) {
      await Future.wait([for (var n = 0; n < 4; n++) app.select(sql)]);
    }
    await other.unprepared('ALTER TABLE items ALTER value TYPE text');
    final found = await Future.wait([
      for (var n = 0; n < 4; n++) app.select(sql),
    ]);
    expect(
      found,
      everyElement([
        {'value': '7'},
      ]),
    );
  });

  test('What the common types take stays prepared, and nothing else', () async {
    await other.unprepared(
      'CREATE TABLE items (b bigint, i int, s smallint, t text, v varchar(9), '
      'o boolean, ts timestamp, tz timestamptz, u uuid, j json, jb jsonb, '
      'n numeric(10,2), d date, r real, f double precision, c char(3), '
      'h time)',
    );
    final results = <String, bool>{};
    for (final (column, value) in <(String, Object)>[
      ('b', 5),
      ('i', 5),
      ('s', 5),
      ('t', 'x'),
      ('v', 'x'),
      ('t', 5),
      ('o', true),
      ('ts', at),
      ('ts', '2026-01-02 15:30:00'),
      ('tz', at),
      ('u', uuid),
      ('j', '{}'),
      ('n', 5),
      ('d', '2026-01-02'),
      // Not these.
      ('b', '5'),
      ('i', '5'),
      ('n', '5.5'),
      ('n', 5.5),
      ('f', 5.5),
      ('r', 5.5),
      ('d', at),
      ('jb', '{}'),
      ('c', 'abc'),
      ('h', '10:00:00'),
      ('u', uuid.toUpperCase()),
    ]) {
      final sql = 'UPDATE items SET $column = \$1 /* ${results.length} */';
      for (var i = 0; i < 5; i++) {
        await app.execute(sql, [value]);
      }
      results['$column ${value.runtimeType} $value'] = await _runsByName(
        app,
        sql,
        value,
      );
    }
    expect(results.values.take(14), everyElement(isTrue), reason: '$results');
    expect(results.values.skip(14), everyElement(isFalse), reason: '$results');
  });

  group('After another process has made a column wider, one transaction fails '
      'at most', () {
    const sql = r'SELECT id, v FROM items WHERE v >= $1 ORDER BY id';
    const rows = [
      {'id': 1, 'v': 'a'},
    ];

    /// The SQLSTATE of a transaction that runs [text], or null.
    Future<String?> failure(
      PostgresDriver app, [
      String text = sql,
      List<Object?> values = const ['a'],
    ]) async {
      try {
        final found = await app.transaction((tx) => tx.select(text, values));
        expect(found, rows);
        return null;
      } on ServerException catch (error) {
        return error.code;
      }
    }

    for (final (pool, shared) in [(1, 0), (1, 8), (3, 0), (3, 8)]) {
      for (final before in [false, true]) {
        test('pool $pool, shared reads $shared'
            '${before ? ', after one that is wrong in itself' : ''}', () async {
          final app = await open(pool: pool, sharedReads: shared);
          await other.unprepared(
            "CREATE TABLE items (id int, v varchar(5), t time); "
            "INSERT INTO items VALUES (1, 'a');",
          );
          for (final type in ['varchar(40)', 'text', 'varchar(20)']) {
            // Every connection keeps it.
            for (var i = 0; i < 5; i++) {
              await Future.wait([
                for (var n = 0; n < pool; n++)
                  app.transaction((tx) async {
                    await tx.select(sql, ['a']);
                    await tx.select('SELECT pg_sleep(0.02)');
                  }),
              ]);
              await Future.wait([
                for (var n = 0; n < 4; n++) app.select(sql, ['a']),
              ]);
            }
            await other.unprepared('ALTER TABLE items ALTER v TYPE $type');
            if (before) {
              const wrong = r"SELECT id FROM items WHERE t ->> 'b' = $1";
              expect(await failure(app, wrong), '42883');
            }
            expect(await failure(app), '0A000', reason: type);
            // On every connection.
            for (var i = 0; i < 3; i++) {
              expect(
                await Future.wait([
                  for (var n = 0; n < pool; n++) failure(app),
                ]),
                everyElement(isNull),
                reason: type,
              );
            }
          }
        });
      }
    }

    test('of those that run at the same moment each', () async {
      final app = await open(pool: 3);
      await other.unprepared(
        'CREATE TABLE items (id int, v varchar(5)); '
        "INSERT INTO items VALUES (1, 'a');",
      );
      // All three have begun before the first of them reads.
      Future<List<String?>> together() async {
        var begun = 0;
        final all = Completer<void>();
        return Future.wait([
          for (var n = 0; n < 3; n++)
            Future(() async {
              try {
                await app.transaction((tx) async {
                  await tx.select('SELECT 1 AS one');
                  if (++begun == 3) {
                    all.complete();
                  }
                  await all.future;
                  expect(await tx.select(sql, ['a']), rows);
                });
                return null;
              } on ServerException catch (error) {
                return error.code;
              }
            }),
        ]);
      }

      for (var i = 0; i < 5; i++) {
        expect(await together(), everyElement(isNull));
      }
      await other.unprepared('ALTER TABLE items ALTER v TYPE text');
      expect(await together(), contains('0A000'));
      expect(await together(), everyElement(isNull));
    });
  });

  group('A date the server reads from a word', () {
    for (final reads in [0, 1]) {
      test(
        'is that of the run${reads == 0 ? '' : ', in a shared read'}',
        () async {
          final on = reads == 0 ? app : await open(sharedReads: 100);
          await other.unprepared('CREATE TABLE log (id int, at timestamptz)');
          const text = "SELECT id FROM log WHERE at <= 'now' AND id > \$1";
          for (var i = 0; i < 6; i++) {
            await on.select(text, [0]);
          }
          await other.unprepared(
            'INSERT INTO log VALUES (1, clock_timestamp())',
          );
          expect(await on.select(text, [0]), hasLength(1));
          expect(await prepared(on), isNot(contains(text)));
        },
      );
    }

    test('is looked for in the literals only', () async {
      await other.unprepared(
        'CREATE TABLE log (id int, at timestamptz, day date, status text)',
      );
      for (final (condition, stays) in [
        ("at >= 'today'", false),
        ("day = ' Yesterday '", false),
        ("at < 'tomorrow 10:00'", false),
        (r"at < E'n\157w'", false),
        (r"at < $a$now$a$", false),
        ("status = '' AND at < 'NOW'", false),
        ("status = 'it''s' AND at < now()", true),
        ("status = 'known'", true),
        ("at < now()", true),
        ('"status" = \'x\' AND "at" < now()', true),
        ('"status" = \'x\' AND "at" < \'now\'', false),
        ("at < '2026-01-02'", true),
      ]) {
        final sql = 'SELECT id FROM log WHERE $condition AND id > \$1';
        for (var i = 0; i < 6; i++) {
          await app.select(sql, [0]);
        }
        expect(
          await prepared(app),
          stays ? contains(sql) : isNot(contains(sql)),
          reason: condition,
        );
      }
    });
  });

  // The server gives no sign of these two. What bounds them is that a statement
  // is not kept for longer than a minute.
  group('Once its time is up, a kept statement sees what another process has '
      'changed:', () {
    const maxAge = Duration(milliseconds: 600);
    Future<void> timeIsUp() => Future<void>.delayed(maxAge * 1.1);

    setUp(() {
      PgStatements.debugMaxAge = maxAge;
      addTearDown(() => PgStatements.debugMaxAge = null);
    });

    for (final (how, reads) in [('', 0), (', shared reads', 8)]) {
      test('a table that hides the one it reads and writes$how', () async {
        await other.unprepared(
          'CREATE SCHEMA kept_a; CREATE SCHEMA kept_b; '
          'CREATE TABLE kept_b.items (v text)',
        );
        final two = await open(path: ['kept_a', 'kept_b'], sharedReads: reads);
        const insert = r'INSERT INTO "items" ("v") VALUES ($1)';
        const select = r'SELECT v FROM items WHERE v <> $1';
        for (var i = 0; i < 6; i++) {
          await two.execute(insert, ['before']);
          await two.select(select, ['']);
        }
        expect(await prepared(two), containsAll([insert, select]));
        await other.unprepared('CREATE TABLE kept_a.items (v text)');
        await timeIsUp();
        for (var i = 0; i < 6; i++) {
          await two.execute(insert, ['after']);
          expect(await two.select(select, ['']), hasLength(i + 1));
        }
        expect(await prepared(two), containsAll([insert, select]));
        expect(
          await other.select("SELECT v FROM kept_b.items WHERE v = 'after'"),
          isEmpty,
        );
      });
    }

    // Which table it means then is not asked: when many tables change at once,
    // the server looks for the names of all kept statements again by itself.
    test('but one that a transaction has run is not prepared again to its end, '
        'and is by the next transaction', () async {
      await other.unprepared('CREATE TABLE kept_types.items (v text)');
      // One connection for the transaction, one beside it.
      final two = await open(pool: 2);
      const insert = r'INSERT INTO "items" ("v") VALUES ($1)';
      const select = r'SELECT v FROM items WHERE v <> $1';
      Future<List<String>> work(QueryExecutor tx) async {
        await tx.execute(insert, ['mine']);
        await tx.select(select, ['']);
        return [
          for (final row in await tx.select(
            'SELECT prepare_time::text AS at FROM pg_prepared_statements '
            "WHERE statement LIKE '%items%' AND statement NOT LIKE '%prepared%' "
            'ORDER BY statement',
          ))
            '${row['at']}',
        ];
      }

      // Never outside of one: only a transaction can renew them.
      for (var i = 0; i < 6; i++) {
        await two.transaction(work);
      }
      late List<String> kept;
      await two.transaction((tx) async {
        kept = await work(tx);
        expect(kept, hasLength(2));
        for (var i = 0; i < 2; i++) {
          await timeIsUp();
          // Another connection finds that the time is up, and then this one.
          await two.select(select, ['']);
          expect(await work(tx), kept);
        }
      });
      final next = await two.transaction(work);
      expect(next, hasLength(2));
      expect(next.toSet().intersection(kept.toSet()), isEmpty);
    });

    test('a key that is a date by now', () async {
      const delete = 'DELETE FROM "days" WHERE "id" = \$1';
      await other.unprepared('CREATE TABLE days (id timestamp PRIMARY KEY)');
      for (var i = 0; i < 6; i++) {
        await app.execute(delete, ['2025-01-01 10:00:00']);
      }
      expect(await prepared(app), contains(delete));
      await other.unprepared(
        "INSERT INTO days VALUES ('2026-01-02'), ('2026-01-03'); "
        'ALTER TABLE days ALTER COLUMN id TYPE date',
      );
      await timeIsUp();
      // The time of day goes, as it does in a statement that is not kept.
      expect(await app.execute(delete, ['2026-01-02 15:30:00']), 1);
      expect(await app.execute(delete, ['2026-01-03 15:30:00']), 1);
    });
  });

  group('A statement of the application itself that changes the tables', () {
    late PostgresDriver two;
    const sql = r'SELECT name FROM hidden WHERE id = $1';

    setUp(() async {
      await other.unprepared(
        'CREATE SCHEMA kept_a; CREATE SCHEMA kept_b; '
        'CREATE TABLE kept_b.hidden (id int, name text); '
        "INSERT INTO kept_b.hidden VALUES (1, 'old')",
      );
      two = await open(path: ['kept_a', 'kept_b']);
      for (var i = 0; i < 6; i++) {
        await two.select(sql, [1]);
      }
      expect(await prepared(two), contains(sql));
    });

    for (final create in [
      'CREATE TABLE kept_a.hidden (id int, name text)',
      'CREATE TABLE kept_a.hidden AS SELECT 2 AS id, name FROM kept_b.hidden',
      'SELECT 2 AS id, name INTO kept_a.hidden FROM kept_b.hidden',
      'CREATE VIEW kept_a.hidden AS SELECT 2 AS id, name FROM kept_b.hidden',
    ]) {
      test('$create: its table is read', () async {
        await two.unprepared(create);
        expect(await two.select(sql, [1]), isEmpty);
      });
    }

    test('one that is rolled back: the table is read as it was', () async {
      await other.unprepared(
        "CREATE TABLE days (v date); INSERT INTO days VALUES ('2026-01-02')",
      );
      const days = r'SELECT COUNT(v) AS n FROM days WHERE v < $1';
      final fresh = await other.select(days, [at]);
      for (final whole in [true, false]) {
        await expectLater(
          app.transaction((tx) async {
            await tx.execute('SAVEPOINT a');
            await tx.execute('ALTER TABLE days ALTER v TYPE timestamp');
            for (var i = 0; i < 6; i++) {
              await tx.select(days, [at]);
            }
            if (whole) {
              throw StateError('undone');
            }
            await tx.execute('ROLLBACK TO SAVEPOINT a');
            expect(await tx.select(days, [at]), fresh);
          }),
          whole ? throwsStateError : completes,
        );
        expect(await app.select(days, [at]), fresh);
      }
    });
  });

  group('A temporary table hides one until its transaction ends', () {
    const sql = r'SELECT count(v) AS n FROM days WHERE v < $1';
    const create = 'CREATE TEMP TABLE days (v timestamp)';

    for (final (how, create, commits) in [
      ('is rolled back', create, false),
      ('drops it', '$create ON COMMIT DROP', true),
      ('commits', create, true),
    ]) {
      test('and $how: the other one is read with its own types', () async {
        await other.unprepared(
          "CREATE TABLE days (v date); INSERT INTO days VALUES ('2026-01-02')",
        );
        final fresh = await other.select(sql, [at]);
        final work = app.transaction((tx) async {
          await tx.execute(create);
          for (var i = 0; i < 6; i++) {
            await tx.select(sql, [at]);
          }
          if (!commits) {
            throw StateError('undone');
          }
        });
        await expectLater(work, commits ? completes : throwsStateError);
        expect(await app.select(sql, [at]), fresh);
        await app.transaction((tx) async {
          await tx.execute(create);
          for (var i = 0; i < 6; i++) {
            await tx.select(sql, [at]);
          }
          await tx.execute('DROP TABLE days');
          expect(await tx.select(sql, [at]), fresh);
        });
        expect(await app.select(sql, [at]), fresh);
      });
    }

    test('and a savepoint is rolled back', () async {
      await other.unprepared(
        "CREATE TABLE days (v date); INSERT INTO days VALUES ('2026-01-02')",
      );
      final fresh = await other.select(sql, [at]);
      await app.transaction((tx) async {
        await tx.execute('SAVEPOINT a');
        await tx.execute(create);
        for (var i = 0; i < 6; i++) {
          await tx.select(sql, [at]);
        }
        await tx.execute('ROLLBACK TO SAVEPOINT a');
        expect(await tx.select(sql, [at]), fresh);
      });
      expect(await app.select(sql, [at]), fresh);
    });
  });

  group('A transaction that has changed what a name means', () {
    setUp(() async {
      for (final (schema, type) in [
        ('kept_a', 'date'),
        ('kept_b', 'timestamp'),
      ]) {
        await other.unprepared(
          'CREATE SCHEMA $schema; '
          "CREATE TYPE $schema.status AS ENUM ('open', 'done'); "
          'CREATE TABLE $schema.orders (id int primary key, at $type, '
          'status $schema.status, name varchar(${type.length}0)); '
          "INSERT INTO $schema.orders VALUES (1, null, 'open', '$schema');",
        );
      }
    });

    for (final (how, change) in [
      ('SET LOCAL', r'SET LOCAL search_path = %'),
      ('SET', r'SET search_path TO %'),
      ('set_config', "SELECT set_config('search_path', '%', true)"),
      ('a DO block', "DO \$\$ BEGIN SET LOCAL search_path = %; END \$\$"),
      ('a function of the application', "SELECT kept_types.use_tenant('%')"),
    ]) {
      test('by $how gets the types of its own schema', () async {
        await other.unprepared(
          'CREATE FUNCTION kept_types.use_tenant(name text) RETURNS void '
          'LANGUAGE plpgsql AS '
          r"$$ BEGIN PERFORM set_config('search_path', name, true); END $$",
        );
        for (var i = 0; i < 16; i++) {
          final schema = i.isEven ? 'kept_a' : 'kept_b';
          await app.transaction((tx) async {
            await tx.select(change.replaceAll('%', schema));
            await tx.execute(
              r'UPDATE orders SET at = $1, status = $2 WHERE id = $3',
              [at, i % 3 == 0 ? 'open' : 'done', 1],
            );
            expect(
              await tx.select(
                r'SELECT id, name, at::text AS at FROM orders WHERE status = $1',
                [i % 3 == 0 ? 'open' : 'done'],
              ),
              [
                {
                  'id': 1,
                  'name': schema,
                  'at': i.isEven ? '2026-01-02' : '2026-01-02 15:30:01.25',
                },
              ],
            );
          });
        }
      });
    }

    test('goes on with the kept ones after a setting that changes no name, '
        'and so does the next one', () async {
      const sql = r'SELECT id FROM kept_a.orders WHERE id = $1';
      for (final name in ['pg_use', '"us\u00e9"']) {
        await other.unprepared(
          'CREATE FUNCTION kept_types.$name(name text) RETURNS void '
          'LANGUAGE plpgsql AS '
          r"$$ BEGIN PERFORM set_config('search_path', name, true); END $$",
        );
      }
      for (var i = 0; i < 4; i++) {
        await app.select(sql, [1]);
      }
      expect(await prepared(app), contains(sql));
      for (final (harmless, change) in [
        (true, "SET LOCAL statement_timeout = '5s'"),
        (true, "SET LOCAL app.tenant = '7'"),
        (true, "SELECT set_config('app.tenant', '7', true)"),
        (true, 'SET TRANSACTION ISOLATION LEVEL REPEATABLE READ'),
        (true, 'SELECT id FROM kept_a.orders FOR UPDATE'),
        (true, 'SELECT pg_advisory_xact_lock(1)'),
        (false, 'SET LOCAL search_path = kept_b'),
        (false, 'SET LOCAL ROLE NONE'),
        (false, 'RESET search_path'),
        (false, "SET LOCAL TIME ZONE 'Asia/Makassar'"),
        (false, "SELECT set_config('Search_Path', 'kept_b', true)"),
        (false, "SELECT kept_types.pg_use('kept_b')"),
        (false, "SELECT kept_types.\"us\u00e9\"('kept_b')"),
      ]) {
        await app.transaction((tx) async {
          await tx.select(change);
          expect(await _runsByName(tx, sql, 1), harmless, reason: change);
        });
        expect(await _runsByName(app, sql, 1), isTrue, reason: change);
      }
    });
  });
}

/// Whether [sql] runs as the statement that the server keeps.
Future<bool> _runsByName(QueryExecutor on, String sql, Object value) async {
  // The server counts the plans of each (PostgreSQL 14).
  Future<int> runs() async {
    final rows = await on.select(
      'SELECT generic_plans + custom_plans AS n FROM pg_prepared_statements '
      r'WHERE statement = $1',
      [sql],
    );
    return rows.isEmpty ? 0 : (rows.single['n']! as num).toInt();
  }

  final before = await runs();
  await on.execute(sql, [value]);
  return await runs() > before;
}
