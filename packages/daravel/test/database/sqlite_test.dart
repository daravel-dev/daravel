import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final class _CreateT extends Migration {
  const _CreateT();

  @override
  String get name => 'create_t';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('t', (table) {
    table.id();
    table.string('name');
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('t');
}

final class _CreateU extends Migration {
  const _CreateU();

  @override
  String get name => 'create_u';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('u', (table) {
    table.id();
    table.integer('t_id');
    table.boolean('flag').defaultTo(false);
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('u');
}

DatabaseManager _manager() => DatabaseManager(
  const DatabaseConfig(
    defaultConnection: 'sqlite',
    connections: <String, ConnectionConfig>{
      'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
    },
  ),
);

void main() {
  late DatabaseManager db;

  setUp(() async {
    db = _manager();
    await db.statement(
      'CREATE TABLE t ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "name" TEXT, "active" TINYINT(1))',
    );
  });

  tearDown(() => db.closeAll());

  test('the read_only option opens the file only to read it: no journal '
      'mode switch, no write, no file left or made', () async {
    final dir = Directory.systemTemp.createTempSync('sqlite_read_only');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = '${dir.path}/app.sqlite';
    final writer = SqliteDriver(path: file);
    await writer.connect();
    await writer.execute('PRAGMA journal_mode = DELETE');
    await writer.execute('CREATE TABLE t (id INTEGER)');
    await writer.close();
    int journal() => File(file).readAsBytesSync()[18];
    expect(journal(), 1, reason: 'a rollback journal');

    final reader = SqliteDriver.fromConfig(
      'sqlite',
      ConnectionConfig(
        driver: 'sqlite',
        database: file,
        options: const {'read_only': true},
      ),
    );
    await reader.connect();
    expect(await reader.select('SELECT count(*) AS n FROM t'), [
      {'n': 0},
    ]);
    await expectLater(
      reader.execute('INSERT INTO t VALUES (1)'),
      throwsA(anything),
    );
    await reader.close();
    expect(journal(), 1, reason: 'not switched to WAL');

    // A WAL database: read, and nothing left beside it.
    final wal = '${dir.path}/wal.sqlite';
    final walWriter = SqliteDriver(path: wal);
    await walWriter.connect();
    await walWriter.execute('CREATE TABLE t (id INTEGER)');
    await walWriter.close();
    final walReader = SqliteDriver.fromConfig(
      'sqlite',
      ConnectionConfig(
        driver: 'sqlite',
        database: wal,
        options: const {'read_only': true},
      ),
    );
    await walReader.connect();
    expect(await walReader.select('SELECT count(*) AS n FROM t'), [
      {'n': 0},
    ]);
    await walReader.close();
    expect([for (final f in dir.listSync()) f.uri.pathSegments.last]..sort(), [
      'app.sqlite',
      'wal.sqlite',
    ]);

    final missing = SqliteDriver.fromConfig(
      'sqlite',
      ConnectionConfig(
        driver: 'sqlite',
        database: '${dir.path}/sub/missing.sqlite',
        options: const {'read_only': 'true'},
      ),
    );
    await expectLater(missing.connect(), throwsA(anything));
    expect(Directory('${dir.path}/sub').existsSync(), isFalse);
    final beside = SqliteDriver.fromConfig(
      'sqlite',
      ConnectionConfig(
        driver: 'sqlite',
        database: '${dir.path}/missing.sqlite',
        options: const {'read_only': true},
      ),
    );
    await expectLater(beside.connect(), throwsA(anything));
    expect(File('${dir.path}/missing.sqlite').existsSync(), isFalse);
  });

  test('select keeps the last duplicate value in the first position', () async {
    final rows = await db.select(
      "SELECT 1 AS id, 'é' AS name, 2 AS id, X'00ff' AS data "
      "UNION ALL SELECT 3, '水', NULL, NULL",
    );
    expect(rows.first.keys, ['id', 'name', 'data']);
    expect(rows.first, {
      'id': 2,
      'name': 'é',
      'data': [0, 255],
    });
    expect(rows.last, {'id': null, 'name': '水', 'data': null});
    rows.first['name'] = 'changed';
    expect(rows.last['name'], '水');
  });

  test(
    'select / execute / insertGetId use bindings (no interpolation)',
    () async {
      final id = await db.insertGetId(
        'INSERT INTO t ("name", "active") VALUES (?, ?)',
        <Object?>['Ana', true],
      );
      expect(id, 1);

      final injected = await db.select(
        'SELECT * FROM t WHERE "name" = ?',
        <Object?>["Ana' OR 1=1 --"],
      );
      expect(injected, isEmpty);

      final rows = await db.select('SELECT * FROM t');
      expect(rows.single['name'], 'Ana');
      expect(rows.single['active'], 1);

      expect(
        await db.statement('UPDATE t SET "name" = ? WHERE "id" = ?', <Object?>[
          'Bo',
          id,
        ]),
        1,
      );
      expect(
        await db.statement('DELETE FROM t WHERE "id" = ?', <Object?>[999]),
        0,
      );
    },
  );

  test(
    'transactions roll back on error and nested calls join the outer one',
    () async {
      await expectLater(
        db.transaction(() async {
          await db.statement('INSERT INTO t ("name") VALUES (?)', <Object?>[
            'outer',
          ]);
          expect(db.inTransaction, isTrue);
          await db.transaction(() async {
            await db.statement('INSERT INTO t ("name") VALUES (?)', <Object?>[
              'inner',
            ]);
          });
          throw StateError('rollback');
        }),
        throwsStateError,
      );
      expect(db.inTransaction, isFalse);
      final count = await db.select('SELECT COUNT(*) AS c FROM t');
      expect(count.single['c'], 0);
    },
  );

  test(
    'committed transactions persist and concurrent ones are serialized',
    () async {
      await Future.wait(
        List<Future<void>>.generate(
          5,
          (i) => db.transaction(() async {
            await db.statement('INSERT INTO t ("name") VALUES (?)', <Object?>[
              'row$i',
            ]);
            await Future<void>.delayed(const Duration(milliseconds: 2));
            await db.statement(
              'UPDATE t SET "active" = 1 WHERE "name" = ?',
              <Object?>['row$i'],
            );
          }),
        ),
      );
      final rows = await db.select(
        'SELECT COUNT(*) AS c FROM t WHERE "active" = 1',
      );
      expect(rows.single['c'], 5);
    },
  );

  test(
    'queries outside an open transaction wait for it instead of joining it',
    () async {
      final inside = Completer<void>();
      final transaction = db.transaction(() async {
        await db.statement('INSERT INTO t ("name") VALUES (?)', <Object?>[
          'rolled back',
        ]);
        inside.complete();
        // Another request runs while this one is suspended.
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(
          (await db.select('SELECT "name" FROM t')).map((r) => r['name']),
          ['rolled back'],
        );
        throw StateError('rollback');
      });
      final failed = expectLater(transaction, throwsStateError);
      await inside.future;
      // Neither sees the uncommitted row nor is rolled back with it.
      final seen = await db.select('SELECT COUNT(*) AS c FROM t');
      final id = await db.insertGetId(
        'INSERT INTO t ("name") VALUES (?)',
        <Object?>['independent'],
      );
      await failed;
      expect(seen.single['c'], 0);
      final rows = await db.select('SELECT "id", "name" FROM t');
      expect(rows.single['name'], 'independent');
      expect(rows.single['id'], id);
    },
  );

  test('migrator runs in batches, reports, rolls back and resets', () async {
    await db.statement('DROP TABLE t');

    // First deployment ships only `create_t` (batch 1).
    final first = Migrator(db, const <Migration>[_CreateT()]);
    expect(await first.run(), <String>['create_t']);
    expect(await first.run(), isEmpty);

    // Second deployment adds `create_u` (batch 2).
    final migrator = Migrator(db, const <Migration>[_CreateT(), _CreateU()]);
    expect(await migrator.run(), <String>['create_u']);

    final status = await migrator.status();
    expect(status.map((s) => s.ran), <bool>[true, true]);
    expect(status.map((s) => s.batch), <int?>[1, 2]);

    final schema = SchemaBuilder(await db.executor());
    expect(await schema.hasTable('u'), isTrue);
    expect(await schema.hasTable('nope'), isFalse);

    // Rolling back one step only undoes the latest batch.
    expect(await migrator.rollback(), <String>['create_u']);
    expect(await schema.hasTable('u'), isFalse);
    expect(await schema.hasTable('t'), isTrue);

    expect(await migrator.rollback(), <String>['create_t']);
    expect(await schema.hasTable('t'), isFalse);
    expect((await migrator.status()).every((s) => !s.ran), isTrue);

    // After a full rollback numbering restarts at 1 (Laravel parity).
    expect(await migrator.run(), <String>['create_t', 'create_u']);
    expect((await migrator.status()).map((s) => s.batch), <int?>[1, 1]);
    expect(await migrator.reset(), <String>['create_u', 'create_t']);
    expect(await schema.hasTable('t'), isFalse);
  });

  test('rollback of an unregistered migration fails loudly', () async {
    final migrator = Migrator(db, const <Migration>[]);
    await migrator.install();
    await db.statement(
      'INSERT INTO "migrations" ("migration", "batch") VALUES (?, ?)',
      <Object?>['ghost', 1],
    );
    await expectLater(migrator.rollback(), throwsStateError);
  });

  test('sqlite grammar compiles the expected DDL', () {
    final blueprint = Blueprint('users')
      ..id()
      ..string('email').unique()
      ..integer('age').nullable().defaultTo(0)
      ..string('role', length: 20).defaultTo('user')
      ..timestamps()
      ..index(<String>['age'])
      ..unique(<String>['email', 'role'], name: 'email_role');

    final statements = const SqliteSchemaGrammar().compileCreate(blueprint);
    expect(
      statements.first,
      'CREATE TABLE "users" ('
      '"id" INTEGER PRIMARY KEY AUTOINCREMENT NOT NULL, '
      '"email" VARCHAR(255) NOT NULL, '
      '"age" INTEGER NULL DEFAULT 0, '
      '"role" VARCHAR(20) NOT NULL DEFAULT \'user\', '
      '"created_at" DATETIME NULL, '
      '"updated_at" DATETIME NULL)',
    );
    // Unique columns get a named index, as Laravel creates them.
    expect(statements.skip(1), [
      'CREATE UNIQUE INDEX "users_email_unique" ON "users" ("email")',
      'CREATE INDEX "users_age_index" ON "users" ("age")',
      'CREATE UNIQUE INDEX "email_role" ON "users" ("email", "role")',
    ]);
  });

  test('identifiers are validated, never interpolated blindly', () {
    const grammar = SqliteSchemaGrammar();
    expect(() => grammar.wrap('users; DROP TABLE x'), throwsArgumentError);
    expect(grammar.wrap('users_2'), '"users_2"');
    expect(grammar.literal("O'Reilly"), "'O''Reilly'");
  });

  test('unknown connections and drivers fail with clear errors', () async {
    expect(() => db.connection('nope'), throwsA(isA<ConfigException>()));
    final pg = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'mysql',
        connections: <String, ConnectionConfig>{
          'mysql': ConnectionConfig(driver: 'mysql', database: 'x'),
        },
      ),
    );
    expect(() => pg.connection(), throwsUnsupportedError);
  });
}
