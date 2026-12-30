import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// `unique()` and `index()` of a column that a migration changes. On SQLite,
/// on PostgreSQL when `DARAVEL_TEST_PG` is set, and by the statements for
/// the servers; package:daravel_mysql has a test of its own.
void main() {
  forEachDatabase((open) {
    late DatabaseManager db;
    late SchemaBuilder schema;

    setUp(() async {
      db = open();
      schema = await freshSchema(db, ['change_index_users']);
      await schema.create('change_index_users', (t) {
        t.id();
        t.string('email').nullable();
        t.string('name').nullable();
      });
    });
    tearDown(() async {
      await schema.dropIfExists('change_index_users');
      await db.closeAll();
    });

    Future<void> change(void Function(Blueprint t) define) =>
        schema.table('change_index_users', define);

    Future<List<Object?>> indexes() async => [
      for (final row in await db.select(
        db.dialectOf() == SqlDialect.postgres
            ? 'SELECT indexname AS name FROM pg_indexes '
                  "WHERE tablename = 'change_index_users' "
                  "AND indexname NOT LIKE '%_pkey' ORDER BY 1"
            : "SELECT name FROM sqlite_master WHERE type = 'index' "
                  "AND tbl_name = 'change_index_users' ORDER BY 1",
      ))
        row['name'],
    ];

    test('unique() is enforced from then on', () async {
      await change((t) => t.string('email').unique().change());
      final users = db.table('change_index_users');
      await users.insert({'email': 'a@example.com'});
      await expectLater(
        db.table('change_index_users').insert({'email': 'a@example.com'}),
        throwsA(isA<UniqueConstraintViolationException>()),
      );
    });

    test('unique() and index() make one index each, once', () async {
      for (var i = 0; i < 2; i++) {
        await change((t) {
          t.string('email', length: 100).unique().change();
          t.string('name', length: 100).index().change();
        });
        expect(await indexes(), [
          'change_index_users_email_unique',
          'change_index_users_name_index',
        ]);
      }
    });

    test('a foreign key of the same change may refer to it', () async {
      await schema.dropIfExists('change_index_users');
      await schema.create('change_index_users', (t) {
        t.integer('code');
        t.integer('parent_code').nullable();
      });
      await change((t) {
        t.integer('code').unique().change();
        t.foreign(['parent_code']).references('code').on('change_index_users');
      });
      await db.table('change_index_users').insert({'code': 1});
      await db.table('change_index_users').insert({
        'code': 2,
        'parent_code': 1,
      });
      await expectLater(
        db.table('change_index_users').insert({'code': 3, 'parent_code': 9}),
        throwsA(isA<QueryException>()),
      );
    });

    test('an index of another name on the column serves', () async {
      await change((t) => t.unique(['email'], name: 'own'));
      await change((t) => t.string('email').unique().change());
      expect(await indexes(), ['own']);
      // Not for unique().
      await change((t) => t.index(['name'], name: 'plain'));
      await change((t) => t.string('name').unique().change());
      expect(await indexes(), [
        'change_index_users_name_unique',
        'own',
        'plain',
      ]);
    });

    test('one that covers more does not, and one dropped in the same change '
        'is made again', () async {
      await change((t) => t.unique(['email', 'name'], name: 'both'));
      await change((t) => t.string('email').unique().change());
      expect(await indexes(), ['both', 'change_index_users_email_unique']);
      await change((t) {
        t.dropIndex('change_index_users_email_unique');
        t.string('email').unique().change();
      });
      expect(await indexes(), ['both', 'change_index_users_email_unique']);
    });
  });

  group('the statements of', () {
    for (final dialect in [
      SqlDialect.postgres,
      SqlDialect.mysql,
      SqlDialect.mariadb,
    ]) {
      test('${dialect.name} make a key before what refers to it', () async {
        for (final key in <void Function(Blueprint t)>[
          (t) => t.integer('code').unique().change(),
          (t) => t.integer('code').primary().change(),
          (t) => t.unique(['code']),
        ]) {
          final server = _Server(dialect, there: false);
          await SchemaBuilder(server).table('categories', (t) {
            t.foreign(['parent_code']).references('code').on('categories');
            key(t);
          });
          expect(server.statements, hasLength(greaterThan(1)));
          expect(server.statements.last, contains('FOREIGN KEY'));
        }
      });
    }
    for (final (dialect, quote) in [
      (SqlDialect.postgres, '"'),
      (SqlDialect.mysql, '`'),
      (SqlDialect.mariadb, '`'),
    ]) {
      test('${dialect.name} end with the index, unless it is there', () async {
        for (final there in [false, true]) {
          final server = _Server(dialect, there: there);
          await SchemaBuilder(server).table('users', (t) {
            t.string('email').unique().change();
            t.string('name').index().change();
            t.string('plain').change();
          });
          expect(
            server.statements.where((s) => s.contains(' INDEX ')),
            there
                ? isEmpty
                : [
                    'CREATE UNIQUE INDEX users_email_unique ON users (email)',
                    'CREATE INDEX users_name_index ON users (name)',
                  ].map(
                    (s) => s.replaceAllMapped(
                      RegExp('[a-z_]+'),
                      (name) => '$quote${name[0]}$quote',
                    ),
                  ),
          );
          expect(server.statements.last.contains(' INDEX '), !there);
          expect(server.asked, 2, reason: 'nothing is asked for `plain`');
        }
      });
    }
  });
}

/// A server that keeps the statements it gets, and has every index or none.
final class _Server implements QueryExecutor {
  _Server(this.dialect, {required this.there});

  final bool there;
  final statements = <String>[];
  var asked = 0;

  @override
  final SqlDialect dialect;

  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const [],
  ]) async {
    if (!sql.contains('pg_index') && !sql.contains('.statistics')) {
      return const [];
    }
    asked++;
    return [
      if (there) {'name': 'own'},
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
