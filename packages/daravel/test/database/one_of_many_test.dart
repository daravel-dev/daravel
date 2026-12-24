import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

// `latestOfMany`, `oldestOfMany` and `ofMany` hold one row of each parent:
// read, counted, written, asked for in `whereHas` or eager loaded. Until
// 1.32 the relation query only ordered the rows, so a delete took them all.

final class OmUser extends Model {
  static HasOne<OmTry> _tries() =>
      HasOne<OmTry>(() => OmTry.definition, foreignKey: 'user_id');

  static final ModelDefinition<OmUser> definition = ModelDefinition<OmUser>(
    table: 'om_users',
    factory: OmUser.new,
    guarded: [],
    timestamps: false,
    relations: {
      'latest': () => _tries().latestOfMany(),
      'oldest': () => _tries().oldestOfMany(),
      'best': () => _tries().ofMany('score', 'max'),
      'worst': () => _tries().ofMany('score', 'min'),
      'referred': () => HasOne<OmUser>(
        () => OmUser.definition,
        foreignKey: 'referrer_id',
      ).latestOfMany(),
    },
  );
  @override
  ModelDefinition<OmUser> get modelDefinition => OmUser.definition;
}

final class OmTry extends Model {
  static final ModelDefinition<OmTry> definition = ModelDefinition<OmTry>(
    table: 'om_tries',
    factory: OmTry.new,
    guarded: [],
    timestamps: false,
    softDeletes: true,
    globalScopes: [(query) => query.where('om_tries.hidden', 0)],
    namedGlobalScopes: {'real': (query) => query.where('kind', '!=', 'test')},
  );
  @override
  ModelDefinition<OmTry> get modelDefinition => OmTry.definition;
}

const _tables = ['om_users', 'om_tries'];

/// The suite, also run on MySQL and MariaDB
/// (`daravel_mysql/test/orm_matrix_test.dart`).
void oneOfManyTests(DatabaseOpener open) {
  late DatabaseManager db;

  setUp(() async {
    db = open();
    addTearDown(db.closeAll);
    final schema = await freshSchema(db, _tables);
    addTearDown(() async {
      for (final table in _tables.reversed) {
        await schema.dropIfExists(table);
      }
    });
    await schema.create('om_users', (t) {
      t.id();
      t.string('name');
      t.integer('referrer_id').nullable();
    });
    await schema.create('om_tries', (t) {
      t.id();
      t.integer('user_id').nullable();
      t.integer('score').nullable();
      t.string('status');
      t.string('kind').defaultTo('real');
      t.integer('hidden').defaultTo(0);
      t.softDeletes();
    });
    await db.table('om_users').insert([
      {'id': 1, 'name': 'ana', 'referrer_id': null},
      {'id': 2, 'name': 'bo', 'referrer_id': 1},
      {'id': 3, 'name': 'cy', 'referrer_id': 1},
      {'id': 4, 'name': 'di', 'referrer_id': 2},
    ]);
    // What counts of Ana: 1 to 5; of Bo: 6 and 7; of Cy one without a
    // score; of Di nothing.
    const gone = '2026-01-01 00:00:00';
    Map<String, Object?> row(
      int id,
      int? user,
      int? score, {
      String status = 'open',
      String kind = 'real',
      int hidden = 0,
      String? deleted,
    }) => {
      'id': id,
      'user_id': user,
      'score': score,
      'status': status,
      'kind': kind,
      'hidden': hidden,
      'deleted_at': deleted,
    };
    await db.table('om_tries').insert([
      row(1, 1, 10, status: 'paid'),
      row(2, 1, 30, status: 'paid'),
      row(3, 1, 30),
      row(4, 1, 10),
      row(5, 1, null),
      row(6, 2, 5),
      row(7, 2, 4, status: 'paid'),
      row(8, 3, null),
      // Higher and later than all, and not counted.
      row(20, 1, 99, deleted: gone),
      row(21, 1, 98, hidden: 1),
      row(22, 1, 97, kind: 'test'),
      row(23, 4, 96, deleted: gone),
      row(24, null, 95),
    ]);
  });

  Future<OmUser> user(int id) async =>
      (await ModelQuery(OmUser.definition, db: db).find(id))!;

  Future<ModelQuery<OmTry>> of(int id, String relation) async =>
      (await user(id)).relatedQuery<OmTry>(relation);

  ModelQuery<OmUser> users() =>
      ModelQuery(OmUser.definition, db: db).orderBy('id');

  Future<List<Object?>> column(
    String name, [
    void Function(QueryBuilder q)? where,
  ]) async {
    final query = db.table('om_tries').orderBy('id');
    where?.call(query);
    return await query.pluck(name) as List<Object?>;
  }

  Future<List<Object?>> left() => column('id');
  Future<List<Object?>> withStatus(String status) =>
      column('id', (q) => q.where('status', status));

  List<Object?> idsOf(List<Model> models) => [
    for (final model in models) model.getAttr<int>('id'),
  ];

  // Ana's picked row, by relation.
  const picks = {'latest': 5, 'oldest': 1, 'best': 3, 'worst': 1};

  group('reads the picked row', () {
    for (final MapEntry(key: relation, value: id) in picks.entries) {
      test('$relation: get, first, count, exists, pluck and sum', () async {
        expect(idsOf(await (await of(1, relation)).get()), [id]);
        final first = await (await of(1, relation)).first();
        expect(first!.getAttr<int>('id'), id);
        expect(await (await of(1, relation)).count(), 1);
        expect(await (await of(1, relation)).exists(), isTrue);
        expect(await (await of(1, relation)).pluck('id'), [id]);
        expect(await (await of(1, relation)).sum('id'), id);
        expect((await (await of(1, relation)).paginate()).total, 1);
      });
    }

    test('a parent without a row that counts has none', () async {
      expect(await (await of(4, 'latest')).get(), isEmpty);
      expect(await (await of(4, 'latest')).count(), 0);
      expect(await (await of(4, 'best')).first(), isNull);
    });

    test('a row without a value is not the largest nor the smallest', () async {
      expect(await (await of(3, 'best')).get(), isEmpty);
      expect(await (await of(3, 'worst')).get(), isEmpty);
      expect(idsOf(await (await of(3, 'latest')).get()), [8]);
    });

    test('a parent that is not saved has no row, not an orphan', () async {
      final query = OmUser.definition
          .newInstance({}, db)
          .relatedQuery<OmTry>('latest');
      expect(await query.get(), isEmpty);
      expect(await query.forceDelete(), 0);
      expect(await left(), contains(24));
    });
  });

  group('a later condition filters the picked row', () {
    test('where', () async {
      // Ana's best is 3, open; the other of the two 30s is paid.
      expect(
        await (await of(1, 'best')).where('status', 'paid').get(),
        isEmpty,
      );
      expect(await (await of(1, 'best')).where('status', 'paid').count(), 0);
      expect(idsOf(await (await of(1, 'best')).where('status', 'open').get()), [
        3,
      ]);
    });

    test('orWhere cannot leave it', () async {
      final query = (await of(
        1,
        'best',
      )).where('status', 'open').orWhere('status', 'paid');
      expect(idsOf(await query.get()), [3]);
      expect(await query.delete(), 1);
      expect(await column('id', (q) => q.whereNotNull('deleted_at')), [
        3,
        20,
        23,
      ]);
    });

    test('withTrashed and withoutGlobalScopes keep the pick', () async {
      expect(idsOf(await (await of(1, 'latest')).withTrashed().get()), [5]);
      expect(idsOf(await (await of(1, 'latest')).withoutGlobalScopes().get()), [
        5,
      ]);
      expect(await (await of(1, 'latest')).onlyTrashed().get(), isEmpty);
    });
  });

  group('writes the picked row only', () {
    test('update', () async {
      expect(await (await of(1, 'best')).update({'status': 'won'}), 1);
      expect(await withStatus('won'), [3]);
      expect(await (await of(1, 'oldest')).update({'status': 'first'}), 1);
      expect(await withStatus('first'), [1]);
    });

    test('an update of the column it picks by', () async {
      expect(await (await of(1, 'best')).update({'score': 0}), 1);
      expect(await (await of(1, 'worst')).increment('score', 100), 1);
      expect(await column('score', (q) => q.where('id', '<', 5)), [
        10,
        30,
        100,
        10,
      ]);
    });

    test('update after a condition the picked row does not meet', () async {
      final paid = (await of(1, 'best')).where('status', 'paid');
      expect(await paid.update({'status': 'won'}), 0);
      expect(await withStatus('won'), isEmpty);
    });

    test('delete, a soft one: the next row is picked then', () async {
      expect(await (await of(1, 'latest')).delete(), 1);
      expect(await column('id', (q) => q.whereNull('deleted_at')), [
        for (var id = 1; id <= 8; id++)
          if (id != 5) id,
        21,
        22,
        24,
      ]);
      expect(await (await of(1, 'latest')).pluck('id'), [4]);
    });

    test('forceDelete', () async {
      expect(await (await of(1, 'latest')).forceDelete(), 1);
      expect(await left(), [1, 2, 3, 4, 6, 7, 8, 20, 21, 22, 23, 24]);
    });

    test('in a transaction', () async {
      final latest = await of(2, 'latest');
      await db.transaction(() async {
        expect(await latest.forceDelete(), 1);
      });
      expect(await left(), isNot(contains(7)));
      expect(await left(), contains(6));
    });

    test('with a limit of its own', () async {
      expect(await (await of(1, 'best')).limit(1).update({'status': 'won'}), 1);
      expect(await withStatus('won'), [3]);
      expect(await (await of(1, 'latest')).limit(1).forceDelete(), 1);
      expect(await left(), isNot(contains(5)));
      expect(await left(), contains(4));
    });

    test('on the parent\'s own table', () async {
      final ana = await user(1);
      final referred = ana.relatedQuery<OmUser>('referred');
      expect(idsOf(await referred.get()), [3]);
      expect(await referred.update({'name': 'last'}), 1);
      expect(await referred.delete(), 1);
      expect(idsOf(await users().get()), [1, 2, 4]);
    });
  });

  group('existence and aggregates see the picked row', () {
    test('whereHas and whereDoesntHave', () async {
      expect(idsOf(await users().whereHas('latest').get()), [1, 2, 3]);
      expect(idsOf(await users().whereHas('best').get()), [1, 2]);
      expect(idsOf(await users().whereDoesntHave('latest').get()), [4]);
      // Ana's best is open, though a paid try has the same score.
      expect(
        idsOf(
          await users()
              .whereHas('best', (q) => q.where('status', 'paid'))
              .get(),
        ),
        isEmpty,
      );
      expect(
        idsOf(
          await users()
              .whereHas('latest', (q) => q.where('status', 'paid'))
              .get(),
        ),
        [2],
      );
    });

    test('an orWhere of whereHas cannot leave it', () async {
      final query = users().whereHas(
        'best',
        (q) => q.where('score', 4).orWhere('status', 'paid'),
      );
      expect(idsOf(await query.get()), isEmpty);
    });

    test('withCount, withSum, withMax and withExists', () async {
      final rows = await users()
          .withCount('latest')
          .withSum('best', 'score')
          .withMax('worst', 'score')
          .withExists('best')
          .get();
      num? number(OmUser user, String name) => switch (user.attributes[name]) {
        null => null,
        final num value => value,
        final Object value => num.parse('$value'),
      };
      expect([for (final u in rows) number(u, 'latest_count')], [1, 1, 1, 0]);
      expect(
        [for (final u in rows) number(u, 'best_sum_score')],
        [30, 5, null, null],
      );
      expect(
        [for (final u in rows) number(u, 'worst_max_score')],
        [10, 4, null, null],
      );
      expect(
        [for (final u in rows) u.attributes['best_exists']],
        [true, true, false, false],
      );
    });

    test('on the parent\'s own table', () async {
      final rows = await users().withCount('referred').get();
      expect(
        [for (final u in rows) u.getAttr<int>('referred_count')],
        [1, 1, 0, 0],
      );
      expect(
        idsOf(
          await users()
              .whereHas('referred', (q) => q.where('name', 'bo'))
              .get(),
        ),
        isEmpty,
      );
    });

    test('an update of the parents that have it', () async {
      final query = ModelQuery(OmUser.definition, db: db);
      expect(
        await query.whereHas('latest', (q) => q.where('status', 'paid')).update(
          {'name': 'paid'},
        ),
        1,
      );
      expect((await user(2)).getAttr<String>('name'), 'paid');
    });
  });

  group('eager loading', () {
    Future<List<Object?>> loaded(
      String relation, [
      void Function(ModelQuery<Model> q)? constraint,
    ]) async {
      final rows = await users().with_({relation: constraint}).get();
      return [
        for (final row in rows)
          (row.relations[relation] as Model?)?.getAttr<int>('id'),
      ];
    }

    test('picks the row the relation query holds', () async {
      expect(await loaded('latest'), [5, 7, 8, null]);
      expect(await loaded('oldest'), [1, 6, 8, null]);
      expect(await loaded('best'), [3, 6, null, null]);
      expect(await loaded('worst'), [1, 7, null, null]);
      expect(await loaded('referred'), [3, 4, null, null]);
    });

    test('a constraint filters the picked row', () async {
      expect(await loaded('best', (q) => q.where('status', 'paid')), [
        null,
        null,
        null,
        null,
      ]);
      expect(
        await loaded(
          'latest',
          (q) => q.where('status', 'paid').orWhere('status', 'open'),
        ),
        [5, 7, 8, null],
      );
      expect(await loaded('latest', (q) => q.withTrashed()), [5, 7, 8, null]);
      expect(await loaded('latest', (q) => q.limit(1)), [5, 7, 8, null]);
    });

    test(
      'binds at most 999 values in a statement (SQLite before 3.32)',
      () async {
        await db.table('om_users').insert([
          for (var id = 101; id <= 600; id++) {'id': id, 'name': 'u$id'},
        ]);
        final rows = await users().get();
        final bound = <int>[];
        db.listen((event) => bound.add(event.bindings.length));
        await rows.load('best');
        expect(bound, everyElement(lessThanOrEqualTo(999)));
        expect((rows.first.relations['best'] as Model?)?.getAttr<int>('id'), 3);
      },
    );

    test('in one query', () async {
      final rows = await users().get();
      final sql = <String>[];
      db.listen((event) => sql.add(event.sql));
      await rows.load('best');
      expect(sql, hasLength(1));
    });
  });

  test(
    'a scope that orders, limits or selects does not change the pick',
    () async {
      final definition = ModelDefinition<OmTry>(
        table: 'om_tries',
        factory: OmTry.new,
        timestamps: false,
        softDeletes: true,
        globalScopes: [
          (query) => query
              .select(['om_tries.id', 'om_tries.user_id'])
              .orderBy('score')
              .limit(3),
        ],
      );
      final best = HasOne<OmTry>(
        () => definition,
        foreignKey: 'user_id',
      ).ofMany('score', 'max')..name = 'best';
      final ana = await user(1);
      // 21 and 22 count here: this definition does not hide them.
      expect(idsOf(await best.queryFor(ana, db).get()), [21]);
    },
  );
}

void main() => forEachDatabase(oneOfManyTests);
