import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// Laravel's `hasManyThrough` leaves out what is reached through a soft
/// deleted model (`throughParentSoftDeletes`): the comments on a deleted post
/// are not among those of its author.
final class TsUser extends Model {
  static final ModelDefinition<TsUser> definition = ModelDefinition<TsUser>(
    table: 'ts_users',
    factory: TsUser.new,
    guarded: [],
    timestamps: false,
    relations: {
      'comments': () => HasManyThrough<TsComment>(
        () => TsComment.definition,
        through: () => TsPost.definition,
        firstKey: 'user_id',
        secondKey: 'post_id',
      ),
      'oneComment': () => HasOneThrough<TsComment>(
        () => TsComment.definition,
        through: () => TsPost.definition,
        firstKey: 'user_id',
        secondKey: 'post_id',
      ),
      'everyComment': () => HasManyThrough<TsComment>(
        () => TsComment.definition,
        through: () => TsPost.definition,
        firstKey: 'user_id',
        secondKey: 'post_id',
      ).withTrashedParents(),
      'firstComment': () => HasOneThrough<TsComment>(
        () => TsComment.definition,
        through: () => TsPost.definition,
        firstKey: 'user_id',
        secondKey: 'post_id',
      ).withTrashedParents(),
    },
  );
  @override
  ModelDefinition<TsUser> get modelDefinition => definition;
}

final class TsPost extends Model {
  static final ModelDefinition<TsPost> definition = ModelDefinition<TsPost>(
    table: 'ts_posts',
    factory: TsPost.new,
    guarded: [],
    timestamps: false,
    softDeletes: true,
  );
  @override
  ModelDefinition<TsPost> get modelDefinition => definition;
}

final class TsComment extends Model {
  static final ModelDefinition<TsComment> definition =
      ModelDefinition<TsComment>(
        table: 'ts_comments',
        factory: TsComment.new,
        guarded: [],
        timestamps: false,
        softDeletes: true,
      );
  @override
  ModelDefinition<TsComment> get modelDefinition => definition;
}

/// Run for the MySQL family by `daravel_mysql`.
void main() => forEachDatabase(throughSoftDeletesTests);

void throughSoftDeletesTests(DatabaseOpener open) {
  late DatabaseManager db;

  setUp(() async {
    db = open();
    for (final (table, columns) in [
      ('ts_users', 'id INTEGER PRIMARY KEY'),
      (
        'ts_posts',
        'id INTEGER PRIMARY KEY, user_id INTEGER, deleted_at TIMESTAMP NULL',
      ),
      (
        'ts_comments',
        'id INTEGER PRIMARY KEY, post_id INTEGER, deleted_at TIMESTAMP NULL',
      ),
    ]) {
      await db.statement('DROP TABLE IF EXISTS $table');
      await db.statement('CREATE TABLE $table ($columns)');
    }
    await db.statement('INSERT INTO ts_users VALUES (1), (2), (3)');
    // User 1 has a deleted post, the first; user 2 has only a deleted one.
    await db.statement(
      "INSERT INTO ts_posts VALUES (1, 1, '2025-01-01 00:00:00'), "
      "(2, 1, NULL), (3, 2, '2025-01-01 00:00:00')",
    );
    await db.statement(
      'INSERT INTO ts_comments VALUES (1, 1, NULL), (2, 2, NULL), '
      "(3, 2, NULL), (4, 3, NULL), (5, 2, '2025-01-01 00:00:00')",
    );
  });

  tearDown(() => db.closeAll());

  ModelQuery<TsUser> users() => TsUser.definition.query(db: db).orderBy('id');
  List<int> ids(Iterable<Model> models) => [
    for (final model in models) model.getAttr<int>('id'),
  ];

  test('the relation of one model', () async {
    final user = (await users().first())!;
    final all = user.modelDefinition
        .relation('comments')!
        .queryFor(user, db)
        .orderBy('ts_comments.id');
    expect(ids(await all.get()), [2, 3]);
  });

  test('eager loads, with and without a limit', () async {
    final loaded = await users().with_({
      'comments': (ModelQuery<Model> q) => q.orderBy('ts_comments.id'),
      'oneComment': (ModelQuery<Model> q) => q.orderBy('ts_comments.id'),
    }).get();
    expect(
      [for (final u in loaded) ids(u.related<List<Model>>('comments'))],
      [
        [2, 3],
        <int>[],
        <int>[],
      ],
    );
    expect(loaded.first.related<Model?>('oneComment')?.getAttr<int>('id'), 2);
    final limited = await users().with_({
      'comments': (ModelQuery<Model> q) => q.orderBy('ts_comments.id').limit(1),
    }).get();
    expect(
      [for (final u in limited) ids(u.related<List<Model>>('comments'))],
      [
        [2],
        <int>[],
        <int>[],
      ],
    );
  });

  test('whereHas, doesntHave and withCount', () async {
    expect(ids(await users().has('comments').get()), [1]);
    expect(ids(await users().doesntHave('comments').get()), [2, 3]);
    final counted = await users().withCount('comments').get();
    expect(
      [for (final u in counted) u.getAttr<int>('comments_count')],
      [2, 0, 0],
    );
  });

  test(
    'withTrashed() is about the related model, not the one between',
    () async {
      final loaded = await users().with_({
        'comments': (ModelQuery<Model> q) =>
            q.withTrashed().orderBy('ts_comments.id'),
      }).get();
      expect(ids(loaded.first.related<List<Model>>('comments')), [2, 3, 5]);
    },
  );

  test(
    'withTrashedParents() is about the model between, not the related one',
    () async {
      final user = (await users().first())!;
      final all = user.modelDefinition
          .relation('everyComment')!
          .queryFor(user, db)
          .orderBy('ts_comments.id');
      expect(ids(await all.get()), [1, 2, 3]);

      final loaded = await users().with_({
        'everyComment': (ModelQuery<Model> q) => q.orderBy('ts_comments.id'),
        'firstComment': (ModelQuery<Model> q) => q.orderBy('ts_comments.id'),
      }).get();
      expect(
        [for (final u in loaded) ids(u.related<List<Model>>('everyComment'))],
        [
          [1, 2, 3],
          [4],
          <int>[],
        ],
      );
      expect(
        [
          for (final u in loaded)
            u.related<Model?>('firstComment')?.getAttr<int>('id'),
        ],
        [1, 4, null],
      );

      expect(ids(await users().has('everyComment').get()), [1, 2]);
      final counted = await users().withCount('everyComment').get();
      expect(
        [for (final u in counted) u.getAttr<int>('every_comment_count')],
        [3, 1, 0],
      );
    },
  );
}
