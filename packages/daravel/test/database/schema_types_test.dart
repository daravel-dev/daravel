import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// The column types a migration makes where Laravel's are other than a
/// guess would say: `float()` is a double, `date()->useCurrent()` a day, and
/// `uuid()` MariaDB's own type. Also run on MySQL and MariaDB
/// (`daravel_mysql/test/orm_matrix_test.dart`).
void schemaTypeTests(DatabaseOpener open) {
  late DatabaseManager db;
  late SchemaBuilder schema;

  setUp(() async {
    db = open();
    addTearDown(db.closeAll);
    schema = await freshSchema(db, ['sy_types']);
    addTearDown(() => schema.dropIfExists('sy_types'));
  });

  test('float() keeps a double', () async {
    await schema.create('sy_types', (t) {
      t.integer('id').primary();
      t.float('ratio');
    });
    const values = [0.1, 123456789.125, -2.5];
    for (final (id, value) in values.indexed) {
      await db.table('sy_types').insert({'id': id, 'ratio': value});
    }
    expect(await db.table('sy_types').orderBy('id').pluck('ratio'), values);
  });

  test('useCurrent() of a date column is the day', () async {
    Future<Object?> today() async =>
        (await db.select('SELECT CURRENT_DATE AS today')).single['today'];
    await schema.create('sy_types', (t) {
      t.integer('id').primary();
      t.date('day').useCurrent();
      t.string('note').nullable();
    });
    final before = await today();
    await db.table('sy_types').insert({'id': 1});
    // SQLite makes the table anew for this, with the default it reads back.
    await schema.table('sy_types', (t) => t.text('note').nullable().change());
    await db.table('sy_types').insert({'id': 2});
    final days = await db.table('sy_types').pluck('day');
    expect(days, everyElement(isIn([before, await today()])));
    expect(days, hasLength(2));
  });

  test('the tables of the cache hold an end after 19 January 2038', () async {
    const tables = ['cache', 'cache_locks'];
    final schema = await freshSchema(db, tables);
    await const CreateCacheTable().up(schema);
    addTearDown(() => const CreateCacheTable().down(schema));
    const later = 0x80000000;
    await db.table('cache').insert({
      'key': 'k',
      'value': '1',
      'expiration': later,
    });
    await db.table('cache_locks').insert({
      'key': 'k',
      'owner': 'o',
      'expiration': later,
    });
    for (final table in tables) {
      expect(await db.table(table).value<Object?>('expiration'), later);
    }
  });
}

/// A MariaDB server of [version] that only keeps the statements it gets.
final class _MariaDb implements QueryExecutor {
  _MariaDb(this.version);

  final String version;
  final statements = <String>[];
  var asked = 0;

  @override
  SqlDialect get dialect => SqlDialect.mariadb;

  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const [],
  ]) async {
    expect(sql, 'SELECT VERSION() AS v');
    asked++;
    return [
      {'v': version},
    ];
  }

  @override
  Future<int> execute(String sql, [List<Object?> bindings = const []]) async {
    statements.add(sql);
    return 0;
  }

  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const [],
  ]) => throw UnimplementedError();
}

void main() {
  forEachDatabase(schemaTypeTests);

  group('the type of each database', () {
    Blueprint table() => Blueprint('t')
      ..float('a')
      ..float('b', precision: 24)
      ..float('c', precision: null)
      ..date('d').useCurrent();

    test('PostgreSQL', () {
      expect(
        const PostgresSchemaGrammar().compileCreate(table()).single,
        'CREATE TABLE "t" ('
        '"a" FLOAT(53) NOT NULL, '
        '"b" FLOAT(24) NOT NULL, '
        '"c" FLOAT NOT NULL, '
        '"d" DATE NOT NULL DEFAULT CURRENT_DATE)',
      );
    });

    test('MySQL and MariaDB', () {
      for (final grammar in const [
        MySqlSchemaGrammar(),
        MySqlSchemaGrammar(SqlDialect.mariadb),
      ]) {
        expect(
          grammar.compileCreate(table()).single,
          startsWith(
            'CREATE TABLE `t` ('
            '`a` FLOAT(53) NOT NULL, '
            '`b` FLOAT(24) NOT NULL, '
            '`c` FLOAT NOT NULL, '
            '`d` DATE NOT NULL DEFAULT (CURDATE()))',
          ),
        );
      }
    });

    test('SQLite', () {
      expect(
        const SqliteSchemaGrammar().compileCreate(table()).single,
        'CREATE TABLE "t" ('
        '"a" FLOAT NOT NULL, '
        '"b" FLOAT NOT NULL, '
        '"c" FLOAT NOT NULL, '
        '"d" DATE NOT NULL DEFAULT CURRENT_DATE)',
      );
    });
  });

  group('uuid() on MariaDB', () {
    for (final (version, type) in const [
      ('11.8.3-MariaDB-ubu2404', 'UUID'),
      ('10.7.0-MariaDB', 'UUID'),
      ('5.5.5-10.11.6-MariaDB-log', 'UUID'),
      ('10.6.22-MariaDB', 'CHAR(36)'),
      ('5.5.68-MariaDB', 'CHAR(36)'),
      ('unknown', 'CHAR(36)'),
    ]) {
      test('$version: $type', () async {
        final server = _MariaDb(version);
        final schema = SchemaBuilder(server);
        await schema.create('posts', (t) {
          t.uuid('id').primary();
          t.foreignUuid('user_id').nullable();
        });
        expect(server.statements.first, contains('`id` $type NOT NULL'));
        expect(server.statements.first, contains('`user_id` $type NULL'));
        await schema.table('posts', (t) {
          t.uuid('batch').nullable();
          t.uuid('user_id').change();
        });
        expect(
          server.statements.skip(1).join('; '),
          allOf(
            contains('`batch` $type NULL'),
            contains('`user_id` $type NOT'),
          ),
        );
        expect(server.asked, 1, reason: 'the version is asked for once');
      });
    }

    test('a table without one asks for no version', () async {
      final server = _MariaDb('11.8.3-MariaDB');
      await SchemaBuilder(server).create('posts', (t) {
        t.id();
        t.string('uuid');
      });
      expect(server.asked, 0);
      expect(server.statements.single, contains('`uuid` VARCHAR(255)'));
    });
  });
}
