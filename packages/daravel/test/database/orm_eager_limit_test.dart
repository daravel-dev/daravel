import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

// A limit or offset inside an eager-load constraint applies per parent, as
// in Laravel 11+ (#869). Every fixture has several parents with more related
// rows each than the limit, so a limit applied to the whole batch shows.

final class GlCountry extends Model {
  static final ModelDefinition<GlCountry> definition =
      ModelDefinition<GlCountry>(
        table: 'gl_countries',
        factory: GlCountry.new,
        guarded: [],
        timestamps: false,
        relations: {
          'users': () => HasMany<GlUser>(
            () => GlUser.definition,
            foreignKey: 'country_id',
          ),
          'posts': () => HasManyThrough<GlPost>(
            () => GlPost.definition,
            through: () => GlUser.definition,
            firstKey: 'country_id',
            secondKey: 'user_id',
          ),
          'onePost': () => HasOneThrough<GlPost>(
            () => GlPost.definition,
            through: () => GlUser.definition,
            firstKey: 'country_id',
            secondKey: 'user_id',
          ),
        },
      );
  @override
  ModelDefinition<GlCountry> get modelDefinition => GlCountry.definition;
}

final class GlUser extends Model {
  static final ModelDefinition<GlUser> definition = ModelDefinition<GlUser>(
    table: 'gl_users',
    factory: GlUser.new,
    guarded: [],
    timestamps: false,
    relations: {
      'posts': () =>
          HasMany<GlPost>(() => GlPost.definition, foreignKey: 'user_id'),
    },
  );
  @override
  ModelDefinition<GlUser> get modelDefinition => GlUser.definition;
}

final class GlPost extends Model {
  static final ModelDefinition<GlPost> definition = ModelDefinition<GlPost>(
    table: 'gl_posts',
    factory: GlPost.new,
    guarded: [],
    timestamps: false,
    relations: {
      'author': () =>
          BelongsTo<GlUser>(() => GlUser.definition, foreignKey: 'user_id'),
      'comments': () =>
          HasMany<GlComment>(() => GlComment.definition, foreignKey: 'post_id'),
      'oneComment': () =>
          HasOne<GlComment>(() => GlComment.definition, foreignKey: 'post_id'),
      'topComment': () => HasOne<GlComment>(
        () => GlComment.definition,
        foreignKey: 'post_id',
      ).ofMany('rank', 'max'),
      'tags': () => BelongsToMany<GlTag>(
        () => GlTag.definition,
        pivotTable: 'gl_post_tag',
        foreignPivotKey: 'post_id',
        relatedPivotKey: 'tag_id',
        withPivot: ['note'],
      ),
      'notes': () =>
          MorphMany<GlNote>(() => GlNote.definition, morphName: 'notable'),
      'oneNote': () =>
          MorphOne<GlNote>(() => GlNote.definition, morphName: 'notable'),
      'labels': () => MorphToMany<GlTag>(
        () => GlTag.definition,
        morphName: 'labelable',
        pivotTable: 'gl_labelables',
        relatedPivotKey: 'tag_id',
      ),
    },
  );
  @override
  ModelDefinition<GlPost> get modelDefinition => GlPost.definition;
}

final class GlVideo extends Model {
  static final ModelDefinition<GlVideo> definition = ModelDefinition<GlVideo>(
    table: 'gl_videos',
    factory: GlVideo.new,
    guarded: [],
    timestamps: false,
    relations: {
      'notes': () =>
          MorphMany<GlNote>(() => GlNote.definition, morphName: 'notable'),
      'labels': () => MorphToMany<GlTag>(
        () => GlTag.definition,
        morphName: 'labelable',
        pivotTable: 'gl_labelables',
        relatedPivotKey: 'tag_id',
      ),
    },
  );
  @override
  ModelDefinition<GlVideo> get modelDefinition => GlVideo.definition;
}

final class GlComment extends Model {
  static final ModelDefinition<GlComment> definition =
      ModelDefinition<GlComment>(
        table: 'gl_comments',
        factory: GlComment.new,
        guarded: [],
        timestamps: false,
      );
  @override
  ModelDefinition<GlComment> get modelDefinition => GlComment.definition;
}

final class GlTag extends Model {
  static final ModelDefinition<GlTag> definition = ModelDefinition<GlTag>(
    table: 'gl_tags',
    factory: GlTag.new,
    guarded: [],
    timestamps: false,
    relations: {
      'labeledPosts': () => MorphedByMany<GlPost>(
        () => GlPost.definition,
        morphName: 'labelable',
        pivotTable: 'gl_labelables',
        foreignPivotKey: 'tag_id',
      ),
    },
  );
  @override
  ModelDefinition<GlTag> get modelDefinition => GlTag.definition;
}

final class GlNote extends Model {
  static final ModelDefinition<GlNote> definition = ModelDefinition<GlNote>(
    table: 'gl_notes',
    factory: GlNote.new,
    guarded: [],
    timestamps: false,
    relations: {
      'notable': () =>
          MorphTo(types: [() => GlPost.definition, () => GlVideo.definition]),
    },
  );
  @override
  ModelDefinition<GlNote> get modelDefinition => GlNote.definition;
}

const List<String> _tables = [
  'gl_countries',
  'gl_users',
  'gl_posts',
  'gl_videos',
  'gl_comments',
  'gl_tags',
  'gl_post_tag',
  'gl_notes',
  'gl_labelables',
];

/// Three countries of two users each; each user writes two posts, so post
/// `p` is user `(p + 1) ~/ 2`'s and country `c` holds posts `4c - 3` to
/// `4c`. Posts 1 to 3 (and videos 1 to 3, same ids on purpose) carry the
/// related rows the tests read.
Future<DatabaseManager> _database(DatabaseOpener open) async {
  final db = open();
  final schema = await freshSchema(db, _tables);
  await schema.create('gl_countries', (t) {
    t.id();
    t.string('name');
  });
  await schema.create('gl_users', (t) {
    t.id();
    t.integer('country_id');
    t.string('name');
  });
  await schema.create('gl_posts', (t) {
    t.id();
    t.integer('user_id');
    t.string('title');
  });
  await schema.create('gl_videos', (t) {
    t.id();
    t.string('title');
  });
  await schema.create('gl_comments', (t) {
    t.id();
    t.integer('post_id');
    t.string('body');
    t.integer('rank');
  });
  await schema.create('gl_tags', (t) {
    t.id();
    t.string('name');
  });
  await schema.create('gl_post_tag', (t) {
    t.integer('post_id');
    t.integer('tag_id');
    t.string('note');
  });
  await schema.create('gl_notes', (t) {
    t.id();
    t.morphs('notable');
    t.string('body');
  });
  await schema.create('gl_labelables', (t) {
    t.integer('tag_id');
    t.morphs('labelable');
  });

  for (var c = 1; c <= 3; c++) {
    await db.table('gl_countries').insert({'name': 'country$c'});
  }
  for (var u = 1; u <= 6; u++) {
    await db.table('gl_users').insert({
      'country_id': (u + 1) ~/ 2,
      'name': 'user$u',
    });
  }
  for (var p = 1; p <= 12; p++) {
    await db.table('gl_posts').insert({
      'user_id': (p + 1) ~/ 2,
      'title': 'post$p',
    });
  }
  for (var v = 1; v <= 3; v++) {
    await db.table('gl_videos').insert({'title': 'video$v'});
  }
  // Interleaved, so one post's comments do not have consecutive ids. Ranks
  // 2, 5, 5, 1, 3: a tie on 5.
  const ranks = [2, 5, 5, 1, 3];
  for (var i = 1; i <= 5; i++) {
    for (var p = 1; p <= 3; p++) {
      await db.table('gl_comments').insert({
        'post_id': p,
        'body': 'p${p}c$i',
        'rank': ranks[i - 1],
      });
    }
  }
  // Names b, a, b, c, a: ties on a and b.
  for (final name in ['b', 'a', 'b', 'c', 'a']) {
    await db.table('gl_tags').insert({'name': name});
  }
  for (var t = 1; t <= 5; t++) {
    for (var p = 1; p <= 3; p++) {
      await db.table('gl_post_tag').insert({
        'post_id': p,
        'tag_id': t,
        'note': 'p${p}t$t',
      });
      await db.table('gl_labelables').insert({
        'tag_id': t,
        'labelable_type': GlPost.definition.morphClass,
        'labelable_id': p,
      });
    }
  }
  for (var v = 1; v <= 3; v++) {
    await db.table('gl_labelables').insert({
      'tag_id': 1,
      'labelable_type': GlVideo.definition.morphClass,
      'labelable_id': v,
    });
  }
  for (var i = 1; i <= 4; i++) {
    for (var p = 1; p <= 3; p++) {
      for (final (prefix, type) in [
        ('pn', GlPost.definition.morphClass),
        ('vn', GlVideo.definition.morphClass),
      ]) {
        await db.table('gl_notes').insert({
          'notable_type': type,
          'notable_id': p,
          'body': '$prefix$p-$i',
        });
      }
    }
  }
  return db;
}

void main() {
  forEachDatabase(eagerLimitTests);
  group('grammar snapshots', groupLimitGrammarTests);
  group('a database without window functions', windowFunctionRefusalTests);
}

/// Also run on MySQL and MariaDB by daravel_mysql/test/orm_matrix_test.dart.
void eagerLimitTests(DatabaseOpener open) {
  late DatabaseManager db;

  setUp(() async {
    db = await _database(open);
    Relation.morphMap({}, false);
    Relation.requireMorphMap(false);
  });

  tearDown(() => db.closeAll());

  Future<List<GlPost>> posts(Map<String, RelationConstraint?> withs) async =>
      await GlPost.definition
          .query(db: db)
          .whereIn('id', [1, 2, 3])
          .orderBy('id')
          .with_(withs)
          .get();

  List<String> bodies(Model parent, String relation) => [
    for (final m in parent.related<List<Model>>(relation))
      m.getAttr<String>('body'),
  ];

  List<int> ids(Model parent, String relation) => [
    for (final m in parent.related<List<Model>>(relation)) m.getAttr<int>('id'),
  ];

  group('HasMany', () {
    test('a limit applies per parent, in the constraint order, ties by '
        'the related key in the direction of the last order', () async {
      final loaded = await posts({
        'comments': (q) => q.orderBy('rank', 'desc').limit(2),
      });
      for (final (i, post) in loaded.indexed) {
        final p = i + 1;
        expect(bodies(post, 'comments'), ['p${p}c3', 'p${p}c2']);
      }
    });

    test('ascending order: ties by the related key ascending', () async {
      final loaded = await posts({
        'comments': (q) => q.orderBy('rank').limit(2),
      });
      for (final (i, post) in loaded.indexed) {
        final p = i + 1;
        expect(bodies(post, 'comments'), ['p${p}c4', 'p${p}c1']);
      }
    });

    test('an offset with a limit skips per parent', () async {
      final loaded = await posts({
        'comments': (q) => q.orderBy('rank', 'desc').offset(1).limit(2),
      });
      for (final (i, post) in loaded.indexed) {
        final p = i + 1;
        expect(bodies(post, 'comments'), ['p${p}c2', 'p${p}c5']);
      }
    });

    test('an offset alone skips per parent and keeps the rest', () async {
      final loaded = await posts({
        'comments': (q) => q.orderBy('rank', 'desc').offset(3),
      });
      for (final (i, post) in loaded.indexed) {
        final p = i + 1;
        expect(bodies(post, 'comments'), ['p${p}c1', 'p${p}c4']);
      }
    });

    test('without an order, by the related key', () async {
      final loaded = await posts({'comments': (q) => q.limit(2)});
      for (final (i, post) in loaded.indexed) {
        final p = i + 1;
        expect(bodies(post, 'comments'), ['p${p}c1', 'p${p}c2']);
      }
    });

    test('limit(0) loads nothing for any parent', () async {
      final loaded = await posts({'comments': (q) => q.limit(0)});
      for (final post in loaded) {
        expect(post.related<List<Model>>('comments'), isEmpty);
      }
    });

    test('with selected columns, ordered by one left out', () async {
      final loaded = await posts({
        'comments:id,body': (q) => q.orderBy('rank', 'desc').limit(1),
      });
      for (final (i, post) in loaded.indexed) {
        final p = i + 1;
        expect(bodies(post, 'comments'), ['p${p}c3']);
        final comment = post.related<List<Model>>('comments').single;
        expect(comment.attributes.keys.toSet(), {'id', 'body', 'post_id'});
      }
    });

    test('with other conditions in the constraint', () async {
      final loaded = await posts({
        'comments': (q) => q.where('rank', '<', 5).orderBy('rank').limit(2),
      });
      for (final (i, post) in loaded.indexed) {
        final p = i + 1;
        expect(bodies(post, 'comments'), ['p${p}c4', 'p${p}c1']);
      }
    });

    test('nested eager loads limit each level per parent', () async {
      final countries = await GlCountry.definition
          .query(db: db)
          .orderBy('id')
          .with_(<String, RelationConstraint>{
            'users': (q) => q.orderBy('id', 'desc').limit(1),
            'users.posts': (q) => q.orderBy('id').limit(1),
          })
          .get();
      for (final (i, country) in countries.indexed) {
        final c = i + 1;
        final users = country.related<List<Model>>('users');
        expect([for (final u in users) u.getAttr<int>('id')], [2 * c]);
        // User u wrote posts 2u - 1 and 2u.
        expect(ids(users.single, 'posts'), [4 * c - 1]);
      }
    });
  });

  group('HasOne', () {
    test('an offset picks the next row of every parent', () async {
      final loaded = await posts({
        'oneComment': (q) => q.orderBy('rank', 'desc').offset(1),
      });
      for (final (i, post) in loaded.indexed) {
        final p = i + 1;
        expect(
          post.related<Model?>('oneComment')?.getAttr<String>('body'),
          'p${p}c2',
        );
      }
    });

    test('of many, with a limit, still one row for every parent', () async {
      final loaded = await posts({'topComment': (q) => q.limit(1)});
      for (final (i, post) in loaded.indexed) {
        final p = i + 1;
        // Rank 5 twice: the larger key, as ofMany breaks ties.
        expect(
          post.related<Model?>('topComment')?.getAttr<String>('body'),
          'p${p}c3',
        );
      }
    });
  });

  group('BelongsToMany', () {
    test('a limit applies per parent and keeps each parent\'s pivot', () async {
      final loaded = await posts({'tags': (q) => q.orderBy('name').limit(3)});
      for (final (i, post) in loaded.indexed) {
        final p = i + 1;
        final tags = post.related<List<Model>>('tags');
        expect([for (final t in tags) t.getAttr<int>('id')], [2, 5, 1]);
        expect(
          [for (final t in tags) t.pivot?['note']],
          ['p${p}t2', 'p${p}t5', 'p${p}t1'],
        );
        for (final tag in tags) {
          expect(tag.attributes, isNot(contains('laravel_row')));
          expect(tag.pivot, isNot(contains('laravel_row')));
        }
      }
    });

    test('an offset with a limit, descending', () async {
      final loaded = await posts({
        'tags': (q) => q.orderBy('name', 'desc').offset(1).limit(2),
      });
      for (final post in loaded) {
        // c(4), b(3), b(1), a(5), a(2): ties by key descending.
        expect(ids(post, 'tags'), [3, 1]);
      }
    });

    test('MorphToMany: per parent, other types left out', () async {
      final loaded = await posts({
        'labels': (q) => q.orderBy('name', 'desc').limit(2),
      });
      for (final post in loaded) {
        expect(ids(post, 'labels'), [4, 3]);
      }
      final videos = await GlVideo.definition.query(db: db).orderBy('id').with_(
        <String, RelationConstraint>{'labels': (q) => q.limit(2)},
      ).get();
      for (final video in videos) {
        expect(ids(video, 'labels'), [1]);
      }
    });

    test('MorphedByMany: per parent', () async {
      final tags = await GlTag.definition.query(db: db).orderBy('id').with_(
        <String, RelationConstraint>{
          'labeledPosts': (q) => q.orderBy('gl_posts.id', 'desc').limit(2),
        },
      ).get();
      expect(tags, hasLength(5));
      for (final tag in tags) {
        expect(ids(tag, 'labeledPosts'), [3, 2]);
      }
    });
  });

  group('HasManyThrough / HasOneThrough', () {
    test('a limit and offset apply per parent', () async {
      final countries = await GlCountry.definition
          .query(db: db)
          .orderBy('id')
          .with_(<String, RelationConstraint>{
            'posts': (q) => q.orderBy('gl_posts.id', 'desc').offset(1).limit(2),
          })
          .get();
      for (final (i, country) in countries.indexed) {
        final c = i + 1;
        expect(ids(country, 'posts'), [4 * c - 1, 4 * c - 2]);
        for (final post in country.related<List<Model>>('posts')) {
          expect(post.attributes[HasManyThrough.throughKeyAlias], c);
          expect(post.attributes, isNot(contains('laravel_row')));
        }
      }
    });

    test('HasOneThrough with an offset', () async {
      final countries = await GlCountry.definition
          .query(db: db)
          .orderBy('id')
          .with_(<String, RelationConstraint>{
            'onePost': (q) => q.orderBy('gl_posts.id').offset(2),
          })
          .get();
      for (final (i, country) in countries.indexed) {
        final c = i + 1;
        expect(
          country.related<Model?>('onePost')?.getAttr<int>('id'),
          4 * c - 1,
        );
      }
    });
  });

  group('morph relations', () {
    test(
      'MorphMany: per parent, another type with the same ids apart',
      () async {
        final loaded = await posts({
          'notes': (q) => q.orderBy('id', 'desc').limit(2),
        });
        for (final (i, post) in loaded.indexed) {
          final p = i + 1;
          expect(bodies(post, 'notes'), ['pn$p-4', 'pn$p-3']);
        }
      },
    );

    test('MorphOne with an offset', () async {
      final loaded = await posts({
        'oneNote': (q) => q.orderBy('id', 'desc').offset(1),
      });
      for (final (i, post) in loaded.indexed) {
        final p = i + 1;
        expect(
          post.related<Model?>('oneNote')?.getAttr<String>('body'),
          'pn$p-3',
        );
      }
    });

    test('MorphTo: a limit of one keeps every owner, an offset none', () async {
      final notes = await GlNote.definition.query(db: db).orderBy('id').with_(
        <String, RelationConstraint>{'notable': (q) => q.limit(1)},
      ).get();
      expect(notes, hasLength(24));
      for (final note in notes) {
        final owner = note.related<Model?>('notable');
        expect(owner?.getAttr<int>('id'), note.getAttr<int>('notable_id'));
      }
      final skipped = await GlNote.definition.query(db: db).with_(
        <String, RelationConstraint>{'notable': (q) => q.offset(1)},
      ).get();
      for (final note in skipped) {
        expect(note.related<Model?>('notable'), isNull);
      }
    });
  });

  group('BelongsTo', () {
    test('a limit of one keeps the owner of every parent', () async {
      final loaded = await posts({'author': (q) => q.limit(1)});
      expect(
        [for (final p in loaded) p.related<Model?>('author')?.key],
        [1, 1, 2],
      );
    });
  });

  group('the row number column', () {
    test('never reaches attributes, toJson, original or dirty state', () async {
      final loaded = await posts({
        'comments': (q) => q.orderBy('rank', 'desc').limit(2),
      });
      for (final post in loaded) {
        for (final comment in post.related<List<Model>>('comments')) {
          expect(comment.attributes, isNot(contains('laravel_row')));
          expect(comment.original, isNot(contains('laravel_row')));
          expect(comment.toJson(), isNot(contains('laravel_row')));
          expect(comment.isDirty(), isFalse);
        }
      }
    });
  });

  group('unchanged', () {
    test('a query that is not an eager load keeps its plain limit', () async {
      final post = (await GlPost.definition.query(db: db).find(1))!;
      final query = post.relatedQuery<GlComment>('comments').limit(2);
      expect(query.toSql(), isNot(contains('ROW_NUMBER')));
      expect(await query.get(), hasLength(2));
      expect(
        GlComment.definition.query(db: db).limit(2).offset(1).toSql(),
        isNot(contains('ROW_NUMBER')),
      );
    });

    test(
      'an eager load without a limit or offset reads no row number',
      () async {
        final (loaded, queries) = await db.captureQueries(
          () => posts({'comments': (q) => q.orderBy('rank', 'desc')}),
        );
        expect(loaded.first.related<List<Model>>('comments'), hasLength(5));
        expect(queries, hasLength(2));
        for (final query in queries) {
          expect(query.sql, isNot(contains('ROW_NUMBER')));
        }
        // No tiebreak on the key either: the order is the constraint's.
        expect(
          queries.last.sql,
          isNot(matches(RegExp(r'gl_comments.?\..?id'))),
        );
      },
    );
  });
}

/// The SQL of a group limit on every dialect, as Laravel 11's grammars
/// write it (`laravel_row`, `laravel_table`).
void groupLimitGrammarTests() {
  late DatabaseManager db;

  setUp(() {
    db = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'sqlite',
        connections: {
          'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
          'pgsql': ConnectionConfig(driver: 'pgsql', database: 'x'),
          'mysql': ConnectionConfig(driver: 'mysql', database: 'x'),
          'mariadb': ConnectionConfig(driver: 'mariadb', database: 'x'),
        },
      ),
    );
  });
  tearDown(() => db.closeAll());

  QueryBuilder query(String connection) => db
      .table('comments', connection: connection)
      .where('approved', true)
      .orderBy('rank', 'desc')
      .orderByRaw('length(body) > ?', [3])
      .offset(1)
      .groupLimit(2, 'post_id');

  test('SQLite', () {
    expect(
      query('sqlite').toSql(),
      'SELECT * FROM (SELECT *, ROW_NUMBER() OVER (PARTITION BY "post_id" '
      'ORDER BY "rank" DESC, length(body) > ?) AS "laravel_row" FROM '
      '"comments" WHERE "approved" = ?) AS "laravel_table" WHERE '
      '"laravel_row" > ? AND "laravel_row" <= ? ORDER BY "laravel_row"',
    );
    expect(query('sqlite').getBindings(), [3, true, 1, 3]);
  });

  test('PostgreSQL numbers the placeholders in order', () {
    expect(
      query('pgsql').toSql(),
      'SELECT * FROM (SELECT *, ROW_NUMBER() OVER (PARTITION BY "post_id" '
      r'ORDER BY "rank" DESC, length(body) > $1) AS "laravel_row" FROM '
      r'"comments" WHERE "approved" = $2) AS "laravel_table" WHERE '
      r'"laravel_row" > $3 AND "laravel_row" <= $4 ORDER BY "laravel_row"',
    );
  });

  test('MySQL and MariaDB', () {
    for (final connection in ['mysql', 'mariadb']) {
      expect(
        query(connection).toSql(),
        'SELECT * FROM (SELECT *, ROW_NUMBER() OVER (PARTITION BY `post_id` '
        'ORDER BY `rank` DESC, length(body) > ?) AS `laravel_row` FROM '
        '`comments` WHERE `approved` = ?) AS `laravel_table` WHERE '
        '`laravel_row` > ? AND `laravel_row` <= ? ORDER BY `laravel_row`',
      );
    }
  });

  test('a limit alone, without an order, selected columns', () {
    expect(
      db
          .table('comments')
          .select(['id', 'body'])
          .groupLimit(3, 'comments.post_id')
          .toSql(),
      'SELECT * FROM (SELECT "id", "body", ROW_NUMBER() OVER (PARTITION BY '
      '"comments"."post_id") AS "laravel_row" FROM "comments") AS '
      '"laravel_table" WHERE "laravel_row" <= ? ORDER BY "laravel_row"',
    );
  });

  test('a negative value removes the limit, and with it the group limit', () {
    expect(
      db.table('comments').groupLimit(-1, 'post_id').toSql(),
      'SELECT * FROM "comments"',
    );
  });

  test('an aggregate ignores the group limit, as it ignores a limit', () async {
    await db.statement('CREATE TABLE comments (post_id INTEGER)');
    await db.table('comments').insert([
      for (final post in [1, 1, 1, 2, 2]) {'post_id': post},
    ]);
    expect(await db.table('comments').groupLimit(1, 'post_id').count(), 5);
    expect(await db.table('comments').groupLimit(1, 'post_id').get(), [
      {'post_id': 1},
      {'post_id': 2},
    ]);
  });
}

/// A server that reports [version] and records every other query.
final class _VersionDriver implements DatabaseDriver {
  _VersionDriver(this.dialect, this.version);

  @override
  String get name => 'main';
  @override
  final SqlDialect dialect;
  final String version;
  int versionQueries = 0;
  final List<String> queries = [];

  @override
  bool get isConnected => true;
  @override
  Future<void> connect() async {}
  @override
  Future<void> close() async {}
  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) async {
    if (sql.toLowerCase().contains('version()')) {
      versionQueries++;
      return [
        {'v': version},
      ];
    }
    queries.add(sql);
    return const [];
  }

  @override
  Future<int> execute(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) async => 0;
  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) async => null;
  @override
  Future<T> transaction<T>(Future<T> Function(QueryExecutor tx) body) =>
      body(this);
}

void windowFunctionRefusalTests() {
  final opened = <DatabaseManager>[];
  tearDown(() async {
    for (final db in opened) {
      await db.closeAll();
    }
    opened.clear();
  });

  (DatabaseManager, _VersionDriver) server(String driver, String version) {
    final fake = _VersionDriver(switch (driver) {
      'sqlite' => SqlDialect.sqlite,
      'pgsql' => SqlDialect.postgres,
      'mariadb' => SqlDialect.mariadb,
      _ => SqlDialect.mysql,
    }, version);
    final db = DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'main',
        connections: {'main': ConnectionConfig(driver: driver, database: 'x')},
      ),
      drivers: {driver: (_, _) => fake},
    );
    opened.add(db);
    return (db, fake);
  }

  Future<void> eagerLoad(DatabaseManager db) async {
    final post = GlPost.definition.newInstance({'id': 1}, db)..exists = true;
    await GlPost.definition
        .query(db: db)
        .loadRelationsOn([post], {'comments': (q) => q.limit(2)});
  }

  for (final (driver, version) in [
    ('mysql', '5.7.44'),
    ('mysql', '8.0.1-dmr'),
    ('mysql', '10.1.48-MariaDB'),
    ('mariadb', '10.1.48-MariaDB-1~bionic'),
    ('mariadb', '5.5.5-10.1.48-MariaDB'),
    ('sqlite', '3.24.0'),
  ]) {
    test('$driver $version: refused before the query runs', () async {
      final (db, fake) = server(driver, version);
      await expectLater(
        eagerLoad(db),
        throwsA(
          isA<UnsupportedError>().having(
            (e) => e.message,
            'message',
            allOf(contains(version), contains('window functions')),
          ),
        ),
      );
      expect(fake.queries, isEmpty);
    });
  }

  test('a group limit whose limit was removed runs on an old server', () async {
    final (db, fake) = server('sqlite', '3.24.0');
    await db.table('comments').groupLimit(-1, 'post_id').get();
    expect(fake.versionQueries, 0);
    expect(fake.queries, ['SELECT * FROM "comments"']);
  });

  for (final (driver, version, probes) in [
    ('mysql', '8.0.36', 1),
    ('mysql', '8.4.3', 1),
    ('mysql', '10.2.44-MariaDB', 1),
    ('mariadb', '11.4.2-MariaDB-ubu2404', 1),
    ('mariadb', '10.2.0-MariaDB', 1),
    ('mariadb', '5.5.5-10.2.44-MariaDB', 1),
    ('sqlite', '3.25.0', 1),
    ('sqlite', '3.46.1', 1),
    ('pgsql', '9.6', 0),
  ]) {
    test('$driver $version: runs, asking the version at most once', () async {
      final (db, fake) = server(driver, version);
      await eagerLoad(db);
      await eagerLoad(db);
      expect(fake.versionQueries, probes);
      expect(fake.queries, hasLength(2));
      expect(fake.queries.first, contains('ROW_NUMBER() OVER'));
    });
  }
}
