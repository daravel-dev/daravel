import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

// loadMissing('posts.comments') where the posts are loaded and their
// comments are not, as Laravel's Collection::loadMissingRelation: each
// level is loaded for the models that lack it.

final class _User extends Model {
  static final ModelDefinition<_User> definition = ModelDefinition<_User>(
    table: 'users',
    factory: _User.new,
    timestamps: false,
    relations: {
      'posts': () =>
          HasMany<_Post>(() => _Post.definition, foreignKey: 'user_id'),
    },
  );

  @override
  ModelDefinition<_User> get modelDefinition => definition;
}

final class _Post extends Model {
  static final ModelDefinition<_Post> definition = ModelDefinition<_Post>(
    table: 'posts',
    factory: _Post.new,
    timestamps: false,
    relations: {
      'user': () =>
          BelongsTo<_User>(() => _User.definition, foreignKey: 'user_id'),
      'comments': () =>
          HasMany<_Comment>(() => _Comment.definition, foreignKey: 'post_id'),
    },
  );

  @override
  ModelDefinition<_Post> get modelDefinition => definition;
}

final class _Comment extends Model {
  static final ModelDefinition<_Comment> definition = ModelDefinition<_Comment>(
    table: 'comments',
    factory: _Comment.new,
    timestamps: false,
  );

  @override
  ModelDefinition<_Comment> get modelDefinition => definition;
}

final class _Video extends Model {
  static final ModelDefinition<_Video> definition = ModelDefinition<_Video>(
    table: 'videos',
    factory: _Video.new,
    timestamps: false,
    relations: {
      'user': () =>
          BelongsTo<_User>(() => _User.definition, foreignKey: 'channel_id'),
    },
  );

  @override
  ModelDefinition<_Video> get modelDefinition => definition;
}

void main() {
  late DatabaseManager db;
  var selects = 0;
  ModelQuery<_User> users() => _User.definition.query(db: db).orderBy('id');
  List<Object?> comments(_Post post) => [
    for (final c in post.related<List<_Comment>>('comments')) c.key,
  ];

  setUp(() async {
    db = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'sqlite',
        connections: {
          'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        },
      ),
    );
    for (final sql in const [
      'CREATE TABLE users (id INTEGER PRIMARY KEY)',
      'CREATE TABLE posts (id INTEGER PRIMARY KEY, user_id INTEGER, '
          'title TEXT)',
      'CREATE TABLE comments (id INTEGER PRIMARY KEY, post_id INTEGER)',
      'INSERT INTO users VALUES (1), (2)',
      "INSERT INTO posts VALUES (10, 1, 'a'), (11, 1, 'b'), (12, 2, 'c')",
      'INSERT INTO comments VALUES (100, 10), (101, 11), (102, 12)',
    ]) {
      await db.statement(sql);
    }
    selects = 0;
    db.listen((_) => selects++);
  });
  tearDown(() => db.closeAll());

  for (final autoload in [false, true]) {
    final kind = autoload ? 'autoloading' : 'plain';
    test('a model ($kind): under a relation that is loaded', () async {
      final query = users().with_('posts');
      if (autoload) {
        query.withRelationshipAutoloading();
      }
      final user = (await query.get()).first;
      final posts = user.related<List<_Post>>('posts');
      selects = 0;
      await user.loadMissing(['posts.comments']);
      expect(user.related<List<_Post>>('posts'), same(posts));
      expect(posts.map(comments), [
        [100],
        [101],
      ]);
      expect(selects, 1);
      // All there: nothing is read.
      await user.loadMissing(['posts.comments', 'posts']);
      expect(selects, 1);
    });
  }

  test('a model: only for the children that lack it', () async {
    final user = (await users().with_('posts').get()).first;
    final posts = user.related<List<_Post>>('posts');
    await posts.first.load('comments');
    final kept = posts.first.related<List<_Comment>>('comments');
    await user.loadMissing(['posts.comments']);
    expect(posts.first.related<List<_Comment>>('comments'), same(kept));
    expect(comments(posts.last), [101]);
  });

  test('a collection where some have the relation and some do not', () async {
    final all = await users().get();
    await all.first.load('posts');
    final kept = all.first.related<List<_Post>>('posts');
    await all.loadMissing(['posts.comments']);
    expect(all.first.related<List<_Post>>('posts'), same(kept));
    expect(
      [
        for (final user in all)
          for (final post in user.related<List<_Post>>('posts')) comments(post),
      ],
      [
        [100],
        [101],
        [102],
      ],
    );
  });

  test('a collection of two databases: each from its own', () async {
    final other = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'sqlite',
        connections: {
          'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        },
      ),
    );
    addTearDown(other.closeAll);
    for (final sql in const [
      'CREATE TABLE users (id INTEGER PRIMARY KEY)',
      'CREATE TABLE posts (id INTEGER PRIMARY KEY, user_id INTEGER, '
          'title TEXT)',
      'INSERT INTO users VALUES (2), (3)',
      "INSERT INTO posts VALUES (70, 2, 'other'), (71, 3, 'other')",
    ]) {
      await other.statement(sql);
    }
    final loaded = (await users().with_('posts').find(1))!;
    final here = (await users().find(2))!;
    final there = await _User.definition.query(db: other).orderBy('id').get();
    await ModelCollection([loaded, there.first, here, there.last])
        .loadMissing(['posts']);
    expect(
      [
        for (final user in [loaded, there.first, here, there.last])
          [for (final p in user.related<List<_Post>>('posts')) p.key],
      ],
      [
        [10, 11],
        [70],
        [12],
        [71],
      ],
    );
  });

  test('a collection of two models: each by its own relation', () async {
    await db.statement(
      'CREATE TABLE videos (id INTEGER PRIMARY KEY, channel_id INTEGER, '
      'user_id INTEGER)',
    );
    await db.statement('INSERT INTO videos VALUES (5, 2, 1)');
    final post = (await _Post.definition.query(db: db).find(10))!;
    await post.load('user');
    final video = (await _Video.definition.query(db: db).find(5))!;
    await ModelCollection<Model>([post, video]).loadMissing(['user']);
    expect(video.related<_User>('user').key, 2);
    expect(post.related<_User>('user').key, 1);
  });

  test('nothing loaded yet: one query for each level, as with load', () async {
    final all = await users().get();
    selects = 0;
    await all.loadMissing(['posts.comments']);
    expect(selects, 2);
    expect(comments(all.last.related<List<_Post>>('posts').single), [102]);
  });

  test('columns of a relation that is loaded: nothing is read', () async {
    final all = await users().with_('posts').get();
    selects = 0;
    await all.loadMissing(['posts:id,user_id']);
    expect(selects, 0);
    expect(
      all.first.related<List<_Post>>('posts').first.getAttr<String>('title'),
      'a',
    );
  });

  test('under an owner that is not there', () async {
    await db.table('posts').insert({'id': 13, 'user_id': null});
    final posts = await _Post.definition
        .query(db: db)
        .with_('user')
        .orderBy('id')
        .get();
    await posts.loadMissing(['user.posts.comments']);
    expect(posts.last.related<_User?>('user'), isNull);
    expect(posts.first.related<_User>('user').relationLoaded('posts'), isTrue);
  });
}
