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
        r'SELECT * FROM "users" WHERE "name" LIKE $1 OR "name" LIKE $2 '
        r'AND "name" NOT LIKE $3 OR "name" NOT LIKE $4',
      );
      expect(all('pgsql', caseSensitive: true).getBindings(), [
        'A%',
        'B_',
        'C*',
        'D?',
      ]);
    });

    test('case-insensitive: LIKE with the pattern as given on SQLite, as '
        'Laravel 12 and 13 compile it; LOWER(column) LIKE a lower-case '
        'pattern elsewhere, as before (#755)', () {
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
      expect(
        all('pgsql', caseSensitive: false).toSql(),
        r'SELECT * FROM "users" WHERE LOWER("name") LIKE $1 '
        r'OR LOWER("name") LIKE $2 AND LOWER("name") NOT LIKE $3 '
        r'OR LOWER("name") NOT LIKE $4',
      );
      for (final connection in ['pgsql', 'mysql', 'mariadb']) {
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
        r'SELECT * FROM "like_people" WHERE LOWER("name") NOT LIKE $1',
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
    final sqlite = db.dialectOf() == SqlDialect.sqlite;

    for (final v in ['Élan', 'élan', 'Straße']) {
      expect(await words(v), contains(v), reason: v);
      expect(await words(v, not: true), isNot(contains(v)), reason: v);
    }
    // ASCII letters ignore case on every database.
    expect(await words('%LAN'), ['Élan', 'élan']);
    expect(await words('straße'), ['Straße']);
    if (sqlite) {
      // SQLite's LIKE folds A to Z only: É and é are different letters.
      expect(await words('Élan'), ['Élan']);
      expect(await words('élan'), ['élan']);
      expect(await words('Él%'), ['Élan']);
      expect(await words('Élan', not: true), ['élan', 'Straße']);
    } else {
      expect(await words('Élan'), ['Élan', 'élan']);
      expect(await words('élan'), ['Élan', 'élan']);
      expect(await words('Él%'), ['Élan', 'élan']);
      expect(await words('Élan', not: true), ['Straße']);
    }
    await schema.dropIfExists('like_words');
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
