import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// Soft deletes and has a global scope with a value of its own.
final class Member extends Model {
  static final ModelDefinition<Member> definition = ModelDefinition<Member>(
    table: 'sq_members',
    factory: Member.new,
    softDeletes: true,
    timestamps: false,
    namedGlobalScopes: {'tenant': (query) => query.where('tenant_id', 7)},
    relations: {
      'letters': () =>
          HasMany<Letter>(() => Letter.definition, foreignKey: 'member_id'),
      'boss': () =>
          BelongsTo<Member>(() => Member.definition, foreignKey: 'boss_id'),
    },
  );

  @override
  ModelDefinition<Member> get modelDefinition => definition;
}

final class Letter extends Model {
  static final ModelDefinition<Letter> definition = ModelDefinition<Letter>(
    table: 'sq_letters',
    factory: Letter.new,
    timestamps: false,
  );

  @override
  ModelDefinition<Letter> get modelDefinition => definition;
}

/// A model query as a subquery of another query, as Laravel takes an
/// Eloquent builder (`Query\Builder::isQueryable`, `createSub`): with its
/// global scopes and without its soft deleted rows, as `toBase()` gives it.
void main() {
  late DatabaseManager db;

  setUp(() async {
    db = sqliteInMemory();
    addTearDown(db.closeAll);
    final schema = await freshSchema(db, ['sq_members', 'sq_letters']);
    await schema.create('sq_members', (t) {
      t.id();
      t.integer('tenant_id');
      t.integer('boss_id').nullable();
      t.integer('age');
      t.timestamp('deleted_at').nullable();
    });
    await schema.create('sq_letters', (t) {
      t.id();
      t.integer('member_id');
      t.string('kind');
    });
    // Member 1 is there; 2 is soft deleted; 3 is of another tenant.
    for (final (id, tenant, gone) in [
      (1, 7, null),
      (2, 7, '2026-01-01 00:00:00'),
      (3, 8, null),
    ]) {
      await db.table('sq_members').insert({
        'id': id,
        'tenant_id': tenant,
        'boss_id': null,
        'age': 30 + id,
        'deleted_at': gone,
      });
      await db.table('sq_letters').insert({
        'id': id * 10,
        'member_id': id,
        'kind': 'a',
      });
    }
  });

  ModelQuery<Member> members() => Member.definition.query(db: db);
  ModelQuery<Letter> letters() => Letter.definition.query(db: db);
  QueryBuilder table() => db.table('sq_letters');
  ModelQuery<Member> older() => members().where('age', '>', 18).select(['id']);
  ModelQuery<Member> own() =>
      members().whereColumn('sq_members.id', '=', 'sq_letters.member_id');

  Future<Object?> ids(Object query) => switch (query) {
    final QueryBuilder query => query.orderBy('id').pluck('id'),
    final ModelQuery<Model> query => query.orderBy('id').pluck('id'),
    _ => throw ArgumentError.value(query),
  };

  /// The SQL of [query] and its bindings.
  void sql(QueryBuilder query, String expected, List<Object?> bindings) {
    expect(query.toSql(), expected);
    expect(query.getBindings(), bindings);
  }

  test('whereIn holds the scopes of the inner model', () async {
    final query = table()
        .where('kind', 'a')
        .whereIn('member_id', older())
        .where('id', '<', 99);
    sql(
      query,
      'SELECT * FROM "sq_letters" WHERE "kind" = ? AND "member_id" IN '
      '(SELECT "id" FROM "sq_members" WHERE "age" > ? AND "tenant_id" = ? '
      'AND "sq_members"."deleted_at" IS NULL) AND "id" < ?',
      ['a', 18, 7, 99],
    );
    expect(await ids(query), [10]);
    expect(await ids(letters().whereIn('member_id', older())), [10]);
  });

  test('withTrashed and withoutGlobalScope of the inner query hold', () async {
    expect(await ids(table().whereIn('member_id', older().withTrashed())), [
      10,
      20,
    ]);
    expect(
      await ids(
        table().whereIn('member_id', older().withoutGlobalScope('tenant')),
      ),
      [10, 30],
    );
    expect(await ids(table().whereIn('member_id', older().onlyTrashed())), [
      20,
    ]);
  });

  test('the relatives of whereIn', () async {
    expect(await ids(table().whereNotIn('member_id', older())), [20, 30]);
    expect(await ids(letters().whereNotIn('member_id', older())), [20, 30]);
    for (final query in [
      table().where('id', 30).orWhereIn('member_id', older()),
      letters().where('id', 30).orWhereIn('member_id', older()),
    ]) {
      expect(await ids(query), [10, 30]);
    }
    for (final query in [
      table().where('id', 10).orWhereNotIn('member_id', older()),
      letters().where('id', 10).orWhereNotIn('member_id', older()),
    ]) {
      expect(await ids(query), [10, 20, 30]);
    }
  });

  test(
    'an orWhere of the inner query does not get out of its scopes',
    () async {
      final either = members().where('age', 31).orWhere('age', '>', 0).select([
        'id',
      ]);
      expect(await ids(table().whereIn('member_id', either)), [10]);
    },
  );

  test('the inner query counts as it is when it is given', () async {
    final inner = older();
    final query = table().whereIn('member_id', inner);
    inner.where('id', 0);
    expect(await ids(query), [10]);
    // And giving it leaves it as it was.
    expect(await ids(older()..where('id', 1)), [1]);
  });

  test('what the inner query eager loads adds no column', () async {
    final query = table().whereIn('member_id', older().with_('boss'));
    expect(await ids(query), [10]);
  });

  test('whereExists and its relatives', () async {
    expect(await ids(table().whereExists(own())), [10]);
    expect(await ids(table().whereNotExists(own())), [20, 30]);
    expect(await ids(table().where('id', 30).orWhereExists(own())), [10, 30]);
    expect(await ids(table().where('id', 10).orWhereNotExists(own())), [
      10,
      20,
      30,
    ]);
    expect(await ids(letters().whereExists(own())), [10]);
    expect(await ids(letters().whereNotExists(own())), [20, 30]);
    expect(await ids(letters().where('id', 30).orWhereExists(own())), [10, 30]);
    expect(await ids(letters().where('id', 10).orWhereNotExists(own())), [
      10,
      20,
      30,
    ]);
  });

  test('fromSub, joinSub, selectSub and union keep their bindings', () async {
    final query = table()
        .select(['sq_letters.id'])
        .selectSub(own().selectRaw('age + ?', [100]), 'much')
        .joinSub(older(), 'm', 'm.id', '=', 'sq_letters.member_id')
        .where('kind', 'a')
        .whereIn('member_id', older().where('age', '<', 90));
    sql(
      query,
      'SELECT "sq_letters"."id", (SELECT age + ? FROM "sq_members" WHERE '
      '"sq_members"."id" = "sq_letters"."member_id" AND "tenant_id" = ? AND '
      '"sq_members"."deleted_at" IS NULL) AS "much" FROM "sq_letters" INNER '
      'JOIN (SELECT "id" FROM "sq_members" WHERE "age" > ? AND "tenant_id" = '
      '? AND "sq_members"."deleted_at" IS NULL) AS "m" ON "m"."id" = '
      '"sq_letters"."member_id" WHERE "kind" = ? AND "member_id" IN (SELECT '
      '"id" FROM "sq_members" WHERE "age" > ? AND "age" < ? AND "tenant_id" '
      '= ? AND "sq_members"."deleted_at" IS NULL)',
      [100, 7, 18, 7, 'a', 18, 90, 7],
    );
    expect(await query.get(), [
      {'id': 10, 'much': 131},
    ]);

    expect(await ids(db.table('x').fromSub(older(), 'm').where('id', '>', 0)), [
      1,
    ]);
    expect(await ids(table().select(['id']).where('id', 30).union(older())), [
      1,
      30,
    ]);
    expect(
      await ids(table().select(['id']).where('id', 30).unionAll(older())),
      [1, 30],
    );
  });

  test('a comparison with a subquery', () async {
    // The oldest member of all is 3, of another tenant.
    ModelQuery<Member> oldest() => members().selectRaw('MAX(id)');
    for (final query in [
      table().where('kind', 'a').where('member_id', oldest()).where('id', 10),
      table().where('kind', 'a').where('member_id', '=', oldest()),
      letters().where('member_id', oldest()),
      table().where('id', 0).orWhere('member_id', '=', oldest()),
    ]) {
      expect(await ids(query), [10]);
    }
    expect(
      await ids(
        table().where(
          'member_id',
          '<',
          db.table('sq_members').selectRaw('MAX(id)'),
        ),
      ),
      [10, 20],
    );
  });

  test('a delete takes the rows of the subquery only', () async {
    expect(await table().whereIn('member_id', older()).delete(), 1);
    expect(await ids(table()), [20, 30]);
  });
}
