import 'dart:async';

import 'package:daravel/daravel.dart';
// The per-parent bounds are internal to eager loading; the grammar
// snapshots build them directly.
import 'package:daravel/src/database/query/group_limit.dart';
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
      'scopedComments': () => HasMany<GlScopedComment>(
        () => GlScopedComment.definition,
        foreignKey: 'post_id',
      ),
      'limitedComments': () => HasMany<GlLimitedComment>(
        () => GlLimitedComment.definition,
        foreignKey: 'post_id',
      ),
      'bodyComments': () => HasMany<GlBodyComment>(
        () => GlBodyComment.definition,
        foreignKey: 'post_id',
      ),
      'rows': () =>
          HasMany<GlRow>(() => GlRow.definition, foreignKey: 'post_id'),
      'oneComment': () =>
          HasOne<GlComment>(() => GlComment.definition, foreignKey: 'post_id'),
      'topComment': () => HasOne<GlComment>(
        () => GlComment.definition,
        foreignKey: 'post_id',
      ).ofMany('points', 'max'),
      'tags': () => BelongsToMany<GlTag>(
        () => GlTag.definition,
        pivotTable: 'gl_post_tag',
        foreignPivotKey: 'post_id',
        relatedPivotKey: 'tag_id',
        withPivot: ['note'],
        withTimestamps: true,
      ),
      'scopedTags': () => BelongsToMany<GlScopedTag>(
        () => GlScopedTag.definition,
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
        relations: {
          'votes': () => HasMany<GlVote>(
            () => GlVote.definition,
            foreignKey: 'comment_id',
          ),
        },
      );
  @override
  ModelDefinition<GlComment> get modelDefinition => GlComment.definition;
}

/// The comments, ordered by a global scope.
final class GlScopedComment extends Model {
  static final ModelDefinition<GlScopedComment> definition =
      ModelDefinition<GlScopedComment>(
        table: 'gl_comments',
        factory: GlScopedComment.new,
        guarded: [],
        timestamps: false,
        globalScopes: [(q) => q.orderBy('points', 'desc')],
      );
  @override
  ModelDefinition<GlScopedComment> get modelDefinition =>
      GlScopedComment.definition;
}

/// The comments, limited by a global scope.
final class GlLimitedComment extends Model {
  static final ModelDefinition<GlLimitedComment> definition =
      ModelDefinition<GlLimitedComment>(
        table: 'gl_comments',
        factory: GlLimitedComment.new,
        guarded: [],
        timestamps: false,
        globalScopes: [(q) => q.orderBy('id').limit(1)],
      );
  @override
  ModelDefinition<GlLimitedComment> get modelDefinition =>
      GlLimitedComment.definition;
}

/// The comments, whose global scope selects only their body.
final class GlBodyComment extends Model {
  static final ModelDefinition<GlBodyComment> definition =
      ModelDefinition<GlBodyComment>(
        table: 'gl_comments',
        factory: GlBodyComment.new,
        guarded: [],
        timestamps: false,
        globalScopes: [
          (q) => q.select(['body']).orderBy('body').limit(2),
        ],
      );
  @override
  ModelDefinition<GlBodyComment> get modelDefinition =>
      GlBodyComment.definition;
}

final class GlVote extends Model {
  static final ModelDefinition<GlVote> definition = ModelDefinition<GlVote>(
    table: 'gl_votes',
    factory: GlVote.new,
    guarded: [],
    timestamps: false,
  );
  @override
  ModelDefinition<GlVote> get modelDefinition => GlVote.definition;
}

/// A table with a real `laravel_row` column.
final class GlRow extends Model {
  static final ModelDefinition<GlRow> definition = ModelDefinition<GlRow>(
    table: 'gl_rows',
    factory: GlRow.new,
    guarded: [],
    timestamps: false,
  );
  @override
  ModelDefinition<GlRow> get modelDefinition => GlRow.definition;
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

/// The tags, whose global scope selects every column of their table.
final class GlScopedTag extends Model {
  static final ModelDefinition<GlScopedTag> definition =
      ModelDefinition<GlScopedTag>(
        table: 'gl_tags',
        factory: GlScopedTag.new,
        guarded: [],
        timestamps: false,
        globalScopes: [
          (q) => q.select(['gl_tags.*']),
        ],
      );
  @override
  ModelDefinition<GlScopedTag> get modelDefinition => GlScopedTag.definition;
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
  'gl_votes',
  'gl_rows',
  'gl_tags',
  'gl_post_tag',
  'gl_notes',
  'gl_labelables',
];

/// Points of comments 1 to 5 of a post: ties on 5 and on 1.
const List<int> _points = [2, 5, 5, 1, 1];

/// Votes of comments 1 to 5 of a post: a tie on 3.
const List<int> _votes = [0, 2, 1, 3, 3];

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
    t.integer('points');
  });
  await schema.create('gl_votes', (t) {
    t.id();
    t.integer('comment_id');
  });
  await schema.create('gl_rows', (t) {
    t.id();
    t.integer('post_id');
    t.integer('laravel_row');
  });
  await schema.create('gl_tags', (t) {
    t.id();
    t.string('name');
    t.timestamp('created_at');
  });
  await schema.create('gl_post_tag', (t) {
    t.integer('post_id');
    t.integer('tag_id');
    t.string('note');
    t.timestamps();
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

  await db.table('gl_countries').insert([
    for (var c = 1; c <= 3; c++) {'name': 'country$c'},
  ]);
  await db.table('gl_users').insert([
    for (var u = 1; u <= 6; u++) {'country_id': (u + 1) ~/ 2, 'name': 'user$u'},
  ]);
  await db.table('gl_posts').insert([
    for (var p = 1; p <= 12; p++) {'user_id': (p + 1) ~/ 2, 'title': 'post$p'},
  ]);
  await db.table('gl_videos').insert([
    for (var v = 1; v <= 3; v++) {'title': 'video$v'},
  ]);
  // Interleaved, so one post's comments do not have consecutive ids:
  // comment i of post p has id 3 * (i - 1) + p.
  await db.table('gl_comments').insert([
    for (var i = 1; i <= 5; i++)
      for (var p = 1; p <= 3; p++)
        {'post_id': p, 'body': 'p${p}c$i', 'points': _points[i - 1]},
  ]);
  await db.table('gl_votes').insert([
    for (var i = 1; i <= 5; i++)
      for (var p = 1; p <= 3; p++)
        for (var v = 0; v < _votes[i - 1]; v++) {'comment_id': 3 * (i - 1) + p},
  ]);
  await db.table('gl_rows').insert([
    for (var i = 1; i <= 3; i++)
      for (var p = 1; p <= 3; p++) {'post_id': p, 'laravel_row': 100 * p + i},
  ]);
  // Names b, a, b, c, a: ties on a and b. Created in the reverse order of
  // their ids, and attached to posts in their order.
  await db.table('gl_tags').insert([
    for (final (i, name) in ['b', 'a', 'b', 'c', 'a'].indexed)
      {'name': name, 'created_at': '2026-01-0${5 - i} 00:00:00'},
  ]);
  await db.table('gl_post_tag').insert([
    for (var t = 1; t <= 5; t++)
      for (var p = 1; p <= 3; p++)
        {
          'post_id': p,
          'tag_id': t,
          'note': 'p${p}t$t',
          'created_at': '2026-02-0$t 00:00:00',
          'updated_at': '2026-02-0$t 00:00:00',
        },
  ]);
  await db.table('gl_labelables').insert([
    for (var t = 1; t <= 5; t++)
      for (var p = 1; p <= 3; p++)
        {
          'tag_id': t,
          'labelable_type': GlPost.definition.morphClass,
          'labelable_id': p,
        },
    for (var v = 1; v <= 3; v++)
      {
        'tag_id': 1,
        'labelable_type': GlVideo.definition.morphClass,
        'labelable_id': v,
      },
  ]);
  await db.table('gl_notes').insert([
    for (var i = 1; i <= 4; i++)
      for (var p = 1; p <= 3; p++)
        for (final (prefix, type) in [
          ('pn', GlPost.definition.morphClass),
          ('vn', GlVideo.definition.morphClass),
        ])
          {'notable_type': type, 'notable_id': p, 'body': '$prefix$p-$i'},
  ]);
  return db;
}

void main() {
  forEachDatabase(eagerLimitTests);
  group('grammar snapshots', groupLimitGrammarTests);
  group('a database without window functions', windowFunctionRefusalTests);
  group('the version read and transactions', versionReadTransactionTests);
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

  /// Expects the [relation] of posts 1 to 3 to be comments [numbers] of each.
  Future<void> expectComments(
    String relation,
    RelationConstraint? constraint,
    List<int> numbers,
  ) async {
    final loaded = await posts({relation: constraint});
    for (final (i, post) in loaded.indexed) {
      final p = i + 1;
      expect(bodies(post, relation), [
        for (final n in numbers) 'p${p}c$n',
      ], reason: 'post $p');
    }
  }

  group('HasMany', () {
    test('a limit applies per parent, in the constraint order, ties by '
        'the related key in the direction of the last order', () async {
      await expectComments(
        'comments',
        (q) => q.orderBy('points', 'desc').limit(2),
        [3, 2],
      );
    });

    test('ascending order: ties by the related key ascending', () async {
      await expectComments('comments', (q) => q.orderBy('points').limit(2), [
        4,
        5,
      ]);
    });

    test('an offset with a limit skips per parent', () async {
      await expectComments(
        'comments',
        (q) => q.orderBy('points', 'desc').offset(1).limit(2),
        [2, 1],
      );
    });

    test('an offset alone skips per parent and keeps the rest', () async {
      await expectComments(
        'comments',
        (q) => q.orderBy('points', 'desc').offset(3),
        [5, 4],
      );
    });

    test('without an order, by the related key', () async {
      await expectComments('comments', (q) => q.limit(2), [1, 2]);
    });

    test('a raw order: ties by the related key ascending', () async {
      await expectComments(
        'comments',
        (q) => q.orderByRaw('points DESC').limit(2),
        [2, 3],
      );
    });

    test('limit(0) loads nothing for any parent', () async {
      final loaded = await posts({'comments': (q) => q.limit(0)});
      for (final post in loaded) {
        expect(post.related<List<Model>>('comments'), isEmpty);
      }
    });

    test('with selected columns, ordered by one left out', () async {
      final loaded = await posts({
        'comments:id,body': (q) => q.orderBy('points', 'desc').limit(1),
      });
      for (final (i, post) in loaded.indexed) {
        final p = i + 1;
        expect(bodies(post, 'comments'), ['p${p}c3']);
        final comment = post.related<List<Model>>('comments').single;
        expect(comment.attributes.keys.toSet(), {'id', 'body', 'post_id'});
      }
    });

    test('with other conditions in the constraint', () async {
      await expectComments(
        'comments',
        (q) => q.where('points', '<', 5).orderBy('points').limit(2),
        [4, 5],
      );
    });

    test('ordered by an alias of the select list', () async {
      final loaded = await posts({
        'comments': (q) => q
            .select(['gl_comments.*'])
            .selectRaw('points * 10 AS weight')
            .orderBy('weight', 'desc')
            .limit(2),
      });
      for (final (i, post) in loaded.indexed) {
        final p = i + 1;
        expect(bodies(post, 'comments'), ['p${p}c3', 'p${p}c2']);
        expect(
          post.related<List<Model>>('comments').first.getAttr<int>('weight'),
          50,
        );
      }
    });

    test('ordered by a withCount column', () async {
      final loaded = await posts({
        'comments': (q) =>
            q.withCount('votes').orderBy('votes_count', 'desc').limit(1),
      });
      for (final (i, post) in loaded.indexed) {
        final p = i + 1;
        expect(bodies(post, 'comments'), ['p${p}c5']);
        final comment = post.related<List<Model>>('comments').single;
        expect(comment.getAttr<int>('votes_count'), 3);
      }
    });

    test('ordered by an alias of a raw select of several columns', () async {
      final loaded = await posts({
        'comments': (q) => q
            .selectRaw('id, post_id, body, points * 10 AS weight')
            .orderBy('weight', 'desc')
            .limit(1),
      });
      for (final (i, post) in loaded.indexed) {
        final p = i + 1;
        expect(bodies(post, 'comments'), ['p${p}c3']);
        expect(
          post.related<List<Model>>('comments').single.getAttr<int>('weight'),
          50,
        );
      }
    });

    test('ordered by an alias written without AS', () async {
      final loaded = await posts({
        'comments': (q) => q
            .select(['gl_comments.*'])
            .selectRaw('points * 10 weight')
            .orderBy('weight', 'desc')
            .limit(1),
      });
      for (final (i, post) in loaded.indexed) {
        expect(bodies(post, 'comments'), ['p${i + 1}c3']);
      }
    });

    test('ordered by the alias of a window function', () async {
      final loaded = await posts({
        'comments': (q) => q
            .selectRaw(
              'gl_comments.*, DENSE_RANK() OVER (ORDER BY points) AS score',
            )
            .orderBy('score', 'desc')
            .limit(2),
      });
      for (final (i, post) in loaded.indexed) {
        final p = i + 1;
        expect(bodies(post, 'comments'), ['p${p}c3', 'p${p}c2']);
        expect(
          [
            for (final c in post.related<List<Model>>('comments'))
              c.getAttr<int>('score'),
          ],
          [3, 3],
        );
      }
    });

    test(
      'ordered by a volatile alias: numbered by the value selected',
      () async {
        final random = switch (db.dialectOf()) {
          SqlDialect.mysql || SqlDialect.mariadb => 'RAND()',
          _ => 'random()',
        };
        // Five comments a post: a second evaluation of the alias shows.
        final (loaded, queries) = await db.captureQueries(
          () => posts({
            'comments': (q) => q
                .select(['gl_comments.*'])
                .selectRaw('$random AS score')
                .orderBy('score', 'desc')
                .limit(2),
          }),
        );
        for (final post in loaded) {
          final scores = [
            for (final c in post.related<List<Model>>('comments'))
              c.getAttr<num>('score'),
          ];
          expect(scores, hasLength(2));
          expect(scores.first, greaterThanOrEqualTo(scores.last));
        }
        expect(random.allMatches(queries.last.sql), hasLength(1));
      },
    );

    test('grouped by an alias with a binding, ordered by it', () async {
      final loaded = await posts({
        'comments': (q) => q
            .select(['post_id'])
            .selectRaw('points * ? AS weight', [10])
            .groupBy(['post_id', 'weight'])
            .orderBy('weight', 'desc')
            .limit(2),
      });
      for (final post in loaded) {
        expect(
          [
            for (final c in post.related<List<Model>>('comments'))
              c.getAttr<int>('weight'),
          ],
          [50, 20],
        );
      }
    });

    test('a raw order of several parts, with a binding', () async {
      // Distance to 1: 1, 4, 4, 0, 0.
      await expectComments(
        'comments',
        (q) => q.orderByRaw('ABS(points - ?) ASC, id DESC', [1]).limit(3),
        [5, 4, 1],
      );
    });

    test('a raw order with a ? in a string, before a binding', () async {
      await expectComments(
        'comments',
        (q) => q
            .orderByRaw(
              "CASE WHEN body = 'why?' THEN 0 ELSE 1 END, "
              'ABS(points - ?) ASC, id DESC',
              [1],
            )
            .limit(3),
        [5, 4, 1],
      );
    });

    test(
      'postgres: a raw order with the operator ??, before a binding',
      () async {
        if (db.dialectOf() != SqlDialect.postgres) {
          return;
        }
        await expectComments(
          'comments',
          (q) => q
              .orderByRaw(
                "('{\"a\": 1}'::jsonb ?? 'a') DESC, "
                'ABS(points - ?) ASC, id DESC',
                [1],
              )
              .limit(3),
          [5, 4, 1],
        );
      },
    );

    test('a raw order naming an alias of the selection ranks by it', () async {
      final loaded = await posts({
        'comments': (q) => q
            .select(['gl_comments.*'])
            .selectRaw('points * 2 AS score')
            .orderByRaw('score DESC')
            .limit(2),
      });
      for (final (i, post) in loaded.indexed) {
        final p = i + 1;
        // 10 twice: ties ascending after a raw order.
        expect(bodies(post, 'comments'), ['p${p}c2', 'p${p}c3']);
      }
    });

    test(
      'a raw order using an alias inside an expression is refused',
      () async {
        await expectLater(
          posts({
            'comments': (q) => q
                .select(['gl_comments.*'])
                .selectRaw('points * 2 AS score')
                .orderByRaw('score * 2 DESC')
                .limit(2),
          }),
          throwsA(
            isA<UnsupportedError>().having(
              (e) => e.message,
              'message',
              allOf(contains('score'), contains('alias')),
            ),
          ),
        );
      },
    );

    test('a raw wildcard is not selected twice with the parent key', () async {
      final (loaded, queries) = await db.captureQueries(
        () => posts({
          'comments': (q) =>
              q.selectRaw('gl_comments.*').orderBy('id').limit(2),
        }),
      );
      for (final (i, post) in loaded.indexed) {
        final p = i + 1;
        expect(bodies(post, 'comments'), ['p${p}c1', 'p${p}c2']);
      }
      expect(
        queries.last.sql,
        isNot(contains('gl_comments.*, "gl_comments"."post_id"')),
      );
    });

    test(
      'a global scope selecting other columns keeps the parent key',
      () async {
        await expectComments('bodyComments', null, [1, 2]);
        await expectComments('bodyComments', (q) => q.distinct(), [1, 2]);
      },
    );

    test('a name Daravel reserves is refused in the selection', () async {
      await expectLater(
        posts({
          'comments': (q) => q
              .select(['gl_comments.*'])
              .selectRaw('1 AS ${GroupLimit.rowNumberColumn}')
              .limit(1),
        }),
        throwsA(
          isA<UnsupportedError>().having(
            (e) => e.message,
            'message',
            contains('reserved'),
          ),
        ),
      );
    });

    test('DISTINCT ordered by a column selected under an alias', () async {
      final loaded = await posts({
        'comments': (q) => q
            .select(['gl_comments.post_id', 'gl_comments.points as score'])
            .distinct()
            .orderBy('gl_comments.points', 'desc')
            .limit(2),
      });
      for (final post in loaded) {
        expect(
          [
            for (final c in post.related<List<Model>>('comments'))
              c.getAttr<int>('score'),
          ],
          [5, 2],
        );
      }
    });

    test(
      'DISTINCT ordered by a column it does not select is refused',
      () async {
        await expectLater(
          posts({
            'comments': (q) => q
                .select(['gl_comments.post_id', 'gl_comments.body'])
                .distinct()
                .orderBy('points')
                .limit(1),
          }),
          throwsA(
            isA<UnsupportedError>().having(
              (e) => e.message,
              'message',
              allOf(contains('DISTINCT'), contains('points')),
            ),
          ),
        );
      },
    );

    test('DISTINCT with the key selected under an alias: ties by it', () async {
      final (loaded, queries) = await db.captureQueries(
        () => posts({
          'comments': (q) => q
              .select([
                'gl_comments.id as comment_id',
                'gl_comments.post_id',
                'gl_comments.points',
              ])
              .distinct()
              .orderBy('points', 'desc')
              .limit(1),
        }),
      );
      for (final (i, post) in loaded.indexed) {
        final comment = post.related<List<Model>>('comments').single;
        // Comments 2 and 3 have 5 points: the larger key.
        expect(comment.getAttr<int>('comment_id'), 6 + i + 1);
      }
      expect(queries.last.sql, matches(RegExp(r'comment_id.? DESC\)')));
    });

    test('joined, without a selection: the related columns only, a bare '
        'order read from the related table', () async {
      final loaded = await posts({
        'comments': (q) => q
            .join('gl_posts', 'gl_posts.id', '=', 'gl_comments.post_id')
            .orderBy('id', 'desc')
            .limit(2),
      });
      for (final (i, post) in loaded.indexed) {
        final p = i + 1;
        final comments = post.related<List<Model>>('comments');
        expect(bodies(post, 'comments'), ['p${p}c5', 'p${p}c4']);
        expect(comments.first.getAttr<int>('id'), 12 + p);
        expect(comments.first.attributes, isNot(contains('title')));
      }
    });

    test('DISTINCT rows are made distinct before they are numbered', () {
      return expectComments(
        'comments',
        (q) => q
            // Five labels per post, and more for videos of the same id: each
            // comment comes back several times before DISTINCT.
            .join(
              'gl_labelables',
              'gl_labelables.labelable_id',
              '=',
              'gl_comments.post_id',
            )
            .select(['gl_comments.*'])
            .distinct()
            .orderBy('gl_comments.points', 'desc')
            .limit(3),
        [3, 2, 1],
      );
    });

    test('DISTINCT without the key selected: no tiebreak on it', () async {
      final loaded = await posts({
        'comments': (q) => q
            .select(['gl_comments.post_id', 'gl_comments.points'])
            .distinct()
            .orderBy('points', 'desc')
            .limit(2),
      });
      for (final post in loaded) {
        final comments = post.related<List<Model>>('comments');
        expect([for (final c in comments) c.getAttr<int>('points')], [5, 2]);
      }
    });

    test('a grouped constraint: no tiebreak on the key', () async {
      final (loaded, queries) = await db.captureQueries(
        () => posts({
          'comments': (q) => q
              .select(['post_id', 'points'])
              .groupBy(['post_id', 'points'])
              .havingRaw('COUNT(*) > ?', [1])
              .orderBy('points', 'desc')
              .offset(1)
              .limit(1),
        }),
      );
      for (final post in loaded) {
        final comments = post.related<List<Model>>('comments');
        expect([for (final c in comments) c.getAttr<int>('points')], [1]);
      }
      // An ungrouped `id` in the window: PostgreSQL and strict MySQL refuse
      // it, which SQLite does not show.
      expect(queries.last.sql, contains('ROW_NUMBER'));
      expect(queries.last.sql, isNot(matches(RegExp(r'gl_comments.?\..?id'))));
    });

    test('a global scope\'s order comes before the tiebreak', () async {
      await expectComments('scopedComments', (q) => q.limit(2), [3, 2]);
    });

    test('a global scope\'s limit applies per parent too', () async {
      await expectComments('limitedComments', null, [1]);
    });

    test('a real laravel_row column is read and kept', () async {
      final loaded = await posts({
        'rows': (q) => q.orderBy('id', 'desc').limit(1),
      });
      for (final (i, post) in loaded.indexed) {
        final p = i + 1;
        final row = post.related<List<Model>>('rows').single;
        expect(row.getAttr<int>('laravel_row'), 100 * p + 3);
        expect(row.attributes, isNot(contains(GroupLimit.rowNumberColumn)));
      }
    });

    test('a union or a row lock with a limit is refused before the query '
        'runs', () async {
      for (final RelationConstraint constraint in [
        (q) => q.limit(1).builder.union(db.table('gl_comments')),
        (q) => q.lockForUpdate().limit(1),
      ]) {
        final (_, queries) = await db.captureQueries(
          () => expectLater(
            posts({'comments': constraint}),
            throwsA(
              isA<UnsupportedError>().having(
                (e) => e.message,
                'message',
                contains('applies to each parent'),
              ),
            ),
          ),
        );
        expect(queries, hasLength(1), reason: 'only the posts were read');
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

    test('a collection load with a constraint', () async {
      final loaded = await GlPost.definition
          .query(db: db)
          .whereIn('id', [1, 2, 3])
          .orderBy('id')
          .get();
      await loaded.load(<String, RelationConstraint>{
        'comments': (q) => q.orderBy('points', 'desc').limit(1),
      });
      for (final (i, post) in loaded.indexed) {
        expect(bodies(post, 'comments'), ['p${i + 1}c3']);
      }
    });

    test('501 parents, over two batches of keys', () async {
      final first = await db.table('gl_posts').max('id') as int;
      // Batched under SQLite's former limit of 999 bound values.
      final bulkPosts = [
        for (var i = 1; i <= 501; i++) {'user_id': 6, 'title': 'bulk$i'},
      ];
      for (var i = 0; i < bulkPosts.length; i += 400) {
        final end = i + 400 > bulkPosts.length ? bulkPosts.length : i + 400;
        await db.table('gl_posts').insert(bulkPosts.sublist(i, end));
      }
      final rows = [
        for (var p = first + 1; p <= first + 501; p++)
          for (final points in [1, 2])
            {'post_id': p, 'body': 'b$p-$points', 'points': points},
      ];
      for (var i = 0; i < rows.length; i += 200) {
        final end = i + 200 > rows.length ? rows.length : i + 200;
        await db.table('gl_comments').insert(rows.sublist(i, end));
      }
      final bulk = await GlPost.definition
          .query(db: db)
          .where('id', '>', first)
          .with_(<String, RelationConstraint>{
            'comments': (q) => q.orderBy('points', 'desc').limit(1),
          })
          .get();
      expect(bulk, hasLength(501));
      for (final post in bulk) {
        expect(bodies(post, 'comments'), ['b${post.key}-2']);
      }
    });
  });

  group('HasOne', () {
    test('an offset picks the next row of every parent', () async {
      final loaded = await posts({
        'oneComment': (q) => q.orderBy('points', 'desc').offset(1),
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
        // Points 5 twice: the larger key, as ofMany breaks ties.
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
          expect(tag.attributes, isNot(contains(GroupLimit.rowNumberColumn)));
          expect(tag.pivot, isNot(contains(GroupLimit.rowNumberColumn)));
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

    test('a bare column the pivot also has is the related table\'s', () async {
      final loaded = await posts({
        'tags': (q) => q.orderBy('created_at').limit(2),
      });
      for (final post in loaded) {
        expect(ids(post, 'tags'), [5, 4]);
      }
    });

    test(
      'an explicit wildcard keeps the pivot, with and without a limit',
      () async {
        for (final (RelationConstraint constraint, expected) in [
          ((q) => q.select(['gl_tags.*']).orderBy('id').limit(2), [1, 2]),
          ((q) => q.select(['gl_tags.*']).orderBy('id'), [1, 2, 3, 4, 5]),
        ]) {
          final loaded = await posts({'tags': constraint});
          for (final (i, post) in loaded.indexed) {
            final p = i + 1;
            expect(ids(post, 'tags'), expected);
            expect(
              post.related<List<Model>>('tags').first.pivot?['note'],
              'p${p}t1',
            );
          }
        }
      },
    );

    test('DISTINCT, by the pivot key of each parent', () async {
      final loaded = await posts({
        'tags': (q) => q.distinct().orderBy('name').limit(2),
      });
      for (final post in loaded) {
        expect(ids(post, 'tags'), [2, 5]);
      }
    });

    test(
      'a constraint selecting no column list keeps the related columns',
      () async {
        final loaded = await posts({
          'tags': (q) => q.select([]).orderBy('id', 'desc').limit(1),
        });
        for (final (i, post) in loaded.indexed) {
          expect(ids(post, 'tags'), [5]);
          expect(
            post.related<List<Model>>('tags').single.pivot?['note'],
            'p${i + 1}t5',
          );
        }
      },
    );

    test('a joined `*`, raw or not, reads only the related table\'s '
        'columns', () async {
      for (final RelationConstraint constraint in [
        (q) => q.select(['*']).orderBy('id').limit(1),
        (q) => q.selectRaw('*').orderBy('id').limit(1),
        (q) => q.addSelect(['gl_tags.*']).orderBy('id').limit(1),
        (q) => q.selectRaw('gl_tags.*').orderBy('id').limit(1),
        (q) => q.select(['*', 'gl_tags.*']).orderBy('id').limit(1),
      ]) {
        final sqls = <String>[];
        final stop = db.listen((event) => sqls.add(event.sql));
        final List<GlPost> loaded;
        try {
          loaded = await posts({'tags': constraint});
        } finally {
          stop();
        }
        // A derived table refuses two columns of one name (MySQL, MariaDB),
        // and PostgreSQL finds an order by one of them ambiguous.
        final tags = sqls.singleWhere((sql) => sql.contains('gl_post_tag'));
        expect(
          RegExp(r'[`"]?gl_tags[`"]?\.\*').allMatches(tags),
          hasLength(1),
          reason: tags,
        );
        for (final (i, post) in loaded.indexed) {
          final tag = post.related<List<Model>>('tags').single;
          expect(tag.getAttr<int>('id'), 1);
          expect(tag.attributes, isNot(contains('note')));
          expect(tag.pivot?['note'], 'p${i + 1}t1');
        }
      }
    });

    test('bare names selected are the related table\'s', () async {
      // The pivot has a `created_at` too.
      final loaded = await posts({
        'tags': (q) => q.select(['id', 'created_at']).orderBy('id').limit(2),
      });
      for (final post in loaded) {
        expect(ids(post, 'tags'), [1, 2]);
        // A string on SQLite and MySQL, a date on PostgreSQL: the tag's,
        // not the pivot row's (February).
        expect(
          '${post.related<List<Model>>('tags').first.attributes['created_at']}',
          startsWith('2026-01-05'),
        );
      }
    });

    test('DISTINCT ordered by a pivot column: by its pivot alias', () async {
      for (final (RelationConstraint constraint, expected) in [
        // Attached in the order of their ids, created in the reverse one.
        (
          (q) => q.distinct().orderBy('gl_post_tag.created_at').limit(2),
          [1, 2],
        ),
        (
          (q) => q.distinct().orderBy('gl_post_tag.note', 'desc').limit(2),
          [5, 4],
        ),
      ]) {
        final loaded = await posts({'tags': constraint});
        for (final post in loaded) {
          expect(ids(post, 'tags'), expected);
        }
      }
    });

    test('a pivot alias spelled in capitals is not selected twice', () async {
      final (loaded, queries) = await db.captureQueries(
        () => posts({
          'tags': (q) => q
              .select(['gl_tags.*', 'gl_post_tag.post_id AS pivot_post_id'])
              .orderBy('id')
              .limit(2),
        }),
      );
      for (final post in loaded) {
        expect(ids(post, 'tags'), [1, 2]);
      }
      expect(
        RegExp(
          r'as\s+["`]?pivot_post_id',
          caseSensitive: false,
        ).allMatches(queries.last.sql),
        hasLength(1),
      );
    });

    test(
      'a global scope selecting the related columns keeps the pivot',
      () async {
        for (final (RelationConstraint constraint, expected) in [
          ((q) => q.orderBy('id').limit(2), [1, 2]),
          ((q) => q.orderBy('id'), [1, 2, 3, 4, 5]),
        ]) {
          final loaded = await posts({'scopedTags': constraint});
          for (final (i, post) in loaded.indexed) {
            expect(ids(post, 'scopedTags'), expected);
            expect(
              post.related<List<Model>>('scopedTags').first.pivot?['note'],
              'p${i + 1}t1',
            );
          }
        }
      },
    );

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
          'labeledPosts': (q) => q.orderBy('id', 'desc').limit(2),
        },
      ).get();
      expect(tags, hasLength(5));
      for (final tag in tags) {
        expect(ids(tag, 'labeledPosts'), [3, 2]);
      }
    });
  });

  group('HasManyThrough / HasOneThrough', () {
    test('a limit and offset apply per parent; a bare id is the related '
        'table\'s', () async {
      final countries = await GlCountry.definition
          .query(db: db)
          .orderBy('id')
          .with_(<String, RelationConstraint>{
            'posts': (q) => q.orderBy('id', 'desc').offset(1).limit(2),
          })
          .get();
      for (final (i, country) in countries.indexed) {
        final c = i + 1;
        expect(ids(country, 'posts'), [4 * c - 1, 4 * c - 2]);
        for (final post in country.related<List<Model>>('posts')) {
          expect(post.attributes[HasManyThrough.throughKeyAlias], c);
          expect(post.attributes, isNot(contains(GroupLimit.rowNumberColumn)));
        }
      }
    });

    test('an explicit wildcard keeps the intermediate key', () async {
      final countries = await GlCountry.definition
          .query(db: db)
          .orderBy('id')
          .with_(<String, RelationConstraint>{
            'posts': (q) => q.select(['gl_posts.*']).orderBy('id').limit(1),
          })
          .get();
      for (final (i, country) in countries.indexed) {
        expect(ids(country, 'posts'), [4 * (i + 1) - 3]);
      }
    });

    test('DISTINCT, by the intermediate key of each parent', () async {
      final countries = await GlCountry.definition
          .query(db: db)
          .orderBy('id')
          .with_(<String, RelationConstraint>{
            'posts': (q) => q.distinct().orderBy('id').limit(1),
          })
          .get();
      for (final (i, country) in countries.indexed) {
        expect(ids(country, 'posts'), [4 * (i + 1) - 3]);
      }
    });

    test('ordered by a bare column it does not select: the related '
        'table\'s, beside the intermediate one', () async {
      final countries = await GlCountry.definition
          .query(db: db)
          .orderBy('id')
          .with_(<String, RelationConstraint>{
            'posts': (q) => q.select(['title']).orderBy('id', 'desc').limit(1),
          })
          .get();
      for (final (i, country) in countries.indexed) {
        final posts = country.related<List<Model>>('posts');
        expect(
          [for (final p in posts) p.getAttr<String>('title')],
          ['post${4 * (i + 1)}'],
        );
      }
    });

    test('DISTINCT ordered by an intermediate column it does not select is '
        'refused', () async {
      await expectLater(
        GlCountry.definition.query(db: db).with_(<String, RelationConstraint>{
          'posts': (q) => q.distinct().orderBy('gl_users.id').limit(1),
        }).get(),
        throwsA(
          isA<UnsupportedError>().having(
            (e) => e.message,
            'message',
            allOf(contains('DISTINCT'), contains('gl_users.id')),
          ),
        ),
      );
    });

    test('HasOneThrough with an offset', () async {
      final countries = await GlCountry.definition
          .query(db: db)
          .orderBy('id')
          .with_(<String, RelationConstraint>{
            'onePost': (q) => q.orderBy('id').offset(2),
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

    test('MorphTo: a limit of one keeps every owner of its own type, an '
        'offset none', () async {
      final notes = await GlNote.definition.query(db: db).orderBy('id').with_(
        <String, RelationConstraint>{'notable': (q) => q.limit(1)},
      ).get();
      expect(notes, hasLength(24));
      for (final note in notes) {
        final owner = note.related<Model?>('notable');
        final id = note.getAttr<int>('notable_id');
        if (note.getAttr<String>('body').startsWith('pn')) {
          expect(owner, isA<GlPost>());
          expect(owner?.getAttr<String>('title'), 'post$id');
        } else {
          expect(owner, isA<GlVideo>());
          expect(owner?.getAttr<String>('title'), 'video$id');
        }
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

  group('DISTINCT on owners', () {
    test('BelongsTo and MorphTo keep the owner of every parent', () async {
      final loaded = await posts({'author': (q) => q.distinct().limit(1)});
      expect(
        [for (final p in loaded) p.related<Model?>('author')?.key],
        [1, 1, 2],
      );
      final notes = await GlNote.definition.query(db: db).with_(
        <String, RelationConstraint>{'notable': (q) => q.distinct().limit(1)},
      ).get();
      for (final note in notes) {
        expect(
          note.related<Model?>('notable')?.key,
          note.getAttr<int>('notable_id'),
        );
      }
    });
  });

  group('the row number column', () {
    test('never reaches attributes, toJson, original or dirty state', () async {
      final loaded = await posts({
        'comments': (q) => q.orderBy('points', 'desc').limit(2),
      });
      for (final post in loaded) {
        for (final comment in post.related<List<Model>>('comments')) {
          for (final keys in [
            comment.attributes.keys,
            comment.original.keys,
            comment.toJson().keys,
          ]) {
            expect(keys, isNot(contains(GroupLimit.rowNumberColumn)));
          }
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
          () => posts({'comments': (q) => q.orderBy('points', 'desc')}),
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

/// The SQL of the per-parent bounds on every dialect.
void groupLimitGrammarTests() {
  QueryAst comments({bool distinct = false}) {
    final ast = QueryAst('comments')
      ..distinct = distinct
      ..groupLimit = const GroupLimit(
        partition: 'post_id',
        table: 'comments',
        key: 'comments.id',
        limit: 2,
        offset: 1,
      );
    ast.columns.addAll([
      'comments.*',
      const RawExpression('points * ? AS weight', [10]),
    ]);
    ast.wheres.add(const BasicWhere('approved', '=', true));
    ast.orders.addAll(const [
      OrderClause('weight', 'DESC'),
      OrderClause('points', 'ASC'),
    ]);
    return ast;
  }

  const numbered =
      'SELECT "__daravel_group_source".*, ROW_NUMBER() OVER (PARTITION BY '
      '"__daravel_group_source"."post_id" ORDER BY '
      '"__daravel_group_source"."weight" DESC, '
      '"__daravel_group_source"."points" ASC, '
      '"__daravel_group_source"."id" ASC) AS "__daravel_group_row" FROM ';
  const bounded =
      'AS "__daravel_group_source") AS "__daravel_group" WHERE '
      '"__daravel_group_row" > ? AND "__daravel_group_row" <= ? ORDER BY '
      '"__daravel_group_row"';

  test('SQLite: numbered by the names in the rows, the key last', () {
    final compiled = const SqliteQueryGrammar().compileSelect(comments());
    expect(
      compiled.sql,
      'SELECT * FROM ($numbered(SELECT "comments".*, points * ? AS weight '
      'FROM "comments" WHERE "approved" = ? LIMIT -1 OFFSET 0) $bounded',
    );
    expect(compiled.bindings, [10, true, 1, 3]);
  });

  test('PostgreSQL numbers the placeholders in order', () {
    expect(
      const PostgresQueryGrammar().compileSelect(comments()).sql,
      'SELECT * FROM ($numbered(SELECT "comments".*, points * \$1 AS weight '
      'FROM "comments" WHERE "approved" = \$2 OFFSET 0) '
      '${bounded.replaceFirst('?', r'$3').replaceFirst('?', r'$4')}',
    );
  });

  test('MySQL and MariaDB', () {
    for (final grammar in const [
      MySqlQueryGrammar(),
      MySqlQueryGrammar(SqlDialect.mariadb),
    ]) {
      expect(
        grammar.compileSelect(comments()).sql,
        'SELECT * FROM ($numbered(SELECT "comments".*, points * ? AS weight '
                'FROM "comments" WHERE "approved" = ? LIMIT '
                '18446744073709551615) $bounded'
            .replaceAll('"', '`'),
      );
    }
  });

  test('orders the rows do not hold are selected under reserved names, a '
      'raw one split with its bindings', () {
    final ast = comments();
    ast.columns
      ..clear()
      ..addAll(['comments.body', 'comments.post_id']);
    ast.orders
      ..clear()
      ..addAll([
        const OrderClause('created_at', 'DESC'),
        OrderClause(
          '',
          '',
          raw: const RawExpression(
            'ABS(points - ?) asc, id - ? DESC NULLS LAST',
            [3, 7],
          ),
        ),
      ]);
    final compiled = const PostgresQueryGrammar().compileSelect(ast);
    expect(
      compiled.sql,
      'SELECT * FROM (SELECT "__daravel_group_source".*, ROW_NUMBER() OVER '
      '(PARTITION BY "__daravel_group_source"."post_id" ORDER BY '
      '"__daravel_group_source"."__daravel_order_0" DESC, '
      '"__daravel_group_source"."__daravel_order_1" ASC, '
      '"__daravel_group_source"."__daravel_order_2" DESC NULLS LAST, '
      '"__daravel_group_source"."__daravel_order_3" ASC) AS '
      '"__daravel_group_row" FROM (SELECT "comments"."body", '
      '"comments"."post_id", "comments"."created_at" AS "__daravel_order_0", '
      r'ABS(points - $1) AS "__daravel_order_1", id - $2 AS '
      '"__daravel_order_2", "comments"."id" AS "__daravel_order_3" FROM '
      r'"comments" WHERE "approved" = $3 OFFSET 0) AS '
      r'"__daravel_group_source") AS "__daravel_group" '
      r'WHERE "__daravel_group_row" > $4 AND "__daravel_group_row" <= $5 '
      'ORDER BY "__daravel_group_row"',
    );
    expect(compiled.bindings, [3, 7, true, 1, 3]);
  });

  test('DISTINCT: numbered over the distinct rows, by their names', () {
    final ast = comments(distinct: true)..columns.removeLast();
    ast.orders
      ..clear()
      ..add(const OrderClause('comments.points', 'DESC'));
    expect(
      const SqliteQueryGrammar().compileSelect(ast).sql,
      'SELECT * FROM (SELECT "__daravel_group_source".*, ROW_NUMBER() OVER '
      '(PARTITION BY "__daravel_group_source"."post_id" ORDER BY '
      '"__daravel_group_source"."points" DESC, "__daravel_group_source"."id" '
      'DESC) AS "__daravel_group_row" FROM (SELECT DISTINCT "comments".* '
      'FROM "comments" WHERE "approved" = ? LIMIT -1 OFFSET 0) AS '
      '"__daravel_group_source") '
      'AS "__daravel_group" WHERE "__daravel_group_row" > ? AND '
      '"__daravel_group_row" <= ? ORDER BY "__daravel_group_row"',
    );
  });

  test('DISTINCT without the key selected: no tiebreak', () {
    final ast = comments(distinct: true);
    ast.columns
      ..clear()
      ..addAll(['comments.post_id', 'comments.points']);
    ast.orders
      ..clear()
      ..add(const OrderClause('points', 'DESC'));
    expect(
      const SqliteQueryGrammar().compileSelect(ast).sql,
      contains(
        'ORDER BY "__daravel_group_source"."points" DESC) AS '
        '"__daravel_group_row"',
      ),
    );
  });

  test('DISTINCT refuses a raw order', () {
    final ast = comments(distinct: true);
    ast.orders.add(OrderClause('', '', raw: RawExpression('random()')));
    expect(
      () => const SqliteQueryGrammar().compileSelect(ast),
      throwsA(isA<UnsupportedError>()),
    );
  });

  group('the select list read', () {
    Projection read(List<Object> columns) => Projection(columns, 'comments');

    test('columns, aliases in any case, wildcards, raw lists', () {
      final projection = read([
        'id',
        'comments.post_id',
        'users.name AS author',
        const RawExpression(
          '"comments".points, body as text, posts.* , COUNT(*) total, '
          'CAST(points AS INT) AS whole, points * 2',
        ),
      ]);
      expect(projection.outputs, {
        'id',
        'post_id',
        'author',
        'points',
        'text',
        'total',
        'whole',
      });
      expect(projection.wildcards, {'posts'});
      expect(projection.sources, {
        'comments.id': 'id',
        'comments.post_id': 'post_id',
        'users.name': 'author',
        'comments.points': 'points',
        'comments.body': 'text',
      });
      expect(projection.outputOf('users.name'), 'author');
      expect(projection.outputOf('author'), 'author');
      expect(projection.outputOf('posts.title'), 'title');
      expect(projection.outputOf('comments.created_at'), isNull);
      expect(projection.outputOf('created_at'), isNull);
      expect(projection.outputOf('meta->a'), isNull);
    });

    test('a keyword ending an expression is not an alias', () {
      expect(
        read([
          const RawExpression(
            'CASE WHEN points > 1 THEN 1 ELSE 0 END, body IS NULL, '
            "'x' label",
          ),
        ]).outputs,
        {'label'},
      );
    });

    test('a name held: listed, aliased, not another table\'s column', () {
      final projection = read([
        'users.id',
        'comments.body',
        const RawExpression('1 AS post_id'),
      ]);
      expect(projection.holds('id'), isFalse);
      expect(projection.holds('users.id'), isTrue);
      expect(projection.holds('body'), isTrue);
      expect(projection.holds('post_id'), isTrue);
      expect(projection.holds('points'), isFalse);
      // Listed itself, beside another table's column of that name.
      expect(read(['users.id', 'comments.id']).holds('id'), isTrue);
    });

    test('commas inside comments and escaped quotes do not split', () {
      expect(
        Projection.parts(
          "a /* x, y */, b -- c, d\n, 'it''s, e', 'f\\', g'",
          backslashEscapes: true,
        ),
        hasLength(4),
      );
      // PostgreSQL: a backslash is a character of the string.
      expect(Projection.parts(r"'C:\', x"), hasLength(2));
    });

    test('aliases: of an expression or of a column of another name', () {
      final projection = read([
        'comments.points AS points',
        'users.name AS author',
        SubSelect(QueryAst('votes'), 'votes_count'),
        const RawExpression('points * 2 score, body AS body'),
      ]);
      expect(projection.aliases, {'author', 'votes_count', 'score'});
    });

    test('the names a raw expression uses on its own', () {
      expect(
        Projection.namesIn(
          "t.score + \"Alias\" - 'lit, x' + x2 * `b`.c + t.\"Q\"",
        ),
        {'t', 'Alias', 'x2', 'b'},
      );
    });

    test('PostgreSQL folds an unquoted raw name to lower case', () {
      final projection = Projection(
        [const RawExpression('points * 2 AS Score, "Mixed" , Body')],
        'comments',
        dialect: SqlDialect.postgres,
      );
      expect(projection.outputs, {'score', 'Mixed', 'body'});
      expect(
        Projection([
          const RawExpression('points * 2 AS Score'),
        ], 'comments').outputs,
        {'Score'},
      );
    });

    test('nothing listed, `*`, raw or not: every column of the table', () {
      for (final columns in [
        <Object>[],
        ['*'],
        [const RawExpression(' * ')],
        [const RawExpression('`comments`.*')],
      ]) {
        final projection = read(columns);
        expect(projection.wildcards, {'comments'});
        expect(projection.holds('post_id'), isTrue);
        expect(projection.holds('comments.post_id'), isTrue);
        expect(projection.holds('posts.id'), isFalse);
      }
    });
  });
}

/// A server that reports [version] (to the version function of its
/// dialect only) and records every other query.
final class _VersionDriver implements DatabaseDriver {
  _VersionDriver(this.dialect, this.version);

  @override
  String get name => 'main';
  @override
  final SqlDialect dialect;
  final String version;
  int versionQueries = 0;
  bool failVersion = false;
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
    // A gap, so concurrent loads overlap.
    await Future<void>.delayed(Duration.zero);
    final asked = dialect == SqlDialect.sqlite
        ? 'SELECT sqlite_version() AS v'
        : 'SELECT VERSION() AS v';
    if (sql == asked) {
      versionQueries++;
      if (failVersion) {
        throw StateError('connection lost');
      }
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

  Future<void> eagerLoad(
    DatabaseManager db, [
    RelationConstraint? constraint,
  ]) async {
    final post = GlPost.definition.newInstance({'id': 1}, db)..exists = true;
    await GlPost.definition
        .query(db: db)
        .loadRelationsOn([post], {'comments': constraint ?? (q) => q.limit(2)});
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

  test('an eager load without a limit runs on an old server', () async {
    final (db, fake) = server('sqlite', '3.24.0');
    await eagerLoad(db, (q) => q.orderBy('id'));
    expect(fake.versionQueries, 0);
    expect(fake.queries.single, isNot(contains('ROW_NUMBER')));
  });

  test('PostgreSQL: a grouped alias with a binding is numbered by its name, '
      'its expression written once', () async {
    final (db, fake) = server('pgsql', '16.4');
    await eagerLoad(
      db,
      (q) => q
          .select(['post_id'])
          .selectRaw('points * ? AS weight', [10])
          .groupBy(['post_id', 'weight'])
          .orderBy('weight', 'desc')
          .limit(2),
    );
    final sql = fake.queries.single;
    expect(sql, contains(r'points * $1 AS weight'));
    expect(sql, isNot(contains(r'points * $2')));
  });

  test('PostgreSQL: a raw order naming an alias ranks by the alias, not '
      'a copy of it in the same select list', () async {
    final (db, fake) = server('pgsql', '16.4');
    await eagerLoad(
      db,
      (q) => q
          .select(['gl_comments.*'])
          .selectRaw('points * 2 AS Score')
          .orderByRaw('SCORE DESC')
          .limit(2),
    );
    final sql = fake.queries.single;
    expect(sql, isNot(contains('__daravel_order_')));
    expect(sql, contains('ORDER BY "__daravel_group_source"."score" DESC'));
  });

  test('a failed version read is not kept', () async {
    final (db, fake) = server('mysql', '8.0.36');
    fake.failVersion = true;
    await expectLater(eagerLoad(db), throwsA(isA<StateError>()));
    fake.failVersion = false;
    await eagerLoad(db);
    expect(fake.versionQueries, 2);
    expect(fake.queries, hasLength(1));
  });

  // Issue #1025: the load outside a transaction got the StateError of the
  // executor that belongs to the ended one.
  test('a load left over from an ended transaction does not fail the '
      'concurrent load of another caller', () async {
    final (db, fake) = server('mysql', '8.0.36');
    late Zone ended;
    await db.transaction(() async => ended = Zone.current);
    final leftOver = ended.run(() => eagerLoad(db));
    final other = eagerLoad(db);
    await Future.wait([
      expectLater(
        leftOver,
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('after its transaction finished'),
          ),
        ),
      ),
      other,
    ]);
    expect(fake.versionQueries, 1);
    expect(fake.queries, hasLength(1));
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
    test('$driver $version: runs, the version read once for concurrent '
        'loads', () async {
      final (db, fake) = server(driver, version);
      await Future.wait([eagerLoad(db), eagerLoad(db), eagerLoad(db)]);
      await eagerLoad(db);
      expect(fake.versionQueries, probes);
      expect(fake.queries, hasLength(4));
      expect(fake.queries.first, contains('ROW_NUMBER() OVER'));
    });
  }
}

void versionReadTransactionTests() {
  test('a load in a transaction does not wait for a version read that '
      'waits for the transaction', () async {
    final db = await _database(
      () => DatabaseManager(
        const DatabaseConfig(
          defaultConnection: 'sqlite',
          connections: {
            'sqlite': ConnectionConfig(
              driver: 'sqlite',
              database: ':memory:',
              options: {'busy_timeout': 300},
            ),
          },
        ),
      ),
    );
    addTearDown(db.closeAll);
    Future<ModelCollection<GlPost>> read() => GlPost.definition
        .query(db: db)
        .whereIn('id', [1, 2, 3])
        .orderBy('id')
        .get();
    final outsidePosts = await read();
    final insidePosts = await read();
    final constraint = <String, RelationConstraint>{
      'comments': (q) => q.orderBy('points', 'desc').limit(1),
    };
    final opened = Completer<void>();
    final proceed = Completer<void>();
    final transaction = db.transaction(() async {
      opened.complete();
      await proceed.future;
      await insidePosts.load(constraint);
    });
    await opened.future;
    // Outside the transaction: its version read waits for the connection.
    final outside = outsidePosts.load(constraint);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    proceed.complete();
    await Future.wait([transaction, outside]);
    for (final loaded in [insidePosts, outsidePosts]) {
      for (final (i, post) in loaded.indexed) {
        expect(
          [
            for (final c in post.related<List<Model>>('comments'))
              c.getAttr<String>('body'),
          ],
          ['p${i + 1}c3'],
        );
      }
    }
  });
}
