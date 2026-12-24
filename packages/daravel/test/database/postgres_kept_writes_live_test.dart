@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:postgres/postgres.dart' as pg;
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// Plain writes keep one plan for any values, in a session that plans every
/// other statement for its own. The tables tell which it was: a column gets
/// `plan_cache_mode` by its default, or by a trigger. Runs when
/// `DARAVEL_TEST_PG` is set, and through a pooler with
/// `DARAVEL_TEST_PGBOUNCER`; PostgreSQL 12 or newer.
void main() {
  final shared = Platform.environment['DARAVEL_TEST_PG'];
  if (shared == null || shared.isEmpty) {
    test('kept writes (skipped: DARAVEL_TEST_PG not set)', () {}, skip: true);
    return;
  }
  // Tests here change what every session of the database gets: its
  // `plan_cache_mode`, and who may call `set_config`.
  final pooler = Platform.environment['DARAVEL_TEST_PGBOUNCER'];
  late final String url;
  setUpAll(() async => url = await ownPostgresDatabase(shared, 'kept_writes'));

  const table = 'kept_writes';
  const each = 'force_custom_plan', usual = 'auto';
  const insert = 'INSERT INTO "$table" ("a") VALUES (\$1) RETURNING "id"';
  const update = 'UPDATE "$table" SET "a" = \$1 WHERE "id" = \$2';
  const delete = 'DELETE FROM "$table" WHERE "id" = \$1';

  Future<PostgresDriver> open({
    String? through,
    int kept = 20,
    int pool = 1,
    PostgresClient client = PostgresClient.daravel,
    Duration queryTimeout = const Duration(seconds: 20),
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
      client: client,
      statementCacheSize: kept,
    );
    await driver.connect();
    addTearDown(driver.close);
    return driver;
  }

  late PostgresDriver eye;

  setUp(() async {
    eye = await open(kept: 0);
    const drop = 'DROP TABLE IF EXISTS $table, kept_writes_log CASCADE';
    addTearDown(() => eye.unprepared(drop));
    await eye.unprepared(
      '$drop; '
      'CREATE TABLE $table (id bigserial PRIMARY KEY, a text, '
      "mode text DEFAULT current_setting('plan_cache_mode'), changed text)",
    );
  });
  Future<Object?> mode(QueryExecutor on) async =>
      (await on.select("SELECT current_setting('plan_cache_mode') AS mode"))
          .single['mode'];

  /// The mode of each insert so far, in their order.
  Future<List<Object?>> modes() async => [
    for (final row in await eye.select('SELECT mode FROM $table ORDER BY id'))
      row['mode'],
  ];

  Future<void> inserts(QueryExecutor on, int count) async {
    for (var i = 0; i < count; i++) {
      await on.insertGetId(insert, ['x']);
    }
  }

  /// How often the server planned the statement that starts so for its values,
  /// and how often it took the plan for any (PostgreSQL 14 and newer).
  Future<(int, int)?> plans(QueryExecutor on, String start) async {
    final version = await on.select(
      "SELECT current_setting('server_version_num')::int AS v",
    );
    if ((version.single['v']! as int) < 140000) {
      return null;
    }
    final row = (await on.select(
      'SELECT custom_plans::int AS c, generic_plans::int AS g '
      "FROM pg_prepared_statements WHERE statement LIKE '$start%'",
    )).single;
    return (row['c']! as int, row['g']! as int);
  }

  /// A function that writes down the mode of each update and delete.
  Future<void> watched() => eye.unprepared(
    'CREATE TABLE kept_writes_log (n serial, op text, mode text); '
    r'CREATE OR REPLACE FUNCTION kept_writes_log() RETURNS trigger AS $$ BEGIN '
    'INSERT INTO kept_writes_log (op, mode) '
    "VALUES (TG_OP, current_setting('plan_cache_mode')); RETURN NULL; END "
    r'$$ LANGUAGE plpgsql; '
    'CREATE TRIGGER log AFTER UPDATE OR DELETE ON $table '
    'FOR EACH ROW EXECUTE FUNCTION kept_writes_log()',
  );

  Future<List<Object?>> logged() async => [
    for (final row in await eye.select(
      'SELECT mode FROM kept_writes_log ORDER BY n',
    ))
      row['mode'],
  ];

  group('An insert', () {
    test('that is kept gets one plan, and the session plans everything else '
        'for its values', () async {
      final driver = await open();
      for (var i = 0; i < 20; i++) {
        expect(await driver.insertGetId(insert, ['x']), i + 1);
        expect(await mode(driver), each);
      }
      // Two runs without a name, and one that prepares it.
      expect(await modes(), [
        ...List.filled(3, each),
        ...List.filled(17, usual),
      ]);
      if (await plans(driver, 'INSERT') case (final custom, final generic)?) {
        expect(custom, lessThanOrEqualTo(6));
        expect(generic, greaterThanOrEqualTo(12));
      }
    });

    test('of several rows, with RETURNING of several columns, gives its '
        'rows', () async {
      final driver = await open();
      const two =
          'INSERT INTO "$table" ("a", "changed") VALUES (\$1, \$2), (\$3, \$4) '
          'RETURNING "id", "a", "mode"';
      for (var i = 0; i < 8; i++) {
        final expected = i < 3 ? each : usual;
        expect(await driver.select(two, ['é$i', null, 'b', 'c']), [
          {'id': 2 * i + 1, 'a': 'é$i', 'mode': expected},
          {'id': 2 * i + 2, 'a': 'b', 'mode': expected},
        ]);
      }
    });

    test('of the application in words of its own stays as it is', () async {
      final driver = await open();
      for (final sql in [
        'INSERT INTO $table (a) VALUES (\$1)',
        'INSERT INTO "$table" ("a") SELECT \$1::text',
        'INSERT INTO "$table" ("a") VALUES (lower(\$1))',
      ]) {
        for (var i = 0; i < 6; i++) {
          await driver.execute(sql, ['x']);
        }
      }
      expect((await modes()).toSet(), {each});
    });

    test('in a transaction stays as it is, and so do the reads behind '
        'it', () async {
      final driver = await open();
      await inserts(driver, 5);
      await driver.transaction((tx) async {
        await inserts(tx, 5);
        expect(await mode(tx), each);
      });
      await inserts(driver, 1);
      expect((await modes()).sublist(3), [
        ...List.filled(2, usual),
        ...List.filled(5, each),
        usual,
      ]);
    });

    test('behind a COMMIT of the body itself is refused, and nothing of it is '
        'sent', () async {
      final driver = await open();
      await inserts(driver, 5);
      for (final commit in ['COMMIT', 'COMMIT;', 'COMMIT; SELECT 1']) {
        await expectLater(
          driver.transaction((tx) async {
            await inserts(tx, 1);
            await UnpreparedExecutor.run(tx, commit);
            await expectLater(inserts(tx, 1), throwsA(isA<pg.PgException>()));
          }),
          throwsA(isA<pg.PgException>()),
        );
        expect(await mode(driver), each);
        await inserts(driver, 1);
      }
      expect((await modes()).sublist(3), [
        ...List.filled(2, usual),
        // In the transaction, and the next one outside of it.
        for (var i = 0; i < 3; i++) ...[each, usual],
      ]);
    });

    test('stays as it is in a transaction that the body has begun after '
        'another, and so do an update, a delete and the reads', () async {
      await watched();
      final driver = await open();
      await inserts(driver, 5);
      for (var i = 1; i < 6; i++) {
        await driver.execute(update, ['kept', i]);
        await driver.execute(delete, [1000 + i]);
      }
      expect((await logged()).last, usual);
      await eye.execute('TRUNCATE kept_writes_log');
      final ends = [
        'COMMIT; BEGIN',
        'COMMIT AND CHAIN',
        'ROLLBACK; BEGIN',
        'ROLLBACK AND CHAIN',
      ];
      for (final end in ends) {
        await driver.transaction((tx) async {
          await tx.execute('SELECT 1');
          await UnpreparedExecutor.run(tx, end);
          final id = await tx.insertGetId(insert, [end]);
          await tx.execute(update, ['$end, changed', id]);
          expect(await mode(tx), each);
          await tx.execute(delete, [1]);
          expect(await mode(tx), each);
        });
        expect(await mode(driver), each);
        await inserts(driver, 1);
      }
      expect((await modes()).sublist(2), [
        ...List.filled(2, usual),
        for (final _ in ends) ...[each, usual],
      ]);
      // An update for each, and the row 1 once.
      expect(await logged(), List.filled(ends.length + 1, each));
    });

    test('of a migration that has committed itself has nothing in front of '
        'it, and leaves nothing behind', () async {
      final driver = await open();
      await inserts(driver, 5);
      await runZoned(
        () => driver.transaction((tx) async {
          await inserts(tx, 1);
          await UnpreparedExecutor.run(tx, 'COMMIT');
          await inserts(tx, 2);
          expect(await mode(tx), each);
        }),
        zoneValues: const {#daravelMigration: true},
      );
      await inserts(driver, 1);
      expect((await modes()).sublist(3), [
        ...List.filled(2, usual),
        ...List.filled(3, each),
        usual,
      ]);
    });

    test('that fails leaves nothing behind, and the next one is as '
        'before', () async {
      await eye.execute('CREATE UNIQUE INDEX ON $table (a)');
      final driver = await open();
      for (var i = 0; i < 10; i++) {
        await driver.insertGetId(insert, ['$i']);
        await expectLater(
          driver.insertGetId(insert, ['$i']),
          throwsA(isA<pg.UniqueViolationException>()),
        );
        expect(await mode(driver), each);
      }
      // The second statement of each round fails, so half of the runs show.
      expect(await modes(), [
        ...List.filled(2, each),
        ...List.filled(8, usual),
      ]);
    });

    test('that is cancelled at its deadline leaves nothing behind', () async {
      final driver = await open(queryTimeout: const Duration(seconds: 1));
      await inserts(driver, 5);
      final locks = Completer<void>(), done = Completer<void>();
      final lock = eye.transaction((tx) async {
        await tx.execute('LOCK TABLE $table IN ACCESS EXCLUSIVE MODE');
        locks.complete();
        await done.future;
      });
      await locks.future;
      final pid = (await driver.select('SELECT pg_backend_pid() AS id')).single;
      await expectLater(
        driver.insertGetId(insert, ['late']),
        throwsA(anything),
      );
      expect(await mode(driver), each);
      expect(
        (await driver.select('SELECT pg_backend_pid() AS id')).single,
        pid,
        reason: 'the connection is whole',
      );
      done.complete();
      await lock;
      await inserts(driver, 1);
      expect(await modes(), [
        ...List.filled(3, each),
        ...List.filled(3, usual),
      ]);
      expect(
        await eye.select("SELECT 1 FROM $table WHERE a = 'late'"),
        isEmpty,
      );
    });

    test('goes on when the table has changed in between', () async {
      final driver = await open();
      await inserts(driver, 6);
      await eye.unprepared(
        'ALTER TABLE $table ADD COLUMN more int NOT NULL DEFAULT 7; '
        'ALTER TABLE $table ALTER COLUMN id TYPE int',
      );
      await inserts(driver, 6);
      await eye.unprepared(
        'ALTER TABLE $table ALTER COLUMN a TYPE int USING 1',
      );
      for (var i = 0; i < 6; i++) {
        expect(await driver.insertGetId(insert, [i]), 13 + i);
      }
      expect((await modes()).last, usual);
      expect(await mode(driver), each);
      await eye.unprepared('DROP TABLE $table');
      await expectLater(
        driver.insertGetId(insert, [1]),
        throwsA(
          isA<pg.ServerException>().having((e) => e.code, 'code', '42P01'),
        ),
      );
      expect(await mode(driver), each);
    });

    test('goes on when the server has forgotten what was prepared', () async {
      final driver = await open();
      for (final reset in [
        'DEALLOCATE ALL',
        r"DO $$ BEGIN EXECUTE 'DEALLOCATE ALL'; END $$",
        // Puts the session back to what it was.
        "SET lock_timeout = '1s'",
      ]) {
        await inserts(driver, 6);
        await driver.unprepared(reset);
        await inserts(driver, 6);
        expect(await mode(driver), each);
        expect((await modes()).last, usual);
      }
      expect(await modes(), hasLength(36));
    });

    test('goes on when the setting may not be changed any more', () async {
      final driver = await open();
      await inserts(driver, 6);
      const function = 'FUNCTION pg_catalog.set_config(text, text, boolean)';
      await eye.unprepared(
        'DROP ROLE IF EXISTS kept_writes_role; '
        "CREATE ROLE kept_writes_role LOGIN PASSWORD 'secret'; "
        'GRANT ALL ON $table, ${table}_id_seq TO kept_writes_role',
      );
      addTearDown(
        () => eye.unprepared(
          'GRANT EXECUTE ON $function TO PUBLIC; '
          'DROP TABLE IF EXISTS $table CASCADE; DROP ROLE kept_writes_role',
        ),
      );
      final other = await open(
        through: Uri.parse(url)
            .replace(userInfo: 'kept_writes_role:secret')
            .toString(),
      );
      await inserts(other, 6);
      expect((await modes()).last, usual);
      await eye.unprepared('REVOKE EXECUTE ON $function FROM PUBLIC');
      await inserts(other, 3);
      expect((await modes()).sublist(12), List.filled(3, each));
    });

    test('into a partitioned table arrives where it belongs', () async {
      await eye.unprepared(
        'CREATE TABLE kept_writes_log (id int NOT NULL, a text, mode text '
        "DEFAULT current_setting('plan_cache_mode')) PARTITION BY RANGE (id)",
      );
      for (var i = 0; i < 8; i++) {
        await eye.unprepared(
          'CREATE TABLE kept_writes_log_$i PARTITION OF kept_writes_log '
          'FOR VALUES FROM (${i * 10}) TO (${i * 10 + 10})',
        );
      }
      final driver = await open();
      const sql = 'INSERT INTO "kept_writes_log" ("id", "a") VALUES (\$1, \$2)';
      for (var i = 0; i < 80; i++) {
        await driver.execute(sql, [(i * 37) % 80, '$i']);
      }
      await expectLater(
        driver.execute(sql, [80, 'none']),
        throwsA(isA<pg.ServerException>()),
      );
      expect(
        (await eye.select(
          'SELECT tableoid::regclass::text AS t, count(*)::int AS n, '
          'min(id) / 10 AS low, max(id) / 10 AS high '
          'FROM kept_writes_log GROUP BY 1 ORDER BY 1',
        )),
        [
          for (var i = 0; i < 8; i++)
            {'t': 'kept_writes_log_$i', 'n': 10, 'low': i, 'high': i},
        ],
      );
      expect(
        (await eye.select(
          'SELECT count(*)::int AS n FROM kept_writes_log '
          "WHERE mode = 'auto'",
        )).single['n'],
        77,
      );
    });

    test('has the queries of its triggers planned as PostgreSQL does by '
        'itself: a rare value does not get the plan of a frequent '
        'one', () async {
      // 60,000 rows of one kind and 20 of another. The trigger counts the kind
      // that is inserted, and tells how many rows it read for that.
      const read =
          "pg_stat_get_xact_tuples_returned('kept_writes_log'::regclass) + "
          "pg_stat_get_xact_tuples_fetched('kept_writes_log'::regclass)";
      await eye.unprepared(
        'CREATE TABLE kept_writes_log (id serial PRIMARY KEY, kind int); '
        'INSERT INTO kept_writes_log (kind) '
        'SELECT CASE WHEN i % 3000 = 0 THEN 1 ELSE 0 END '
        'FROM generate_series(1, 60000) i; '
        'CREATE INDEX ON kept_writes_log (kind); ANALYZE kept_writes_log; '
        r'CREATE OR REPLACE FUNCTION kept_writes_log() RETURNS trigger AS $$ '
        'DECLARE before bigint := $read; BEGIN '
        'SELECT count(*)::text INTO NEW.changed FROM kept_writes_log '
        'WHERE kind = NEW.a::int; '
        "NEW.changed := NEW.changed || ' of ' || $read - before; RETURN NEW; END "
        r'$$ LANGUAGE plpgsql; '
        'CREATE TRIGGER look BEFORE INSERT ON $table '
        'FOR EACH ROW EXECUTE FUNCTION kept_writes_log()',
      );
      final driver = await open();
      const both = '$insert, "changed", "mode"';
      for (var i = 0; i < 40; i++) {
        final kind = i % 8 == 7 ? '0' : '1';
        final row = (await driver.select(both, [kind])).single;
        final [found, _, seen] = '${row['changed']}'.split(' ');
        expect(found, kind == '1' ? '20' : '59980');
        expect(int.parse(seen), kind == '1' ? lessThan(100) : greaterThan(999));
        expect(row['mode'], i < 3 ? each : usual);
      }
    });

    test('leaves a trigger function the setting it was given', () async {
      await eye.unprepared(
        r'CREATE OR REPLACE FUNCTION kept_writes_log() RETURNS trigger AS $$ '
        "BEGIN NEW.changed := current_setting('plan_cache_mode'); RETURN NEW; "
        r'END $$ LANGUAGE plpgsql SET plan_cache_mode = force_custom_plan; '
        'CREATE TRIGGER look BEFORE INSERT ON $table '
        'FOR EACH ROW EXECUTE FUNCTION kept_writes_log()',
      );
      final driver = await open();
      for (var i = 0; i < 6; i++) {
        final row = (await driver.select('$insert, "changed", "mode"', [
          'x',
        ])).single;
        expect(row['changed'], each);
        expect(row['mode'], i < 3 ? each : usual);
      }
    });

    test('runs a deferred constraint, and what refuses it is its '
        'error', () async {
      await eye.unprepared(
        'CREATE TABLE kept_writes_log (id int PRIMARY KEY); '
        'INSERT INTO kept_writes_log VALUES (1); '
        'ALTER TABLE $table ADD COLUMN ref int REFERENCES kept_writes_log '
        'DEFERRABLE INITIALLY DEFERRED',
      );
      final driver = await open();
      const sql = 'INSERT INTO "$table" ("ref") VALUES (\$1)';
      for (var i = 0; i < 8; i++) {
        await driver.execute(sql, [1]);
        await expectLater(
          driver.execute(sql, [2]),
          throwsA(isA<pg.ForeignKeyViolationException>()),
        );
      }
      expect(await modes(), hasLength(8));
      expect(await mode(driver), each);
    });

    test('is as before without kept statements, and with '
        'package:postgres', () async {
      for (final driver in [
        await open(kept: 0),
        await open(client: PostgresClient.package),
      ]) {
        await inserts(driver, 6);
        expect(await mode(driver), usual);
        expect(
          (await driver.select(
            'SELECT count(*)::int AS n FROM pg_prepared_statements '
            "WHERE name LIKE 'daravel_%'",
          )).single['n'],
          0,
        );
      }
    });

    test('leaves the setting of a role and of a database alone', () async {
      final database = Uri.parse(url).path.substring(1);
      await eye.unprepared(
        'DROP ROLE IF EXISTS kept_writes_role; '
        "CREATE ROLE kept_writes_role LOGIN SUPERUSER PASSWORD 'secret'",
      );
      addTearDown(() => eye.unprepared('DROP ROLE kept_writes_role'));
      for (final value in ['force_custom_plan', 'force_generic_plan']) {
        for (final (owner, user) in [
          ('ROLE kept_writes_role', 'kept_writes_role:secret'),
          ('DATABASE "$database"', Uri.parse(url).userInfo),
        ]) {
          await eye.unprepared('TRUNCATE $table');
          await eye.unprepared('ALTER $owner SET plan_cache_mode = $value');
          try {
            final other = await open(
              through: Uri.parse(url).replace(userInfo: user).toString(),
            );
            await inserts(other, 6);
          } finally {
            await eye.unprepared('ALTER $owner RESET plan_cache_mode');
          }
          expect((await modes()).toSet(), {value}, reason: '$owner $value');
        }
      }
    });
  });

  group('An update or a delete', () {
    setUp(() async {
      await watched();
      await eye.execute(
        'INSERT INTO $table (a) SELECT i::text FROM generate_series(1, 50) i',
      );
    });

    test('of one primary key gets one plan', () async {
      final driver = await open();
      for (var i = 1; i <= 10; i++) {
        expect(await driver.execute(update, ['new', i]), 1);
        expect(await driver.execute(delete, [i + 20]), 1);
        expect(await mode(driver), each);
      }
      // The fourth run asks the server whether that is the key.
      expect(await logged(), [
        ...List.filled(8, each),
        ...List.filled(12, usual),
      ]);
      expect(await driver.execute(update, ['none', 21]), 0);
      expect(
        (await eye.select('SELECT id FROM $table WHERE a = \$1', [
          'new',
        ])).length,
        10,
      );
      // Its answer is not a row of theirs.
      const returning = '$update RETURNING "id", "a"';
      const value = '$delete RETURNING "a"';
      for (var i = 1; i <= 8; i++) {
        expect(await driver.select(returning, ['r$i', i]), [
          {'id': i, 'a': 'r$i'},
        ]);
        expect(await driver.insertGetId(value, [i]), 'r$i');
      }
    });

    test('of another column, or of more than the key, stays as it '
        'is', () async {
      final driver = await open();
      for (var i = 1; i <= 6; i++) {
        for (final (sql, values) in [
          ('UPDATE "$table" SET "changed" = \$1 WHERE "a" = \$2', ['x', '$i']),
          (
            'UPDATE "$table" SET "changed" = \$1 WHERE "id" = \$2 AND "a" = \$3',
            ['x', i, '$i'],
          ),
          ('UPDATE "$table" SET "changed" = \$1 WHERE "id" >= \$2', ['x', 50]),
          ('DELETE FROM "$table" WHERE "a" = \$1', ['$i']),
        ]) {
          expect(await driver.execute(sql, values), 1);
        }
      }
      expect((await logged()).toSet(), {each});
    });

    test('of a table whose key is of two columns stays as it is', () async {
      await eye.unprepared(
        'ALTER TABLE $table DROP CONSTRAINT ${table}_pkey; '
        'ALTER TABLE $table ADD PRIMARY KEY (id, a)',
      );
      final driver = await open();
      for (var i = 1; i <= 8; i++) {
        expect(await driver.execute(update, ['new', i]), 1);
      }
      expect((await logged()).toSet(), {each});
    });

    test('of a table that others inherit from stays as it is, for they have '
        'rows with the same key', () async {
      await eye.unprepared(
        'CREATE TABLE ${table}_child () INHERITS ($table); '
        "INSERT INTO ${table}_child (id, a) VALUES (1, 'c'), (1, 'c')",
      );
      final driver = await open();
      for (var i = 1; i <= 8; i++) {
        expect(await driver.execute(update, ['new', i]), i == 1 ? 3 : 1);
      }
      expect((await logged()).toSet(), {each});
    });

    test('of a partitioned table by its key gets one plan', () async {
      await eye.unprepared(
        'DROP TABLE $table; '
        'CREATE TABLE $table (id bigint PRIMARY KEY, a text) '
        'PARTITION BY RANGE (id); '
        'CREATE TABLE ${table}_1 PARTITION OF $table '
        'FOR VALUES FROM (1) TO (5); '
        'CREATE TABLE ${table}_2 PARTITION OF $table DEFAULT; '
        'INSERT INTO $table (id) SELECT generate_series(1, 10); '
        'CREATE TRIGGER log AFTER UPDATE OR DELETE ON $table '
        'FOR EACH ROW EXECUTE FUNCTION kept_writes_log()',
      );
      final driver = await open();
      for (var i = 1; i <= 8; i++) {
        expect(await driver.execute(update, ['new', i]), 1);
      }
      expect(await logged(), [
        ...List.filled(4, each),
        ...List.filled(4, usual),
      ]);
    });

    test('whose key another process has dropped still finds its '
        'rows', () async {
      final driver = await open();
      for (var i = 1; i <= 5; i++) {
        expect(await driver.execute(update, ['new', i]), 1);
      }
      await eye.unprepared(
        'ALTER TABLE $table DROP CONSTRAINT ${table}_pkey; '
        'INSERT INTO $table (id, a) SELECT 7, i::text '
        'FROM generate_series(1, 40) i',
      );
      expect(await driver.execute(update, ['new', 6]), 1);
      expect(await driver.execute(update, ['new', 7]), 41);
      expect(await driver.execute(delete, [7]), 41);
    });

    DatabaseManager manager() {
      final uri = Uri.parse(url);
      final manager = DatabaseManager(
        DatabaseConfig(
          defaultConnection: 'pgsql',
          connections: {
            'pgsql': ConnectionConfig(
              driver: 'pgsql',
              host: uri.host,
              port: uri.port,
              database: uri.path.substring(1),
              username: uri.userInfo.split(':').first,
              password: uri.userInfo.split(':').last,
              options: const {'pool': 1, 'statement_cache_size': 20},
            ),
          },
        ),
      );
      addTearDown(manager.closeAll);
      return manager;
    }

    test('by the query builder is one of these', () async {
      final db = manager();
      final query = QueryBuilder(db, table);
      for (var i = 1; i <= 6; i++) {
        await query.clone().insert({'a': 'b$i'});
        await query.clone().where('id', i).update({'a': 'c', 'changed': null});
        await query.clone().where('id', i).delete();
      }
      expect((await modes()).sublist(44), [
        ...List.filled(3, each),
        ...List.filled(3, usual),
      ]);
      expect((await logged()).sublist(8), List.filled(4, usual));
    });

    test('by a model is one of these', () async {
      final db = manager();
      for (var i = 1; i <= 6; i++) {
        final made = await _Row.definition.query(db: db).create({'a': 'b$i'});
        final row = (await _Row.definition.query(db: db).find(i))!;
        row.setAttr('a', 'c');
        await row.save();
        await _Row.definition.query(db: db).whereKey(i).update({'a': 'd'});
        await row.delete();
        expect(made.key, 50 + i);
      }
      expect((await modes()).sublist(44), [
        ...List.filled(3, each),
        ...List.filled(3, usual),
      ]);
      // Two updates with one text, and a delete, six times: an update has its
      // answer about the key after four runs of it.
      expect(await logged(), [
        ...List.filled(6, each),
        ...[usual, usual, each],
        ...[usual, usual, each],
        ...List.filled(6, usual),
      ]);
    });
  });

  if (pooler != null && pooler.isNotEmpty) {
    test('Behind a pooler that swaps sessions nothing is set', () async {
      final bouncer = Uri.parse(pooler)
          .replace(path: Uri.parse(url).path)
          .toString();
      final drivers = [
        for (var i = 0; i < 3; i++) await open(through: bouncer, pool: 4),
      ];
      await Future.wait([
        for (var i = 0; i < 300; i++)
          drivers[i % 3].insertGetId(insert, ['$i']),
      ]);
      final all = await modes();
      expect(all, hasLength(300));
      expect(all.toSet(), {usual});
      for (var i = 0; i < 6; i++) {
        expect(await mode(drivers[i % 3]), usual);
      }
    });
  }
}

final class _Row extends Model {
  static final ModelDefinition<_Row> definition = ModelDefinition<_Row>(
    table: 'kept_writes',
    factory: _Row.new,
    guarded: [],
    timestamps: false,
  );

  @override
  ModelDefinition<_Row> get modelDefinition => definition;
}
