@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
// The framework's own wiring, which the application binds.
import 'package:daravel/src/database/query_executor.dart' show PoolWaitMetrics;
import 'package:postgres/postgres.dart' as pg;
import 'package:test/test.dart';

/// Counts the waits it is told of, as the handler limit does.
final class _Waits implements ConnectionWaits {
  final List<int> asked = [];
  final Set<Object> pools = Set.identity();
  int open = 0;
  int given = 0;

  @override
  void Function({required bool connected}) begin(Object pool, int connections) {
    pools.add(pool);
    asked.add(connections);
    open++;
    var waits = true;
    return ({required connected}) {
      if (waits) {
        waits = false;
        open--;
        given += connected ? 1 : 0;
      }
    };
  }
}

/// Runs only when `DARAVEL_TEST_PG` is set, e.g.
/// `DARAVEL_TEST_PG=postgres://daravel:secret@127.0.0.1:5432/daravel_test`.
/// CI provides a PostgreSQL service container; locally start one with
/// `docker run -e POSTGRES_USER=daravel -e POSTGRES_PASSWORD=secret
/// -e POSTGRES_DB=daravel_test -p 5432:5432 postgres:16`.
void main() {
  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url == null || url.isEmpty) {
    test(
      'postgres integration (skipped: DARAVEL_TEST_PG not set)',
      () {},
      skip: true,
    );
    return;
  }
  final uri = Uri.parse(url);
  final userInfo = uri.userInfo.split(':');

  late DatabaseManager db;

  test('a query and a transaction say that they wait for a connection, '
      'until they have it or give up', () async {
    final pooled = DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'pgsql',
        connections: {
          'pgsql': ConnectionConfig(
            driver: 'pgsql',
            database: uri.path.replaceFirst('/', ''),
            host: uri.host,
            port: uri.port,
            username: userInfo.first,
            password: userInfo[1],
            options: const {
              'pool': 1,
              'connect_timeout': 2,
              'sslmode': 'disable',
            },
          ),
        },
      ),
    );
    addTearDown(pooled.closeAll);
    await pooled.select('SELECT 1 AS one');
    final holding = Completer<void>();
    final release = Completer<void>();
    final held = pooled.transaction(() async {
      holding.complete();
      await release.future;
    });
    await holding.future;
    final waits = _Waits();
    final (query, transaction, inTransaction) = ConnectionWaits.run(
      waits,
      () => (
        pooled.select('SELECT 1 AS one'),
        pooled.transaction(() async => waits.open),
        pooled.transaction(() async {
          await pooled.select('SELECT 2 AS two');
          return waits.asked.length;
        }),
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(waits.asked, [1, 1, 1], reason: 'the size of the pool, each time');
    expect(waits.open, 3);
    release.complete();
    await held;
    await query;
    expect(await transaction, 1, reason: 'the third still waited');
    expect(await inTransaction, 3, reason: 'inside, nothing is asked for');
    expect(waits.open, 0);
    expect(waits.given, 3);
    expect(waits.pools, hasLength(1), reason: 'one pool, asked three times');

    // A pool that gives none in time: the wait is over all the same.
    final again = Completer<void>();
    final keep = Completer<void>();
    final kept = pooled.transaction(() async {
      again.complete();
      await keep.future;
    });
    await again.future;
    final tooLate = ConnectionWaits.run(
      waits,
      () => [pooled.select('SELECT 1 AS one'), pooled.transaction(() async {})],
    );
    // Both at the same moment, in any order.
    await Future.wait([
      for (final late in tooLate)
        expectLater(late, throwsA(isA<PoolExhaustedException>())),
    ]);
    expect(waits.asked, hasLength(5));
    expect(waits.open, 0);
    expect(waits.given, 3, reason: 'no connection came of these');
    keep.complete();
    await kept;
  });

  test('a transaction reports its wait for a connection', () async {
    final uri = Uri.parse(url);
    final user = uri.userInfo.split(':');
    final db = DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'pgsql',
        connections: {
          'pgsql': ConnectionConfig(
            driver: 'pgsql',
            database: uri.path.replaceFirst('/', ''),
            host: uri.host,
            port: uri.port,
            username: user.first,
            password: user[1],
            options: const {'pool': 1, 'sslmode': 'disable'},
          ),
        },
      ),
    );
    addTearDown(db.closeAll);
    final waits = <Duration>[];
    db.listenTransactions((event) {
      if (event is DbTransactionBeginning) {
        waits.add(event.poolWait);
      }
    });
    Future<void> hold() =>
        db.transaction(() => db.select('SELECT pg_sleep(0.2)'));
    await Future.wait([hold(), hold()]);
    final sorted = [for (final w in waits) w.inMilliseconds]..sort();
    expect(
      sorted.last,
      greaterThan(100),
      reason: 'one queued behind the other',
    );
  });

  test('with a receiver of its waits the pool says what it lends and who '
      'waits, and reports each wait (#689)', () async {
    final waits = <Duration>[];
    final driver = PostgresDriver(
      host: uri.host,
      port: uri.hasPort ? uri.port : 5432,
      database: uri.path.replaceFirst('/', ''),
      username: userInfo.first,
      password: userInfo.length > 1 ? userInfo[1] : null,
      maxConnections: 1,
    )..poolWaits = waits.add;
    expect(driver.poolUsage(), isNull, reason: 'not connected');
    await driver.connect();
    addTearDown(driver.close);
    final isHeld = Completer<void>();
    final release = Completer<void>();
    final held = driver.transaction((tx) async {
      await tx.select('SELECT 1 AS one');
      isHeld.complete();
      await release.future;
    });
    await isHeld.future;
    final queued = driver.select('SELECT 1 AS one');
    // It waits for this long at least: more than is asked below.
    await Future<void>.delayed(const Duration(milliseconds: 150));
    final during = driver.poolUsage()!;
    release.complete();
    await Future.wait([held, queued]);
    final after = driver.poolUsage()!;
    expect((during.inUse, during.waiting, during.idle), (1, 1, null));
    expect((after.inUse, after.waiting), (0, 0));
    // The transaction's wait, then the query's behind it.
    expect(waits, hasLength(2));
    expect(waits.first.inMilliseconds, lessThan(100));
    expect(waits.last.inMilliseconds, greaterThan(100));
    // Without one nothing is counted.
    final plain = PostgresDriver(
      host: uri.host,
      port: uri.hasPort ? uri.port : 5432,
      database: uri.path.replaceFirst('/', ''),
      username: userInfo.first,
      password: userInfo.length > 1 ? userInfo[1] : null,
    );
    await plain.connect();
    addTearDown(plain.close);
    expect(plain.poolUsage(), isNull);
    // From the configuration, the application's while /metrics is on.
    final reported = <String>[];
    Container.setRoot(
      Container()..instance<PoolWaitMetrics>(
        PoolWaitMetrics(
          (connection) =>
              (_) => reported.add(connection),
        ),
      ),
    );
    addTearDown(() => Container.setRoot(null));
    final configured = PostgresDriver.fromConfig(
      'reporting',
      ConnectionConfig(driver: 'pgsql', database: 'daravel_test'),
    );
    configured.poolWaits!(Duration.zero);
    expect(reported, ['reporting']);
    Container.setRoot(Container());
    expect(
      PostgresDriver.fromConfig(
        'pgsql',
        ConnectionConfig(driver: 'pgsql', database: 'daravel_test'),
      ).poolWaits,
      isNull,
    );
  });

  PostgresDriver poolOfOne({void Function(Duration)? poolWaits}) =>
      PostgresDriver(
        host: uri.host,
        port: uri.hasPort ? uri.port : 5432,
        database: uri.path.replaceFirst('/', ''),
        username: userInfo.first,
        password: userInfo.length > 1 ? userInfo[1] : null,
        maxConnections: 1,
        connectTimeout: const Duration(milliseconds: 300),
      )..poolWaits = poolWaits;

  test('a statement that leaves a transaction open fails the same with or '
      'without a receiver of the waits (#689)', () async {
    for (final receiver in <void Function(Duration)?>[null, (_) {}]) {
      final driver = poolOfOne(poolWaits: receiver);
      await driver.connect();
      addTearDown(driver.close);
      final mode = receiver == null ? "the pool's execute" : 'its own borrow';
      for (final open in ['BEGIN', 'START TRANSACTION; SELECT 1']) {
        await expectLater(
          driver.unprepared(open),
          throwsA(
            isA<pg.PgException>().having(
              (e) => e.message,
              'message',
              contains('left a transaction open'),
            ),
          ),
          reason: '$mode: $open',
        );
      }
      await expectLater(
        driver.execute('BEGIN'),
        throwsA(isA<pg.PgException>()),
        reason: mode,
      );
      // The connection went, and its transaction with it: a later insert
      // is committed, as another connection sees.
      await driver.execute('CREATE TABLE IF NOT EXISTS left_open (n int)');
      await driver.execute('DELETE FROM left_open');
      await driver.execute('INSERT INTO left_open VALUES (1)');
      final other = poolOfOne();
      await other.connect();
      addTearDown(other.close);
      expect(await other.select('SELECT count(*)::int AS n FROM left_open'), [
        {'n': 1},
      ], reason: '$mode: committed');
      if (receiver != null) {
        final usage = driver.poolUsage()!;
        expect((usage.inUse, usage.waiting), (0, 0));
      }
    }
  });

  test(
    'the pool gauges come back to nothing after a failed query, a '
    'failed or rolled back transaction and an exhausted pool (#689)',
    () async {
      final driver = poolOfOne(poolWaits: (_) {});
      await driver.connect();
      addTearDown(driver.close);
      void idle(String after) {
        final usage = driver.poolUsage()!;
        expect((usage.inUse, usage.waiting), (0, 0), reason: after);
      }

      await expectLater(driver.select('SELECT 1/0 AS x'), throwsA(anything));
      idle('a failing query');
      await expectLater(
        driver.execute('INSERT INTO no_such_table VALUES (1)'),
        throwsA(anything),
      );
      idle('a failing statement');
      await expectLater(
        driver.transaction((tx) async {
          await tx.select('SELECT 1 AS one');
          throw StateError('the body gives up');
        }),
        throwsA(isA<StateError>()),
      );
      idle('a throwing transaction body');
      await expectLater(
        driver.transaction((tx) => tx.select('SELECT 1/0 AS x')),
        throwsA(anything),
      );
      idle('a transaction rolled back after a failing query');
      final inside = Completer<void>();
      final release = Completer<void>();
      final held = driver.transaction((tx) async {
        inside.complete();
        await release.future;
      });
      await inside.future;
      for (final late in [
        driver.select('SELECT 1 AS one'),
        driver.transaction((tx) async {}),
      ]) {
        await expectLater(late, throwsA(isA<PoolExhaustedException>()));
      }
      final usage = driver.poolUsage()!;
      expect((usage.inUse, usage.waiting), (1, 0), reason: 'only the holder');
      release.complete();
      await held;
      idle('an exhausted pool');
      expect(await driver.select('SELECT 1 AS one'), [
        {'one': 1},
      ]);
      idle('a query after it all');

      // A receiver that throws still gives the connection back.
      final throwing = poolOfOne(
        poolWaits: (_) => throw StateError('receiver'),
      );
      await throwing.connect();
      addTearDown(throwing.close);
      await expectLater(throwing.select('SELECT 1 AS one'), throwsStateError);
      await expectLater(throwing.transaction((tx) async {}), throwsStateError);
      final after = throwing.poolUsage()!;
      expect(
        (after.inUse, after.waiting),
        (0, 0),
        reason: 'a throwing receiver',
      );
    },
  );

  test('poolWait is the time a query waited for a connection', () async {
    final uri = Uri.parse(url);
    final user = uri.userInfo.split(':');
    final db = DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'pgsql',
        connections: {
          'pgsql': ConnectionConfig(
            driver: 'pgsql',
            database: uri.path.replaceFirst('/', ''),
            host: uri.host,
            port: uri.port,
            username: user.first,
            password: user[1],
            options: const {'pool': 1, 'sslmode': 'disable'},
          ),
        },
      ),
    );
    addTearDown(db.closeAll);
    final events = <QueryExecuted>[];
    db.listen(events.add);
    await Future.wait([
      db.select('SELECT pg_sleep(0.2)'),
      db.select('SELECT pg_sleep(0.2)'),
    ]);
    final waits = [for (final e in events) e.poolWait.inMilliseconds]..sort();
    expect(waits.last, greaterThan(100), reason: 'one queued behind the other');
    for (final event in events) {
      expect(event.time.inMilliseconds, inInclusiveRange(150, 1000));
    }
  });

  group('schemas other than the current one', () {
    DatabaseManager manager([Map<String, Object?> options = const {}]) =>
        DatabaseManager(
          DatabaseConfig(
            defaultConnection: 'pgsql',
            connections: {
              'pgsql': ConnectionConfig(
                driver: 'pgsql',
                database: uri.path.replaceFirst('/', ''),
                host: uri.host,
                port: uri.hasPort ? uri.port : 5432,
                username: userInfo.first,
                password: userInfo.length > 1 ? userInfo[1] : null,
                options: {'pool': 2, 'sslmode': 'disable', ...options},
              ),
            },
          ),
        );

    setUp(() async {
      final admin = manager();
      await admin.statement('DROP SCHEMA IF EXISTS daravel_hr CASCADE');
      await admin.statement('CREATE SCHEMA daravel_hr');
      await admin.statement(
        'CREATE TABLE daravel_hr.staff (id INT PRIMARY KEY, name TEXT NOT NULL)',
      );
      await admin.statement(
        'CREATE TABLE daravel_hr.answers (id INT, exam INT) PARTITION BY LIST (exam)',
      );
      await admin.statement(
        'CREATE VIEW daravel_hr.staff_names AS SELECT name FROM daravel_hr.staff',
      );
      await admin.statement(
        'CREATE MATERIALIZED VIEW daravel_hr.staff_count AS SELECT count(*) AS total FROM daravel_hr.staff',
      );
      await admin.closeAll();
    });

    tearDown(() async {
      final admin = manager();
      await admin.statement('DROP SCHEMA IF EXISTS daravel_hr CASCADE');
      await admin.closeAll();
    });

    test('schema.table, views and partitioned tables are seen', () async {
      final admin = manager();
      addTearDown(admin.closeAll);
      final schema = SchemaBuilder(await admin.executor());
      expect(await schema.hasTable('daravel_hr.staff'), isTrue);
      expect(await schema.hasTable('daravel_hr.answers'), isTrue);
      expect(await schema.hasTable('staff'), isFalse);
      expect(await schema.hasTable('daravel_hr.nope'), isFalse);
      expect(await schema.hasTable('daravel_hr.staff_names'), isFalse);
      expect(await schema.hasView('daravel_hr.staff_names'), isTrue);
      expect(await schema.hasView('daravel_hr.staff_count'), isTrue);
      expect(await schema.hasView('daravel_hr.staff'), isFalse);
      expect((await schema.getColumns('daravel_hr.staff')).map((c) => c.name), [
        'id',
        'name',
      ]);
      expect(
        (await schema.getColumns('daravel_hr.staff_names')).single.name,
        'name',
      );
      expect(() => schema.hasTable('a.b.c'), throwsArgumentError);
    });

    test('uncast dates reach JSON as PDO text, in every type', () async {
      final admin = manager();
      addTearDown(admin.closeAll);
      await admin.statement('''
        CREATE TABLE daravel_hr.moments (
          day DATE, at TIMESTAMP(6), at_zone TIMESTAMPTZ, empty TIMESTAMP
        )''');
      await admin.statement('''
        INSERT INTO daravel_hr.moments VALUES (
          '2024-01-02', '2024-01-02 10:20:30.5', '2024-01-02 10:20:30+00', NULL
        )''');
      final row = (await admin.select('SELECT * FROM daravel_hr.moments'))
          .single;
      expect(row['day'], isA<DateTime>());
      expect(row['empty'], isNull);
      expect(Response.json(row).bodyBytes, isNotNull);
      expect(jsonDate(row['day']! as DateTime), '2024-01-02');
      expect(jsonDate(row['at']! as DateTime), '2024-01-02 10:20:30.5');
      expect(jsonDate(row['at_zone']! as DateTime), '2024-01-02 10:20:30+00');
    });

    test('network types come back as PostgreSQL prints them', () async {
      final admin = manager();
      addTearDown(admin.closeAll);
      final row = (await admin.select('''
        SELECT '10.0.0.1'::inet a, '10.0.0.1/24'::inet b,
          '2001:db8::1'::inet c, '2001:db8::1/64'::inet d,
          '10.0.0.0/8'::cidr e, '08:00:2b:01:02:03'::macaddr f,
          NULL::inet g,
          '08:00:2b:01:02:03:04:05'::macaddr8 h''')).single;
      expect(row, {
        'a': '10.0.0.1',
        'b': '10.0.0.1/24',
        'c': '2001:db8::1',
        'd': '2001:db8::1/64',
        'e': '10.0.0.0/8',
        'f': '08:00:2b:01:02:03',
        'g': null,
        'h': '08:00:2b:01:02:03:04:05',
      });
    });

    test('search_path applies to every connection of the pool', () async {
      final scoped = manager({'search_path': 'daravel_hr, public'});
      addTearDown(scoped.closeAll);
      final schema = SchemaBuilder(await scoped.executor());
      expect(await schema.hasTable('staff'), isTrue);
      final rows = await Future.wait([
        for (var i = 0; i < 4; i++)
          scoped.select('SELECT current_schema() AS s, pg_sleep(0.05)'),
      ]);
      expect(rows.map((r) => r.single['s']).toSet(), {'daravel_hr'});
    });
  });

  setUp(() async {
    db = DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'pgsql',
        connections: {
          'pgsql': ConnectionConfig(
            driver: 'pgsql',
            database: uri.path.replaceFirst('/', ''),
            host: uri.host,
            port: uri.hasPort ? uri.port : 5432,
            username: userInfo.first,
            password: userInfo.length > 1 ? userInfo[1] : null,
            options: const {'pool': 4, 'sslmode': 'disable'},
          ),
        },
      ),
    );
    final schema = SchemaBuilder(await db.executor());
    await schema.dropIfExists('pg_items');
    await schema.create('pg_items', (t) {
      t.id();
      t.string('name').unique();
      t.integer('qty').defaultTo(0);
      t.boolean('active').defaultTo(true);
      t.json('tags').nullable();
      t.timestamps();
    });
  });

  tearDown(() async {
    await SchemaBuilder(await db.executor()).dropIfExists('pg_items');
    await db.closeAll();
  });

  test('unique/exists where pairs from a string: values bound, a column '
      'that is not an identifier refused', () async {
    const hostile = "b'; DROP TABLE pg_items; --";
    await db.table('pg_items').insert([
      {'name': 'a', 'qty': 1},
      {'name': hostile, 'qty': 2},
    ]);
    final container = Container()..instance<DatabaseManager>(db);
    Future<Map<String, List<String>>> check(Object? value, String rule) =>
        Validator({'name': value}, {'name': rule}, container: container).run();
    expect(await check('a', 'exists:pg_items,name,qty,1'), isEmpty);
    expect(await check('a', 'exists:pg_items,name,qty,2'), isNotEmpty);
    expect(await check('a', 'unique:pg_items,name,NULL,id,qty,!1'), isEmpty);
    expect(await check(hostile, 'exists:pg_items,name,name,$hostile'), isEmpty);
    await expectLater(
      check('a', 'exists:pg_items,name,qty";DROP TABLE pg_items;--,1'),
      throwsArgumentError,
    );
    // exists on a list: every distinct value must be found (getMultiCount).
    expect(await check(['a', hostile], 'exists:pg_items,name'), isEmpty);
    expect(await check(['a', 'a'], 'exists:pg_items,name,qty,1'), isEmpty);
    expect(
      await check(['a', hostile], 'exists:pg_items,name,qty,1'),
      isNotEmpty,
    );
    expect(await check(['a', 'zzz'], 'exists:pg_items,name'), isNotEmpty);
    // Request values that are not plain: a list inside the list fails the
    // rule, a map is its values, unique reads the first value, `true`
    // binds as 1 (a boolean against an integer column is an error here),
    // and a list longer than a query's placeholders fails, not an error.
    expect(
      await check([
        ['a'],
      ], 'exists:pg_items,name'),
      isNotEmpty,
    );
    expect(await check({'k': 'a'}, 'exists:pg_items,name'), isEmpty);
    expect(await check(['a', 'zzz'], 'unique:pg_items,name'), isNotEmpty);
    expect(await check(<Object?>[], 'unique:pg_items,name'), isEmpty);
    Future<Map<String, List<String>>> checkId(Object? value) => Validator(
      {'id': value},
      {'id': 'exists:pg_items,id'},
      container: container,
    ).run();
    expect(await checkId(true), isEmpty);
    expect(await checkId([1, true]), isEmpty);
    expect(await checkId([1, false]), isNotEmpty);
    expect(
      await checkId([for (var i = 1; i <= ExistsRule.maxListValues; i++) i]),
      isNotEmpty,
    );
    expect(await checkId([for (var i = 1; i <= 70000; i++) i]), isNotEmpty);
    expect(await db.table('pg_items').count(), 2);
  });

  test('exists and unique ask for a boolean in a column of booleans, of '
      'numbers and of texts', () async {
    await db.table('pg_items').insert([
      {'name': 'a', 'qty': 1, 'active': false},
      {'name': '0', 'qty': 2, 'active': false},
    ]);
    final container = Container()..instance<DatabaseManager>(db);
    for (final (column, value, held) in const [
      ('active', false, true),
      ('active', true, false),
      ('qty', false, false),
      ('qty', true, true),
      ('name', true, false),
      ('name', false, true),
    ]) {
      Future<bool> passes(Object? value, String rule) => Validator(
        {'field': value},
        {'field': '$rule:pg_items,$column'},
        container: container,
      ).passes();
      final reason = '$column $value';
      expect(await passes(value, 'exists'), held, reason: reason);
      expect(await passes([value], 'exists'), held, reason: reason);
      expect(await passes(value, 'unique'), !held, reason: reason);
    }
    // `a` is not it.
    await db.table('pg_items').where('name', '0').delete();
    final validator = Validator(
      {'name': false},
      {'name': 'exists:pg_items,name'},
      container: container,
    );
    expect(await validator.passes(), isFalse);
  });

  test('CRUD, RETURNING ids, upsert, named bindings and savepoints', () async {
    final id = await db.table('pg_items').insertGetId({
      'name': 'a',
      'qty': 1,
      'tags': '["x", "y"]',
    });
    expect(id, 1);
    await db.table('pg_items').upsert({'name': 'a', 'qty': 5}, ['name'], [
      'qty',
    ]);
    expect((await db.table('pg_items').where('name', 'a').sole())['qty'], 5);
    expect(
      await db.select('SELECT qty FROM pg_items WHERE name = :n', {'n': 'a'}),
      [
        {'qty': 5},
      ],
    );
    expect(
      await db.table('pg_items').whereJsonLength('tags', '>', 1).count(),
      1,
    );

    await db.transaction(() async {
      await db.table('pg_items').insert({'name': 'b'});
      await expectLater(
        db.transaction(() async {
          await db.table('pg_items').insert({'name': 'c'});
          throw StateError('rollback c');
        }),
        throwsStateError,
      );
    });
    expect(await db.table('pg_items').orderBy('id').pluck('name'), ['a', 'b']);
    expect(await db.table('pg_items').count(), 2);
    await db.table('pg_items').truncate();
    expect(await db.table('pg_items').count(), 0);
  });

  test('non-finite doubles round-trip as PostgreSQL reads them', () async {
    final schema = SchemaBuilder(await db.executor());
    await schema.dropIfExists('pg_floats');
    await schema.create('pg_floats', (t) {
      t.id();
      t.doublePrecision('v');
    });
    try {
      for (final v in [double.infinity, double.negativeInfinity, double.nan]) {
        await db.table('pg_floats').insert({'v': v});
      }
      final values = [
        for (final row in await db.table('pg_floats').orderBy('id').get())
          row['v'],
      ];
      expect(values[0], double.infinity);
      expect(values[1], double.negativeInfinity);
      expect(values[2], isA<double>().having((d) => d.isNaN, 'isNaN', isTrue));
    } finally {
      await schema.dropIfExists('pg_floats');
    }
  });
  test('a duplicate is a UniqueConstraintViolationException', () async {
    await db.table('pg_items').insert({'name': 'dup'});
    await expectLater(
      db.table('pg_items').insert({'name': 'dup'}),
      throwsA(
        isA<UniqueConstraintViolationException>()
            .having((e) => e.connectionName, 'connection', 'pgsql')
            .having(
              (e) => '${e.previous.runtimeType}',
              'driver error',
              contains('UniqueViolation'),
            ),
      ),
    );
    await expectLater(
      db.table('pg_items_missing').get(),
      throwsA(
        isA<QueryException>().having(
          (e) => e,
          'type',
          isNot(isA<UniqueConstraintViolationException>()),
        ),
      ),
    );
  });

  test(
    'createOrFirst keeps the transaction usable; firstOrCreate races',
    () async {
      final items = _Item.definition;
      await db.transaction(() async {
        await items.query(db: db).create({'name': 'kept'});
        // Refused by the unique index inside the transaction: a savepoint, so
        // the transaction is not aborted and commits.
        final again = await items.query(db: db).createOrFirst({'name': 'kept'});
        expect(again.wasRecentlyCreated, isFalse);
        await items.query(db: db).create({'name': 'after'});
      });
      expect(await db.table('pg_items').count(), 2);

      final racers = await Future.wait([
        for (var i = 0; i < 12; i++)
          items.query(db: db).firstOrCreate({'name': 'race'}, {'qty': i}),
      ]);
      expect({for (final r in racers) r.attributes['id']}, hasLength(1));
      expect(await db.table('pg_items').where('name', 'race').count(), 1);
    },
  );

  test('a rolled-back transaction keeps its pooled connection', () async {
    // #155: package:postgres's pool closed the connection behind any error
    // that is not a PgException, which is every error a body throws.
    final pooled = DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'pgsql',
        connections: {
          'pgsql': ConnectionConfig(
            driver: 'pgsql',
            database: uri.path.replaceFirst('/', ''),
            host: uri.host,
            port: uri.hasPort ? uri.port : 5432,
            username: userInfo.first,
            password: userInfo.length > 1 ? userInfo[1] : null,
            options: const {'pool': 1, 'sslmode': 'disable'},
          ),
        },
      ),
    );
    addTearDown(pooled.closeAll);
    final backends = <Object?>{};
    Future<void> remember() async {
      final rows = await pooled.select('SELECT pg_backend_pid() AS pid');
      backends.add(rows.single['pid']);
    }

    await pooled.transaction(remember);
    // An application error.
    await expectLater(
      pooled.transaction(() async {
        await remember();
        throw StateError('business rule');
      }),
      throwsStateError,
    );
    // A statement error, which reaches the body as a QueryException.
    await expectLater(
      pooled.transaction(() async {
        await remember();
        await pooled.select('SELECT * FROM missing_table_155');
      }),
      throwsA(isA<QueryException>()),
    );
    // A timeout.
    final resume = Completer<void>();
    await expectLater(
      pooled.transaction(() async {
        await remember();
        await resume.future;
      }, timeout: const Duration(milliseconds: 50)),
      throwsA(isA<TransactionTimeoutException>()),
    );
    resume.complete();
    // A test's baseline transaction.
    await pooled.rollbackAfter(remember);
    await pooled.transaction(remember);
    expect(backends, hasLength(1), reason: 'one connection served them all');
  });

  test('an exhausted pool is reported as such', () async {
    // #156: the pool's wait surfaced as a bare TimeoutException wrapped
    // in a QueryException, indistinguishable from a slow query.
    final pooled = DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'pgsql',
        connections: {
          'pgsql': ConnectionConfig(
            driver: 'pgsql',
            database: uri.path.replaceFirst('/', ''),
            host: uri.host,
            port: uri.hasPort ? uri.port : 5432,
            username: userInfo.first,
            password: userInfo.length > 1 ? userInfo[1] : null,
            options: const {
              'pool': 1,
              'sslmode': 'disable',
              'connect_timeout': 1,
            },
          ),
        },
      ),
    );
    addTearDown(pooled.closeAll);
    await pooled.select('SELECT 1');
    final holding = Completer<void>();
    final release = Completer<void>();
    final held = pooled.transaction(() async {
      holding.complete();
      await release.future;
    });
    await holding.future;
    await expectLater(
      pooled.select('SELECT 2 AS two'),
      throwsA(
        isA<PoolExhaustedException>()
            .having((e) => e.sql, 'sql', 'SELECT 2 AS two')
            .having((e) => e.waited, 'waited', const Duration(seconds: 1)),
      ),
    );
    await expectLater(
      pooled.transaction(() async {}),
      throwsA(isA<PoolExhaustedException>()),
    );
    release.complete();
    await held;
    expect(await pooled.select('SELECT 3 AS three'), [
      {'three': 3},
    ]);
  });

  test('typed text conditions match literally (ESCAPE)', () async {
    const name = ModelColumn<Model, String>('name');
    await db.table('pg_items').insert([
      {'name': '100% cotton'},
      {'name': '1000 cotton'},
      {'name': 'snake_case'},
      {'name': 'snakeXcase'},
      {'name': 'wow!'},
    ]);
    Future<List<Object?>> names(ColumnPredicate<Model> p) async =>
        await db.table('pg_items').where(p).orderBy('id').pluck('name')
            as List<Object?>;
    expect(await names(name.startsWith('100%')), ['100% cotton']);
    expect(await names(name.contains('_')), ['snake_case']);
    expect(await names(name.endsWith('!')), ['wow!']);
    // LIKE is case-sensitive on PostgreSQL.
    expect(await names(name.like('SNAKE%')), isEmpty);
  });
}

final class _Item extends Model {
  static final ModelDefinition<_Item> definition = ModelDefinition<_Item>(
    table: 'pg_items',
    factory: _Item.new,
    guarded: [],
  );

  @override
  ModelDefinition<_Item> get modelDefinition => _Item.definition;
}
