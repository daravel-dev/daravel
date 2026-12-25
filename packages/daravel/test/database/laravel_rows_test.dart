import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// Chains of calls whose SQL gave other rows than the SQL Laravel 12.75 writes
/// for the same chain, found by running both on SQLite, PostgreSQL, MySQL and
/// MariaDB. Run for the MySQL family by `daravel_mysql`.
void main() => forEachDatabase(laravelRowsTests);

void laravelRowsTests(DatabaseOpener open) {
  late DatabaseManager db;

  setUp(() async {
    db = open();
    for (final table in ['lr_posts', 'lr_users']) {
      await db.statement('DROP TABLE IF EXISTS $table');
    }
    final json = switch (db.dialectOf()) {
      SqlDialect.sqlite => 'TEXT',
      SqlDialect.postgres => 'JSONB',
      _ => 'JSON',
    };
    await db.statement(
      'CREATE TABLE lr_users (id INTEGER PRIMARY KEY, team INTEGER, '
      'age INTEGER, meta $json)',
    );
    await db.statement(
      'CREATE TABLE lr_posts (id INTEGER PRIMARY KEY, user_id INTEGER, '
      'deleted_on INTEGER)',
    );
    await db.table('lr_users').insert([
      {'id': 1, 'team': 1, 'age': 20, 'meta': '{"a":1}'},
      {'id': 2, 'team': 2, 'age': 20, 'meta': '{"a":null}'},
      {'id': 3, 'team': 1, 'age': 30, 'meta': '{}'},
      {'id': 4, 'team': 2, 'age': 40, 'meta': null},
      {'id': 5, 'team': 1, 'age': 50, 'meta': '{"a":"null"}'},
    ]);
    await db.table('lr_posts').insert([
      {'id': 1, 'user_id': 1, 'deleted_on': null},
      {'id': 2, 'user_id': 1, 'deleted_on': 7},
      {'id': 3, 'user_id': 2, 'deleted_on': 7},
    ]);
  });
  tearDown(() async {
    for (final table in ['lr_posts', 'lr_users']) {
      await db.statement('DROP TABLE IF EXISTS $table');
    }
    await db.closeAll();
  });

  QueryBuilder users() => db.table('lr_users');
  Future<List<Object?>> ids(QueryBuilder query) async => [
    for (final row in await query.get()) row['id'],
  ];

  group('where of a join with null', () {
    Future<List<Object?>> joined(String operator) => ids(
      users()
          .select(['lr_posts.id as id'])
          .join(
            'lr_posts',
            (JoinBuilder j) => j
                .on('lr_posts.user_id', '=', 'lr_users.id')
                .where('lr_posts.deleted_on', operator, null),
          )
          .orderBy('lr_posts.id'),
    );

    test('= null is IS NULL', () async {
      expect(await joined('='), [1]);
    });

    test('!= null is IS NOT NULL', () async {
      expect(await joined('!='), [2, 3]);
      expect(await joined('<>'), [2, 3]);
    });

    test('at a JSON path a JSON null counts, and a value is compared as '
        'where does', () async {
      Future<List<Object?>> joined(String operator, Object? value) => ids(
        users()
            .select(['lr_users.id as id'])
            .join(
              'lr_posts',
              (JoinBuilder j) => j
                  .on('lr_posts.user_id', '=', 'lr_users.id')
                  .where('lr_users.meta->a', operator, value),
            )
            .orderBy('lr_posts.id'),
      );
      expect(await joined('=', null), [2]);
      expect(await joined('!=', null), [1, 1]);
      expect(await joined('=', 1), [1, 1]);
    });

    test('an expression is written, not bound', () async {
      final query = users()
          .select(['lr_users.id as id'])
          .join(
            'lr_posts',
            (JoinBuilder j) => j
                .on('lr_posts.user_id', '=', 'lr_users.id')
                .where('lr_posts.id', '=', RawExpression('? + 1', [2])),
          );
      expect(await ids(query), [2]);
    });
  });

  test('orWhere with a map is one group before the next condition', () async {
    final query = users()
        .where('id', 4)
        .orWhere({'age': 20, 'id': 3})
        .where('team', 1)
        .orderBy('id');
    // id = 4 OR ((age = 20 OR id = 3) AND team = 1)
    expect(await ids(query), [1, 3, 4]);
    expect(await ids(users().orWhere(const <String, Object?>{})), hasLength(5));
  });

  test('whereNull of a JSON path takes a JSON null too', () async {
    expect(await ids(users().whereNull('meta->a').orderBy('id')), [2, 3, 4]);
    expect(await ids(users().where('meta->a', null).orderBy('id')), [2, 3, 4]);
    // The text "null" is a value.
    expect(await ids(users().whereNotNull('meta->a').orderBy('id')), [1, 5]);
    expect(await ids(users().where('meta->a', '!=', null).orderBy('id')), [
      1,
      5,
    ]);
  });

  group('a JSON path to a value that is no list', () {
    setUp(() async {
      await db.table('lr_users').where('id', 3).update({'meta': '{"a":"id"}'});
      await db.table('lr_users').where('id', 1).update({
        'meta': '{"a":["id","en"]}',
      });
    });

    test('whereJsonContains looks at it', () async {
      Future<List<Object?>> holding(Object? value) =>
          ids(users().whereJsonContains('meta->a', value).orderBy('id'));
      expect(await holding('id'), [1, 3]);
      expect(await holding('null'), [5]);
      expect(await holding(null), [2]);
    });

    test('whereJsonLength does not fail over a string', () async {
      if (db.dialectOf() == SqlDialect.postgres) {
        // "cannot get array length of a scalar", as with Laravel's SQL.
        return;
      }
      expect(await ids(users().whereJsonLength('meta->a', 2)), [1]);
    });
  });

  group('an order and a limit before union()', () {
    QueryBuilder youngest() => users().select(['id']).orderBy('age').limit(1);
    QueryBuilder oldest() => users().select(['id']).orderByDesc('age').limit(2);

    test('hold for the first query alone', () async {
      expect(
        await ids(youngest().where('team', 1).unionAll(oldest())),
        unorderedEquals([1, 5, 4]),
      );
      // The rows of a UNION have no order of their own.
      expect(
        await ids(oldest().offset(1).union(youngest().where('id', 2))),
        unorderedEquals([4, 3, 2]),
      );
    });

    test('and those after it for all rows', () async {
      final query = oldest().unionAll(users().select(['id']).where('id', 1));
      expect(await ids(query.orderBy('id').limit(2)), [1, 4]);
      expect(await ids(query.offset(1)), [4, 5]);
    });

    test('count() and paginate() keep them', () async {
      QueryBuilder query() =>
          oldest().unionAll(users().select(['id']).where('team', 1));
      expect(await query().count(), 5);
      final page = await query().orderBy('id').paginate(perPage: 2);
      expect(page.total, 5);
      expect([for (final row in page.items) row['id']], [1, 3]);
    });

    test('reorder() drops both', () async {
      final query = users()
          .select(['id'])
          .orderByDesc('age')
          .unionAll(users().select(['id']).where('id', 0))
          .reorder('id');
      expect(await ids(query), [1, 2, 3, 4, 5]);
      expect(query.toSql(), isNot(contains('age')));
    });

    test('cursorPaginate() goes by the order before it', () async {
      final query = users()
          .where('team', 1)
          .orderBy('id')
          .union(users().where('team', 2));
      final first = await query.cursorPaginate(perPage: 3);
      expect([for (final row in first.items) row['id']], [1, 2, 3]);
      final next = await query.cursorPaginate(
        perPage: 3,
        cursor: first.nextCursor,
      );
      expect([for (final row in next.items) row['id']], [4, 5]);
    });
  });

  test('comment() writes the comment of a column', () async {
    if (db.dialectOf() == SqlDialect.sqlite) {
      return; // SQLite keeps no comments.
    }
    final schema = SchemaBuilder(await db.executor());
    await schema.dropIfExists('lr_told');
    addTearDown(() => schema.dropIfExists('lr_told'));
    await schema.create('lr_told', (table) {
      table.id().comment('the key');
      table.string('name').unique().comment(r"it's a\b, 50%");
      table.integer('hits').defaultTo(0);
    });
    await schema.table('lr_told', (table) {
      table.text('note').nullable().comment('added');
      table.bigInteger('hits').defaultTo(0).comment('changed').change();
    });
    final rows = await db.select(
      db.dialectOf() == SqlDialect.postgres
          ? 'SELECT attname AS name, col_description(attrelid, attnum) AS told '
                "FROM pg_attribute WHERE attrelid = 'lr_told'::regclass "
                'AND attnum > 0 AND NOT attisdropped ORDER BY attnum'
          : 'SELECT column_name AS name, column_comment AS told '
                'FROM information_schema.columns WHERE table_schema = DATABASE() '
                "AND table_name = 'lr_told' ORDER BY ordinal_position",
    );
    expect(
      {for (final row in rows) row['name']: row['told']},
      {
        'id': 'the key',
        'name': r"it's a\b, 50%",
        'hits': 'changed',
        'note': 'added',
      },
    );
  });

  test('decimalString reads a double written with an exponent', () async {
    await db.statement('DROP TABLE IF EXISTS lr_rates');
    addTearDown(() => db.statement('DROP TABLE IF EXISTS lr_rates'));
    await db.statement(
      'CREATE TABLE lr_rates (id INTEGER PRIMARY KEY, rate DOUBLE PRECISION)',
    );
    await db.table('lr_rates').insert([
      for (final (index, rate) in [0.1 + 0.2 - 0.3, 1.25e22, 2.5].indexed)
        {'id': index + 1, 'rate': rate},
    ]);
    final rates = await _Rate.definition.query(db: db).orderBy('id').get();
    expect(
      [for (final rate in rates) rate.toJson()['rate']],
      ['0.00', '12500000000000000000000.00', '2.50'],
    );
  });

  test('Cast.json reads the plain string it stored', () async {
    final query = _JsonUser.definition.query(db: db);
    final user = (await query.find(1))!;
    for (final value in [
      'hello',
      'it is "so"',
      {
        'a': [1, null],
      },
    ]) {
      user.setAttr('meta', value);
      expect(await user.save(), isTrue);
      final again = (await _JsonUser.definition.query(db: db).find(1))!;
      expect(again.getAttr<Object?>('meta'), value);
      expect(again.toJson()['meta'], value);
    }
  });

  group('A relation of one, of an owner that several models share', () {
    setUp(() async {
      await db.statement('DROP TABLE IF EXISTS lr_notes');
      await db.statement(
        'CREATE TABLE lr_notes (id INTEGER PRIMARY KEY, about_type VARCHAR(20), '
        'about_id INTEGER)',
      );
      await db.table('lr_posts').delete();
      await db.table('lr_posts').insert([
        {'id': 1, 'user_id': 1},
        {'id': 2, 'user_id': 1},
        {'id': 3, 'user_id': 1},
        {'id': 4, 'user_id': 2},
        {'id': 5, 'user_id': 2},
      ]);
      await db.table('lr_notes').insert([
        {'id': 1, 'about_type': 'lr_user', 'about_id': 1},
      ]);
    });
    tearDown(() => db.statement('DROP TABLE IF EXISTS lr_notes'));

    for (final (name, first, second) in [
      ('firstPost', 1, 4),
      ('note', 1, null),
      ('postNote', 1, null),
    ]) {
      test('$name is loaded once for each owner', () async {
        final posts = await _Post.definition
            .query(db: db)
            .with_(['author.$name'])
            .orderBy('id')
            .get();
        expect(
          [
            for (final post in posts)
              post
                  .related<_User?>('author')!
                  .related<Model?>(name)
                  ?.getAttr<int>('id'),
          ],
          [first, first, first, second, second],
        );
      });
    }

    test('a MorphTo whose type is an empty text is null', () async {
      await db.table('lr_notes').insert([
        {'id': 2, 'about_type': '', 'about_id': 0},
        {'id': 3, 'about_type': null, 'about_id': null},
      ]);
      final notes = await _Note.definition
          .query(db: db)
          .with_(['about'])
          .orderBy('id')
          .get();
      expect(
        [
          for (final note in notes)
            note.related<_User?>('about')?.getAttr<int>('id'),
        ],
        [1, null, null],
      );
      final note = (await _Note.definition.query(db: db).find(2))!;
      await note.load('about');
      expect(note.related<_User?>('about'), isNull);
    });
  });
}

final class _Rate extends Model {
  static final ModelDefinition<_Rate> definition = ModelDefinition<_Rate>(
    table: 'lr_rates',
    factory: _Rate.new,
    timestamps: false,
    casts: {'rate': Cast.decimalString(2)},
  );
  @override
  ModelDefinition<_Rate> get modelDefinition => definition;
}

final class _JsonUser extends Model {
  static final ModelDefinition<_JsonUser> definition =
      ModelDefinition<_JsonUser>(
        table: 'lr_users',
        factory: _JsonUser.new,
        timestamps: false,
        casts: {'meta': Cast.json},
      );
  @override
  ModelDefinition<_JsonUser> get modelDefinition => definition;
}

final class _User extends Model {
  static final ModelDefinition<_User> definition = ModelDefinition<_User>(
    table: 'lr_users',
    factory: _User.new,
    timestamps: false,
    morphClass: 'lr_user',
    relations: {
      'firstPost': () =>
          HasOne<_Post>(() => _Post.definition, foreignKey: 'user_id'),
      'note': () => MorphOne<_Note>(() => _Note.definition, morphName: 'about'),
      'postNote': () => HasOneThrough<_Note>(
        () => _Note.definition,
        through: () => _Post.definition,
        firstKey: 'user_id',
        secondKey: 'about_id',
      ),
    },
  );
  @override
  ModelDefinition<_User> get modelDefinition => definition;
}

final class _Post extends Model {
  static final ModelDefinition<_Post> definition = ModelDefinition<_Post>(
    table: 'lr_posts',
    factory: _Post.new,
    timestamps: false,
    relations: {
      'author': () =>
          BelongsTo<_User>(() => _User.definition, foreignKey: 'user_id'),
    },
  );
  @override
  ModelDefinition<_Post> get modelDefinition => definition;
}

final class _Note extends Model {
  static final ModelDefinition<_Note> definition = ModelDefinition<_Note>(
    table: 'lr_notes',
    factory: _Note.new,
    timestamps: false,
    relations: {
      'about': () => MorphTo(types: [() => _User.definition]),
    },
  );
  @override
  ModelDefinition<_Note> get modelDefinition => definition;
}
