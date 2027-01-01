import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

// An update or a delete keeps to the rows the query describes: its limit,
// its joins and its offset count, and what the statement cannot honour is
// refused before anything is written. Until 1.31.0 only the wheres counted.

final class LwUser extends Model {
  static final ModelDefinition<LwUser> definition = ModelDefinition<LwUser>(
    table: 'lw_users',
    factory: LwUser.new,
    guarded: [],
    timestamps: false,
    relations: {
      'posts': () =>
          HasMany<LwPost>(() => LwPost.definition, foreignKey: 'user_id'),
      'comments': () => HasManyThrough<LwComment>(
        () => LwComment.definition,
        through: () => LwPost.definition,
        firstKey: 'user_id',
        secondKey: 'post_id',
      ),
    },
  );
  @override
  ModelDefinition<LwUser> get modelDefinition => LwUser.definition;
}

final class LwPost extends Model {
  static final ModelDefinition<LwPost> definition = ModelDefinition<LwPost>(
    table: 'lw_posts',
    factory: LwPost.new,
    guarded: [],
    softDeletes: true,
    relations: {
      'comments': () =>
          HasMany<LwComment>(() => LwComment.definition, foreignKey: 'post_id'),
    },
  );
  @override
  ModelDefinition<LwPost> get modelDefinition => LwPost.definition;
}

final class LwComment extends Model {
  static final ModelDefinition<LwComment> definition =
      ModelDefinition<LwComment>(
        table: 'lw_comments',
        factory: LwComment.new,
        guarded: [],
        timestamps: false,
      );
  @override
  ModelDefinition<LwComment> get modelDefinition => LwComment.definition;
}

final class LwTag extends Model {
  static final ModelDefinition<LwTag> definition = ModelDefinition<LwTag>(
    table: 'lw_tags',
    factory: LwTag.new,
    guarded: [],
    relations: {
      'posts': () => BelongsToMany<LwPost>(
        () => LwPost.definition,
        pivotTable: 'lw_post_tag',
        foreignPivotKey: 'tag_id',
        relatedPivotKey: 'post_id',
        withTimestamps: true,
      ),
    },
  );
  @override
  ModelDefinition<LwTag> get modelDefinition => LwTag.definition;
}

const _tables = [
  'lw_users',
  'lw_posts',
  'lw_comments',
  'lw_tags',
  'lw_post_tag',
];

/// The suite, also run on MySQL and MariaDB
/// (`daravel_mysql/test/orm_matrix_test.dart`).
void limitedWriteTests(DatabaseOpener open) {
  late DatabaseManager db;
  late bool mysql;

  setUp(() async {
    db = open();
    mysql = db.dialectOf().isMySqlFamily;
    addTearDown(db.closeAll);
    final schema = await freshSchema(db, _tables);
    addTearDown(() async {
      for (final table in _tables.reversed) {
        await schema.dropIfExists(table);
      }
    });
    await schema.create('lw_users', (t) {
      t.id();
      t.string('name');
      t.boolean('banned');
      t.integer('version').defaultTo(0);
    });
    await schema.create('lw_posts', (t) {
      t.id();
      t.integer('user_id');
      // Also columns of lw_users: bare, they are ambiguous in a join.
      t.string('name');
      t.integer('version').defaultTo(0);
      t.integer('views').defaultTo(0);
      t.json('meta').nullable();
      t.timestamps();
      t.softDeletes();
    });
    await schema.create('lw_comments', (t) {
      t.id();
      t.integer('post_id');
    });
    await schema.create('lw_tags', (t) {
      t.id();
      t.timestamps();
    });
    await schema.create('lw_post_tag', (t) {
      t.integer('post_id');
      t.integer('tag_id');
      t.timestamps();
    });
    await db.table('lw_users').insert([
      {'id': 1, 'name': 'ana', 'banned': true},
      {'id': 2, 'name': 'bo', 'banned': false},
    ]);
    // Of Ana 1, 3 and 5; of Bo 2, 4 and 6.
    await db.table('lw_posts').insert([
      for (var id = 1; id <= 6; id++)
        {'id': id, 'user_id': id.isOdd ? 1 : 2, 'name': 'p$id', 'views': 0},
    ]);
    // Post 1 has one comment, post 2 two, post 3 three.
    await db.table('lw_comments').insert([
      for (final post in [1, 2, 2, 3, 3, 3]) {'post_id': post},
    ]);
  });

  QueryBuilder posts() => db.table('lw_posts');
  ModelQuery<LwPost> models() => ModelQuery(LwPost.definition, db: db);

  Future<List<Object?>> ids([void Function(QueryBuilder q)? where]) async {
    final query = posts().orderBy('id');
    where?.call(query);
    return await query.pluck('id') as List<Object?>;
  }

  Future<List<Object?>> viewed() => ids((q) => q.where('views', '>', 0));

  Future<void> refused(
    Future<Object?> Function() write,
    String what, {
    List<int> viewedBefore = const [],
  }) async {
    await expectLater(
      write,
      throwsA(
        isA<UnsupportedError>().having(
          (e) => e.message,
          'message',
          allOf(contains(what), contains('nothing was written')),
        ),
      ),
    );
    expect(await ids(), [1, 2, 3, 4, 5, 6]);
    expect(await viewed(), viewedBefore);
  }

  group('limit', () {
    test('delete() deletes the first rows in the order', () async {
      expect(
        await posts().where('views', 0).orderBy('id').limit(2).delete(),
        2,
      );
      expect(await ids(), [3, 4, 5, 6]);
      expect(await posts().orderByDesc('id').limit(1).delete(), 1);
      expect(await ids(), [3, 4, 5]);
    });

    test('limit(0) writes nothing', () async {
      expect(await posts().limit(0).delete(), 0);
      expect(await posts().limit(0).update({'views': 1}), 0);
      expect(await ids(), [1, 2, 3, 4, 5, 6]);
      expect(await viewed(), isEmpty);
    });

    test('update(), increment() and decrement() write those rows', () async {
      expect(
        await posts().where('user_id', 1).orderByDesc('id').limit(2).update({
          'views': 7,
          'meta->seen': true,
        }),
        2,
      );
      expect(await viewed(), [3, 5]);
      expect(await posts().orderBy('id').limit(1).increment('views', 3), 1);
      expect(await posts().where('id', 1).value<int>('views'), 3);
      expect(await posts().orderByDesc('views').limit(1).decrement('views'), 1);
      expect(
        ((await posts().whereIn('id', [3, 5]).pluck('views')) as List).toSet(),
        {6, 7},
      );
    });

    test('a random order deletes no more than the limit', () async {
      expect(await posts().inRandomOrder().limit(2).delete(), 2);
      expect(await ids(), hasLength(4));
    });

    test('updateOrInsert() keeps to it', () async {
      await posts()
          .orderBy('id')
          .limit(1)
          .updateOrInsert({'user_id': 2}, {'views': 1});
      expect(await viewed(), [2]);
    });

    test('a table alias', () async {
      final query = db.table('lw_posts').from('lw_posts', alias: 'p');
      // MySQL before 8.0.16 and MariaDB before 11.6 take no alias in a
      // single-table DELETE, so the update stands for both there.
      expect(
        await query.where('p.user_id', 1).orderBy('p.id').limit(1).update({
          'views': 1,
        }),
        1,
      );
      expect(await viewed(), [1]);
      if (!mysql) {
        expect(
          await db
              .table('lw_posts as p')
              .where('p.user_id', 2)
              .orderBy('p.id')
              .limit(1)
              .delete(),
          1,
        );
        expect(await ids(), [1, 3, 4, 5, 6]);
      }
    });
  });

  group('join', () {
    test('delete() deletes the rows of its own table that match', () async {
      expect(
        await posts()
            .join('lw_users', 'lw_users.id', '=', 'lw_posts.user_id')
            .where('lw_users.banned', true)
            .delete(),
        3,
      );
      expect(await ids(), [2, 4, 6]);
      expect(await db.table('lw_users').count(), 2);
    });

    test('without a where the join alone decides', () async {
      expect(
        await posts()
            .join('lw_comments', 'lw_comments.post_id', '=', 'lw_posts.id')
            .delete(),
        3,
      );
      expect(await ids(), [4, 5, 6]);
      expect(await db.table('lw_comments').count(), 6);
    });

    test('a left join, a closure with a value and a joinSub', () async {
      expect(
        await posts()
            .leftJoin('lw_comments as c', (JoinBuilder j) {
              j.on('c.post_id', '=', 'lw_posts.id').where('c.post_id', '<', 3);
            })
            .whereNull('c.id')
            .update({'views': 1}),
        4,
      );
      expect(await viewed(), [3, 4, 5, 6]);
      final busy = db
          .table('lw_comments')
          .select(['post_id'])
          .groupBy(['post_id'])
          .havingRaw('count(*) > ?', [2]);
      expect(
        await posts()
            .joinSub(busy, 'busy', 'busy.post_id', '=', 'lw_posts.id')
            .where('views', 1)
            .delete(),
        1,
      );
      expect(await ids(), [1, 2, 4, 5, 6]);
    });

    test('update() and increment() write a row once, and a column both '
        'tables have in its own table', () async {
      QueryBuilder commented() => posts().join(
        'lw_comments',
        'lw_comments.post_id',
        '=',
        'lw_posts.id',
      );
      expect(await commented().increment('views'), 3);
      expect(await posts().orderBy('id').pluck('views'), [1, 1, 1, 0, 0, 0]);
      expect(
        await posts()
            .join('lw_users', 'lw_users.id', '=', 'lw_posts.user_id')
            .where('lw_users.banned', false)
            .increment('version', 2),
        3,
      );
      expect(await posts().orderBy('id').pluck('version'), [0, 2, 0, 2, 0, 2]);
      expect(await db.table('lw_users').sum('version'), 0);
      expect(
        await posts()
            .join('lw_users', 'lw_users.id', '=', 'lw_posts.user_id')
            .where('lw_users.name', 'ana')
            .update({'name': 'new', 'meta->by': 'ana'}),
        3,
      );
      expect(await ids((q) => q.where('name', 'new')), [1, 3, 5]);
      expect(await ids((q) => q.where('meta->by', 'ana')), [1, 3, 5]);
      expect(await db.table('lw_users').orderBy('id').pluck('name'), [
        'ana',
        'bo',
      ]);
    });

    test('a self join by alias', () async {
      // The posts that are not the newest of their user.
      expect(
        await db.table('lw_posts as a').join('lw_posts as b', (JoinBuilder j) {
          j.on('b.user_id', '=', 'a.user_id').on('b.id', '>', 'a.id');
        }).delete(),
        4,
      );
      expect(await ids(), [5, 6]);
    });

    test('delete(id) deletes that row', () async {
      expect(
        await posts()
            .join('lw_users', 'lw_users.id', '=', 'lw_posts.user_id')
            .where('banned', true)
            .delete(3),
        1,
      );
      expect(await ids(), [1, 2, 4, 5, 6]);
    });

    test('delete(id) deletes that row alone after an orWhere()', () async {
      expect(
        await posts().where('user_id', 1).orWhere('user_id', 2).delete(3),
        1,
      );
      expect(await ids(), [1, 2, 4, 5, 6]);
      expect(
        await posts()
            .join('lw_users', 'lw_users.id', '=', 'lw_posts.user_id')
            .where('banned', true)
            .orWhere('views', 0)
            .delete(4),
        1,
      );
      expect(await ids(), [1, 2, 5, 6]);
    });

    test('a column of another table is refused, one of its own is '
        'written', () async {
      QueryBuilder joined([String table = 'lw_posts']) => db
          .table(table)
          .join(
            'lw_users',
            'lw_users.id',
            '=',
            '${table.split(' ').last}.user_id',
          )
          .where('lw_users.banned', true);
      for (final write in [
        () => joined().update({'views': 1, 'lw_users.name': 'x'}),
        () => joined().update({'lw_users.meta->a': 1}),
        () => joined().increment('views', 1, {'lw_users.version': 1}),
        () => joined().increment('lw_users.version'),
        () => joined().decrement('views', 1, {'lw_users.version': 1}),
        // Not the name its columns go by.
        () => joined('lw_posts as p').update({'lw_posts.views': 1}),
      ]) {
        await refused(write, 'its own table');
      }
      await refused(
        () => models()
            .join('lw_users', 'lw_users.id', '=', 'lw_posts.user_id')
            .update({'lw_users.name': 'x'}),
        'its own table',
      );
      expect(await db.table('lw_users').orderBy('id').pluck('name'), [
        'ana',
        'bo',
      ]);
      expect(await db.table('lw_users').sum('version'), 0);

      expect(await joined().increment('lw_posts.views'), 3);
      expect(
        await joined('lw_posts as p').update({'p.name': 'x', 'p.meta->a': 1}),
        3,
      );
      expect(await viewed(), [1, 3, 5]);
      expect(await ids((q) => q.where('name', 'x')), [1, 3, 5]);
      expect(await ids((q) => q.where('meta->a', 1)), [1, 3, 5]);
    });

    test('with a limit it counts the rows get() returns, or is refused '
        'on MySQL', () async {
      QueryBuilder query() => posts()
          .join('lw_users', 'lw_users.id', '=', 'lw_posts.user_id')
          .where('lw_users.banned', true)
          .orderByDesc('lw_posts.id')
          .limit(2);
      if (mysql) {
        await refused(() => query().delete(), 'limit() with a join');
        await refused(
          () => query().update({'views': 1}),
          'limit() with a join',
        );
        return;
      }
      expect(await query().update({'views': 1}), 2);
      expect(await viewed(), [3, 5]);
      expect(await query().delete(), 2);
      expect(await ids(), [1, 2, 4, 6]);
    });
  });

  test('an order by an alias reads it however the alias is written', () async {
    // The alias has the name of a column, which sorts the other way round.
    await posts().update({'views': RawExpression('id')});
    final last = <String, QueryBuilder Function()>{
      for (final alias in [
        'views /* shown */',
        'views -- shown\n',
        '/* it\'s */ views',
        if (mysql) ...['views # shown\n', "/* */ views # it's\n"],
      ])
        alias: () => posts().selectRaw('id, 10 - id AS $alias'),
    };
    var left = 6;
    for (final MapEntry(key: alias, value: selected) in last.entries) {
      final query = selected().orderBy('views').limit(1);
      expect((await query.get()).single['id'], left, reason: alias);
      if (mysql) {
        await refused(query.delete, 'alias', viewedBefore: [1, 2, 3, 4, 5, 6]);
        continue;
      }
      expect(await query.delete(), 1);
      expect(await ids(), hasLength(--left), reason: alias);
      expect(await posts().max('id'), left, reason: alias);
    }
    if (!mysql) {
      await posts()
          .selectRaw('id, 10 - id AS views')
          .orderByRaw('/* it\'s */ views')
          .limit(1)
          .delete();
      expect(await ids(), [1, 2]);
    }
  });

  test('offset() skips rows, or is refused on MySQL', () async {
    if (mysql) {
      await refused(
        () => posts().orderBy('id').offset(4).limit(9).delete(),
        'offset()',
      );
      await refused(() => posts().offset(1).update({'views': 1}), 'offset()');
      return;
    }
    // Keeps the newest four.
    expect(await posts().orderByDesc('id').offset(4).delete(), 2);
    expect(await ids(), [3, 4, 5, 6]);
    expect(
      await posts().orderBy('id').offset(1).limit(2).update({'views': 1}),
      2,
    );
    expect(await viewed(), [4, 5]);
  });

  test('a write is of the query as it was when called', () async {
    final query = posts().orderBy('id').limit(1);
    final values = <String, Object?>{'views': 1};
    final update = query.update(values);
    values['views'] = 9;
    query.limit(-1);
    expect(await update, 1);
    expect(await posts().sum('views'), 1);
    query.limit(1);
    final delete = query.delete();
    query.limit(-1);
    expect(await delete, 1);
    query.limit(1);
    // A listener runs between the two statements of PostgreSQL.
    db.listen((_) => query.limit(-1));
    expect(await query.delete(), 1);
    expect(await ids(), [3, 4, 5, 6]);
  });

  test('a model query too, whatever is added before it runs', () async {
    // Each write is called, then the same query is narrowed or widened.
    Future<void> check(
      Future<int> Function(ModelQuery<LwPost> query) write,
      Future<List<Object?>> Function() written,
    ) async {
      final query = models().where('id', 1);
      final running = write(query);
      query.orWhere('id', 2);
      expect(await running, 1);
      expect(await written(), [1]);
    }

    await check((q) => q.update({'views': 1}), viewed);
    await check((q) => q.increment('views'), viewed);
    await check((q) => q.decrement('version', 1), viewed);
    Future<List<Object?>> trashed() => ids((q) => q.whereNotNull('deleted_at'));
    await check((q) => q.delete(), trashed);
    await posts().where('id', 2).update({'deleted_at': '2026-01-01 00:00:00'});
    await check(
      (q) => q.restore(),
      () => ids((q) => q.whereNull('deleted_at').where('id', '<', 3)),
    );
    await check(
      (q) => q.forceDelete(),
      () async => [
        for (final id in [1, 2])
          if (!(await ids()).contains(id)) id,
      ],
    );
  });

  group('find or write after an orWhere() goes by the whole condition', () {
    test('as it was when called', () async {
      // `views > 100`, added after the call, would find no row.
      Future<Object?> later(
        Future<LwPost> Function(ModelQuery<LwPost> query) run,
      ) async {
        final query = models().where('id', 1).orWhere('id', 2);
        final running = run(query);
        query.where('views', '>', 100);
        return (await running).attributes['id'];
      }

      const named = {'name': 'p2'};
      expect(await later((q) => q.firstOrNew(named)), 2);
      expect(await later((q) => q.firstOrCreate(named, {'user_id': 1})), 2);
      expect(await later((q) => q.updateOrCreate(named, {'views': 0})), 2);
      expect(await ids(), [1, 2, 3, 4, 5, 6]);
    });

    test('updateOrInsert()', () async {
      // Of posts 1 and 2 the one named p2; as `1 OR (2 AND p2)` it was both.
      await posts()
          .where('id', 1)
          .orWhere('id', 2)
          .updateOrInsert({'name': 'p2'}, {'views': 7});
      expect(await viewed(), [2]);
      // None of them is named p3, so it is a new row.
      await posts()
          .where('id', 1)
          .orWhere('id', 2)
          .updateOrInsert({'name': 'p3', 'user_id': 1}, {'views': 8, 'id': 7});
      expect(await viewed(), [2, 7]);
    });

    test('firstOrNew(), firstOrCreate() and updateOrCreate()', () async {
      ModelQuery<LwPost> two() => models().where('id', 1).orWhere('id', 2);
      final found = await two().firstOrCreate({'name': 'p2'}, {'user_id': 1});
      expect(found.getAttr<int>('id'), 2);
      expect((await two().firstOrNew({'name': 'p3'})).exists, isFalse);
      final written = await two().updateOrCreate({'name': 'p2'}, {'views': 9});
      expect(written.getAttr<int>('id'), 2);
      expect(await viewed(), [2]);
      expect(await ids(), [1, 2, 3, 4, 5, 6]);
    });
  });

  test('writes at once inside one transaction all count', () async {
    await db.transaction(() async {
      QueryBuilder one() => posts().where('id', 1);
      final counts = await Future.wait([
        one().limit(1).increment('views'),
        one().limit(1).increment('views'),
        one().increment('views'),
        one().limit(1).increment('views'),
      ]);
      expect(counts, [1, 1, 1, 1]);
    });
    expect(await posts().where('id', 1).value<int>('views'), 4);
  });

  test('a limited write that fails leaves the transaction usable', () async {
    await db.transaction(() async {
      await posts().where('id', 1).limit(1).update({'views': 1});
      await expectLater(
        () => posts().where('id', 2).limit(1).update({'nowhere': 1}),
        throwsA(isA<QueryException>()),
      );
      await posts().where('id', 3).limit(1).update({'views': 1});
    });
    expect(await viewed(), [1, 3]);
  });

  test('an empty whereRaw() alone is no condition to write by', () async {
    // As `whereRaw(conditions.join(' AND '))` is without one of them.
    final posts = db.table('lw_posts').whereRaw('');
    final count = await db.table('lw_posts').count();
    expect(await posts.count(), count, reason: 'a read has all rows, as ever');
    await expectLater(
      posts.delete(),
      throwsA(
        isA<UnsupportedError>().having(
          (error) => error.message,
          'message',
          // Not "read the keys first": those are the keys of every row.
          allOf(contains('every row'), isNot(contains('pluck'))),
        ),
      ),
    );
    await expectLater(posts.limit(1).delete(), throwsUnsupportedError);
    await expectLater(
      db.table('lw_posts').whereRaw('').update({'user_id': 1}),
      throwsUnsupportedError,
    );
    await expectLater(
      db.table('lw_posts').whereRaw('').groupBy(['id']).delete(),
      throwsA(
        isA<UnsupportedError>().having(
          (e) => e.message,
          'message',
          contains('every row'),
        ),
      ),
      reason: 'not the advice to delete by the keys it reads',
    );
    expect(await db.table('lw_posts').count(), count);
  });

  test('what the statement cannot honour is refused', () async {
    for (final (what, QueryBuilder Function() query) in [
      ('groupBy()', () => posts().groupBy(['user_id'])),
      ('having()', () => posts().having('views', '=', 0)),
      ('union()', () => posts().union(posts().where('id', 1))),
      (
        'distinct() with a limit',
        () => posts().select(['user_id']).distinct().limit(1),
      ),
      ('fromSub()', () => posts().fromSub(posts().where('id', 1), 'one')),
      (
        'a row lock with a join',
        () => posts()
            .join('lw_users', 'lw_users.id', '=', 'lw_posts.user_id')
            .lockForUpdate(),
      ),
      (
        'the number of a selected column',
        () => posts().select(['name']).orderByRaw('id, 1 desc').limit(1),
      ),
      for (final order in [
        '1 /* the name */ desc',
        '/* the name */1',
        '-- the name\n 1',
        '1--',
        '(1) desc',
        '( /* , */ 1 )',
        if (db.dialectOf() == SqlDialect.sqlite) ...['+1', '0x1 desc'],
      ])
        (
          'the number of a selected column',
          () => posts().select(['name']).orderByRaw(order).limit(1),
        ),
      (
        'an order by a selected alias',
        () => posts().selectRaw('count(*) as n').orderBy('n').limit(1),
      ),
      if (db.dialectOf() == SqlDialect.postgres)
        (
          'rightJoin()',
          () => posts().rightJoin(
            'lw_users',
            'lw_users.id',
            '=',
            'lw_posts.user_id',
          ),
        ),
    ]) {
      await refused(() => query().delete(), what);
      await refused(() => query().update({'views': 1}), what);
      await refused(() => query().increment('views'), what);
    }
  });

  group('a model query', () {
    test('delete() soft deletes, restore() and forceDelete() keep to the '
        'limit', () async {
      expect(await models().orderBy('id').limit(2).delete(), 2);
      expect(await ids((q) => q.whereNotNull('deleted_at')), [1, 2]);
      // The next two: the first are trashed.
      expect(await models().orderBy('id').limit(2).delete(), 2);
      expect(await ids((q) => q.whereNotNull('deleted_at')), [1, 2, 3, 4]);
      expect(await models().orderByDesc('id').limit(1).restore(), 1);
      expect(await ids((q) => q.whereNotNull('deleted_at')), [1, 2, 3]);
      expect(await models().orderBy('id').limit(1).forceDelete(), 1);
      expect(await ids(), [2, 3, 4, 5, 6]);
    });

    test('update() and increment() keep to the limit', () async {
      expect(await models().orderBy('id').limit(1).update({'views': 1}), 1);
      expect(await models().orderBy('id').limit(2).increment('views'), 2);
      expect(await posts().orderBy('id').pluck('views'), [2, 1, 0, 0, 0, 0]);
    });

    test('an order by a withCount() column decides the rows', () async {
      Future<int> delete() => models()
          .withCount('comments')
          .orderBy('comments_count', 'desc')
          .limit(2)
          .forceDelete();
      if (mysql) {
        // The statement selects nothing, and a column of that name in the
        // table would be read instead.
        await refused(delete, 'an order by a selected alias');
        await refused(
          () => posts()
              .selectRaw('id * -1 as id')
              .orderBy('id')
              .limit(1)
              .delete(),
          'an order by a selected alias',
        );
        return;
      }
      expect(await delete(), 2);
      expect(await ids(), [1, 4, 5, 6]);
    });

    test('a mistake is told also when no row matches', () async {
      await expectLater(
        () => posts().where('id', 99).limit(1).update({'veiws': 1}),
        throwsA(isA<QueryException>()),
      );
      expect(await posts().where('id', 99).limit(1).update({'views': 1}), 0);
    });

    test('an aggregate in a selected subquery may order the rows', () async {
      Future<int> delete() => posts()
          .selectRaw(
            '(select count(*) from lw_comments '
            'where lw_comments.post_id = lw_posts.id) as n',
          )
          .orderBy('n', 'desc')
          .limit(1)
          .delete();
      if (mysql) {
        return refused(delete, 'an order by a selected alias');
      }
      expect(await delete(), 1);
      expect(await ids(), [1, 2, 4, 5, 6]);
    });

    test("SQLite's max() of several values may order the rows", () async {
      if (db.dialectOf() != SqlDialect.sqlite) {
        return;
      }
      for (final call in ['max(id, (select 0))', 'MIN(id, (select 9), 8)']) {
        final last = await posts().max('id');
        final query = posts()
            .selectRaw('$call as ranked')
            .orderBy('ranked', 'desc')
            .limit(1);
        expect(await query.delete(), 1, reason: call);
        expect(await posts().where('id', last).count(), 0, reason: call);
      }
    });

    test('a selected aggregate that no order reads is left out', () async {
      final query = posts().selectRaw('count(*) as total').orderBy('id');
      expect(await query.limit(2).delete(), 2);
      expect(await ids(), [3, 4, 5, 6]);
    });

    test('of a hasMany relation keeps to its limit', () async {
      final ana = (await ModelQuery(LwUser.definition, db: db).find(1))!;
      expect(
        await ana
            .relatedQuery<LwPost>('posts')
            .orderByDesc('id')
            .limit(1)
            .forceDelete(),
        1,
      );
      expect(await ids(), [1, 2, 3, 4, 6]);
    });

    test('of a relation through a join writes the related rows', () async {
      final tag = await ModelQuery(LwTag.definition, db: db).create();
      await tag.attach('posts', [1, 2]);
      final other = await ModelQuery(LwTag.definition, db: db).create();
      await other.attach('posts', [3]);
      // Posts and pivot both have an updated_at.
      expect(await tag.relatedQuery<LwPost>('posts').update({'views': 1}), 2);
      expect(await viewed(), [1, 2]);
      expect(await tag.relatedQuery<LwPost>('posts').delete(), 2);
      expect(await ids((q) => q.whereNull('deleted_at')), [3, 4, 5, 6]);
      expect(await db.table('lw_post_tag').count(), 3);

      // Nothing is reached through a deleted post.
      await db.table('lw_posts').update({'deleted_at': null});
      final bo = (await ModelQuery(LwUser.definition, db: db).find(2))!;
      expect(await bo.relatedQuery<LwComment>('comments').delete(), 2);
      expect(await db.table('lw_comments').count(), 4);
    });
  });

  test('a delete a few at a time until none is left', () async {
    final deleted = <int>[];
    do {
      deleted.add(await posts().where('user_id', 1).limit(2).delete());
    } while (deleted.last > 0);
    expect(deleted, [2, 1, 0]);
    expect(await ids(), [2, 4, 6]);
  });

  /// What [first] and [second] return, the second started while the first's
  /// transaction holds its rows.
  Future<(int, int)> atOnce(
    Future<int> Function(DatabaseManager db) first,
    Future<int> Function(DatabaseManager db) second,
  ) async {
    final other = open();
    addTearDown(other.closeAll);
    final written = Completer<void>();
    final commit = Completer<void>();
    final one = db.transaction(() async {
      final count = await first(db);
      written.complete();
      await commit.future;
      return count;
    });
    await written.future;
    final two = second(other);
    // Long enough for the second to wait for the first's rows.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    commit.complete();
    return (await one, await two);
  }

  test('two claims at once take different rows', () async {
    if (db.dialectOf() == SqlDialect.sqlite) {
      return; // One writer at a time.
    }
    Future<int> claim(DatabaseManager on, int worker) => on
        .table('lw_posts')
        .where('views', 0)
        .orderBy('id')
        .limit(2)
        .update({'views': worker});
    expect(await atOnce((db) => claim(db, 1), (db) => claim(db, 2)), (2, 2));
    expect(await posts().orderBy('id').pluck('views'), [1, 1, 2, 2, 0, 0]);
  });

  test('postgres: two claim while a third inserts, each row once', () async {
    if (db.dialectOf() != SqlDialect.postgres) {
      return; // Of the two statements PostgreSQL needs.
    }
    const added = 120;
    final workers = [open(), open(), open()];
    for (final worker in workers) {
      addTearDown(worker.closeAll);
    }
    var inserting = true;
    Future<void> insert() async {
      for (var i = 0; i < added; i++) {
        // Below the rows there are: each comes first in the order.
        await workers[0].transaction(() async {
          await workers[0].table('lw_posts').insert({
            'id': -i - 1,
            'user_id': 1,
            'name': 'new',
          });
          await Future<void>.delayed(const Duration(milliseconds: 1));
        });
      }
      inserting = false;
    }

    Future<int> claim(DatabaseManager on) async {
      var claimed = 0;
      while (true) {
        final last = !inserting;
        final count = await on
            .table('lw_posts')
            .where('views', 0)
            .orderBy('id')
            .limit(5)
            .increment('views');
        claimed += count;
        if (last && count == 0) {
          return claimed;
        }
      }
    }

    final (_, one, two) = await (
      insert(),
      claim(workers[1]),
      claim(workers[2]),
    ).wait;
    expect(one + two, added + 6);
    expect(await posts().where('views', 1).count(), added + 6);
  });

  test('a row changed meanwhile that still matches is written', () async {
    if (db.dialectOf() == SqlDialect.sqlite) {
      return; // One writer at a time.
    }
    Future<int> one(DatabaseManager on) =>
        on.table('lw_posts').where('id', 1).limit(1).increment('views');
    expect(await atOnce(one, one), (1, 1));
    expect(await posts().where('id', 1).value<int>('views'), 2);

    Future<int> joined(DatabaseManager on) => on
        .table('lw_posts')
        .join('lw_users', 'lw_users.id', '=', 'lw_posts.user_id')
        .where('lw_users.banned', true)
        .increment('views');
    expect(await atOnce(joined, joined), (3, 3));
    expect(await posts().orderBy('id').pluck('views'), [4, 0, 2, 0, 2, 0]);
  });
}

void main() {
  forEachDatabase(limitedWriteTests);

  group('statements', () {
    final db = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'sqlite',
        connections: {
          'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        },
      ),
    );
    QueryBuilder jobs([String table = 'jobs']) => db.table(table);
    const grammars = [
      SqliteQueryGrammar(),
      PostgresQueryGrammar(),
      MySqlQueryGrammar(),
      MySqlQueryGrammar(SqlDialect.mariadb),
    ];

    test('without a join, limit or offset are the same as ever', () {
      for (final grammar in grammars) {
        String delete(QueryBuilder query) =>
            grammar.compileDelete(query.ast).sql;
        final q = grammar.quoteOpen;
        final first = grammar.parameter(1);
        final second = grammar.parameter(2);
        final all = 'DELETE FROM ${q}jobs$q';
        final some = '$all WHERE ${q}status$q = $first';
        expect(delete(jobs()), all);
        for (final query in [
          jobs(),
          jobs().orderBy('id'),
          jobs().select(['id']).distinct(),
          jobs().lockForUpdate(),
          jobs().from('jobs', alias: 'j'),
          // Laravel's way to take a limit or an offset off.
          jobs().limit(5).limit(-1).offset(0),
        ]) {
          expect(delete(query.where('status', 'x')), some);
        }
        expect(
          delete(jobs('jobs as j').where('j.status', 'x')),
          'DELETE FROM ${q}jobs$q AS ${q}j$q '
          'WHERE ${q}j$q.${q}status$q = $first',
        );
        final update = grammar.compileUpdate(
          jobs().where('status', 'x').orderBy('id').ast,
          {'tries': 2},
        );
        expect(
          update.sql,
          'UPDATE ${q}jobs$q SET ${q}tries$q = $first '
          'WHERE ${q}status$q = $second',
        );
        expect(update.bindings, [2, 'x']);
      }
    });

    test("an alias beside MySQL's own comment is seen there", () {
      for (final list in [
        '10 - id AS n # shown\n, id',
        "id, 10 - id n # it's",
      ]) {
        final query = jobs().selectRaw(list).orderBy('n').limit(1).ast;
        for (final dialect in [SqlDialect.mysql, SqlDialect.mariadb]) {
          expect(
            () => QueryGrammar.forDialect(dialect).compileDelete(query),
            throwsUnsupportedError,
            reason: list,
          );
        }
      }
    });

    test("nor is an order in MariaDB's own comment lost", () {
      final query = jobs()
          .selectRaw('id, 10 - id AS n')
          .orderByRaw('/*M! n */')
          .limit(1);
      expect(
        () => QueryGrammar.forDialect(.mariadb).compileDelete(query.ast),
        throwsUnsupportedError,
      );
    });

    test("a position beside MySQL's own comment is seen there", () {
      for (final order in ['1 # the first\n', '# the first\n 1 desc', '1 #']) {
        final queries = [
          jobs().orderByRaw(order).limit(1),
          jobs().orderBy(RawExpression(order)).limit(1),
        ];
        for (final dialect in [SqlDialect.mysql, SqlDialect.mariadb]) {
          for (final query in queries) {
            expect(
              () => QueryGrammar.forDialect(dialect).compileDelete(query.ast),
              throwsUnsupportedError,
              reason: order,
            );
          }
        }
      }
    });

    test('with a limit', () {
      final query = jobs().where('status', 'x').orderBy('id').limit(3).ast;
      final [sqlite, postgres, mysql, mariadb] = [
        for (final grammar in grammars) grammar.compileDelete(query),
      ];
      expect(
        sqlite.sql,
        'DELETE FROM "jobs" WHERE ("jobs"."_rowid_") IN '
        '(WITH "__daravel_picked" AS (SELECT "jobs"."_rowid_" AS '
        '"__daravel_row_0" FROM "jobs" WHERE "status" = ? ORDER BY "id" ASC '
        'LIMIT ?) SELECT "__daravel_row_0" FROM "__daravel_picked")',
      );
      expect(
        postgres.sql,
        r'DELETE FROM "jobs" WHERE ("jobs"."tableoid", "jobs"."ctid") IN '
        '(WITH "__daravel_picked" AS (SELECT "jobs"."tableoid" AS '
        '"__daravel_row_0", "jobs"."ctid" AS "__daravel_row_1" FROM "jobs" '
        r'WHERE "status" = $1 ORDER BY "id" ASC LIMIT $2 FOR UPDATE OF '
        '"jobs") SELECT "__daravel_row_0", "__daravel_row_1" '
        'FROM "__daravel_picked")',
      );
      final lock = const PostgresQueryGrammar().compileWriteLock(
        query,
        delete: true,
      )!;
      expect(lock.sql, startsWith('WITH "__daravel_picked" AS (SELECT '));
      expect(
        lock.sql,
        endsWith(
          r'LIMIT $2 FOR UPDATE OF "jobs") SELECT '
          'coalesce(array_agg("__daravel_row_0")::text, \'{}\') AS '
          '"__daravel_row_0", '
          'coalesce(array_agg("__daravel_row_1")::text, \'{}\') AS '
          '"__daravel_row_1" FROM "__daravel_picked"',
        ),
      );
      expect(lock.bindings, ['x', 3]);
      final write = const PostgresQueryGrammar().compileUpdateOf(
        ['{16384}', '{"(0,1)"}'],
        query,
        {'tries': 1},
      );
      expect(
        write.sql,
        r'UPDATE "jobs" SET "tries" = $1 WHERE ("jobs"."tableoid", '
        r'"jobs"."ctid") IN (SELECT * FROM unnest($2::text::oid[], '
        r'$3::text::tid[]))',
      );
      expect(write.bindings, [1, '{16384}', '{"(0,1)"}']);
      expect(
        mysql.sql,
        'DELETE FROM `jobs` WHERE `status` = ? ORDER BY `id` ASC LIMIT ?',
      );
      expect(mariadb.sql, mysql.sql);
      for (final compiled in [sqlite, postgres, mysql]) {
        expect(compiled.bindings, ['x', 3]);
      }
    });

    test('with a join bind their values in the order of the SQL', () {
      final query = jobs('app.jobs as j')
          .join('queues as q', (JoinBuilder j) {
            j.on('q.id', '=', 'j.queue_id').where('q.paused', '=', true);
          })
          .where('j.status', 'x')
          .ast;
      final [sqlite, postgres, mysql, _] = [
        for (final grammar in grammars)
          grammar.compileUpdate(query, {'tries': 2}),
      ];
      expect(
        mysql.sql,
        'UPDATE `app`.`jobs` AS `j` INNER JOIN `queues` AS `q` ON '
        '`q`.`id` = `j`.`queue_id` AND `q`.`paused` = ? '
        'SET `j`.`tries` = ? WHERE `j`.`status` = ?',
      );
      expect(mysql.bindings, [true, 2, 'x']);
      expect(postgres.sql, contains(r'SET "tries" = $1 WHERE'));
      expect(postgres.sql, contains('FOR NO KEY UPDATE OF "j"'));
      expect(sqlite.bindings, [2, true, 'x']);
      expect(postgres.bindings, [2, true, 'x']);
      expect(
        const MySqlQueryGrammar().compileDelete(query).sql,
        startsWith('DELETE `j` FROM `app`.`jobs` AS `j` INNER JOIN '),
      );
    });
  });

  group('sqlite', () {
    late DatabaseManager db;
    setUp(() {
      db = sqliteInMemory();
      addTearDown(db.closeAll);
    });

    test('a column of its own named rowid is not taken for the row', () async {
      await db.statement('CREATE TABLE odd (id INTEGER, rowid INTEGER)');
      await db.table('odd').insert([
        for (var id = 1; id <= 3; id++) {'id': id, 'rowid': 7},
      ]);
      expect(await db.table('odd').orderBy('id').limit(1).delete(), 1);
      expect(await db.table('odd').pluck('id'), [2, 3]);
    });

    test('a table with a column of its own named _rowid_', () async {
      await db.statement(
        'CREATE TABLE odd2 (id INTEGER PRIMARY KEY, "_ROWID_" INTEGER, '
        'rowid INTEGER)',
      );
      await db.statement('CREATE TABLE other (odd_id INTEGER)');
      await db.table('other').insert({'odd_id': 3});
      await db.table('odd2').insert([
        for (var id = 1; id <= 4; id++) {'id': id, '_ROWID_': 7, 'rowid': 7},
      ]);
      expect(await db.table('odd2').where('id', 1).limit(1).delete(), 1);
      expect(
        await db.table('main.odd2 as o').orderByDesc('o.id').limit(1).delete(),
        1,
      );
      expect(
        await db
            .table('odd2')
            .join('other', 'other.odd_id', '=', 'odd2.id')
            .update({'rowid': 8}),
        1,
      );
      expect(await db.table('odd2').orderBy('id').get(), [
        {'id': 2, '_ROWID_': 7, 'rowid': 7},
        {'id': 3, '_ROWID_': 7, 'rowid': 8},
      ]);
    });

    test('a table with columns of all three names refuses it', () async {
      await db.statement(
        'CREATE TABLE full (id INTEGER PRIMARY KEY, _rowid_, rowid, oid)',
      );
      await db.table('full').insert([
        {'id': 1, '_rowid_': 7},
        {'id': 2, '_rowid_': 7},
      ]);
      await expectLater(
        db.table('full').orderBy('id').limit(1).delete(),
        throwsA(
          isA<UnsupportedError>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('columns named _rowid_, rowid and oid'),
              contains('nothing was written'),
            ),
          ),
        ),
      );
      expect(await db.table('full').count(), 2);
      expect(await db.table('full').where('id', 1).delete(), 1);
    });

    test('a table WITHOUT ROWID refuses it, and nothing is written', () async {
      await db.statement(
        'CREATE TABLE bare (id INTEGER PRIMARY KEY) WITHOUT ROWID',
      );
      await db.table('bare').insert([
        {'id': 1},
        {'id': 2},
      ]);
      await expectLater(
        () => db.table('bare').orderBy('id').limit(1).delete(),
        throwsA(
          isA<QueryException>().having(
            (e) => '$e',
            'text',
            contains('_rowid_'),
          ),
        ),
      );
      expect(await db.table('bare').count(), 2);
      expect(await db.table('bare').where('id', 1).delete(), 1);
    });

    test('a table of an attached database', () async {
      await db.statement("ATTACH DATABASE ':memory:' AS side");
      await db.statement('CREATE TABLE side.jobs (id INTEGER PRIMARY KEY)');
      await db.table('side.jobs').insert([
        {'id': 1},
        {'id': 2},
      ]);
      expect(await db.table('side.jobs').orderBy('id').limit(1).delete(), 1);
      expect(await db.table('side.jobs').pluck('id'), [2]);
    });
  });

  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url != null && url.isNotEmpty) {
    test(
      'postgres: in an aborted transaction it fails as a query does',
      () async {
        final db = postgresFromUrl(url);
        addTearDown(db.closeAll);
        final failures = <Object>[];
        await expectLater(
          db.transaction(() async {
            for (final run in [
              () => db.select('SELECT 1/0'),
              () => db.table('pg_class').limit(1).update({'relname': 'x'}),
            ]) {
              try {
                await run();
              } on Object catch (error) {
                failures.add(error);
              }
            }
          }),
          throwsA(anything),
        );
        expect(failures, everyElement(isA<QueryException>()));
        expect((failures[1] as QueryException).sql, startsWith('SAVEPOINT'));
      },
      tags: 'integration',
    );

    test('postgres: a partitioned table, whose partitions repeat a ctid, and '
        'a table of a schema', () async {
      final db = postgresFromUrl(url);
      addTearDown(db.closeAll);
      Future<void> drop() async {
        await db.statement('DROP TABLE IF EXISTS public.lw_parts');
      }

      await drop();
      addTearDown(drop);
      await db.statement(
        'CREATE TABLE lw_parts (id int, kind int) PARTITION BY LIST (kind)',
      );
      for (final kind in [1, 2, 3]) {
        await db.statement(
          'CREATE TABLE lw_parts_$kind PARTITION OF lw_parts '
          'FOR VALUES IN ($kind)',
        );
      }
      await db.table('lw_parts').insert([
        for (var id = 1; id <= 6; id++) {'id': id, 'kind': (id - 1) % 3 + 1},
      ]);
      expect(await db.table('lw_parts').orderBy('id').limit(1).delete(), 1);
      expect(await db.table('lw_parts').orderBy('id').pluck('id'), [
        2, 3, 4, 5, 6, //
      ]);
      expect(
        await db.table('public.lw_parts').orderByDesc('id').limit(1).update({
          'id': 60,
        }),
        1,
      );
      expect(await db.table('lw_parts').orderBy('id').pluck('id'), [
        2, 3, 4, 5, 60, //
      ]);
    }, tags: 'integration');
  }
}
