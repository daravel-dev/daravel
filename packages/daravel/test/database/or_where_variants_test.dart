import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// A soft deleting model, so each `or*` form is checked inside the
/// `deleted_at IS NULL` constraint.
final class Post extends Model {
  static final ModelDefinition<Post> definition = ModelDefinition<Post>(
    table: 'or_posts',
    factory: Post.new,
    softDeletes: true,
    timestamps: false,
    relations: {
      'comments': () =>
          HasMany<Comment>(() => Comment.definition, foreignKey: 'post_id'),
    },
  );

  @override
  ModelDefinition<Post> get modelDefinition => Post.definition;

  static const cols = (
    userId: ModelColumn<Post, int>('user_id'),
    votes: ModelColumn<Post, int>('votes'),
    publishedAt: ModelColumn<Post, String?>('published_at'),
  );
}

final class Comment extends Model {
  static final ModelDefinition<Comment> definition = ModelDefinition<Comment>(
    table: 'or_comments',
    factory: Comment.new,
    timestamps: false,
  );

  @override
  ModelDefinition<Comment> get modelDefinition => Comment.definition;
}

/// One `or*` form: what it adds to `where('title', 'a')` on
/// `DB.table('or_posts')` ([table]) and on `Post.query()` ([model]), the
/// SQL of that condition on SQLite, its bindings, the titles of the table's
/// rows that match and those of the rows that are not soft deleted.
typedef _Case = ({
  String name,
  void Function(QueryBuilder query)? table,
  void Function(ModelQuery<Post> query) model,
  String sql,
  List<Object?> bindings,
  List<String> rows,
  List<String> live,
});

/// The `or*` forms of `QueryBuilder` and `ModelQuery` (#542): each is the
/// condition of its `where*` form joined with `OR`, as Laravel 12's
/// `Query\Builder::orWhere*` (which `Eloquent\Builder` passes through) is
/// its `where*` with `$boolean = 'or'`. On a model with soft deletes the
/// conditions are put in parentheses before `deleted_at IS NULL` is added,
/// as Laravel's `callScope` does, so a soft deleted row that matches the
/// `OR` branch stays out.
void main() {
  forEachDatabase(orWhereVariantTests);
  _sqlTests();
}

/// The rows of each `or*` form, on any database (`orm_matrix_test` of
/// `daravel_mysql` runs them on MySQL and MariaDB); the SQL text is checked
/// on SQLite only.
void orWhereVariantTests(DatabaseOpener open) {
  late DatabaseManager db;
  late bool sqlite;

  setUp(() async {
    db = open();
    sqlite = db.dialectOf() == SqlDialect.sqlite;
    final schema = await freshSchema(db, ['or_posts', 'or_comments']);
    await schema.create('or_posts', (t) {
      t.id();
      t.string('title');
      t.integer('user_id');
      t.integer('votes');
      t.integer('goal');
      t.timestamp('published_at').nullable();
      t.timestamp('created_at').nullable();
      t.json('meta');
      t.timestamp('deleted_at').nullable();
    });
    await schema.create('or_comments', (t) {
      t.id();
      t.integer('post_id');
    });
    // b-trashed and c-trashed are soft deleted copies of b and c; b and
    // b-trashed have a comment.
    const published = '2026-02-01 00:00:00';
    const deleted = '2026-04-01 00:00:00';
    for (final (title, user, votes, goal, at, created, tags, gone) in [
      ('a', 1, 5, 0, null, '2026-01-01 10:00:00', '["x"]', null),
      ('b', 2, 10, 10, published, '2026-02-15 09:00:00', '["y","z"]', null),
      ('c', 3, 20, 0, null, '2025-03-20 08:00:00', '[]', null),
      (
        'b-trashed',
        2,
        10,
        10,
        published,
        '2026-02-15 09:00:00',
        '["y","z"]',
        deleted,
      ),
      ('c-trashed', 3, 20, 0, null, '2025-03-20 08:00:00', '[]', deleted),
    ]) {
      final id = await db.table('or_posts').insertGetId({
        'title': title,
        'user_id': user,
        'votes': votes,
        'goal': goal,
        'published_at': at,
        'created_at': created,
        'meta': '{"tags":$tags}',
        'deleted_at': gone,
      });
      if (title.startsWith('b')) {
        await db.table('or_comments').insert({'post_id': id});
      }
    }
  });

  tearDown(() => db.closeAll());

  QueryBuilder comments() => db
      .table('or_comments')
      .whereColumn('or_comments.post_id', '=', 'or_posts.id');
  const commentsSql =
      'EXISTS (SELECT * FROM "or_comments" WHERE '
      '"or_comments"."post_id" = "or_posts"."id")';

  final cases = <_Case>[
    (
      name: 'orWhereNull',
      table: (q) => q.orWhereNull('published_at'),
      model: (q) => q.orWhereNull('published_at'),
      sql: '"published_at" IS NULL',
      bindings: [],
      rows: ['a', 'c', 'c-trashed'],
      live: ['a', 'c'],
    ),
    (
      name: 'orWhereNotNull',
      table: (q) => q.orWhereNotNull('published_at'),
      model: (q) => q.orWhereNotNull('published_at'),
      sql: '"published_at" IS NOT NULL',
      bindings: [],
      rows: ['a', 'b', 'b-trashed'],
      live: ['a', 'b'],
    ),
    (
      name: 'orWhereIn',
      table: (q) => q.orWhereIn('user_id', [2]),
      model: (q) => q.orWhereIn('user_id', [2]),
      sql: '"user_id" IN (?)',
      bindings: [2],
      rows: ['a', 'b', 'b-trashed'],
      live: ['a', 'b'],
    ),
    (
      name: 'orWhereNotIn',
      table: (q) => q.orWhereNotIn('user_id', [1, 2]),
      model: (q) => q.orWhereNotIn('user_id', [1, 2]),
      sql: '"user_id" NOT IN (?, ?)',
      bindings: [1, 2],
      rows: ['a', 'c', 'c-trashed'],
      live: ['a', 'c'],
    ),
    (
      name: 'orWhereBetween',
      table: (q) => q.orWhereBetween('votes', 10, 15),
      model: (q) => q.orWhereBetween('votes', 10, 15),
      sql: '"votes" BETWEEN ? AND ?',
      bindings: [10, 15],
      rows: ['a', 'b', 'b-trashed'],
      live: ['a', 'b'],
    ),
    (
      name: 'orWhereNotBetween',
      table: (q) => q.orWhereNotBetween('votes', 1, 15),
      model: (q) => q.orWhereNotBetween('votes', 1, 15),
      sql: '"votes" NOT BETWEEN ? AND ?',
      bindings: [1, 15],
      rows: ['a', 'c', 'c-trashed'],
      live: ['a', 'c'],
    ),
    (
      name: 'orWhereColumn',
      table: (q) => q.orWhereColumn('votes', '=', 'goal'),
      model: (q) => q.orWhereColumn('votes', '=', 'goal'),
      sql: '"votes" = "goal"',
      bindings: [],
      rows: ['a', 'b', 'b-trashed'],
      live: ['a', 'b'],
    ),
    (
      name: 'orWhereRaw',
      table: (q) => q.orWhereRaw('votes > ?', [15]),
      model: (q) => q.orWhereRaw('votes > ?', [15]),
      sql: 'votes > ?',
      bindings: [15],
      rows: ['a', 'c', 'c-trashed'],
      live: ['a', 'c'],
    ),
    (
      name: 'orWhereLike',
      table: (q) => q.orWhereLike('title', 'C%'),
      model: (q) => q.orWhereLike('title', 'C%'),
      // Plain LIKE with the pattern as given on SQLite, as Laravel 12
      // (#755).
      sql: '"title" LIKE ?',
      bindings: ['C%'],
      rows: ['a', 'c', 'c-trashed'],
      live: ['a', 'c'],
    ),
    (
      name: 'orWhereLike, case-sensitive',
      table: (q) => q.orWhereLike('title', 'b%', caseSensitive: true),
      model: (q) => q.orWhereLike('title', 'b%', caseSensitive: true),
      // GLOB on SQLite, with the pattern converted, as Laravel 12 (#740).
      sql: '"title" GLOB ?',
      bindings: ['b*'],
      rows: ['a', 'b', 'b-trashed'],
      live: ['a', 'b'],
    ),
    (
      name: 'orWhereNotLike',
      table: (q) => q.orWhereNotLike('title', '%B%'),
      model: (q) => q.orWhereNotLike('title', '%B%'),
      sql: '"title" NOT LIKE ?',
      bindings: ['%B%'],
      rows: ['a', 'c', 'c-trashed'],
      live: ['a', 'c'],
    ),
    (
      name: 'orWhereNotLike, case-sensitive',
      table: (q) => q.orWhereNotLike('title', '%b%', caseSensitive: true),
      model: (q) => q.orWhereNotLike('title', '%b%', caseSensitive: true),
      sql: '"title" NOT GLOB ?',
      bindings: ['*b*'],
      rows: ['a', 'c', 'c-trashed'],
      live: ['a', 'c'],
    ),
    (
      name: 'orWhereDate',
      table: (q) => q.orWhereDate('created_at', '2026-02-15'),
      model: (q) => q.orWhereDate('created_at', '2026-02-15'),
      sql: "strftime('%Y-%m-%d', \"created_at\") = ?",
      bindings: ['2026-02-15'],
      rows: ['a', 'b', 'b-trashed'],
      live: ['a', 'b'],
    ),
    (
      name: 'orWhereDate with an operator',
      table: (q) => q.orWhereDate('created_at', '<', '2026-01-01'),
      model: (q) => q.orWhereDate('created_at', '<', '2026-01-01'),
      sql: "strftime('%Y-%m-%d', \"created_at\") < ?",
      bindings: ['2026-01-01'],
      rows: ['a', 'c', 'c-trashed'],
      live: ['a', 'c'],
    ),
    (
      name: 'orWhereYear',
      table: (q) => q.orWhereYear('created_at', 2025),
      model: (q) => q.orWhereYear('created_at', 2025),
      sql: "CAST(strftime('%Y', \"created_at\") AS INTEGER) = ?",
      bindings: [2025],
      rows: ['a', 'c', 'c-trashed'],
      live: ['a', 'c'],
    ),
    (
      name: 'orWhereMonth',
      table: (q) => q.orWhereMonth('created_at', 2),
      model: (q) => q.orWhereMonth('created_at', 2),
      sql: "CAST(strftime('%m', \"created_at\") AS INTEGER) = ?",
      bindings: [2],
      rows: ['a', 'b', 'b-trashed'],
      live: ['a', 'b'],
    ),
    (
      name: 'orWhereDay',
      table: (q) => q.orWhereDay('created_at', '>', 19),
      model: (q) => q.orWhereDay('created_at', '>', 19),
      sql: "CAST(strftime('%d', \"created_at\") AS INTEGER) > ?",
      bindings: [19],
      rows: ['a', 'c', 'c-trashed'],
      live: ['a', 'c'],
    ),
    (
      name: 'orWhereJsonContains',
      table: (q) => q.orWhereJsonContains('meta->tags', 'y'),
      model: (q) => q.orWhereJsonContains('meta->tags', 'y'),
      sql:
          "CASE WHEN json_extract(\"meta\", '\$.\"tags\"') IS NOT NULL "
          "THEN json_type(\"meta\", '\$.\"tags\"') <> 'object' "
          "AND EXISTS (SELECT 1 FROM json_each(\"meta\", '\$.\"tags\"') "
          'AS "__daravel_json_0" WHERE "__daravel_json_0".value = ? '
          "AND \"__daravel_json_0\".type = 'text') END",
      bindings: ['y'],
      rows: ['a', 'b', 'b-trashed'],
      live: ['a', 'b'],
    ),
    (
      name: 'orWhereJsonLength',
      table: (q) => q.orWhereJsonLength('meta->tags', 0),
      model: (q) => q.orWhereJsonLength('meta->tags', 0),
      sql: "json_array_length(json_extract(\"meta\", '\$.\"tags\"')) = ?",
      bindings: [0],
      rows: ['a', 'c', 'c-trashed'],
      live: ['a', 'c'],
    ),
    (
      name: 'orWhereAny',
      table: (q) => q.orWhereAny(['user_id', 'goal'], '=', 10),
      model: (q) => q.orWhereAny(['user_id', 'goal'], '=', 10),
      sql: '("user_id" = ? OR "goal" = ?)',
      bindings: [10, 10],
      rows: ['a', 'b', 'b-trashed'],
      live: ['a', 'b'],
    ),
    (
      name: 'orWhereAll',
      table: (q) => q.orWhereAll(['user_id', 'votes'], '>=', 3),
      model: (q) => q.orWhereAll(['user_id', 'votes'], '>=', 3),
      sql: '("user_id" >= ? AND "votes" >= ?)',
      bindings: [3, 3],
      rows: ['a', 'c', 'c-trashed'],
      live: ['a', 'c'],
    ),
    (
      name: 'orWhereNone',
      table: (q) => q.orWhereNone(['votes', 'goal'], '=', 10),
      model: (q) => q.orWhereNone(['votes', 'goal'], '=', 10),
      sql: 'NOT ("votes" = ? OR "goal" = ?)',
      bindings: [10, 10],
      rows: ['a', 'c', 'c-trashed'],
      live: ['a', 'c'],
    ),
    (
      name: 'orWhereNot',
      table: (q) => q.orWhereNot((n) => n.where('votes', '<', 15)),
      model: (q) => q.orWhereNot((n) => n.where('votes', '<', 15)),
      sql: 'NOT ("votes" < ?)',
      bindings: [15],
      rows: ['a', 'c', 'c-trashed'],
      live: ['a', 'c'],
    ),
    (
      name: 'orWhereExists',
      table: (q) => q.orWhereExists(comments()),
      model: (q) => q.orWhereExists(comments()),
      sql: commentsSql,
      bindings: [],
      rows: ['a', 'b', 'b-trashed'],
      live: ['a', 'b'],
    ),
    (
      name: 'orWhereNotExists',
      table: (q) => q.orWhereNotExists(comments()),
      model: (q) => q.orWhereNotExists(comments()),
      sql: 'NOT $commentsSql',
      bindings: [],
      rows: ['a', 'c', 'c-trashed'],
      live: ['a', 'c'],
    ),
    (
      name: 'orHas',
      table: null,
      model: (q) => q.orHas('comments'),
      sql: commentsSql,
      bindings: [],
      rows: [],
      live: ['a', 'b'],
    ),
    (
      name: 'orDoesntHave',
      table: null,
      model: (q) => q.orDoesntHave('comments'),
      sql: 'NOT $commentsSql',
      bindings: [],
      rows: [],
      live: ['a', 'c'],
    ),
  ];

  Future<List<String>> titles(Future<List<Object?>> rows) async =>
      [for (final title in await rows) '$title']..sort();

  /// [actual] is [expected] on SQLite; other grammars quote, number their
  /// placeholders and spell the date and JSON functions their own way.
  void sqliteSql(String actual, String expected) {
    if (sqlite) {
      expect(actual, expected);
    }
  }

  group('QueryBuilder', () {
    for (final c in cases.where((c) => c.table != null)) {
      test('${c.name} joins its condition with OR', () async {
        final query = db.table('or_posts').where('title', 'a');
        c.table!(query);
        sqliteSql(
          query.toSql(),
          'SELECT * FROM "or_posts" WHERE "title" = ? OR ${c.sql}',
        );
        if (sqlite) {
          expect(query.getBindings(), ['a', ...c.bindings]);
        }
        expect(await titles(query.pluck('title').then((r) => r as List)), [
          ...c.rows,
        ]);
      });
    }

    test('orHavingRaw joins a raw HAVING with OR', () async {
      final query = db
          .table('or_posts')
          .select(['user_id'])
          .groupBy(['user_id'])
          .having('user_id', '=', 1)
          .orHavingRaw('COUNT(*) > ?', [1]);
      sqliteSql(
        query.toSql(),
        'SELECT "user_id" FROM "or_posts" GROUP BY "user_id" '
        'HAVING "user_id" = ? OR COUNT(*) > ?',
      );
      expect(query.getBindings(), [1, 1]);
      expect(await query.orderBy('user_id').pluck('user_id'), [1, 2, 3]);
    });
  });

  group('ModelQuery with soft deletes', () {
    for (final c in cases) {
      test('${c.name} stays inside deleted_at IS NULL', () async {
        final query = Post.definition.query(db: db).where('title', 'a');
        c.model(query);
        sqliteSql(
          query.toSql(),
          'SELECT * FROM "or_posts" WHERE ("title" = ? OR ${c.sql}) '
          'AND "or_posts"."deleted_at" IS NULL',
        );
        if (sqlite) {
          expect(query.prepared().getBindings(), ['a', ...c.bindings]);
        }
        expect(await titles(query.pluck('title').then((r) => r as List)), [
          ...c.live,
        ]);
      });
    }

    test('an or* form first in the query is grouped too', () async {
      final query = Post.definition.query(db: db).orWhereNull('published_at');
      sqliteSql(
        query.toSql(),
        'SELECT * FROM "or_posts" WHERE ("published_at" IS NULL) '
        'AND "or_posts"."deleted_at" IS NULL',
      );
      expect(await titles(query.pluck('title').then((r) => r as List)), [
        'a',
        'c',
      ]);
    });

    test('onlyTrashed keeps the OR inside deleted_at IS NOT NULL', () async {
      final query = Post.definition
          .query(db: db)
          .where('title', 'b-trashed')
          .orWhereNull('published_at')
          .onlyTrashed();
      sqliteSql(
        query.toSql(),
        'SELECT * FROM "or_posts" WHERE '
        '("title" = ? OR "published_at" IS NULL) '
        'AND "or_posts"."deleted_at" IS NOT NULL',
      );
      expect(await titles(query.pluck('title').then((r) => r as List)), [
        'b-trashed',
        'c-trashed',
      ]);
    });

    test('withTrashed lets the soft deleted rows in', () async {
      final query = Post.definition
          .query(db: db)
          .where('title', 'a')
          .orWhereNotNull('published_at')
          .withTrashed();
      sqliteSql(
        query.toSql(),
        'SELECT * FROM "or_posts" WHERE "title" = ? '
        'OR "published_at" IS NOT NULL',
      );
      expect(await titles(query.pluck('title').then((r) => r as List)), [
        'a',
        'b',
        'b-trashed',
      ]);
    });

    test('orHaving and orHavingRaw count the live rows only', () async {
      ModelQuery<Post> grouped() => Post.definition
          .query(db: db)
          .select(['user_id'])
          .groupBy(['user_id'])
          .having('user_id', '=', 1);
      final raw = grouped().orHavingRaw('COUNT(*) > ?', [1]);
      sqliteSql(
        raw.toSql(),
        'SELECT "user_id" FROM "or_posts" WHERE '
        '"or_posts"."deleted_at" IS NULL '
        'GROUP BY "user_id" HAVING "user_id" = ? OR COUNT(*) > ?',
      );
      expect(await raw.pluck('user_id'), [1]);
      final basic = grouped().orHaving('user_id', '>', 2);
      sqliteSql(
        basic.toSql(),
        'SELECT "user_id" FROM "or_posts" WHERE '
        '"or_posts"."deleted_at" IS NULL '
        'GROUP BY "user_id" HAVING "user_id" = ? OR "user_id" > ?',
      );
      expect(await basic.orderBy('user_id').pluck('user_id'), [1, 3]);
      // The table, soft deleted rows included, has two rows for 2 and 3.
      expect(
        await db
            .table('or_posts')
            .select(['user_id'])
            .groupBy(['user_id'])
            .having('user_id', '=', 1)
            .orHavingRaw('COUNT(*) > ?', [1])
            .orderBy('user_id')
            .pluck('user_id'),
        [1, 2, 3],
      );
    });
  });
}

/// What needs no rows: the SQL of the `or*` forms against their long forms,
/// on SQLite and, for the vector distance, PostgreSQL.
void _sqlTests() {
  final db = DatabaseManager(
    const DatabaseConfig(
      defaultConnection: 'sqlite',
      connections: {
        'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        'pgsql': ConnectionConfig(driver: 'pgsql', database: 'x'),
      },
    ),
  );
  tearDownAll(db.closeAll);

  QueryBuilder comments() => db
      .table('or_comments')
      .whereColumn('or_comments.post_id', '=', 'or_posts.id');

  group('SQL', () {
    test('orWhereNotNull is whereNull(not: true, boolean: OR)', () {
      final short = db.table('posts').where('id', 1).orWhereNotNull('title');
      final long = db
          .table('posts')
          .where('id', 1)
          .whereNull('title', not: true, boolean: 'OR');
      expect(short.toSql(), long.toSql());
      expect(
        short.toSql(),
        'SELECT * FROM "posts" WHERE "id" = ? OR "title" IS NOT NULL',
      );
    });

    test('an or* form first in the query reads as its where* form', () {
      expect(
        db.table('posts').orWhereNotNull('title').toSql(),
        db.table('posts').whereNotNull('title').toSql(),
      );
      expect(
        db.table('posts').orWhereBetween('votes', 1, 2).toSql(),
        db.table('posts').whereBetween('votes', 1, 2).toSql(),
      );
    });

    test('orWhereVectorDistanceLessThan joins with OR', () {
      final query = db
          .table('items', connection: 'pgsql')
          .where('id', 1)
          .orWhereVectorDistanceLessThan('embedding', [1, 0], 0.5);
      expect(
        query.toSql(),
        r'SELECT * FROM "items" WHERE "id" = $1 OR ("embedding" <=> $2) <= $3',
      );
      expect(query.getBindings(), [1, '[1,0]', 0.5]);
    });

    test('ModelQuery has the where* forms the or* forms pair with', () {
      String sql(void Function(ModelQuery<Post> q) build) {
        final query = Post.definition.query(db: db)..withTrashed();
        build(query);
        return query.toSql();
      }

      String table(void Function(QueryBuilder q) build) {
        final query = db.table('or_posts');
        build(query);
        return query.toSql();
      }

      expect(
        sql((q) => q.whereNotBetween('votes', 1, 2)),
        table((q) => q.whereNotBetween('votes', 1, 2)),
      );
      expect(
        sql((q) => q.whereNot((n) => n.where('votes', 1))),
        table((q) => q.whereNot((n) => n.where('votes', 1))),
      );
      expect(
        sql((q) => q.whereExists(comments())),
        table((q) => q.whereExists(comments())),
      );
      expect(
        sql((q) => q.whereNotExists(comments())),
        table((q) => q.whereNotExists(comments())),
      );
      expect(
        sql((q) => q.whereJsonContains('meta->tags', 'y')),
        table((q) => q.whereJsonContains('meta->tags', 'y')),
      );
      expect(
        sql((q) => q.whereJsonLength('meta->tags', '>', 1)),
        table((q) => q.whereJsonLength('meta->tags', '>', 1)),
      );
      expect(
        sql((q) => q.whereAll(['votes', 'goal'], '=', 1)),
        table((q) => q.whereAll(['votes', 'goal'], '=', 1)),
      );
      expect(
        sql((q) => q.whereNone(['votes', 'goal'], '=', 1)),
        table((q) => q.whereNone(['votes', 'goal'], '=', 1)),
      );
      expect(
        sql((q) => q.havingRaw('COUNT(*) > ?', [1])),
        table((q) => q.havingRaw('COUNT(*) > ?', [1])),
      );
    });

    // The typed conditions reach every form above through orWhere, so the
    // typed column API has no gap of its own.
    test('typed isNull, isNotNull, inValues, notInValues, between and '
        'notBetween through orWhere', () {
      void same(
        void Function(ModelQuery<Post> q) typed,
        void Function(ModelQuery<Post> q) string,
      ) {
        final a = Post.definition.query(db: db).where('title', 'a');
        final b = Post.definition.query(db: db).where('title', 'a');
        typed(a);
        string(b);
        expect(a.toSql(), b.toSql());
        expect(a.prepared().getBindings(), b.prepared().getBindings());
      }

      same(
        (q) => q.orWhere(Post.cols.publishedAt.isNull()),
        (q) => q.orWhereNull('published_at'),
      );
      same(
        (q) => q.orWhere(Post.cols.publishedAt.isNotNull()),
        (q) => q.orWhereNotNull('published_at'),
      );
      same(
        (q) => q.orWhere(Post.cols.userId.inValues([2])),
        (q) => q.orWhereIn('user_id', [2]),
      );
      same(
        (q) => q.orWhere(Post.cols.userId.notInValues([1, 2])),
        (q) => q.orWhereNotIn('user_id', [1, 2]),
      );
      same(
        (q) => q.orWhere(Post.cols.votes.between(10, 15)),
        (q) => q.orWhereBetween('votes', 10, 15),
      );
      same(
        (q) => q.orWhere(Post.cols.votes.notBetween(1, 15)),
        (q) => q.orWhereNotBetween('votes', 1, 15),
      );
    });
  });
}
