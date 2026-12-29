import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

const List<String> tables = ['xfer_posts', 'xfer_categories', 'xfer_users'];

/// A UUID as bytes, six of them not valid UTF-8 (#522).
final Uint8List avatar = Uint8List.fromList([
  0x0B, 0x9A, 0x2F, 0x8E, 0x5C, 0x1D, 0x4C, 0x47, //
  0x9A, 0x3E, 0x2F, 0x0D, 0x6C, 0x7B, 0x8A, 0x91,
]);

final class CreateTransferTables extends Migration {
  const CreateTransferTables();
  @override
  String get name => '2026_10_26_000000_create_xfer_tables';
  @override
  Future<void> up(SchemaBuilder schema) async {
    await schema.create('xfer_users', (t) {
      t.id();
      t.string('name');
      t.boolean('active');
      t.json('meta').nullable();
      t.timestamp('created_at').nullable();
      t.binary('avatar').nullable();
    });
    await schema.create('xfer_posts', (t) {
      t.id();
      t.foreignId('user_id').constrained('xfer_users');
      t.string('title');
    });
    await schema.create('xfer_categories', (t) {
      t.id();
      final parent = t.foreignId('parent_id');
      parent.nullable();
      parent.constrained('xfer_categories');
      t.string('name');
    });
  }

  @override
  Future<void> down(SchemaBuilder schema) async {
    for (final table in tables) {
      await schema.dropIfExists(table);
    }
  }
}

const List<Migration> migrations = [CreateTransferTables()];

DatabaseManager manager(ConnectionConfig connection) => DatabaseManager(
  DatabaseConfig(defaultConnection: 'main', connections: {'main': connection}),
  drivers: const {
    'mysql': MySqlDriver.fromConfig,
    'mariadb': MySqlDriver.fromConfig,
  },
);

/// A SQLite source with users, posts referencing them and categories
/// referencing each other (category 3's parent, 5, comes later).
Future<DatabaseManager> seededSource(String path) async {
  final db = manager(ConnectionConfig(driver: 'sqlite', database: path));
  await Migrator(db, migrations).run();
  await db.table('xfer_users').insert([
    {
      'id': 1,
      'name': 'Teo',
      'active': true,
      'meta': jsonEncode({'role': 'admin'}),
      'created_at': '2026-10-26 08:00:00',
      'avatar': avatar,
    },
    {
      'id': 2,
      'name': 'Ana',
      'active': false,
      'meta': null,
      'created_at': null,
      'avatar': null,
    },
    {
      'id': 7,
      'name': 'Budi',
      'active': true,
      'meta': '[1,2]',
      'created_at': '2026-01-02 03:04:05',
      'avatar': null,
    },
  ]);
  await db.table('xfer_posts').insert([
    {'id': 1, 'user_id': 7, 'title': 'First'},
    {'id': 2, 'user_id': 1, 'title': 'Second'},
  ]);
  await db.table('xfer_categories').insert([
    {'id': 1, 'parent_id': null, 'name': 'Root'},
    {'id': 3, 'parent_id': 5, 'name': 'Late child'},
    {'id': 5, 'parent_id': 1, 'name': 'Parent'},
  ]);
  return db;
}

/// Drops the transfer tables and the ledger rows of a shared test database.
Future<void> reset(DatabaseManager db) async {
  final schema = SchemaBuilder(await db.executor());
  for (final table in tables) {
    await schema.dropIfExists(table);
  }
  if (await schema.hasTable('migrations')) {
    await db
        .table('migrations')
        .where('migration', CreateTransferTables().name)
        .delete();
  }
}

ConnectionConfig fromUrl(String url) => connectionFromSpec(
  url,
  const DatabaseConfig(defaultConnection: 'x', connections: {}),
  basePath: '.',
);

void main() {
  group('connectionFromSpec', () {
    const config = DatabaseConfig(
      defaultConnection: 'sqlite',
      connections: {
        'sqlite': ConnectionConfig(
          driver: 'sqlite',
          database: '/app/db.sqlite',
        ),
      },
    );

    test('configured names, sqlite paths and URLs', () {
      expect(
        connectionFromSpec('sqlite', config, basePath: '/app').database,
        '/app/db.sqlite',
      );
      expect(
        connectionFromSpec(
          'sqlite:old.sqlite',
          config,
          basePath: '/app',
        ).database,
        p.join('/app', 'old.sqlite'),
      );
      expect(
        connectionFromSpec(
          'sqlite::memory:',
          config,
          basePath: '/app',
        ).database,
        ':memory:',
      );
      final pg = connectionFromSpec(
        'postgres://shop:s%40cret@db.internal:6432/shop?sslmode=require',
        config,
        basePath: '/app',
      );
      expect(pg.driver, 'pgsql');
      expect(pg.host, 'db.internal');
      expect(pg.port, 6432);
      expect(pg.database, 'shop');
      expect(pg.username, 'shop');
      expect(pg.password, 's@cret');
      expect(pg.options['sslmode'], 'require');
      final my = connectionFromSpec(
        'mysql://root@localhost/shop',
        config,
        basePath: '/app',
      );
      expect((my.driver, my.port, my.password), ('mysql', 3306, null));
      expect(describeConnection(pg), 'pgsql://db.internal:6432/shop');
    });

    test('unknown specs explain the accepted forms', () {
      expect(
        () => connectionFromSpec('oracle://x/y', config, basePath: '/'),
        throwsA(isA<FormatException>()),
      );
      expect(
        () => connectionFromSpec('pgsql://host', config, basePath: '/'),
        throwsA(isA<FormatException>()),
      );
    });
  });

  group('adaptValue', () {
    test('documents, booleans and dates follow the target', () {
      expect(adaptValue({'a': 1}, 'jsonb', SqlDialect.postgres), '{"a":1}');
      expect(adaptValue(0, 'boolean', SqlDialect.postgres), false);
      expect(adaptValue('1', 'boolean', SqlDialect.postgres), true);
      expect(adaptValue(1, 'integer', SqlDialect.postgres), 1);
      final when = DateTime.utc(2026, 10, 26, 8, 30, 5);
      expect(
        adaptValue(when, 'datetime', SqlDialect.sqlite),
        '2026-10-26 08:30:05',
      );
      expect(adaptValue(when, 'date', SqlDialect.mysql), '2026-10-26');
      expect(adaptValue(null, 'boolean', SqlDialect.postgres), isNull);
    });

    test('bytes stay bytes on every target (#522)', () {
      for (final dialect in SqlDialect.values) {
        expect(adaptValue(avatar, 'blob', dialect), same(avatar));
        expect(adaptValue(avatar, 'bytea', dialect), same(avatar));
      }
      expect(adaptValue(<int>[1, 2], 'json', SqlDialect.mysql), '[1,2]');
    });

    test('bits are digits, a number or bytes, as the column has them', () {
      const lite = SqlDialect.sqlite;
      const my = SqlDialect.mysql;
      const pg = SqlDialect.postgres;
      final most = (BigInt.one << 64) - BigInt.one;
      // PostgreSQL gives a `bit` as its digits, MySQL as a number.
      for (final (value, from, into, dialect, arrives)
          in <(Object, String, String, SqlDialect, Object)>[
            ('00000101', 'bit', 'bit(8)', my, 5),
            ('00000101', 'bit', 'bigint unsigned', my, 5),
            ('10', 'bit varying', 'decimal(10,2)', my, 2),
            ('1', 'bit', 'tinyint(1)', my, 1),
            ('', 'bit varying', 'bit(8)', my, 0),
            ('1' * 64, 'bit', 'bit(64)', my, most),
            ('00000101', 'bit', 'INTEGER', lite, 5),
            ('00000101', 'bit', 'boolean', lite, 5),
            // Any type without TEXT, CHAR or BLOB makes a number of digits.
            ('00000101', 'bit', 'UNSIGNED BIG INT', lite, 5),
            ('00000101', 'bit', 'varchar(8)', lite, '00000101'),
            ('00000101', 'bit', 'TEXT', lite, '00000101'),
            ('00000101', 'bit', '', lite, '00000101'),
            ('00000101', 'bit', 'double precision', pg, 5),
            ('00', 'bit', 'boolean', pg, false),
            ('10', 'bit', 'boolean', pg, true),
            ('00000101', 'bit', 'bit', pg, '00000101'),
            ('', 'bit varying', 'bit varying', pg, ''),
            ('00000101', 'bit', 'varchar(20)', my, '00000101'),
            ('101', 'bit', 'interval', pg, '101'),
            ('101', 'bit', 'json', my, '"101"'),
            ('100000010', 'bit', 'varbinary(4)', my, [1, 2]),
            ('', 'bit varying', 'BLOB', lite, <int>[]),
            (5, 'bit(8)', 'bit', pg, '00000101'),
            (0, 'bit(3)', 'bit varying', pg, '000'),
            (most, 'bit(64)', 'bit', pg, '1' * 64),
            (258, 'bit(12)', 'bytea', pg, [1, 2]),
            (1, 'bit(1)', 'binary(1)', my, [1]),
            (5, 'bit(64)', 'longblob', my, [0, 0, 0, 0, 0, 0, 0, 5]),
            (0, 'bit(1)', 'boolean', pg, false),
            (most, 'bit(64)', 'boolean', pg, true),
            (5, 'bit(8)', 'bit(8)', my, 5),
            (5, 'bit(8)', 'integer', pg, 5),
            (5, 'bit(8)', '', lite, 5),
          ]) {
        final sent = adaptValue(value, into, dialect, from: from);
        expect(sent, arrives, reason: '$from $value to $into of $dialect');
        expect(sent is Uint8List, arrives is List, reason: '$from to $into');
      }
      // No bits: a text or a number of any other column.
      expect(adaptValue('101', 'int', my, from: 'varchar(3)'), '101');
      expect(adaptValue(101, 'bytea', pg, from: 'int'), 101);
    });

    test('a number above 2^63 is a text to PostgreSQL, which has no whole '
        'number for it', () {
      final id = BigInt.parse('18446744073709551615');
      expect(adaptValue(id, 'numeric', SqlDialect.postgres), '$id');
      expect(adaptValue(id, 'bigint unsigned', SqlDialect.mysql), id);
    });

    test('MySQL is given no more digits of a second than the column keeps, '
        'as it would round them', () {
      const last = '9999-12-31 23:59:59.999999';
      for (final dialect in [SqlDialect.mysql, SqlDialect.mariadb]) {
        for (final (value, type, text) in const [
          (last, 'datetime', '9999-12-31 23:59:59'),
          (last, 'datetime(3)', '9999-12-31 23:59:59.999'),
          (last, 'timestamp(6)', last),
          (last, 'date', '9999-12-31 23:59:59'),
          (last, 'varchar(40)', last),
          ('23:59:59.999999', 'time', '23:59:59'),
          ('23:59:59.999999', 'time(1)', '23:59:59.9'),
          ('-01:02:03.5', 'time(3)', '-01:02:03.5'),
          ('1.5', 'time', '1.5'),
          ('12:30', 'time', '12:30'),
        ]) {
          expect(adaptValue(value, type, dialect), text, reason: type);
        }
        final half = DateTime.utc(2024, 1, 2, 1, 2, 3, 500);
        expect(adaptValue(half, 'time', dialect), '2024-01-02 01:02:03');
        expect(adaptValue(half, 'time(2)', dialect), '2024-01-02 01:02:03.50');
      }
      for (final dialect in [SqlDialect.sqlite, SqlDialect.postgres]) {
        expect(adaptValue(last, 'datetime', dialect), last);
      }
    });
  });

  late Directory dir;
  setUp(() async => dir = await Directory.systemTemp.createTemp('xfer_'));
  tearDown(() async {
    try {
      await dir.delete(recursive: true);
    } on FileSystemException {
      // Windows may still hold the database file briefly.
    }
  });

  /// Copies the seeded source into [target] and checks every row.
  Future<void> transferInto(DatabaseManager target) async {
    final source = await seededSource(p.join(dir.path, 'source.sqlite'));
    addTearDown(source.closeAll);
    final report = await DatabaseTransfer(
      source: source,
      target: target,
      migrations: migrations,
      chunk: 2, // several pages per table
    ).run();
    expect(report.migrated, [CreateTransferTables().name]);
    // Parents first: users before the posts that reference them.
    final order = report.rows.keys.toList();
    expect(order.indexOf('xfer_users'), lessThan(order.indexOf('xfer_posts')));
    expect(report.rows, {
      'xfer_users': 3,
      'xfer_posts': 2,
      'xfer_categories': 3,
    });

    final users = await target.table('xfer_users').orderBy('id').get();
    expect([for (final u in users) u['id']], [1, 2, 7]);
    bool truthy(Object? v) => v == true || v == 1 || v == '1';
    expect([for (final u in users) truthy(u['active'])], [true, false, true]);
    Object? decoded(Object? v) => v is String ? jsonDecode(v) : v;
    expect(decoded(users[0]['meta']), {'role': 'admin'});
    expect(users[1]['meta'], isNull);
    expect(decoded(users[2]['meta']), [1, 2]);
    expect(users[0]['avatar'], isA<Uint8List>());
    expect(users[0]['avatar'], avatar);
    expect(users[1]['avatar'], isNull);
    final created = users[0]['created_at'];
    expect(
      created is DateTime
          ? created.toUtc().toIso8601String()
          : '$created'.replaceFirst(' ', 'T'),
      startsWith('2026-10-26T08:00:00'),
    );
    final categories = await target
        .table('xfer_categories')
        .orderBy('id')
        .get();
    expect([for (final c in categories) c['parent_id']], [null, 5, 1]);

    // The next id continues after the copied ones.
    await target.table('xfer_users').insert({'name': 'New', 'active': true});
    final fresh = await target.table('xfer_users').where('name', 'New').first();
    expect(fresh!['id'], 8);

    // A filled target is refused unless asked to replace it.
    await expectLater(
      DatabaseTransfer(
        source: source,
        target: target,
        migrations: migrations,
      ).run(),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('--truncate'),
        ),
      ),
    );
    final again = await DatabaseTransfer(
      source: source,
      target: target,
      migrations: migrations,
      truncate: true,
    ).run();
    expect(again.migrated, isEmpty);
    expect(await target.table('xfer_users').count(), 3);
  }

  test('sqlite to sqlite', () async {
    final target = manager(
      ConnectionConfig(
        driver: 'sqlite',
        database: p.join(dir.path, 'target.sqlite'),
      ),
    );
    addTearDown(target.closeAll);
    await transferInto(target);
  });

  // Issue 541: Schema.getColumns lists SQLite's generated columns, which
  // SQLite refuses to insert into; the copy leaves them to SQLite.
  test('sqlite generated columns are computed, not copied', () async {
    Future<DatabaseManager> withGenerated(String file) async {
      final db = manager(
        ConnectionConfig(driver: 'sqlite', database: p.join(dir.path, file)),
      );
      await db.statement(
        'CREATE TABLE xfer_generated (id INTEGER PRIMARY KEY, a TEXT, '
        'b TEXT GENERATED ALWAYS AS (lower(a)) VIRTUAL, '
        'c INTEGER GENERATED ALWAYS AS (length(a)) STORED)',
      );
      return db;
    }

    final source = await withGenerated('generated_source.sqlite');
    addTearDown(source.closeAll);
    final target = await withGenerated('generated_target.sqlite');
    addTearDown(target.closeAll);
    await source.table('xfer_generated').insert({'id': 1, 'a': 'ABC'});
    final report = await DatabaseTransfer(
      source: source,
      target: target,
      migrations: const [],
      migrate: false,
    ).run();
    expect(report.rows, {'xfer_generated': 1});
    expect(report.notes, isEmpty);
    expect(await target.table('xfer_generated').sole(), {
      'id': 1,
      'a': 'ABC',
      'b': 'abc',
      'c': 3,
    });
  });

  // Issue 541: a generated column of the target is left to the target,
  // whatever the source has, and a note says so for a plain source column;
  // a generated column of the source is read and copied into a plain
  // column of the target.
  Future<void> transferGenerated(DatabaseManager target, String ddl) async {
    final source = manager(
      ConnectionConfig(
        driver: 'sqlite',
        database: p.join(dir.path, 'generated_mixed.sqlite'),
      ),
    );
    addTearDown(source.closeAll);
    await source.statement(
      'CREATE TABLE xfer_generated (id INTEGER PRIMARY KEY, a TEXT, '
      'b TEXT GENERATED ALWAYS AS (lower(a)) VIRTUAL, c INTEGER)',
    );
    await source.table('xfer_generated').insert({'id': 1, 'a': 'ABC', 'c': 99});
    final schema = SchemaBuilder(await target.executor());
    await schema.dropIfExists('xfer_generated');
    addTearDown(() => schema.dropIfExists('xfer_generated'));
    await target.statement(ddl);
    final report = await DatabaseTransfer(
      source: source,
      target: target,
      migrations: const [],
      migrate: false,
      tables: const {'xfer_generated'},
    ).run();
    expect(report.rows, {'xfer_generated': 1});
    expect(report.notes, [
      'xfer_generated: c generated in the target; not copied',
    ]);
    final row = await target.table('xfer_generated').sole();
    expect([row['a'], row['b'], row['c']], ['ABC', 'abc', 3]);
  }

  test('generated columns: the target computes its own (sqlite)', () async {
    final target = manager(
      ConnectionConfig(
        driver: 'sqlite',
        database: p.join(dir.path, 'generated_mixed_target.sqlite'),
      ),
    );
    addTearDown(target.closeAll);
    await transferGenerated(
      target,
      'CREATE TABLE xfer_generated (id INTEGER PRIMARY KEY, a TEXT, b TEXT, '
      'c INTEGER GENERATED ALWAYS AS (length(a)) STORED)',
    );
  });

  final pgUrl = Platform.environment['DARAVEL_TEST_PG'];
  test(
    'sqlite to PostgreSQL (sequences continue, booleans converted)',
    () async {
      final target = manager(fromUrl(pgUrl!));
      addTearDown(() async {
        await reset(target);
        await target.closeAll();
      });
      await reset(target);
      await transferInto(target);
      // The keys deferred for the copy are back to how migrations made them.
      final keys = await (await target.executor()).select(
        'SELECT constraint_name, is_deferrable '
        'FROM information_schema.table_constraints '
        "WHERE constraint_type = 'FOREIGN KEY' "
        "AND table_name IN ('xfer_posts', 'xfer_categories')",
      );
      expect(keys, hasLength(2));
      expect({for (final k in keys) k['is_deferrable']}, {'NO'});
    },
    skip: pgUrl == null || pgUrl.isEmpty ? 'DARAVEL_TEST_PG not set' : false,
  );

  test('PostgreSQL identity sequences continue from their own start and '
      'step: after the copied ids, at the start on an empty table, '
      'downwards on a descending one', () async {
    final target = manager(fromUrl(pgUrl!));
    addTearDown(target.closeAll);
    final source = manager(
      ConnectionConfig(
        driver: 'sqlite',
        database: p.join(dir.path, 'identity_source.sqlite'),
      ),
    );
    addTearDown(source.closeAll);
    const names = {'xfer_ident_full', 'xfer_ident_empty', 'xfer_ident_down'};
    for (final name in names) {
      await source.statement(
        'CREATE TABLE $name (id INTEGER PRIMARY KEY, a TEXT)',
      );
    }
    await source.table('xfer_ident_full').insert({'id': 1000, 'a': 'x'});
    await source.table('xfer_ident_full').insert({'id': 1004, 'a': 'y'});
    await source.table('xfer_ident_down').insert({'id': -5, 'a': 'x'});
    await source.table('xfer_ident_down').insert({'id': -2, 'a': 'y'});
    final schema = SchemaBuilder(await target.executor());
    for (final name in names) {
      await schema.dropIfExists(name);
    }
    addTearDown(() async {
      for (final name in names) {
        await schema.dropIfExists(name);
      }
    });
    for (final name in ['xfer_ident_full', 'xfer_ident_empty']) {
      await target.statement(
        'CREATE TABLE $name (id bigint GENERATED BY DEFAULT AS IDENTITY '
        '(START WITH 1000 MINVALUE 1000) PRIMARY KEY, a text)',
      );
    }
    await target.statement(
      'CREATE TABLE xfer_ident_down (id bigint GENERATED BY DEFAULT AS '
      'IDENTITY (START WITH -1 INCREMENT BY -1 MAXVALUE -1) PRIMARY KEY, '
      'a text)',
    );
    await DatabaseTransfer(
      source: source,
      target: target,
      migrations: const [],
      migrate: false,
      tables: names,
    ).run();
    Future<Object?> next(String table) async {
      await target.table(table).insert({'a': 'new'});
      return (await target.table(table).where('a', 'new').sole())['id'];
    }

    expect(await next('xfer_ident_full'), 1005);
    expect(await next('xfer_ident_empty'), 1000);
    expect(await next('xfer_ident_down'), -6);
  }, skip: pgUrl == null || pgUrl.isEmpty ? 'DARAVEL_TEST_PG not set' : false);

  test('PostgreSQL identities start at seqstart when all ids precede '
      'the sequence range', () async {
    final target = manager(fromUrl(pgUrl!));
    addTearDown(target.closeAll);
    final source = manager(
      ConnectionConfig(
        driver: 'sqlite',
        database: p.join(dir.path, 'identity_bounds.sqlite'),
      ),
    );
    addTearDown(source.closeAll);
    final schema = SchemaBuilder(await target.executor());
    for (final (name, options, id, start) in [
      ('xfer_below_min', 'MINVALUE 1000 START WITH 1010', 999, 1010),
      ('xfer_above_max', 'INCREMENT BY -1 MAXVALUE -1 START WITH -10', 0, -10),
    ]) {
      await source.statement(
        'CREATE TABLE $name (id INTEGER PRIMARY KEY, a TEXT)',
      );
      await source.table(name).insert({'id': id, 'a': 'copied'});
      await schema.dropIfExists(name);
      addTearDown(() => schema.dropIfExists(name));
      await target.statement(
        'CREATE TABLE $name (id bigint GENERATED BY DEFAULT AS IDENTITY '
        '($options) PRIMARY KEY, a text)',
      );
      await DatabaseTransfer(
        source: source,
        target: target,
        migrations: const [],
        migrate: false,
        tables: {name},
      ).run();
      await target.table(name).insert({'a': 'new'});
      expect((await target.table(name).where('a', 'new').sole())['id'], start);
    }
  }, skip: pgUrl == null || pgUrl.isEmpty ? 'DARAVEL_TEST_PG not set' : false);

  test('a transfer that fails on a later table leaves the PostgreSQL '
      'sequences of the earlier ones as they were', () async {
    final target = manager(fromUrl(pgUrl!));
    addTearDown(target.closeAll);
    final source = manager(
      ConnectionConfig(
        driver: 'sqlite',
        database: p.join(dir.path, 'sequence_rollback.sqlite'),
      ),
    );
    addTearDown(source.closeAll);
    final schema = SchemaBuilder(await target.executor());
    // Sorted by name: the first is reset, then the second fails (its id is
    // beyond its MAXVALUE).
    for (final (name, options, id) in [
      ('xfer_seq_a', 'MINVALUE 1000 START WITH 1000', 999),
      ('xfer_seq_b', 'MAXVALUE 10', 11),
    ]) {
      await source.statement(
        'CREATE TABLE $name (id INTEGER PRIMARY KEY, a TEXT)',
      );
      await source.table(name).insert({'id': id, 'a': 'copied'});
      await schema.dropIfExists(name);
      addTearDown(() => schema.dropIfExists(name));
      await target.statement(
        'CREATE TABLE $name (id bigint GENERATED BY DEFAULT AS IDENTITY '
        '($options) PRIMARY KEY, a text)',
      );
    }
    // Takes 1000 from the sequence: the next one is 1001.
    await target.table('xfer_seq_a').insert({'a': 'kept'});
    await expectLater(
      DatabaseTransfer(
        source: source,
        target: target,
        migrations: const [],
        migrate: false,
        truncate: true,
        tables: {'xfer_seq_a', 'xfer_seq_b'},
      ).run(),
      throwsA(anything),
    );
    expect(await target.table('xfer_seq_a').pluck('id'), [1000]);
    // setval would have stayed at the start (1000) after the rollback.
    await target.table('xfer_seq_a').insert({'a': 'new'});
    expect(
      (await target.table('xfer_seq_a').where('a', 'new').sole())['id'],
      1001,
    );
  }, skip: pgUrl == null || pgUrl.isEmpty ? 'DARAVEL_TEST_PG not set' : false);

  test('a role that may write a PostgreSQL table and set its sequence, but '
      'owns neither, cannot transfer into it: nothing is copied', () async {
    final config = fromUrl(pgUrl!);
    final target = manager(config);
    addTearDown(target.closeAll);
    final source = manager(
      ConnectionConfig(
        driver: 'sqlite',
        database: p.join(dir.path, 'sequence_owner.sqlite'),
      ),
    );
    addTearDown(source.closeAll);
    await source.statement(
      'CREATE TABLE xfer_owned (id INTEGER PRIMARY KEY, a TEXT)',
    );
    await source.table('xfer_owned').insert({'id': 7, 'a': 'copied'});
    await target.statement('DROP TABLE IF EXISTS xfer_owned');
    await target.statement(
      'CREATE TABLE xfer_owned (id bigserial PRIMARY KEY, a text)',
    );
    addTearDown(() => target.statement('DROP TABLE IF EXISTS xfer_owned'));
    final role = 'xfer_role_$pid';
    await target.statement("CREATE ROLE $role LOGIN PASSWORD 'secret'");
    addTearDown(() async {
      await target.statement('DROP OWNED BY $role');
      await target.statement('DROP ROLE IF EXISTS $role');
    });
    await target.statement(
      'GRANT SELECT, INSERT, UPDATE, DELETE ON xfer_owned TO $role',
    );
    await target.statement(
      'GRANT USAGE, SELECT, UPDATE ON SEQUENCE xfer_owned_id_seq TO $role',
    );
    final limited = manager(
      ConnectionConfig(
        driver: config.driver,
        database: config.database,
        host: config.host,
        port: config.port,
        username: role,
        password: 'secret',
      ),
    );
    addTearDown(limited.closeAll);
    // What the grants are for: the application's own inserts, and setval.
    await limited.table('xfer_owned').insert({'a': 'own'});
    await limited.select("SELECT setval('xfer_owned_id_seq', 5)");
    await limited.table('xfer_owned').delete();
    await expectLater(
      DatabaseTransfer(
        source: source,
        target: limited,
        migrations: const [],
        migrate: false,
        tables: {'xfer_owned'},
      ).run(),
      throwsA(
        predicate<Object>(
          (e) => '$e'.contains('must be owner of sequence xfer_owned_id_seq'),
          'names the sequence',
        ),
      ),
    );
    expect(await target.table('xfer_owned').count(), 0);
    // The table's owner owns the sequence of a serial column with it.
    await target.statement('ALTER TABLE xfer_owned OWNER TO $role');
    await DatabaseTransfer(
      source: source,
      target: limited,
      migrations: const [],
      migrate: false,
      tables: {'xfer_owned'},
    ).run();
    await limited.table('xfer_owned').insert({'a': 'next'});
    expect(await target.table('xfer_owned').orderBy('id').pluck('id'), [7, 8]);
  }, skip: pgUrl == null || pgUrl.isEmpty ? 'DARAVEL_TEST_PG not set' : false);

  test('a failed transfer keeps the numbers that a PostgreSQL identity '
      'column the source does not have took for its rows', () async {
    final target = manager(fromUrl(pgUrl!));
    addTearDown(target.closeAll);
    final source = manager(
      ConnectionConfig(
        driver: 'sqlite',
        database: p.join(dir.path, 'sequence_used.sqlite'),
      ),
    );
    addTearDown(source.closeAll);
    for (final (name, options, id) in [
      ('xfer_used_a', '', 1),
      ('xfer_used_b', '(MAXVALUE 10)', 11),
    ]) {
      await source.statement('CREATE TABLE $name (id INTEGER PRIMARY KEY)');
      await source.table(name).insert({'id': id});
      await target.statement('DROP TABLE IF EXISTS $name');
      addTearDown(() => target.statement('DROP TABLE IF EXISTS $name'));
      await target.statement(
        'CREATE TABLE $name (id bigint GENERATED BY DEFAULT AS IDENTITY '
        '$options PRIMARY KEY)',
      );
    }
    await target.statement(
      'ALTER TABLE xfer_used_a DROP CONSTRAINT xfer_used_a_pkey',
    );
    await target.statement('ALTER TABLE xfer_used_a ALTER id DROP IDENTITY');
    await target.statement(
      'ALTER TABLE xfer_used_a ADD number bigint GENERATED BY DEFAULT AS '
      'IDENTITY',
    );
    await expectLater(
      DatabaseTransfer(
        source: source,
        target: target,
        migrations: const [],
        migrate: false,
        tables: {'xfer_used_a', 'xfer_used_b'},
      ).run(),
      throwsA(isA<StateError>()),
    );
    expect(await target.table('xfer_used_a').count(), 0);
    await target.table('xfer_used_a').insert({'id': 1});
    expect(await target.table('xfer_used_a').pluck('number'), [2]);
  }, skip: pgUrl == null || pgUrl.isEmpty ? 'DARAVEL_TEST_PG not set' : false);

  test('generated columns: the target computes its own (PostgreSQL)', () async {
    final target = manager(fromUrl(pgUrl!));
    addTearDown(target.closeAll);
    await transferGenerated(
      target,
      'create table xfer_generated (id bigint primary key, a text, b text, '
      'c integer generated always as (length(a)) stored)',
    );
  }, skip: pgUrl == null || pgUrl.isEmpty ? 'DARAVEL_TEST_PG not set' : false);

  final myUrl = Platform.environment['DARAVEL_TEST_MYSQL'];
  test(
    'sqlite to MySQL/MariaDB',
    () async {
      final target = manager(fromUrl(myUrl!));
      addTearDown(() async {
        await reset(target);
        await target.closeAll();
      });
      await reset(target);
      await transferInto(target);
    },
    skip: myUrl == null || myUrl.isEmpty ? 'DARAVEL_TEST_MYSQL not set' : false,
  );

  test(
    'a transfer that fails leaves foreign key checks on (MySQL/MariaDB)',
    () async {
      final source = manager(
        const ConnectionConfig(driver: 'sqlite', database: ':memory:'),
      );
      addTearDown(source.closeAll);
      for (final sql in [
        'create table xfer_p (id integer primary key)',
        'create table xfer_c (id integer primary key, p_id integer, a text)',
        'insert into xfer_p values (1)',
        'insert into xfer_c values (1, 1, null)',
      ]) {
        await source.statement(sql);
      }
      final target = manager(fromUrl('$myUrl?pool=1'));
      Future<void> drop() async {
        await target.statement('drop table if exists xfer_c');
        await target.statement('drop table if exists xfer_p');
      }

      addTearDown(() async {
        await drop();
        await target.closeAll();
      });
      await drop();
      await target.statement(
        'create table xfer_p (id int primary key) engine=InnoDB',
      );
      await target.statement(
        'create table xfer_c (id int primary key, p_id int, '
        'a varchar(9) not null, constraint xfer_fk foreign key (p_id) '
        'references xfer_p (id)) engine=InnoDB',
      );
      Future<void> transfer() => expectLater(
        DatabaseTransfer(
          source: source,
          target: target,
          migrations: const [],
          migrate: false,
        ).run(),
        throwsA(isA<QueryException>()),
      );
      Future<void> refusesOrphans() => expectLater(
        target.table('xfer_c').insert({'id': 5, 'p_id': 99, 'a': 'x'}),
        throwsA(isA<QueryException>()),
      );

      await transfer();
      await refusesOrphans();
      // A caller that goes on in a transaction of its own.
      await target.transaction(() async {
        await transfer();
        await refusesOrphans();
      });
    },
    skip: myUrl == null || myUrl.isEmpty ? 'DARAVEL_TEST_MYSQL not set' : false,
  );

  test(
    'generated columns: the target computes its own (MySQL/MariaDB)',
    () async {
      final target = manager(fromUrl(myUrl!));
      addTearDown(target.closeAll);
      await transferGenerated(
        target,
        'create table xfer_generated (id bigint primary key, a varchar(20), '
        'b varchar(20), c int generated always as (char_length(a)) stored)',
      );
    },
    skip: myUrl == null || myUrl.isEmpty ? 'DARAVEL_TEST_MYSQL not set' : false,
  );

  test('a dry run counts the source and changes nothing', () async {
    final source = await seededSource(p.join(dir.path, 'source.sqlite'));
    addTearDown(source.closeAll);
    final target = manager(
      ConnectionConfig(
        driver: 'sqlite',
        database: p.join(dir.path, 'target.sqlite'),
      ),
    );
    addTearDown(target.closeAll);
    final report = await DatabaseTransfer(
      source: source,
      target: target,
      migrations: migrations,
    ).run(dryRun: true);
    expect(report.rows, {
      'xfer_categories': 3,
      'xfer_posts': 2,
      'xfer_users': 3,
    });
    expect(await SchemaBuilder(await target.executor()).getTables(), isEmpty);
  });

  test(
    'the command copies between the configured database and a URL',
    () async {
      final sourcePath = p.join(dir.path, 'app.sqlite');
      final seeded = await seededSource(sourcePath);
      await seeded.closeAll();
      final targetPath = p.join(dir.path, 'copy.sqlite');
      Application createApp() => Application.configure(basePath: dir.path)
          .withEnv({
            'APP_ENV': 'local',
            'DB_CONNECTION': 'sqlite',
            'DB_DATABASE': sourcePath,
          })
          .withMigrations(migrations)
          .create();
      final code = await DartisanRunner(createApp)
          .run(['db:transfer', '--from=sqlite', '--to=sqlite:$targetPath']);
      expect(code, 0);
      final copy = manager(
        ConnectionConfig(driver: 'sqlite', database: targetPath),
      );
      addTearDown(copy.closeAll);
      expect(await copy.table('xfer_posts').count(), 2);
    },
  );
}
