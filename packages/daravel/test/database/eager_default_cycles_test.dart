import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

// `withRelations` of two models that name each other. Laravel's `$with`
// loads such a pair until PHP runs out of memory; here a load stops at a
// row whose relation is being loaded already further up.

final class _User extends Model {
  static final ModelDefinition<_User> definition = ModelDefinition<_User>(
    table: 'users',
    factory: _User.new,
    timestamps: false,
    withRelations: ['posts'],
    relations: {
      'posts': () =>
          HasMany<_Post>(() => _Post.definition, foreignKey: 'author_id'),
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
    withRelations: ['author', 'tags'],
    relations: {
      'author': () =>
          BelongsTo<_User>(() => _User.definition, foreignKey: 'author_id'),
      'tags': () => BelongsToMany<_Tag>(
        () => _Tag.definition,
        pivotTable: 'post_tag',
        foreignPivotKey: 'post_id',
        relatedPivotKey: 'tag_id',
      ),
    },
  );

  @override
  ModelDefinition<_Post> get modelDefinition => definition;
}

final class _Tag extends Model {
  static final ModelDefinition<_Tag> definition = ModelDefinition<_Tag>(
    table: 'tags',
    factory: _Tag.new,
    timestamps: false,
  );

  @override
  ModelDefinition<_Tag> get modelDefinition => definition;
}

/// A tree whose `$with` names itself, as Laravel's applications have them.
final class _Folder extends Model {
  static final ModelDefinition<_Folder> definition = ModelDefinition<_Folder>(
    table: 'folders',
    factory: _Folder.new,
    timestamps: false,
    withRelations: ['children'],
    relations: {
      'children': () =>
          HasMany<_Folder>(() => _Folder.definition, foreignKey: 'parent_id'),
    },
  );

  @override
  ModelDefinition<_Folder> get modelDefinition => definition;
}

/// A comment whose owner is loaded with it, and has its comments with it.
final class _Comment extends Model {
  static final ModelDefinition<_Comment> definition = ModelDefinition<_Comment>(
    table: 'comments',
    factory: _Comment.new,
    timestamps: false,
    withRelations: ['subject'],
    relations: {
      'subject': () => MorphTo(types: [() => _Page.definition]),
    },
  );

  @override
  ModelDefinition<_Comment> get modelDefinition => definition;
}

final class _Page extends Model {
  static final ModelDefinition<_Page> definition = ModelDefinition<_Page>(
    table: 'pages',
    factory: _Page.new,
    timestamps: false,
    withRelations: ['comments'],
    relations: {
      'comments': () =>
          MorphMany<_Comment>(() => _Comment.definition, morphName: 'subject'),
    },
  );

  @override
  ModelDefinition<_Page> get modelDefinition => definition;
}

void main() {
  late DatabaseManager db;
  var selects = 0;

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
      'CREATE TABLE posts (id INTEGER PRIMARY KEY, author_id INTEGER)',
      'CREATE TABLE tags (id INTEGER PRIMARY KEY)',
      'CREATE TABLE post_tag (post_id INTEGER, tag_id INTEGER)',
      'CREATE TABLE folders (id INTEGER PRIMARY KEY, parent_id INTEGER)',
      'CREATE TABLE pages (id INTEGER PRIMARY KEY)',
      'CREATE TABLE comments (id INTEGER PRIMARY KEY, subject_type TEXT, '
          'subject_id INTEGER)',
      'INSERT INTO users VALUES (1), (2)',
      'INSERT INTO posts VALUES (10, 1), (11, 1), (12, 2)',
      'INSERT INTO tags VALUES (5)',
      'INSERT INTO post_tag VALUES (10, 5)',
      'INSERT INTO folders VALUES (1, NULL), (2, 1), (3, 2), (4, 3), (5, 3), '
          '(8, 9), (9, 8)',
      'INSERT INTO pages VALUES (1)',
    ]) {
      await db.statement(sql);
    }
    await db.table('comments').insert({
      'id': 1,
      'subject_type': Relation.morphClassOf(_Page.definition),
      'subject_id': 1,
    });
    selects = 0;
    // Bounds a load that would never end.
    db.listen((event) {
      if (++selects > 60) {
        throw StateError('a load without end');
      }
    });
  });
  tearDown(() => db.closeAll());

  test(
    'two models that load each other end where the row comes back',
    () async {
      final users = await _User.definition.query(db: db).orderBy('id').get();
      final posts = users.first.related<List<_Post>>('posts');
      expect(posts.map((p) => p.key), [10, 11]);
      expect(posts.first.related<_User>('author').key, 1);
      expect(
        posts.first.related<_User>('author').relationLoaded('posts'),
        isFalse,
      );
      expect(posts.first.related<List<_Tag>>('tags').single.key, 5);
      expect(selects, 4, reason: 'users, posts, authors, tags');
      expect(users.first.toJson()['posts'], hasLength(2));
    },
  );

  test('from the other side, and with a load by name', () async {
    final post = (await _Post.definition.query(db: db).find(10))!;
    final author = post.related<_User>('author');
    expect(author.related<List<_Post>>('posts').map((p) => p.key), [10, 11]);
    selects = 0;
    await author.load(['posts']);
    expect(author.related<List<_Post>>('posts'), hasLength(2));
    expect(selects, lessThan(8));
  });

  test('a load by name that comes to a row twice is not cut', () async {
    // A post names its author, and by name the author's posts are asked for:
    // each of those has its own author and tags.
    final post = (await _Post.definition
        .query(db: db)
        .with_('author.posts')
        .find(10))!;
    final posts = post.related<_User>('author').related<List<_Post>>('posts');
    expect(posts.map((p) => p.key), [10, 11]);
    expect(posts.first.related<_User>('author').key, 1);
    expect(posts.first.related<List<_Tag>>('tags').single.key, 5);
  });

  test('through a MorphTo', () async {
    final page = (await _Page.definition.query(db: db).find(1))!;
    final comment = page.related<List<_Comment>>('comments').single;
    expect(
      comment.related<_Page>('subject').relationLoaded('comments'),
      isFalse,
    );
    expect(selects, 3);
  });

  test('a tree is loaded down to its leaves', () async {
    final root = (await _Folder.definition.query(db: db).find(1))!;
    List<_Folder> under(_Folder folder) =>
        folder.related<List<_Folder>>('children');
    final deepest = under(under(under(root).single).single);
    expect(deepest.map((f) => f.key), [4, 5]);
    expect(under(deepest.first), isEmpty);
  });

  test('a tree whose levels come from one query keeps its leaves', () async {
    final all = await _Folder.definition
        .query(db: db)
        .whereIn('id', [1, 2])
        .orderBy('id')
        .get();
    List<_Folder> under(_Folder folder) =>
        folder.related<List<_Folder>>('children');
    for (final second in [under(all.first).single, all.last]) {
      final third = under(second).single;
      expect(under(third).map((f) => f.key), [4, 5]);
      expect(under(under(third).last), isEmpty);
    }
  });

  test('a tree beside rows that are each other\'s parent', () async {
    final all = await _Folder.definition
        .query(db: db)
        .whereIn('id', [1, 2, 8])
        .orderBy('id')
        .get();
    var folder = all.first;
    for (final key in [2, 3, 4]) {
      folder = folder.related<List<_Folder>>('children').first;
      expect(folder.key, key);
    }
    expect(folder.related<List<_Folder>>('children'), isEmpty);
  });

  test('rings of several lengths end once each was walked', () async {
    // Together they are back where they began after 5 * 7 * 11 levels.
    await db.table('folders').delete();
    var first = 1;
    final firsts = <int>[];
    for (final length in [5, 7, 11]) {
      firsts.add(first);
      await db.table('folders').insert([
        for (var i = 0; i < length; i++)
          {'id': first + i, 'parent_id': first + (i + length - 1) % length},
      ]);
      first += length;
    }
    selects = 0;
    final all = await _Folder.definition
        .query(db: db)
        .whereIn('id', firsts)
        .get();
    expect(selects, lessThanOrEqualTo(24));
    var folder = all.last;
    for (var i = 1; i < 11; i++) {
      folder = folder.related<List<_Folder>>('children').single;
      expect(folder.key, firsts.last + i);
    }
  });

  test('a row without a key beside one that is its own parent', () async {
    await db.statement('DROP TABLE folders');
    await db.statement('CREATE TABLE folders (id INTEGER, parent_id INTEGER)');
    await db.statement('INSERT INTO folders VALUES (8, 8), (NULL, 8)');
    final folder = (await _Folder.definition.query(db: db).find(8))!;
    final children = folder.related<List<_Folder>>('children');
    expect(children.map((f) => f.key), unorderedEquals([8, null]));
  });

  test('rows that are each other\'s parent end too', () async {
    final folder = (await _Folder.definition.query(db: db).find(8))!;
    final child = folder.related<List<_Folder>>('children').single;
    final again = child.related<List<_Folder>>('children').single;
    expect((child.key, again.key), (9, 8));
    expect(again.relationLoaded('children'), isFalse);
  });
}
