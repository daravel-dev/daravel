// `dartisan migrate` on the database of a Laravel application whose tokens
// are there already, made by Sanctum's own migration.
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

void main() {
  late DatabaseManager db;
  late SchemaBuilder schema;
  late List<String> told;
  const table = 'personal_access_tokens';
  const migration = CreatePersonalAccessTokensTable();

  setUp(() async {
    db = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'main',
        connections: {
          'main': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        },
      ),
    );
    schema = SchemaBuilder(await db.executor());
    told = [];
  });
  tearDown(() => db.closeAll());

  /// Sanctum's table; its 2.x made it without [expires].
  Future<void> madeBySanctum(String name, {bool expires = true}) async {
    await schema.create(table, (table) {
      table.id();
      table.morphs('tokenable');
      table.string('name');
      table.string('token', length: 64).unique();
      table.text('abilities').nullable();
      table.timestamp('last_used_at').nullable();
      if (expires) {
        table.timestamp('expires_at').nullable();
      }
      table.timestamps();
    });
    await Migrator(db, const []).install();
    await db.table('migrations').insert({'migration': name, 'batch': 1});
  }

  Future<void> token() => db.table(table).insert({
    'tokenable_type': r'App\Models\User',
    'tokenable_id': 1,
    'name': 'phone',
    'token': 'a' * 64,
  });

  Future<T> listening<T>(Future<T> Function() body) =>
      IOOverrides.runZoned(body, stderr: () => _Told(told));

  Future<List<String>> migrate() => listening(Migrator(db, [migration]).run);
  Future<List<String>> rollback() =>
      listening(Migrator(db, [migration]).rollback);

  test('a table that install:api has made is kept, with its tokens', () async {
    await madeBySanctum('2026_03_01_101500_create_${table}_table');
    await token();

    expect(await migrate(), [migration.name]);

    expect(await db.table(table).count(), 1);
    expect(told, isEmpty);
  });

  test('a migration that is listed twice is looked at once', () async {
    await madeBySanctum(migration.name, expires: false);

    await listening(Migrator(db, const [migration, migration]).run);

    expect(told, hasLength(1));
  });

  test('a table that cannot be looked at stops nothing', () async {
    final migrator = Migrator(db, const [_OutOfReach(), migration]);

    expect(await listening(migrator.run), hasLength(2));

    expect(told.single, allOf(contains('out_of_reach'), contains('no answer')));
  });

  test('a rollback leaves the tokens', () async {
    await migrate();
    await token();

    expect(await rollback(), [migration.name]);

    expect(await db.table(table).count(), 1);
    // A new table of users begins at 1 again, and so would its tokens.
    expect(
      told.single,
      allOf(contains('because it has rows'), contains('users')),
    );
    // The next migrate finds it, and one without rows goes.
    await migrate();
    await db.table(table).delete();
    await rollback();
    expect(await schema.hasTable(table), isFalse);
  });

  test('a rollback leaves the empty table of install:api', () async {
    await madeBySanctum('2026_03_01_101500_create_${table}_table');
    await migrate();

    await rollback();

    expect(await schema.hasTable(table), isTrue);
    expect(told.single, isNot(contains('users')));
  });

  test('a rollback that leaves the tokens for another migration says what '
      'they are too', () async {
    await madeBySanctum('2026_03_01_101500_create_${table}_table');
    await migrate();
    await token();

    await rollback();

    expect(await db.table(table).count(), 1);
    expect(told.single, allOf(contains('is recorded'), contains('users')));
  });

  test('a rollback beside a table of migrations that is not one of Laravel '
      'asks it nothing', () async {
    await migrate();
    await schema.drop('migrations');
    await schema.create('migrations', (table) {
      table.id();
      table.string('version');
    });
    await db.table('migrations').insert({'version': '1'});

    await listening(() => migration.down(schema));

    expect(await schema.hasTable(table), isFalse);
    expect(told, isEmpty);
  });

  for (final (what, name, ran) in [
    ('the name of Daravel', migration.name, <String>[]),
    (
      'another name',
      '2021_03_01_101500_create_${table}_table',
      [migration.name],
    ),
  ]) {
    test('migrate names the column that Sanctum 2 did not make, recorded under '
        '$what', () async {
      await madeBySanctum(name, expires: false);

      expect(await migrate(), ran);

      expect(
        told.single,
        allOf(contains('[$table]'), contains('[expires_at]')),
      );
      // Again at each run, until it is there: with the statement it gives.
      told.clear();
      expect(await migrate(), isEmpty);
      final add = told.single.split('run: ').last;
      for (final statement in add.split('; ')) {
        await (await db.executor()).execute(statement);
      }
      final column = (await schema.getColumns(table))
          .singleWhere((column) => column.name == 'expires_at');
      expect(column.nullable, isTrue);
      told.clear();
      await migrate();
      expect(told, isEmpty);
    });
  }
}

/// A migration whose table is on a server that does not answer.
final class _OutOfReach extends Migration implements KeepsTables {
  const _OutOfReach();

  @override
  String get name => '2026_01_01_000000_out_of_reach';

  @override
  Future<void> up(SchemaBuilder schema) async {}

  @override
  Future<void> down(SchemaBuilder schema) async {}

  @override
  Future<List<String>> lacking(SchemaBuilder schema) =>
      throw StateError('no answer');
}

/// A standard error that keeps its lines.
final class _Told implements Stdout {
  _Told(this.lines);

  final List<String> lines;

  @override
  void writeln([Object? object = '']) => lines.add('$object');

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
