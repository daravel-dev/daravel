@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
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

/// Runs only when `DARAVEL_TEST_MYSQL` is set, e.g.
/// `DARAVEL_TEST_MYSQL=mysql://daravel:secret@127.0.0.1:3306/daravel_test`.
/// CI runs it against MySQL 8.4 and MariaDB 11.
void main() {
  final url = Platform.environment['DARAVEL_TEST_MYSQL'];
  if (url == null || url.isEmpty) {
    test(
      'mysql integration (skipped: DARAVEL_TEST_MYSQL not set)',
      () {},
      skip: true,
    );
    return;
  }
  final uri = Uri.parse(url);
  final user = uri.userInfo.split(':');
  final connection = ConnectionConfig(
    driver: 'mysql',
    database: uri.path.replaceFirst('/', ''),
    host: uri.host,
    port: uri.hasPort ? uri.port : 3306,
    username: user.first,
    password: user.length > 1 ? Uri.decodeComponent(user[1]) : null,
    options: const {'pool': 4},
  );

  late DatabaseManager db;

  setUp(() async {
    db = DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'mysql',
        connections: {'mysql': connection},
      ),
      drivers: const {'mysql': MySqlDriver.fromConfig},
    );
    final schema = SchemaBuilder(await db.executor());
    for (final table in ['my_items', 'my_tags']) {
      await schema.dropIfExists(table);
    }
    await schema.create('my_items', (t) {
      t.id();
      t.string('name').unique();
      t.integer('qty').defaultTo(0);
      t.boolean('active').defaultTo(true);
      t.decimal('price', precision: 8, scale: 2).nullable();
      t.json('tags').nullable();
      t.text('note').nullable();
      t.dateTime('seen_at').nullable();
      t.timestamps();
    });
  });

  tearDown(() async {
    final schema = SchemaBuilder(await db.executor());
    for (final table in ['my_items', 'my_tags']) {
      await schema.dropIfExists(table);
    }
    await db.closeAll();
  });

  test('unique/exists where pairs from a string: values bound, a column '
      'that is not an identifier refused', () async {
    const hostile = "b'; DROP TABLE my_items; --";
    await db.table('my_items').insert([
      {'name': 'a', 'qty': 1},
      {'name': hostile, 'qty': 2},
    ]);
    final container = Container()..instance<DatabaseManager>(db);
    Future<Map<String, List<String>>> check(Object? value, String rule) =>
        Validator({'name': value}, {'name': rule}, container: container).run();
    expect(await check('a', 'exists:my_items,name,qty,1'), isEmpty);
    expect(await check('a', 'exists:my_items,name,qty,2'), isNotEmpty);
    expect(await check('a', 'unique:my_items,name,NULL,id,qty,!1'), isEmpty);
    expect(await check(hostile, 'exists:my_items,name,name,$hostile'), isEmpty);
    await expectLater(
      check('a', 'exists:my_items,name,qty";DROP TABLE my_items;--,1'),
      throwsArgumentError,
    );
    // exists on a list: every distinct value must be found (getMultiCount).
    expect(await check(['a', hostile], 'exists:my_items,name'), isEmpty);
    expect(await check(['a', 'a'], 'exists:my_items,name,qty,1'), isEmpty);
    expect(
      await check(['a', hostile], 'exists:my_items,name,qty,1'),
      isNotEmpty,
    );
    expect(await check(['a', 'zzz'], 'exists:my_items,name'), isNotEmpty);
    // Request values that are not plain: a list inside the list fails the
    // rule, a map is its values, unique reads the first value, `true`
    // binds as 1, and a list longer than a query's placeholders (65 535
    // here) fails, not an error.
    expect(
      await check([
        ['a'],
      ], 'exists:my_items,name'),
      isNotEmpty,
    );
    expect(await check({'k': 'a'}, 'exists:my_items,name'), isEmpty);
    expect(await check(['a', 'zzz'], 'unique:my_items,name'), isNotEmpty);
    expect(await check(<Object?>[], 'unique:my_items,name'), isEmpty);
    Future<Map<String, List<String>>> checkId(Object? value) => Validator(
      {'id': value},
      {'id': 'exists:my_items,id'},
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
    expect(await db.table('my_items').count(), 2);
  });

  test('exists and unique ask for a boolean in a column of booleans, of '
      'numbers and of texts', () async {
    await db.table('my_items').insert([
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
        {'field': '$rule:my_items,$column'},
        container: container,
      ).passes();
      final reason = '$column $value';
      expect(await passes(value, 'exists'), held, reason: reason);
      expect(await passes([value], 'exists'), held, reason: reason);
      expect(await passes(value, 'unique'), !held, reason: reason);
    }
    // `a` is not it.
    await db.table('my_items').where('name', '0').delete();
    final validator = Validator(
      {'name': false},
      {'name': 'exists:my_items,name'},
      container: container,
    );
    expect(await validator.passes(), isFalse);
  });

  test('exists and unique compare a number with a text as texts, and with a '
      'number as numbers', () async {
    await db.statement('DROP TABLE IF EXISTS my_codes');
    addTearDown(() => db.statement('DROP TABLE IF EXISTS my_codes'));
    await db.statement(
      'CREATE TABLE my_codes (id BIGINT PRIMARY KEY, code VARCHAR(40), '
      'price DECIMAL(8, 2), rate DOUBLE)',
    );
    await db.statement(
      "INSERT INTO my_codes VALUES (9007199254740992, 'abc', 1.50, 0.1), "
      "(7, '12x', 2, 3), (8, '5', 3, 1e20), (1, '1x', 1, 1)",
    );
    final container = Container()..instance<DatabaseManager>(db);
    for (final (column, value, held) in const [
      ('code', 0, false),
      ('code', 0.0, false),
      ('code', 12, false),
      ('code', true, false),
      ('id', true, true),
      ('code', 5, true),
      ('code', 5.0, true),
      ('id', 7, true),
      ('id', 7.0, true),
      ('id', 7.5, false),
      ('id', 9007199254740992, true),
      ('id', 9007199254740993, false),
      ('price', 1.5, true),
      ('price', 2, true),
      ('rate', 0.1, true),
      ('rate', 1e20, true),
    ]) {
      Future<bool> passes(Object? value, String rule) => Validator(
        {'field': value},
        {'field': '$rule:my_codes,$column'},
        container: container,
      ).passes();
      final reason = '$column $value';
      expect(await passes(value, 'exists'), held, reason: reason);
      expect(await passes([value], 'exists'), held, reason: reason);
      expect(await passes(value, 'unique'), !held, reason: reason);
    }
  });

  test('a TINYINT(1) reads as the number it holds, as in Laravel', () async {
    // A column that a PHP application counts in: 0, 1, 2, ...
    await db.statement('DROP TABLE IF EXISTS my_states');
    addTearDown(() => db.statement('DROP TABLE IF EXISTS my_states'));
    await db.statement(
      'CREATE TABLE my_states (id INT PRIMARY KEY, state TINYINT(1), '
      'level TINYINT(1) UNSIGNED, active TINYINT(1))',
    );
    await db.statement(
      'INSERT INTO my_states VALUES (1, 2, 200, 2), (2, -1, 0, 0), '
      '(3, 1, 1, NULL)',
    );
    const rows = [
      {'id': 1, 'state': 2, 'level': 200, 'active': 2},
      {'id': 2, 'state': -1, 'level': 0, 'active': 0},
      {'id': 3, 'state': 1, 'level': 1, 'active': null},
    ];
    // The text protocol, and a prepared statement.
    expect(await db.select('SELECT * FROM my_states ORDER BY id'), rows);
    final all = db.table('my_states').where('id', '<', 9).orderBy('id');
    expect(await all.get(), rows);
    expect(
      await db.table('my_states').where('state', 2).value<int>('state'),
      2,
    );
  });

  test('CRUD, ids, upsert, named bindings and value types', () async {
    final id = await db.table('my_items').insertGetId({
      'name': 'a',
      'qty': 1,
      'active': false,
      'price': 9.5,
      'tags': '["x", "y"]',
      'note': 'naïve 🐉',
      'seen_at': DateTime.utc(2026, 1, 2, 3, 4, 5),
    });
    expect(id, 1);
    await db.table('my_items').upsert({'name': 'a', 'qty': 5}, ['name'], [
      'qty',
    ]);
    final row = await db.table('my_items').where('name', 'a').sole();
    expect(row['qty'], 5);
    expect(row['active'], 0, reason: 'booleans are TINYINT(1), as in Laravel');
    expect(row['note'], 'naïve 🐉', reason: 'utf8mb4');
    expect(row['seen_at'], '2026-01-02 03:04:05', reason: "Laravel's format");
    expect(
      await db.select('SELECT qty FROM my_items WHERE name = :n', {'n': 'a'}),
      [
        {'qty': 5},
      ],
    );
    expect(
      await db.table('my_items').whereJsonLength('tags', '>', 1).count(),
      1,
    );
    expect(
      await db.table('my_items').where('name', "a' OR 1=1 -- ").count(),
      0,
      reason: 'bindings never reach the SQL text',
    );
  });

  test('transactions roll back; nested ones are savepoints', () async {
    await db.transaction(() async {
      await db.table('my_items').insert({'name': 'b'});
      await expectLater(
        db.transaction(() async {
          await db.table('my_items').insert({'name': 'c'});
          throw StateError('rollback c');
        }),
        throwsStateError,
      );
    });
    await expectLater(
      db.transaction(() async {
        await db.table('my_items').insert({'name': 'd'});
        throw StateError('rollback all');
      }),
      throwsStateError,
    );
    expect(await db.table('my_items').orderBy('id').pluck('name'), ['b']);
    final page = await db.table('my_items').paginate(perPage: 10);
    expect(page.total, 1);
    await db.table('my_items').truncate();
    expect(await db.table('my_items').count(), 0);
  });

  test('schema introspection', () async {
    final schema = SchemaBuilder(await db.executor());
    expect(await schema.hasTable('my_items'), isTrue);
    expect(await schema.hasTable('nope'), isFalse);
    expect(await schema.getTables(), contains('my_items'));
    final columns = {
      for (final c in await schema.getColumns('my_items')) c.name: c,
    };
    expect(columns['id']!.autoIncrement, isTrue);
    expect(columns['id']!.primary, isTrue);
    expect(columns['note']!.nullable, isTrue);
    expect(columns['name']!.nullable, isFalse);
    await schema.table('my_items', (t) => t.string('extra').nullable());
    expect(await schema.hasColumn('my_items', 'extra'), isTrue);
  });

  test('dropAllTables drops tables joined by foreign keys', () async {
    final schema = SchemaBuilder(await db.executor());
    Future<void> build() async {
      await schema.create('my_parents', (t) => t.id());
      await schema.create('my_children', (t) {
        t.id();
        t.foreignId('my_parent_id').constrained();
        t.foreignId('sibling_id').nullable().constrained('my_children');
      });
      await schema.create('my_parent_child', (t) {
        t.foreignId('my_parent_id').constrained();
        t.foreignId('my_child_id').constrained('my_children');
      });
      final parent = await db.table('my_parents').insertGetId({});
      final child = await db.table('my_children').insertGetId({
        'my_parent_id': parent,
      });
      await db.table('my_parent_child').insert({
        'my_parent_id': parent,
        'my_child_id': child,
      });
      await db.statement(
        'CREATE OR REPLACE VIEW my_parent_view AS SELECT id FROM my_parents',
      );
    }

    // Twice: the second run finds the tables the first one created again.
    for (var run = 0; run < 2; run++) {
      await build();
      expect(await schema.getTables(), isNot(contains('my_parent_view')));
      await schema.dropAllTables();
      expect(await schema.getTables(), isEmpty, reason: 'run $run');
      await db.statement('DROP VIEW my_parent_view');
    }
    // Every pooled connection still checks foreign keys.
    final checks = await Future.wait([
      for (var i = 0; i < 4; i++)
        db.select('SELECT @@foreign_key_checks AS on_'),
    ]);
    expect(
      [for (final rows in checks) '${rows.single['on_']}'],
      [for (var i = 0; i < 4; i++) '1'],
    );
  });

  // CI runs this file again with TZ=Asia/Makassar: MySQL gives timestamps as
  // `Y-m-d H:i:s` without a zone, written in UTC.
  test('a token expiring later is valid in any process time zone', () async {
    final schema = SchemaBuilder(await db.executor());
    await schema.dropIfExists('personal_access_tokens');
    await const CreatePersonalAccessTokensTable().up(schema);
    final now = DateTime.now().toUtc();
    final expiresAt = DateTime.utc(
      now.year,
      now.month,
      now.day,
      now.hour,
      now.minute,
      now.second,
    ).add(const Duration(minutes: 15));
    final id = await db.table('personal_access_tokens').insertGetId({
      'tokenable_type': 'users',
      'tokenable_id': 1,
      'name': 'x',
      'token': 'hash',
      'expires_at': expiresAt,
      'created_at': now,
    });
    final row = await db
        .table('personal_access_tokens')
        .where('id', id)
        .first();
    final token = PersonalAccessToken.fromRow(row!);
    expect(token.expiresAt, expiresAt);
    expect(token.isExpired(now), isFalse);
    await schema.drop('personal_access_tokens');
  });

  test('a composite primary key with a long name is created', () async {
    final schema = SchemaBuilder(await db.executor());
    await schema.dropIfExists('attempt_item_selections');
    await schema.create('attempt_item_selections', (t) {
      t.unsignedBigInteger('attempt_item_id');
      t.unsignedBigInteger('question_option_id');
      t.primary(['attempt_item_id', 'question_option_id']);
    });
    final columns = {
      for (final c in await schema.getColumns('attempt_item_selections'))
        c.name: c,
    };
    expect(columns['attempt_item_id']!.primary, isTrue);
    expect(columns['question_option_id']!.primary, isTrue);
    await schema.drop('attempt_item_selections');
  });

  test('framework migrations create Laravel\'s shared tables', () async {
    final tables = [
      'cache',
      'cache_locks',
      'jobs',
      'job_batches',
      'failed_jobs',
      'personal_access_tokens',
      'migrations',
    ];
    final schema = SchemaBuilder(await db.executor());
    for (final table in tables) {
      await schema.dropIfExists(table);
    }
    final migrator = Migrator(db, const [
      CreateCacheTable(),
      CreateJobsTable(),
      CreatePersonalAccessTokensTable(),
    ]);
    final ran = await migrator.run();
    expect(ran, hasLength(3));
    for (final table in tables) {
      expect(await schema.hasTable(table), isTrue, reason: table);
    }
    await migrator.reset();
    for (final table in tables.where((t) => t != 'migrations')) {
      expect(await schema.hasTable(table), isFalse, reason: table);
    }
    await schema.dropIfExists('migrations');
  });

  test('the database queue on MySQL: reservedUntil and extend in whole '
      'seconds; an extension within the same second changes nothing', () async {
    final schema = SchemaBuilder(await db.executor());
    // A table of its own, with the columns of CreateJobsTable's `jobs`.
    const table = 'my_reserved_jobs';
    await schema.dropIfExists(table);
    await schema.create(table, (t) {
      t.id();
      t.string('queue').index();
      t.longText('payload');
      t.tinyInteger('attempts').unsigned();
      t.unsignedInteger('reserved_at').nullable();
      t.unsignedInteger('available_at');
      t.unsignedInteger('created_at');
    });
    addTearDown(() => schema.dropIfExists(table));
    const second = 1800000000 * 1000;
    var now = DateTime.fromMillisecondsSinceEpoch(second + 999, isUtc: true);
    final queue = DatabaseQueue(
      db,
      table: table,
      retryAfter: const Duration(seconds: 3),
      clock: () => now,
    );
    await queue.push(JobPayload.forJob(const _Ping()), queue: 'default');
    final job = (await queue.pop('default'))!;
    expect(job.reservedUntil!.millisecondsSinceEpoch, second + 3000);

    // The same second as the pop: MySQL counts the row as unchanged.
    now = DateTime.fromMillisecondsSinceEpoch(second + 999, isUtc: true);
    expect(await queue.extend(job), isNull);
    now = DateTime.fromMillisecondsSinceEpoch(second + 2999, isUtc: true);
    expect(await queue.pop('default'), isNull, reason: 'end unchanged');

    // A later second moves it.
    now = DateTime.fromMillisecondsSinceEpoch(second + 1500, isUtc: true);
    final until = await queue.extend(job);
    expect(until!.millisecondsSinceEpoch, second + 4000);
    now = DateTime.fromMillisecondsSinceEpoch(second + 3999, isUtc: true);
    expect(await queue.pop('default'), isNull, reason: '1 ms before');
    now = DateTime.fromMillisecondsSinceEpoch(second + 4000, isUtc: true);
    expect((await queue.pop('default'))!.id, job.id);
  });

  test('clear() tells of the unique jobs that waited, and a failed job is '
      'forgotten alone', () async {
    final schema = SchemaBuilder(await db.executor());
    const tables = ['failed_jobs', 'job_batches', 'jobs'];
    for (final table in tables) {
      await schema.dropIfExists(table);
    }
    await const CreateJobsTable().up(schema);
    addTearDown(() async {
      for (final table in tables) {
        await schema.dropIfExists(table);
      }
    });
    final told = <String?>[];
    final queue = DatabaseQueue(db);
    // ignore: invalid_use_of_internal_member
    queue.onCleared = (payload) async => told.add(payload.uniqueKey);
    for (final key in ['held', 'one', 'two', null]) {
      await queue.push(
        JobPayload.forJob(
          const _Ping(),
          uniqueKey: key,
          uniqueOwner: key == null ? null : 'owner',
        ),
        queue: 'default',
      );
    }
    expect((await queue.pop('default'))!.payload.uniqueKey, 'held');
    expect(await queue.clear('default'), 4);
    expect(told, ['one', 'two']);

    final failed = DatabaseFailedJobProvider(db);
    final first = await failed.log(
      connection: 'mysql',
      queue: 'default',
      payload: '{"uuid":"a"}',
      exception: 'boom',
    );
    final other = await failed.log(
      connection: 'mysql',
      queue: 'default',
      payload: '{"uuid":"$first"}',
      exception: 'boom',
    );
    expect((await failed.find('$first'))?.id, other);
    expect(await failed.forget(first), isTrue);
    expect([for (final job in await failed.all()) job.id], [other]);
  });

  test('an application uses the driver through withDatabaseDriver', () async {
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_CONNECTION': 'mysql',
          'DB_HOST': connection.host!,
          'DB_PORT': '${connection.port}',
          'DB_DATABASE': connection.database,
          'DB_USERNAME': connection.username ?? '',
          'DB_PASSWORD': connection.password ?? '',
        })
        .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    await app.run(() async {
      expect(DB.manager.dialectOf(), SqlDialect.mysql);
      expect(await DB.table('my_items').count(), 0);
    });
  });

  test(
    'DB_INIT_COMMANDS runs on every connection the pool opens (#709)',
    () async {
      final app = Application.configure(basePath: Directory.systemTemp.path)
          .withEnv({
            'APP_ENV': 'testing',
            'DB_CONNECTION': 'mysql',
            'DB_HOST': connection.host!,
            'DB_PORT': '${connection.port}',
            'DB_DATABASE': connection.database,
            'DB_USERNAME': connection.username ?? '',
            'DB_PASSWORD': connection.password ?? '',
            'DB_POOL_SIZE': '2',
            'DB_INIT_COMMANDS':
                'SET SESSION group_concat_max_len = 1000000; '
                'SET SESSION sql_safe_updates = 1',
          })
          .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
          .create();
      await app.boot();
      addTearDown(app.shutdown);
      const sql =
          'SELECT CONNECTION_ID() AS id, '
          '@@SESSION.group_concat_max_len AS max_len, '
          '@@SESSION.sql_safe_updates AS safe';
      await app.run(() async {
        final db = DB.manager;
        // One connection held by a transaction, so the query beside it needs
        // a second one from the pool.
        final holding = Completer<Map<String, Object?>>();
        final release = Completer<void>();
        final held = db.transaction(() async {
          holding.complete((await db.select(sql)).single);
          await release.future;
        });
        final first = await holding.future;
        final second = (await db.select(sql)).single;
        release.complete();
        await held;
        expect('${second['id']}', isNot('${first['id']}'));
        for (final row in [first, second]) {
          expect('${row['max_len']}', '1000000');
          expect('${row['safe']}', '1');
        }
      });
    },
  );

  test('a duplicate is a UniqueConstraintViolationException', () async {
    await db.table('my_items').insert({'name': 'dup'});
    await expectLater(
      db.table('my_items').insert({'name': 'dup'}),
      throwsA(
        isA<UniqueConstraintViolationException>()
            .having((e) => e.connectionName, 'connection', 'mysql')
            .having(
              (e) => '${e.previous.runtimeType}',
              'driver error',
              contains('MySQLServerException'),
            )
            // The class package:daravel_mysql exports (#758).
            .having(
              (e) => e.previous,
              'previous',
              isA<MySQLServerException>().having(
                (e) => e.errorCode,
                'errorCode',
                1062,
              ),
            ),
      ),
    );
    await expectLater(
      db.table('my_items_missing').get(),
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
      expect(await db.table('my_items').count(), 2);

      final racers = await Future.wait([
        for (var i = 0; i < 12; i++)
          items.query(db: db).firstOrCreate({'name': 'race'}, {'qty': i}),
      ]);
      expect({for (final r in racers) r.attributes['id']}, hasLength(1));
      expect(await db.table('my_items').where('name', 'race').count(), 1);
    },
  );

  test(
    "DB_STRICT as Laravel's 'strict': legacy inserts and the mode",
    () async {
      Future<(String, Object?)> run(String? strict) async {
        final manager = DatabaseManager(
          DatabaseConfig(
            defaultConnection: 'mysql',
            connections: {
              'mysql': ConnectionConfig(
                driver: 'mysql',
                database: connection.database,
                host: connection.host,
                port: connection.port,
                username: connection.username,
                password: connection.password,
                options: {'pool': 1, 'strict': strict},
              ),
            },
          ),
          drivers: const {'mysql': MySqlDriver.fromConfig},
        );
        try {
          final mode =
              (await manager.select('SELECT @@SESSION.sql_mode AS m'))
                      .first['m']
                  as String;
          await manager.statement('DROP TABLE IF EXISTS my_legacy');
          await manager.statement(
            'CREATE TABLE my_legacy (id INT AUTO_INCREMENT PRIMARY KEY, '
            'name VARCHAR(20) NOT NULL, merchant_id INT NOT NULL)',
          );
          Object? error;
          try {
            // merchant_id has no value and no default: what a Laravel 8
            // application with 'strict' => false relies on.
            await manager.statement(
              "INSERT INTO my_legacy (name) VALUES ('a')",
            );
          } on Object catch (e) {
            error = e;
          }
          await manager.statement('DROP TABLE my_legacy');
          return (mode, error);
        } finally {
          await manager.closeAll();
        }
      }

      final (loose, looseError) = await run('false');
      expect(loose, 'NO_ENGINE_SUBSTITUTION');
      expect(looseError, isNull, reason: 'merchant_id becomes 0');

      final (strict, strictError) = await run('true');
      expect(strict, contains('STRICT_TRANS_TABLES'));
      expect(strict, contains('ONLY_FULL_GROUP_BY'));
      expect(
        strictError,
        isNotNull,
        reason: "Field 'merchant_id' doesn't have a default value",
      );
    },
  );

  group('JSON columns', () {
    setUp(() async {
      await db.table('my_items').insert([
        {
          'id': 1,
          'name': 'a',
          'tags': '{"lang":"id","n":{"x":1},"list":[1,2],"on":true}',
        },
        {'id': 2, 'name': 'b', 'tags': '{"lang":"en","count":7}'},
        {'id': 3, 'name': 'c', 'tags': null},
      ]);
    });

    Future<List<Object?>> ids(QueryBuilder query) async => [
      for (final row in await query.orderBy('id').get()) row['id'],
    ];

    test('where, with text, a number and a boolean', () async {
      final items = db.table('my_items');
      expect(await ids(items.where('tags->lang', 'id')), [1]);
      expect(await ids(db.table('my_items').where('tags->n->x', 1)), [1]);
      expect(await ids(db.table('my_items').where('tags->count', 7)), [2]);
      expect(await ids(db.table('my_items').where('tags->on', true)), [1]);
    });

    test('orderBy', () async {
      final rows = await db
          .table('my_items')
          .whereNotNull('tags')
          .orderBy('tags->lang')
          .get();
      expect([for (final row in rows) row['id']], [2, 1]);
    });

    test('whereJsonContains, also on a path', () async {
      expect(
        await ids(db.table('my_items').whereJsonContains('tags->list', 2)),
        [1],
      );
      expect(
        await ids(db.table('my_items').whereJsonContains('tags->list', 9)),
        isEmpty,
      );
    });

    test('update keeps the other keys and the JSON types', () async {
      await db.table('my_items').where('id', 1).update({
        'qty': 5,
        'tags->lang': 'en',
        'tags->flag': true,
        'tags->count': 3,
        'tags->more': [1, 2],
        'tags->n->x': 2,
      });
      expect(await ids(db.table('my_items').where('tags->n->x', 2)), [1]);
      expect(await ids(db.table('my_items').where('tags->flag', true)), [1]);
      expect(await ids(db.table('my_items').where('tags->lang', 'en')), [1, 2]);
      expect(
        await ids(db.table('my_items').whereJsonContains('tags->more', 2)),
        [1],
      );
      final row = (await db.table('my_items').where('id', 1).first())!;
      expect(row['qty'], 5);
    });

    test('a write to a NULL column keeps its value', () async {
      await db.table('my_items').where('id', 3).update({'tags->lang': 'fr'});
      expect(await ids(db.table('my_items').where('tags->lang', 'fr')), [3]);
    });
  });

  test('values read the same through the text and binary protocols', () async {
    // 'strict' false: the server accepts the zero date.
    final manager = DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'mysql',
        connections: {
          'mysql': ConnectionConfig(
            driver: 'mysql',
            database: connection.database,
            host: connection.host,
            port: connection.port,
            username: connection.username,
            password: connection.password,
            options: const {'pool': 1, 'strict': 'false'},
          ),
        },
      ),
      drivers: const {'mysql': MySqlDriver.fromConfig},
    );
    try {
      await manager.statement('DROP TABLE IF EXISTS my_types');
      await manager.statement(
        'CREATE TABLE my_types (id INT AUTO_INCREMENT PRIMARY KEY, '
        'flag TINYINT(1), small TINYINT, big BIGINT UNSIGNED, ratio DOUBLE, '
        'amount DECIMAL(8,2), day DATE, at DATETIME, stamp TIMESTAMP NULL, '
        'yr YEAR, zero DATE, zero_at DATETIME, nothing INT)',
      );
      await manager.statement(
        'INSERT INTO my_types (flag, small, big, ratio, amount, day, at, '
        'stamp, yr, zero, zero_at) VALUES (1, -5, 18446744073709551615, 1.5, '
        "12.34, '2026-02-28', '2026-02-28 13:14:15', '2026-02-28 13:14:15', "
        "2026, '0000-00-00', '0000-00-00 00:00:00')",
      );
      // No bindings: text protocol. A binding: a prepared statement, whose
      // binary rows mysql_dart formats as text again.
      final text = (await manager.select('SELECT * FROM my_types')).single;
      final binary = (await manager.select(
        'SELECT * FROM my_types WHERE id = ?',
        [1],
      )).single;
      expect(text, {
        'id': 1,
        'flag': 1,
        'small': -5,
        'big': BigInt.parse('18446744073709551615'),
        'ratio': 1.5,
        'amount': '12.34',
        'day': '2026-02-28',
        'at': '2026-02-28 13:14:15',
        'stamp': '2026-02-28 13:14:15',
        'yr': 2026,
        'zero': null,
        'zero_at': null,
        'nothing': null,
      });
      expect(binary, text, reason: 'DATE is a date, not a midnight datetime');
      await manager.statement('DROP TABLE my_types');
    } finally {
      await manager.closeAll();
    }
  });

  test('a BIT is a number and a second has the digits of its column, in both '
      'protocols', () async {
    addTearDown(() => db.statement('DROP TABLE IF EXISTS my_digits'));
    await db.statement('DROP TABLE IF EXISTS my_digits');
    await db.statement(
      'CREATE TABLE my_digits (id INT PRIMARY KEY, yes BIT(1), wide BIT(12), '
      'most BIT(64), at DATETIME(3), stamp TIMESTAMP(6) NULL, '
      'clock TIME(2), whole DATETIME)',
    );
    await db.statement(
      "INSERT INTO my_digits VALUES (1, b'1', 2049, ~0, "
      "'2026-02-28 13:14:15.12', '2026-02-28 13:14:15.000001', "
      "'-26:03:04.5', '2026-02-28 13:14:15'), "
      "(2, b'0', 0, 1, '2026-02-28 13:14:15', '2026-02-28 13:14:15', "
      "'10:00:00', '2026-02-28 13:14:15'), "
      '(3, NULL, NULL, NULL, NULL, NULL, NULL, NULL)',
    );
    final text = await db.select('SELECT * FROM my_digits ORDER BY id');
    expect(text, [
      {
        'id': 1,
        'yes': 1,
        'wide': 2049,
        'most': BigInt.parse('18446744073709551615'),
        'at': '2026-02-28 13:14:15.120',
        'stamp': '2026-02-28 13:14:15.000001',
        'clock': '-26:03:04.50',
        'whole': '2026-02-28 13:14:15',
      },
      {
        'id': 2,
        'yes': 0,
        'wide': 0,
        'most': 1,
        'at': '2026-02-28 13:14:15.000',
        'stamp': '2026-02-28 13:14:15.000000',
        'clock': '10:00:00.00',
        'whole': '2026-02-28 13:14:15',
      },
      {
        'id': 3,
        for (final name in [
          ...['yes', 'wide', 'most', 'at', 'stamp', 'clock', 'whole'],
        ])
          name: null,
      },
    ]);
    // With a binding, the rows come in the binary protocol.
    for (final rows in [
      await db.select('SELECT * FROM my_digits WHERE id > ? ORDER BY id', [0]),
      await db.table('my_digits').where('id', '>', 0).orderBy('id').get(),
    ]) {
      expect(rows, text);
    }
    for (final (i, yes) in [
      1,
      true,
      Uint8List.fromList([1]),
    ].indexed) {
      await db.table('my_digits').insert({'id': 10 + i, 'yes': yes});
      final row = await db.table('my_digits').where('id', 10 + i).first();
      expect(row!['yes'], 1, reason: '$yes');
    }
    // The cast reads it, as in Laravel.
    expect(
      [
        // ignore: invalid_use_of_internal_member
        for (final model in _Digits.definition.hydrateAll(text))
          model.getAttr<bool?>('yes'),
      ],
      [true, false, null],
    );
    // What was read finds its row again.
    for (final row in text.take(2)) {
      expect(
        await db.table('my_digits').where({...row}).count(),
        1,
        reason: '$row',
      );
    }
  });

  test('an expression over a BIT is its number, whatever the server sends it '
      'as', () async {
    addTearDown(() => db.statement('DROP TABLE IF EXISTS my_bits'));
    await db.statement('DROP TABLE IF EXISTS my_bits');
    await db.statement(
      'CREATE TABLE my_bits (id INT PRIMARY KEY, yes BIT(1), wide BIT(12), '
      'most BIT(64))',
    );
    await db.statement("INSERT INTO my_bits VALUES (1, b'0', 2049, ~0)");
    final wrong = <String>[];
    for (final (column, number) in [
      ('yes', 0),
      ('wide', 2049),
      ('most', BigInt.parse('18446744073709551615')),
    ]) {
      for (final expression in [
        'MAX($column)',
        'MIN($column)',
        for (final function in ['COALESCE', 'IFNULL', 'GREATEST', 'LEAST'])
          '$function($column, $column)',
        'NULLIF($column, 7)',
        '(SELECT $column)',
        '(SELECT MAX($column) FROM my_bits)',
        // MySQL makes UTF-8 of the bits here.
        if (column != 'most') ...[
          'IF(id, $column, NULL)',
          'CASE id WHEN 1 THEN $column END',
        ],
      ]) {
        final sql = 'SELECT $expression AS it FROM my_bits';
        for (final rows in [
          await db.select(sql),
          // With a binding, the rows come in the binary protocol.
          await db.select('$sql WHERE id > ?', [0]),
          await db.select('SELECT it FROM ($sql WHERE id > ?) AS q', [0]),
          await db.select('$sql UNION ALL $sql'),
        ]) {
          if (rows.any((row) => row['it'] != number)) {
            wrong.add('$expression: $rows');
          }
        }
      }
    }
    expect(wrong, isEmpty);
  });

  test('a number above 2^63 - 1 is written back as it was read', () async {
    addTearDown(() => db.statement('DROP TABLE IF EXISTS my_digits'));
    await db.statement('DROP TABLE IF EXISTS my_digits');
    await db.statement(
      'CREATE TABLE my_digits (id INT AUTO_INCREMENT PRIMARY KEY, '
      'most BIT(64), first BIT(64), n BIGINT UNSIGNED)',
    );
    await db.statement(
      'INSERT INTO my_digits (most, first, n) VALUES '
      '(~0, 1 << 63, 18446744073709551614)',
    );
    final row = (await db.table('my_digits').first())!;
    final most = BigInt.parse('18446744073709551615');
    expect(row, {
      'id': 1,
      'most': most,
      'first': BigInt.one << 63,
      'n': most - BigInt.one,
    });
    await db.table('my_digits').insert({...row, 'id': 2});
    // The same text with numbers of other types, and with these again.
    await db.table('my_digits').insert({
      'id': 3,
      'most': 1,
      'first': 2,
      'n': 3,
    });
    await db.table('my_digits').where('id', 3).update({...row, 'id': 3});
    expect(await db.table('my_digits').orderBy('id').get(), [
      for (final id in [1, 2, 3]) {...row, 'id': id},
    ]);
    // A BigInt that would fit an int, as a computation gives it.
    await db.table('my_digits').insert({
      'id': 4,
      'most': BigInt.from(5),
      'first': BigInt.from(9223372036854775807),
      'n': BigInt.from(7),
    });
    expect(await db.table('my_digits').where('id', 4).first(), {
      'id': 4,
      'most': 5,
      'first': 9223372036854775807,
      'n': 7,
    });
    await db.table('my_digits').where('most', BigInt.from(5)).delete();
    for (final column in ['most', 'first', 'n']) {
      expect(
        await db.table('my_digits').where(column, row[column]).count(),
        3,
        reason: column,
      );
      expect(
        await db.table('my_digits').where(column, '<', row[column]).count(),
        0,
        reason: column,
      );
    }
  });

  test('an exhausted pool is reported within the connect timeout', () async {
    // #156: mysql_dart queues callers for a connection without a bound.
    final pooled = DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'mysql',
        connections: {
          'mysql': ConnectionConfig(
            driver: 'mysql',
            database: connection.database,
            host: connection.host,
            port: connection.port,
            username: connection.username,
            password: connection.password,
            options: const {'pool': 1, 'connect_timeout': 1},
          ),
        },
      ),
      drivers: const {'mysql': MySqlDriver.fromConfig},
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
        isA<PoolExhaustedException>().having(
          (e) => e.sql,
          'sql',
          'SELECT 2 AS two',
        ),
      ),
    );
    await expectLater(
      pooled.transaction(() async {}),
      throwsA(isA<PoolExhaustedException>()),
    );
    release.complete();
    await held;
    // The connections the abandoned callers were handed went back.
    expect(await pooled.select('SELECT 3 AS three'), [
      {'three': 3},
    ]);
  });

  test('a query and a transaction say that they wait for a connection, '
      'until they have it or give up', () async {
    final pooled = DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'mysql',
        connections: {
          'mysql': ConnectionConfig(
            driver: 'mysql',
            database: uri.path.replaceFirst('/', ''),
            host: uri.host,
            port: uri.port,
            username: user.first,
            password: user[1],
            options: const {'pool': 1, 'connect_timeout': 2},
          ),
        },
      ),
      drivers: const {'mysql': MySqlDriver.fromConfig},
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
    for (final late in tooLate) {
      await expectLater(late, throwsA(isA<PoolExhaustedException>()));
    }
    expect(waits.asked, hasLength(5));
    expect(waits.open, 0);
    expect(waits.given, 3, reason: 'no connection came of these');
    keep.complete();
    await kept;
  });

  test('typed text conditions match literally (ESCAPE)', () async {
    const name = ModelColumn<Model, String>('name');
    await db.table('my_items').insert([
      {'name': '100% cotton'},
      {'name': '1000 cotton'},
      {'name': 'snake_case'},
      {'name': 'snakeXcase'},
      {'name': 'wow!'},
    ]);
    Future<List<Object?>> names(ColumnPredicate<Model> p) async =>
        await db.table('my_items').where(p).orderBy('id').pluck('name')
            as List<Object?>;
    expect(await names(name.startsWith('100%')), ['100% cotton']);
    expect(await names(name.contains('_')), ['snake_case']);
    expect(await names(name.endsWith('!')), ['wow!']);
    // The default collations compare case-insensitively.
    expect(await names(name.like('SNAKE%')), ['snake_case', 'snakeXcase']);
  });
}

final class _Item extends Model {
  static final ModelDefinition<_Item> definition = ModelDefinition<_Item>(
    table: 'my_items',
    factory: _Item.new,
    guarded: [],
  );

  @override
  ModelDefinition<_Item> get modelDefinition => _Item.definition;
}

final class _Digits extends Model {
  static final ModelDefinition<_Digits> definition = ModelDefinition<_Digits>(
    table: 'my_digits',
    factory: _Digits.new,
    casts: {'yes': Cast.boolean},
  );

  @override
  ModelDefinition<_Digits> get modelDefinition => _Digits.definition;
}

final class _Ping extends Job {
  const _Ping();

  @override
  String get jobName => 'ping';

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext context) async {}
}
