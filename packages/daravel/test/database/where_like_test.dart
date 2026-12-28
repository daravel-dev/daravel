import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

final class LikePerson extends Model {
  static final ModelDefinition<LikePerson> definition =
      ModelDefinition<LikePerson>(
        table: 'like_people',
        factory: LikePerson.new,
        guarded: [],
        timestamps: false,
      );
  @override
  ModelDefinition<LikePerson> get modelDefinition => LikePerson.definition;
}

void main() {
  forEachDatabase(whereLikeTests);

  final pg = Platform.environment['DARAVEL_TEST_PG'];
  if (pg != null && pg.isNotEmpty) {
    group('pgsql, a libc database whose LC_CTYPE is C (#765)', () {
      cCollationTests(pg);
    }, tags: 'integration');
  }

  group('grammar snapshots (#740)', () {
    late DatabaseManager db;
    final opened = <DatabaseManager>[];

    DatabaseManager manager(String defaultConnection) {
      final manager = DatabaseManager(
        DatabaseConfig(
          defaultConnection: defaultConnection,
          connections: const {
            'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
            'pgsql': ConnectionConfig(driver: 'pgsql', database: 'x'),
            'mysql': ConnectionConfig(driver: 'mysql', database: 'x'),
            'mariadb': ConnectionConfig(driver: 'mariadb', database: 'x'),
          },
        ),
      );
      opened.add(manager);
      return manager;
    }

    setUp(() => db = manager('sqlite'));
    tearDown(() async {
      for (final manager in opened) {
        await manager.closeAll();
      }
      opened.clear();
    });

    QueryBuilder all(String connection, {required bool caseSensitive}) => db
        .table('users', connection: connection)
        .whereLike('name', 'A%', caseSensitive: caseSensitive)
        .orWhereLike('name', 'B_', caseSensitive: caseSensitive)
        .whereNotLike('name', 'C*', caseSensitive: caseSensitive)
        .orWhereNotLike('name', 'D?', caseSensitive: caseSensitive);

    test('case-sensitive: GLOB on SQLite, LIKE BINARY on MySQL and '
        'MariaDB, LIKE on PostgreSQL, as Laravel 12 compiles it', () {
      expect(
        all('sqlite', caseSensitive: true).toSql(),
        'SELECT * FROM "users" WHERE "name" GLOB ? OR "name" GLOB ? '
        'AND "name" NOT GLOB ? OR "name" NOT GLOB ?',
      );
      expect(all('sqlite', caseSensitive: true).getBindings(), [
        'A*',
        'B?',
        'C[*]',
        'D[?]',
      ]);
      for (final connection in ['mysql', 'mariadb']) {
        expect(
          all(connection, caseSensitive: true).toSql(),
          'SELECT * FROM `users` WHERE `name` LIKE BINARY ? '
          'OR `name` LIKE BINARY ? AND `name` NOT LIKE BINARY ? '
          'OR `name` NOT LIKE BINARY ?',
          reason: connection,
        );
        expect(all(connection, caseSensitive: true).getBindings(), [
          'A%',
          'B_',
          'C*',
          'D?',
        ], reason: connection);
      }
      expect(
        all('pgsql', caseSensitive: true).toSql(),
        r'SELECT * FROM "users" WHERE "name"::text LIKE $1 '
        r'OR "name"::text LIKE $2 AND "name"::text NOT LIKE $3 '
        r'OR "name"::text NOT LIKE $4',
      );
      expect(all('pgsql', caseSensitive: true).getBindings(), [
        'A%',
        'B_',
        'C*',
        'D?',
      ]);
    });

    test('case-insensitive: LIKE with the pattern as given on SQLite, as '
        'Laravel 12 and 13 compile it; LOWER(column) LIKE LOWER(?) on '
        'PostgreSQL (#765); LOWER(column) LIKE a lower-case pattern on '
        'MySQL and MariaDB, as before (#755)', () {
      expect(
        all('sqlite', caseSensitive: false).toSql(),
        'SELECT * FROM "users" WHERE "name" LIKE ? '
        'OR "name" LIKE ? AND "name" NOT LIKE ? '
        'OR "name" NOT LIKE ?',
      );
      expect(all('sqlite', caseSensitive: false).getBindings(), [
        'A%',
        'B_',
        'C*',
        'D?',
      ]);
      for (final connection in ['mysql', 'mariadb']) {
        expect(
          all(connection, caseSensitive: false).toSql(),
          'SELECT * FROM `users` WHERE LOWER(`name`) LIKE ? '
          'OR LOWER(`name`) LIKE ? AND LOWER(`name`) NOT LIKE ? '
          'OR LOWER(`name`) NOT LIKE ?',
          reason: connection,
        );
      }
      // The pattern is lowered by the same LOWER() as the column, under
      // the same collation, so a value always matches itself (#765).
      expect(
        all('pgsql', caseSensitive: false).toSql(),
        r'SELECT * FROM "users" WHERE LOWER("name"::text) LIKE LOWER($1) '
        r'OR LOWER("name"::text) LIKE LOWER($2) '
        r'AND LOWER("name"::text) NOT LIKE LOWER($3) '
        r'OR LOWER("name"::text) NOT LIKE LOWER($4)',
      );
      expect(all('pgsql', caseSensitive: false).getBindings(), [
        'A%',
        'B_',
        'C*',
        'D?',
      ]);
      for (final connection in ['mysql', 'mariadb']) {
        expect(all(connection, caseSensitive: false).getBindings(), [
          'a%',
          'b_',
          'c*',
          'd?',
        ], reason: connection);
      }
    });

    test('case-insensitive on SQLite keeps a JSON path selector and a '
        'qualified column as written (#755)', () {
      expect(
        db.table('users').whereLike('meta->name', 'É%').toSql(),
        'SELECT * FROM "users" WHERE '
        "json_extract(\"meta\", '\$.\"name\"') LIKE ?",
      );
      expect(
        db.table('users').whereNotLike('users.name', 'É%').toSql(),
        'SELECT * FROM "users" WHERE "users"."name" NOT LIKE ?',
      );
      expect(db.table('users').whereLike('meta->name', 'É%').getBindings(), [
        'É%',
      ]);
    });

    test('case-insensitive on PostgreSQL lowers a JSON path selector and '
        'a qualified column, and binds the pattern as given (#765)', () {
      final pg = manager('pgsql');
      expect(
        pg.table('users').whereLike('meta->name', 'É%').toSql(),
        'SELECT * FROM "users" WHERE '
        "LOWER(\"meta\"->>'name') LIKE LOWER(\$1)",
      );
      expect(pg.table('users').whereLike('meta->name', 'É%').getBindings(), [
        'É%',
      ]);
      expect(
        pg
            .table('users')
            .where('id', 1)
            .whereNotLike('users.name', 'É%')
            .toSql(),
        r'SELECT * FROM "users" WHERE "id" = $1 AND '
        r'LOWER("users"."name"::text) NOT LIKE LOWER($2)',
      );
    });

    test('the SQLite GLOB pattern is converted as Laravel\'s '
        'prepareWhereLikeBinding converts it: a backslash and [ are kept', () {
      List<Object?> binding(String pattern) => db
          .table('users')
          .whereLike('name', pattern, caseSensitive: true)
          .getBindings();
      expect(binding('*?%_'), ['[*][?]*?']);
      expect(binding('100%'), ['100*']);
      // Laravel does not treat an escape: `\%` becomes `\*`, a backslash
      // then any text, since GLOB has no escape character.
      expect(binding(r'100\%'), [r'100\*']);
      // `[` passes through, so it opens a GLOB character class.
      expect(binding('[ab]%'), ['[ab]*']);
    });

    test('a model query forwards every form to the same code', () {
      ModelQuery<LikePerson> people(String connection) =>
          LikePerson.definition.query(db: manager(connection));
      expect(
        people('sqlite')
            .whereLike('name', 'A%', caseSensitive: true)
            .orWhereLike('name', 'B_', caseSensitive: true)
            .whereNotLike('name', 'C*', caseSensitive: true)
            .orWhereNotLike('name', 'D?', caseSensitive: true)
            .toSql(),
        'SELECT * FROM "like_people" WHERE "name" GLOB ? OR "name" GLOB ? '
        'AND "name" NOT GLOB ? OR "name" NOT GLOB ?',
      );
      expect(
        people('mariadb')
            .whereNotLike('name', 'A%', caseSensitive: true)
            .toSql(),
        'SELECT * FROM `like_people` WHERE `name` NOT LIKE BINARY ?',
      );
      expect(
        people('pgsql').orWhereNotLike('name', 'A%').toSql(),
        r'SELECT * FROM "like_people" '
        r'WHERE LOWER("name"::text) NOT LIKE LOWER($1)',
      );
      expect(
        people('sqlite').orWhereNotLike('name', 'A%').toSql(),
        'SELECT * FROM "like_people" WHERE "name" NOT LIKE ?',
      );
    });

    test('where() still refuses the operators whereLike writes', () {
      for (final operator in [
        'like binary',
        'not like binary',
        'glob',
        'not glob',
      ]) {
        expect(
          () => db.table('users').where('name', operator, 'x'),
          throwsArgumentError,
          reason: operator,
        );
      }
    });
  });
}

/// `whereLike` and its forms against a real database (#740). Also run on
/// MySQL and MariaDB by daravel_mysql/test/orm_matrix_test.dart, whose
/// default collation ignores case.
void whereLikeTests(DatabaseOpener open) {
  late DatabaseManager db;

  setUp(() async {
    db = open();
    final schema = await freshSchema(db, ['like_people']);
    await schema.create('like_people', (t) {
      t.id();
      t.string('name');
    });
    for (final name in [
      'alice',
      'Alice',
      'ALICE',
      'Al*ce',
      'Al?ce',
      'Al%ce',
      'Al_ce',
      'Bob',
    ]) {
      await db.table('like_people').insert({'name': name});
    }
  });
  tearDown(() => db.closeAll());

  Future<List<Object?>> names(QueryBuilder query) async =>
      await query.orderBy('id').pluck('name') as List<Object?>;
  QueryBuilder people() => db.table('like_people');

  test('caseSensitive: true does not match a value that differs only in '
      'letter case', () async {
    expect(await names(people().whereLike('name', 'Alice')), [
      'alice',
      'Alice',
      'ALICE',
    ]);
    expect(
      await names(people().whereLike('name', 'Alice', caseSensitive: true)),
      ['Alice'],
    );
    expect(
      await names(people().whereLike('name', '%ICE', caseSensitive: true)),
      ['ALICE'],
    );
  });

  test('% and _ are wildcards; * and ? match themselves', () async {
    Future<List<Object?>> matching(String pattern) =>
        names(people().whereLike('name', pattern, caseSensitive: true));
    expect(await matching('Al%'), [
      'Alice',
      'Al*ce',
      'Al?ce',
      'Al%ce',
      'Al_ce',
    ]);
    expect(await matching('Al_ce'), [
      'Alice',
      'Al*ce',
      'Al?ce',
      'Al%ce',
      'Al_ce',
    ]);
    expect(await matching('Al*ce'), ['Al*ce']);
    expect(await matching('Al?ce'), ['Al?ce']);
    expect(await matching('*'), <Object?>[]);
  });

  test('whereNotLike, orWhereLike and orWhereNotLike', () async {
    expect(
      await names(people().whereNotLike('name', 'Al%', caseSensitive: true)),
      ['alice', 'ALICE', 'Bob'],
    );
    expect(await names(people().whereNotLike('name', 'al%')), ['Bob']);
    expect(
      await names(
        people()
            .where('name', 'Bob')
            .orWhereLike('name', 'ALICE', caseSensitive: true),
      ),
      ['ALICE', 'Bob'],
    );
    expect(
      await names(
        people()
            .where('name', 'Bob')
            .orWhereNotLike('name', '%l%', caseSensitive: true),
      ),
      ['ALICE', 'Bob'],
    );
  });

  test('a value outside ASCII matches a pattern equal to itself; '
      'SQLite ignores ASCII case only, the LOWER() of the others folds É '
      '(#755)', () async {
    await unicodeTable(
      db,
      foldsOutsideAscii: switch (db.dialectOf()) {
        SqlDialect.sqlite => false,
        // False under a libc locale whose LC_CTYPE is C; DARAVEL_TEST_PG
        // may name such a database (#765).
        SqlDialect.postgres =>
          (await db.select("SELECT LOWER('É') AS l")).single['l'] == 'é',
        _ => true,
      },
    );
  });

  test('a model query matches the same rows', () async {
    Future<List<Object?>> modelNames(ModelQuery<LikePerson> query) async =>
        await query.orderBy('id').pluck('name') as List<Object?>;
    ModelQuery<LikePerson> query() => LikePerson.definition.query(db: db);
    expect(
      await modelNames(query().whereLike('name', 'Alice', caseSensitive: true)),
      ['Alice'],
    );
    expect(
      await modelNames(
        query()
            .whereLike('name', 'Al*ce', caseSensitive: true)
            .orWhereLike('name', 'ALICE', caseSensitive: true),
      ),
      ['ALICE', 'Al*ce'],
    );
    expect(
      await modelNames(
        query()
            .whereNotLike('name', 'A%', caseSensitive: true)
            .orWhereNotLike('name', '%', caseSensitive: true),
      ),
      ['alice', 'Bob'],
    );
  });
}

/// The rows `Élan`, `élan` and `Straße`, matched by the default,
/// case-insensitive `whereLike` (#755). [foldsOutsideAscii] says whether
/// the database folds `É` to `é` there; either way a value matches a
/// pattern equal to itself.
Future<void> unicodeTable(
  DatabaseManager db, {
  required bool foldsOutsideAscii,
}) async {
  final schema = await freshSchema(db, ['like_words']);
  await schema.create('like_words', (t) {
    t.id();
    t.string('v');
  });
  for (final v in ['Élan', 'élan', 'Straße']) {
    await db.table('like_words').insert({'v': v});
  }
  Future<List<Object?>> words(String pattern, {bool not = false}) async =>
      await (not
                  ? db.table('like_words').whereNotLike('v', pattern)
                  : db.table('like_words').whereLike('v', pattern))
              .orderBy('id')
              .pluck('v')
          as List<Object?>;

  for (final v in ['Élan', 'élan', 'Straße']) {
    expect(await words(v), contains(v), reason: v);
    expect(await words(v, not: true), isNot(contains(v)), reason: v);
  }
  // ASCII letters ignore case on every database.
  expect(await words('%LAN'), ['Élan', 'élan']);
  expect(await words('straße'), ['Straße']);
  if (foldsOutsideAscii) {
    expect(await words('Élan'), ['Élan', 'élan']);
    expect(await words('élan'), ['Élan', 'élan']);
    expect(await words('Él%'), ['Élan', 'élan']);
    expect(await words('Élan', not: true), ['Straße']);
  } else {
    // A to Z only: É and é are different letters.
    expect(await words('Élan'), ['Élan']);
    expect(await words('élan'), ['élan']);
    expect(await words('Él%'), ['Élan']);
    expect(await words('Élan', not: true), ['élan', 'Straße']);
  }
  await schema.dropIfExists('like_words');
}

/// [unicodeTable] in a database created with the libc provider and
/// `LC_COLLATE` and `LC_CTYPE` `C` next to the one [url] names: a libc
/// `LOWER()` follows `LC_CTYPE`, and folds `A` to `Z` only there (#765).
/// An ICU locale would fold `É` whatever `LC_CTYPE` says. Skipped for a
/// user that may not create a database; CI's may.
void cCollationTests(String url) {
  test('the default whereLike matches a value outside ASCII to itself, '
      'and folds A to Z only', () async {
    final admin = postgresFromUrl(url);
    addTearDown(admin.closeAll);
    final may = await admin.select(
      'SELECT rolcreatedb OR rolsuper AS may FROM pg_roles '
      'WHERE rolname = current_user',
    );
    if (may.single['may'] != true) {
      markTestSkipped('the user may not create a database');
      return;
    }
    final uri = Uri.parse(url);
    final name = '${uri.path.replaceFirst('/', '')}_like_c';
    await admin.unprepared('DROP DATABASE IF EXISTS "$name" WITH (FORCE)');
    // LOCALE_PROVIDER (PostgreSQL 15 and later), so a cluster whose
    // default provider is ICU still gives a libc database.
    final version = await admin.select(
      "SELECT current_setting('server_version_num')::int AS v",
    );
    final libc = (version.single['v'] as int) >= 150000
        ? ' LOCALE_PROVIDER libc'
        : '';
    await admin.unprepared(
      'CREATE DATABASE "$name" TEMPLATE template0$libc '
      "ENCODING 'UTF8' LC_COLLATE 'C' LC_CTYPE 'C'",
    );
    addTearDown(
      () => admin.unprepared('DROP DATABASE IF EXISTS "$name" WITH (FORCE)'),
    );
    final db = postgresFromUrl(uri.replace(path: '/$name').toString());
    try {
      expect(await db.select("SELECT lower('É') AS l"), [
        {'l': 'É'},
      ], reason: 'LOWER() folds A to Z only here');
      await unicodeTable(db, foldsOutsideAscii: false);
    } finally {
      await db.closeAll();
    }
  });
}
