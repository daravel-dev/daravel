import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

// The constraint of an eager load holds within the rows of its parents: an
// `orWhere` in it used to leave them, so each batch of 500 parents brought
// the same rows again, and a limit counted rows of nobody.

final class _Author extends Model {
  static final ModelDefinition<_Author> definition = ModelDefinition<_Author>(
    table: 'authors',
    factory: _Author.new,
    timestamps: false,
    relations: {
      'posts': () =>
          HasMany<_Post>(() => _Post.definition, foreignKey: 'author_id'),
      'shared': () => BelongsToMany<_Post>(
        () => _Post.definition,
        pivotTable: 'author_post',
        foreignPivotKey: 'author_id',
        relatedPivotKey: 'post_id',
      ),
    },
  );

  @override
  ModelDefinition<_Author> get modelDefinition => definition;
}

final class _Post extends Model {
  static final ModelDefinition<_Post> definition = ModelDefinition<_Post>(
    table: 'posts',
    factory: _Post.new,
    timestamps: false,
  );

  @override
  ModelDefinition<_Post> get modelDefinition => definition;
}

void main() {
  late DatabaseManager db;
  final sql = <String>[];
  void published(ModelQuery<Model> q) =>
      q.where('published', 1).orWhere('pinned', 1);

  setUp(() async {
    db = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'sqlite',
        connections: {
          'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        },
      ),
    );
    await db.statement('CREATE TABLE authors (id INTEGER PRIMARY KEY)');
    await db.statement(
      'CREATE TABLE posts (id INTEGER PRIMARY KEY, author_id INTEGER, '
      'published INTEGER, pinned INTEGER)',
    );
    await db.statement(
      'CREATE TABLE author_post (author_id INTEGER, post_id INTEGER)',
    );
    await db.table('authors').insert([
      for (var id = 1; id <= 501; id++) {'id': id},
    ]);
    await db.table('posts').insert([
      for (var id = 1; id <= 501; id++)
        {'id': id, 'author_id': id, 'published': 1, 'pinned': 0},
    ]);
    await db.table('posts').insert([
      {'id': 900, 'author_id': 1, 'published': 0, 'pinned': 1},
      {'id': 901, 'author_id': 1, 'published': 0, 'pinned': 0},
    ]);
    await db.table('author_post').insert([
      for (final id in [1, 900, 901]) {'author_id': 1, 'post_id': id},
    ]);
    sql.clear();
    db.listen((event) => sql.add(event.sql));
  });
  tearDown(() => db.closeAll());

  for (final relation in ['posts', 'shared']) {
    test('$relation: each row once, whatever the number of parents', () async {
      final authors = await _Author.definition
          .query(db: db)
          .orderBy('id')
          .with_({relation: published})
          .get();
      expect(
        authors.first.related<List<_Post>>(relation).map((p) => p.key),
        unorderedEquals([1, 900]),
      );
      expect(
        [for (final a in authors) a.related<List<_Post>>(relation).length],
        [2, for (var i = 2; i <= 501; i++) relation == 'posts' ? 1 : 0],
      );
    });
  }

  test('withWhereHas too, and one that begins with an orWhere', () async {
    final authors = await _Author.definition
        .query(db: db)
        .orderBy('id')
        .withWhereHas('posts', published)
        .get();
    expect(authors.first.related<List<_Post>>('posts'), hasLength(2));

    final author = (await _Author.definition.query(db: db).find(1))!;
    await author.load({
      'posts': (ModelQuery<Model> q) => q.orWhere('pinned', 1),
    });
    expect(author.related<List<_Post>>('posts').single.key, 900);
  });

  test('one without an OR is written as before', () async {
    final author = (await _Author.definition.query(db: db).find(1))!;
    sql.clear();
    await author.load({
      'posts': (ModelQuery<Model> q) => q.where('pinned', 1).orderBy('id'),
    });
    expect(
      sql.single,
      'SELECT * FROM "posts" WHERE "author_id" IN (?) AND "pinned" = ? '
      'ORDER BY "id" ASC',
    );
  });
}
