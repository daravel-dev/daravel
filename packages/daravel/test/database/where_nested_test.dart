import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final class Post extends Model {
  static final ModelDefinition<Post> definition = ModelDefinition<Post>(
    table: 'posts',
    factory: Post.new,
  );

  @override
  ModelDefinition<Post> get modelDefinition => Post.definition;
}

/// `whereNested(callback, [boolean])` (#672), Laravel's
/// `Query\Builder::whereNested(Closure $callback, $boolean = 'and')`: the
/// group `where(closure)` builds, with a typed callback parameter so
/// `(q) => ...` infers under strict-inference.
void main() {
  late DatabaseManager db;

  setUp(() async {
    db = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'sqlite',
        connections: {
          'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        },
      ),
    );
    await db.statement(
      'CREATE TABLE posts ("id" INTEGER PRIMARY KEY AUTOINCREMENT, '
      '"title" TEXT, "published" INTEGER, "scheduled_at" TEXT)',
    );
    await db.table('posts').insert([
      {'title': 'a', 'published': 0, 'scheduled_at': null},
      {'title': 'b', 'published': 0, 'scheduled_at': '2026-01-01'},
      {'title': 'c', 'published': 0, 'scheduled_at': '2027-01-01'},
      {'title': 'd', 'published': 1, 'scheduled_at': null},
    ]);
  });

  tearDown(() => db.closeAll());

  QueryBuilder scheduled(QueryBuilder q) =>
      q.whereNull('scheduled_at').orWhere('scheduled_at', '<=', '2026-06-01');

  void sameQuery(QueryBuilder actual, QueryBuilder expected, [String? why]) {
    expect(actual.toSql(), expected.toSql(), reason: why);
    expect(actual.getBindings(), expected.getBindings(), reason: why);
  }

  group('QueryBuilder.whereNested', () {
    test('builds the SQL and bindings of where(closure)', () async {
      final nested = db
          .table('posts')
          .where('published', 0)
          .whereNested((q) => scheduled(q));
      final closure = db
          .table('posts')
          .where('published', 0)
          .where((QueryBuilder q) => scheduled(q));
      sameQuery(nested, closure);
      expect(
        nested.toSql(),
        'SELECT * FROM "posts" WHERE "published" = ? AND '
        '("scheduled_at" IS NULL OR "scheduled_at" <= ?)',
      );
      expect(nested.getBindings(), [0, '2026-06-01']);
      expect(await nested.pluck('title'), ['a', 'b']);
    });

    test("with 'or' builds the SQL and bindings of orWhere(closure)", () {
      for (final boolean in ['or', 'OR']) {
        final nested = db
            .table('posts')
            .where('published', 1)
            .whereNested((q) => scheduled(q), boolean);
        final closure = db
            .table('posts')
            .where('published', 1)
            .orWhere((QueryBuilder q) => scheduled(q));
        sameQuery(nested, closure, boolean);
        expect(nested.toSql(), contains(' OR ("scheduled_at" IS NULL'));
      }
    });

    test('an empty group adds no condition, as in Laravel', () {
      // addNestedWhereQuery adds the group only when it has conditions;
      // where(closure) goes through whereNested, so it does the same.
      final nested = db
          .table('posts')
          .whereNested((q) {})
          .where('published', 1);
      final closure = db
          .table('posts')
          .where((QueryBuilder q) {})
          .where('published', 1);
      expect(nested.toSql(), 'SELECT * FROM "posts" WHERE "published" = ?');
      sameQuery(closure, nested);
    });

    test('an empty negated group adds no condition, as in Laravel', () {
      // Laravel's whereNot(closure) is where(closure, null, null,
      // 'and not'), which calls whereNested, so an empty group adds nothing
      // there too; so do whereNone([]) and whereAll([]), which build a group
      // that holds for every row. whereAny([]) holds for none, unlike there.
      for (final boolean in ['AND', 'OR']) {
        final negated = db
            .table('posts')
            .where('published', 1)
            .whereNot((QueryBuilder q) {}, boolean);
        expect(
          negated.toSql(),
          'SELECT * FROM "posts" WHERE "published" = ?',
          reason: boolean,
        );
        expect(negated.getBindings(), [1], reason: boolean);
      }
      for (final query in [
        db.table('posts').whereNone([], '=', 1),
        db.table('posts').whereAll([], '=', 1),
      ]) {
        expect(query.toSql(), 'SELECT * FROM "posts"');
        expect(query.getBindings(), isEmpty);
      }
      expect(
        db.table('posts').whereAny([], '=', 1).toSql(),
        'SELECT * FROM "posts" WHERE 0 = 1',
      );
      expect(
        () => db.table('posts').whereNot((QueryBuilder q) {}, 'xor'),
        throwsArgumentError,
      );
      final notEmpty = db
          .table('posts')
          .whereNot((QueryBuilder q) => scheduled(q));
      expect(
        notEmpty.toSql(),
        'SELECT * FROM "posts" WHERE NOT '
        '("scheduled_at" IS NULL OR "scheduled_at" <= ?)',
      );
    });

    test('whereNot through ModelQuery.builder', () async {
      // ModelQuery has no whereNot of its own; its builder's is reached
      // through query.builder.
      final query = Post.definition.query(db: db)
        ..builder.whereNot((QueryBuilder q) => scheduled(q));
      final titles = [
        for (final post in await query.get()) post.getAttr<String>('title'),
      ];
      expect(titles, ['c']);
      final empty = Post.definition.query(db: db)
        ..builder.whereNot((QueryBuilder q) {});
      expect(empty.toSql(), 'SELECT * FROM "posts"');
    });

    test('a boolean other than and/or is refused, empty group or not', () {
      expect(
        () => db.table('posts').whereNested((q) {}, 'xor'),
        throwsArgumentError,
      );
      expect(
        () => db.table('posts').whereNested((q) => scheduled(q), 'xor'),
        throwsArgumentError,
      );
    });
  });

  group('ModelQuery.whereNested', () {
    test('builds the SQL and bindings of where(closure)', () async {
      final nested = Post.definition
          .query(db: db)
          .where('published', 0)
          .whereNested((q) => scheduled(q));
      final closure = Post.definition
          .query(db: db)
          .where('published', 0)
          .where((QueryBuilder q) => scheduled(q));
      expect(nested.toSql(), closure.toSql());
      expect(nested.prepared().getBindings(), closure.prepared().getBindings());
      expect(
        nested.toSql(),
        contains(
          'WHERE "published" = ? AND '
          '("scheduled_at" IS NULL OR "scheduled_at" <= ?)',
        ),
      );
      final titles = [
        for (final post in await nested.get()) post.getAttr<String>('title'),
      ];
      expect(titles, ['a', 'b']);
    });

    test("with 'or' builds the SQL and bindings of orWhere(closure)", () {
      final nested = Post.definition
          .query(db: db)
          .where('published', 1)
          .whereNested((q) => scheduled(q), 'or');
      final closure = Post.definition
          .query(db: db)
          .where('published', 1)
          .orWhere((QueryBuilder q) => scheduled(q));
      expect(nested.toSql(), closure.toSql());
      expect(nested.prepared().getBindings(), closure.prepared().getBindings());
      expect(nested.toSql(), contains(' OR ("scheduled_at" IS NULL'));
    });
  });
}
