import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

final class TotalItem extends Model {
  static final ModelDefinition<TotalItem> definition =
      ModelDefinition<TotalItem>(
        table: 'total_items',
        factory: TotalItem.new,
        guarded: [],
        timestamps: false,
        softDeletes: true,
        globalScopes: [(query) => query.where('n', '<', 100)],
        relations: {
          'parts': () => HasMany<TotalPart>(
            () => TotalPart.definition,
            foreignKey: 'item_id',
          ),
        },
      );

  @override
  ModelDefinition<TotalItem> get modelDefinition => TotalItem.definition;
}

final class TotalPart extends Model {
  static final ModelDefinition<TotalPart> definition =
      ModelDefinition<TotalPart>(
        table: 'total_parts',
        factory: TotalPart.new,
        guarded: [],
        timestamps: false,
      );

  @override
  ModelDefinition<TotalPart> get modelDefinition => TotalPart.definition;
}

void main() => forEachDatabase(paginationTotalTests);

/// The totals and aggregates of queries whose rows are not those of their
/// table: grouped, filtered by `HAVING`, distinct, a union, locked.
void paginationTotalTests(DatabaseOpener open) {
  late DatabaseManager db;
  // Its driver opens no connection before a statement.
  final dialect = open().dialectOf();
  final Object notOnPostgres = dialect == SqlDialect.postgres
      ? 'PostgreSQL refuses the query itself'
      : false;
  final Object onlyOnMysql =
      dialect == SqlDialect.mysql || dialect == SqlDialect.mariadb
      ? false
      : 'HAVING without a group filters rows on MySQL and MariaDB alone';

  // Kinds a, a, a, b, b, c with n 1, 2, 3, 10, 20, 5; then a trashed d and
  // an e the model's global scope leaves out.
  setUp(() async {
    db = open();
    addTearDown(db.closeAll);
    final schema = await freshSchema(db, ['total_items', 'total_parts']);
    await schema.create('total_items', (t) {
      t.integer('id').primary();
      t.string('kind');
      t.integer('n');
      t.timestamp('deleted_at').nullable();
    });
    await schema.create('total_parts', (t) {
      t.integer('id').primary();
      t.integer('item_id');
      t.string('name');
    });
    await db.table('total_items').insert([
      for (final (i, (kind, n)) in [
        ('a', 1), ('a', 2), ('a', 3), ('b', 10), ('b', 20), ('c', 5), //
        ('d', 7), ('e', 100),
      ].indexed)
        {
          'id': i + 1,
          'kind': kind,
          'n': n,
          'deleted_at': kind == 'd' ? '2026-01-01 00:00:00' : null,
        },
    ]);
    await db.table('total_parts').insert([
      for (final (i, item) in [1, 1, 2, 4].indexed)
        {'id': i + 1, 'item_id': item, 'name': 'p$i'},
    ]);
  });

  test('a raw aggregate is the one row it gives, of no rows too', () async {
    for (final (from, n) in [(0, 8), (99, 0)]) {
      final page = await db
          .table('total_items')
          .where('id', '>', from)
          .selectRaw('COUNT(*) AS n')
          .paginate(page: 1, perPage: 3);
      expect(page.items, [
        {'n': n},
      ]);
      expect((page.total, page.lastPage, page.hasMorePages), (1, 1, false));
    }
  });

  test(
    'an aggregate beside a subquery is one row, one in it is none',
    () async {
      Future<(int, int)> total(String sql) async {
        final page = await db
            .table('total_items')
            .selectRaw(sql)
            .paginate(page: 1, perPage: 3);
        return (page.total, page.items.length);
      }

      expect(await total('COUNT(*) AS n, (SELECT 1) AS marker'), (1, 1));
      expect(await total("COUNT(*) AS n, 'OVER (' AS marker"), (1, 1));
      expect(await total('(SELECT COUNT(*) FROM total_parts) AS n, id'), (
        8,
        3,
      ));
      expect(await total("id, 'count(x)' AS marker"), (8, 3));
    },
  );

  test(
    'a window function leaves the rows, which are counted as ever',
    () async {
      final read = <String>[];
      db.listen((query) => read.add(query.sql));
      final page = await db
          .table('total_items')
          .join('total_parts', 'total_parts.item_id', '=', 'total_items.id')
          .selectRaw(
            'total_items.id, total_parts.id, COUNT(*) OVER (ORDER BY '
            'total_parts.id) AS n, SUM(n) OVER () AS m',
          )
          .paginate(page: 1, perPage: 3);
      expect((page.total, page.items.length), (4, 3));
      expect(read.first.toLowerCase(), isNot(contains('from (')));
    },
  );

  test('the aggregates that PostgreSQL has beside the common ones', () {
    for (final (sql, one) in [
      ('BOOL_AND(active) AS a', true),
      ('every(active)', true),
      ('stddev_pop(n)', true),
      ('percentile_cont(0.5) WITHIN GROUP (ORDER BY n)', true),
      ('count(*) FILTER (WHERE n > 1) AS c', true),
      ('count(*) FILTER (WHERE n > 1) OVER () AS c', false),
      ('SUM(COUNT(*)) OVER ()', true),
      ('account(n)', false),
      ('n /* count(*) */', false),
      ('pg_catalog.count(*) AS c', true),
      ('count /* audit */ (*) AS c', true),
      ('max(n, 0) AS c', true),
      ('n, "pg_catalog" . sum(n) OVER () AS c', false),
    ]) {
      expect(QueryGrammar.givesOneRow(RawExpression(sql)), one, reason: sql);
    }
  });

  test("SQLite's max() and min() of several values are none", () {
    for (final (sql, one) in [
      ('max(n, (SELECT 0)) AS c', false),
      ("min(n, ')', 1)", false),
      ('max(coalesce(n, 0))', true),
      ('max(count(*), 1)', true),
      ('max(n, 0), sum(n)', true),
      ('total(n)', true),
    ]) {
      expect(
        QueryGrammar.givesOneRow(RawExpression(sql), dialect: .sqlite),
        one,
        reason: sql,
      );
    }
  });

  test("one in MySQL's comment or string is none", () async {
    const texts = [
      'total_items.id, total_parts.id # count(*)\n',
      r"total_items.id, total_parts.id, 'it\'s count(*)' AS label",
    ];
    for (final sql in texts) {
      for (final dialect in [SqlDialect.mysql, SqlDialect.mariadb]) {
        final column = RawExpression(sql);
        expect(
          QueryGrammar.givesOneRow(column, dialect: dialect),
          isFalse,
          reason: sql,
        );
      }
      if (db.grammarFor().dialect.isMySqlFamily) {
        final page = await db
            .table('total_items')
            .join('total_parts', 'total_parts.item_id', '=', 'total_items.id')
            .selectRaw(sql)
            .paginate(page: 1, perPage: 3);
        expect((page.total, page.items.length), (4, 3), reason: sql);
      }
    }
    // A string ends there on the others.
    const ended = RawExpression(r"'\', count(*)");
    expect(QueryGrammar.givesOneRow(ended, dialect: .postgres), isTrue);
  });

  test('an aggregate behind the name of its schema is one row', () async {
    if (db.grammarFor().dialect != SqlDialect.postgres) {
      return;
    }
    final page = await db
        .table('total_items')
        .selectRaw('pg_catalog.count(*) AS n')
        .paginate(page: 1, perPage: 3);
    expect((page.total, page.lastPage, page.hasMorePages), (1, 1, false));
  });

  test('a raw column that is none is counted as ever', () async {
    final read = <String>[];
    db.listen((query) => read.add(query.sql));
    final page = await db
        .table('total_items')
        .selectRaw('n + 1 AS counted')
        .orderBy('id')
        .paginate(page: 1, perPage: 3);
    expect((page.total, page.lastPage), (8, 3));
    expect(read.first.toLowerCase(), isNot(contains('from (')));
  });

  QueryBuilder items() =>
      db.table('total_items').where('total_items.id', '<', 7);

  /// Walks every page of [query]: [rows] are the values of [column] over
  /// all of them, and their number is the total each page tells.
  Future<void> expectPages(
    QueryBuilder query,
    String column,
    List<Object?> rows, {
    int perPage = 2,
  }) async {
    final read = <Object?>[];
    var last = 1;
    for (var number = 1; number <= last; number++) {
      final page = await query.paginate(page: number, perPage: perPage);
      expect(page.total, rows.length, reason: 'page $number');
      last = page.lastPage;
      read.addAll([for (final row in page.items) row[column]]);
    }
    expect(read, rows);
  }

  group('paginate() counts', () {
    test('the groups of a grouped query', () async {
      QueryBuilder kinds() =>
          items().select(['kind']).groupBy(['kind']).orderBy('kind');
      await expectPages(kinds(), 'kind', ['a', 'b', 'c']);
      // Two groups, the first of three rows.
      await expectPages(kinds().where('n', '<>', 5), 'kind', ['a', 'b']);
    });

    test('no group as no row', () async {
      final page = await items().where('n', '>', 1000).select(['kind']).groupBy(
        ['kind'],
      ).paginate();
      expect(page.total, 0);
      expect(page.items, isEmpty);
    });

    test('the groups HAVING keeps, with the bindings in order', () async {
      final query = items()
          .selectRaw('kind, sum(n * ?) as tenfold', [10])
          .leftJoin('total_parts', 'total_parts.item_id', '=', 'total_items.id')
          .where('n', '<>', 5)
          .groupBy(['kind'])
          .havingRaw('sum(n * ?) > ?', [2, 5])
          .orderByRaw('sum(n * ?) desc', [3]);
      // Item 1 has two parts: 2 * 1 + 2 + 3.
      final page = await query.paginate(perPage: 1);
      expect(page.total, 2);
      expect(page.items.single['kind'], 'b');
      await expectPages(query, 'kind', ['b', 'a'], perPage: 1);
    });

    test('an alias of a raw selection in HAVING', () async {
      final query = items()
          .selectRaw('kind, count(*) as items')
          .groupBy(['kind'])
          .having('items', '>', 1)
          .orderBy('kind');
      await expectPages(query, 'kind', ['a', 'b'], perPage: 1);
    }, skip: notOnPostgres);

    test('rows filtered by HAVING without a group', () async {
      final query = items().having('n', '>', 2).orderBy('id');
      await expectPages(query, 'id', [3, 4, 5, 6]);
    }, skip: onlyOnMysql);

    test('one row for an aggregate with HAVING and no group', () async {
      final page = await items().selectRaw('count(*) as items').havingRaw(
        'count(*) > ?',
        [2],
      ).paginate();
      expect(page.total, 1);
      expect(page.items, hasLength(1));
    });

    test('a grouped query over a join, without a selection', () async {
      // `id` is a column of both tables: MySQL refuses the two in a
      // subquery.
      for (final (query, name) in [
        (db.table('total_items'), 'total_items'),
        (db.table('total_items as i'), 'i'),
        (db.table('total_items AS i'), 'i'),
        (db.table('x').from('total_items', alias: 'i'), 'i'),
      ]) {
        query
            .join('total_parts', 'total_parts.item_id', '=', '$name.id')
            .groupBy(['$name.id', 'total_parts.id'])
            .orderBy('$name.id');
        final page = await query.paginate(perPage: 3);
        expect(page.total, 4);
        expect(page.items, hasLength(3));
        expect(await query.havingRaw('count(*) > ?', [0]).count(), 4);
      }
    });

    test('a selection with two columns of one name, except where the '
        'server refuses it in a subquery', () async {
      final query = items()
          .select(['total_items.id', 'total_parts.id'])
          .join('total_parts', 'total_parts.item_id', '=', 'total_items.id')
          .groupBy(['total_items.id', 'total_parts.id']);
      if (dialect case SqlDialect.mysql || SqlDialect.mariadb) {
        await expectLater(
          query.paginate(),
          throwsA(
            isA<QueryException>().having(
              (e) => '$e',
              'message',
              contains('Duplicate column name'),
            ),
          ),
        );
      } else {
        expect((await query.paginate()).total, 4);
      }
    });

    test('the rows of a distinct query', () async {
      final query = items().select(['kind']).distinct().orderBy('kind');
      await expectPages(query, 'kind', ['a', 'b', 'c']);
      expect((await items().distinct().paginate()).total, 6);
    });

    test('the rows of a distinct query over a join', () async {
      final query = items()
          .select(['total_items.*'])
          .distinct()
          .join('total_parts', 'total_parts.item_id', '=', 'total_items.id')
          .orderBy('id');
      await expectPages(query, 'id', [1, 2, 4]);
    });

    test('the rows of a union, with the bindings of both sides', () async {
      QueryBuilder union({bool all = false}) => items()
          .select(['id', 'kind'])
          .where('kind', 'a')
          .union(items().select(['id', 'kind']).where('n', '<', 6), all: all)
          .orderBy('id');
      await expectPages(union(), 'id', [1, 2, 3, 6]);
      await expectPages(union(all: true), 'id', [
        1,
        1,
        2,
        2,
        3,
        3,
        6,
      ], perPage: 3);
    });

    test('a union whose sides are grouped, distinct or limited', () async {
      final query = items()
          .select(['kind'])
          .groupBy(['kind'])
          .havingRaw('count(*) > ?', [1])
          .unionAll(items().select(['kind']).distinct().where('n', '>', 4))
          .unionAll(items().select(['kind']).orderByDesc('n').limit(1))
          .orderBy('kind');
      await expectPages(query, 'kind', ['a', 'b', 'b', 'b', 'c']);
    });

    test('without the limit and offset of the query, which stay on '
        'it', () async {
      final query = items()
          .where('n', '<>', 5)
          .select(['kind'])
          .groupBy(['kind'])
          .orderBy('kind')
          .limit(1)
          .offset(1);
      expect((await query.paginate(perPage: 2)).total, 2);
      expect(await query.pluck('kind'), ['b']);
    });

    test('the groups of a derived table, joined', () async {
      final query = db
          .table('x')
          .fromSub(items().select(['id', 'kind']), 'i')
          .join('total_parts', 'total_parts.item_id', '=', 'i.id')
          .select(['i.kind'])
          .groupBy(['i.kind'])
          .orderBy('i.kind');
      await expectPages(query, 'kind', ['a', 'b'], perPage: 1);
    });

    test('paginateJson() of a grouped and of a distinct query', () async {
      for (final query in [
        items().where('n', '<>', 5).groupBy(['kind']),
        items().where('n', '<>', 5).distinct(),
      ]) {
        final body = await (await query.paginateJson(
          columns: ['kind'],
          perPage: 2,
        )).bodyText();
        expect(body, contains('"total":2'));
      }
    });
  });

  group('a locked page', () {
    test('is read in a transaction with its total', () async {
      for (final page in [1, 2]) {
        final (read, queries) = await db.captureQueries(
          () => db.transaction(
            () => items()
                .orderBy('id')
                .lockForUpdate()
                .paginate(page: page, perPage: 4),
          ),
        );
        expect(read.total, 6);
        expect(read.items, hasLength(page == 1 ? 4 : 2));
        final statements = [
          for (final query in queries)
            if (query.sql.startsWith('SELECT')) query.sql,
        ];
        expect(statements, hasLength(2));
        final locks = [
          for (final sql in statements) sql.contains('FOR UPDATE'),
        ];
        // PostgreSQL refuses to lock what an aggregate reads. MySQL and
        // MariaDB count what they lock, as in Laravel. SQLite has no lock.
        expect(locks, switch (dialect) {
          SqlDialect.postgres => [false, true],
          SqlDialect.sqlite => [false, false],
          _ => [true, true],
        });
      }
    });

    test('takes a shared lock too', () async {
      final page = await db.transaction(
        () => items().orderBy('id').sharedLock().paginate(perPage: 4),
      );
      expect(page.total, 6);
      expect(page.items, hasLength(4));
    });

    test('of a grouped and of a distinct query, where the server has '
        'it', () async {
      for (final query in [
        items().select(['kind']).groupBy(['kind']),
        items().select(['kind']).distinct(),
      ]) {
        final page = await db.transaction(
          () => query.orderBy('kind').lockForUpdate().paginate(perPage: 2),
        );
        expect(page.total, 3);
        expect(page.items, hasLength(2));
      }
    }, skip: notOnPostgres);

    test('leaves count() to lock or to be refused', () async {
      Future<int> count() =>
          db.transaction(() => items().lockForUpdate().count());
      if (dialect == SqlDialect.postgres) {
        await expectLater(count(), throwsA(isA<QueryException>()));
      } else {
        expect(await count(), 6);
      }
    });
  });

  group('aggregates', () {
    QueryBuilder union() => items()
        .select(['kind', 'n'])
        .where('kind', 'a')
        .unionAll(items().select(['kind', 'n']).where('n', '>', 9));

    test('of a union read all its rows', () async {
      expect(await union().count(), 5);
      expect(await union().count('kind'), 5);
      expect(await union().sum('n'), 36);
      expect(await union().avg('n'), closeTo(7.2, 0.0001));
      expect(await union().min('n'), 1);
      expect(await union().max('n'), 20);
      expect(await union().distinct().count('kind'), 2);
    });

    test('of a union keep its limit, offset and order', () async {
      final query = union().orderByDesc('n').limit(2);
      expect(await query.count(), 2);
      expect(await query.sum('n'), 30);
      expect(await query.offset(1).sum('n'), 13);
    });

    test('of a query with HAVING read the groups it keeps', () async {
      QueryBuilder kept() => items()
          .selectRaw('kind, sum(n) as total')
          .groupBy(['kind'])
          .havingRaw('sum(n) > ?', [5]);
      expect(await kept().count(), 2);
      expect(await kept().sum('total'), 36);
      expect(await kept().max('total'), isIn([30, '30']));
      expect(await kept().orderByRaw('sum(n)').limit(1).sum('total'), 6);
      expect(await kept().where('n', '>', 1000).count(), 0);
      expect(await kept().where('n', '>', 1000).sum('total'), 0);
    });

    test('with HAVING may read a column of a joined table', () async {
      final query = items()
          .join('total_parts', 'total_parts.item_id', '=', 'total_items.id')
          .groupBy(['total_items.id', 'total_parts.id'])
          .havingRaw('count(*) > ?', [0]);
      expect(await query.sum('item_id'), 8);
      expect(await query.max('item_id'), 4);
      expect(await query.count('item_id'), 4);
      expect(await query.sum(DB.raw('item_id')), 8);
      // Any other SQL reads the columns of the query's own table.
      expect(await query.sum(DB.raw('n * 2')), 28);
      // A column of both tables is ambiguous, as it is by its name.
      await expectLater(
        query.sum(DB.raw('id')),
        throwsA(isA<QueryException>()),
      );
    });

    test('of a distinct query with HAVING and a limit', () async {
      final query = items()
          .distinct()
          .groupBy(['id', 'kind'])
          .havingRaw('count(*) > ?', [0])
          .limit(3);
      // The limit is of the distinct values.
      expect(await query.count('kind'), 3);
      expect(await query.count(DB.raw('kind')), 3);
    });

    test('with HAVING may read a JSON path that the query does not '
        'select', () async {
      final schema = await freshSchema(db, ['total_metas']);
      await schema.create('total_metas', (t) {
        t.integer('id').primary();
        t.integer('item_id');
        t.json('meta');
      });
      await db.table('total_metas').insert([
        for (final (i, views) in [3, 40, 5].indexed)
          {'id': i + 1, 'item_id': i + 1, 'meta': '{"views": $views}'},
      ]);
      QueryBuilder kept() => db
          .table('total_metas')
          .groupBy(['total_metas.id'])
          .havingRaw('total_metas.id > ?', [1]);
      expect(await kept().count('meta->views'), 2);
      expect(await kept().max('meta->views'), isIn([40, '5']));
      expect(
        await kept()
            .join('total_items', 'total_items.id', '=', 'total_metas.item_id')
            .count('total_metas.meta->views'),
        2,
      );
      // PostgreSQL has no sum of a text, with or without HAVING.
      if (dialect != SqlDialect.postgres) {
        expect(await kept().sum('meta->views'), 45);
        expect(await kept().select(['id', 'meta']).sum('meta->views'), 45);
      }
    });

    test('count() of a distinct query is its number of rows', () async {
      final query = items().select(['kind']).distinct();
      expect(await query.count(), 3);
      expect(await query.count('kind'), 3);
      // As for a query that is not distinct, the limit is not the count's.
      expect(await query.orderBy('kind').limit(1).count(), 3);
      expect(await items().distinct().sum('n'), 41);
    });

    test('leave the query as it was', () async {
      final query = union().orderBy('n').limit(2);
      final before = query.toSql();
      await query.count();
      await query.sum('n');
      await query.paginate();
      expect(query.toSql(), before);
    });
  });

  group('models', () {
    test('a grouped page holds to the scopes', () async {
      final page = await TotalItem.definition
          .query(db: db)
          .select(['kind'])
          .groupBy(['kind'])
          .orderBy('kind')
          .paginate(perPage: 2);
      expect(page.total, 3);
      expect(page.items.map((item) => item['kind']), ['a', 'b']);
      final trashed = await TotalItem.definition
          .query(db: db)
          .withTrashed()
          .select(['kind'])
          .groupBy(['kind'])
          .paginate(perPage: 2);
      expect(trashed.total, 4);
    });

    test('a distinct page and its count() hold to the scopes', () async {
      ModelQuery<TotalItem> kinds() => TotalItem.definition
          .query(db: db)
          .select(['kind'])
          .distinct()
          .orderBy('kind');
      expect((await kinds().paginate(perPage: 2)).total, 3);
      expect(await kinds().count(), 3);
    });

    test('a counted relation in HAVING', () async {
      ModelQuery<TotalItem> query() => TotalItem.definition
          .query(db: db)
          .withCount(['parts'])
          .having('parts_count', '>', 0)
          .orderBy('id');
      final page = await query().paginate(perPage: 2);
      expect(page.total, 3);
      expect(page.items.map((item) => item['parts_count']), [2, 1]);
      expect(await query().count(), 3);
      expect(await query().sum('parts_count'), 4);
    }, skip: onlyOnMysql);

    test('a counted relation of a grouped query', () async {
      final page = await TotalItem.definition
          .query(db: db)
          .withCount(['parts'])
          .groupBy(['total_items.id'])
          .orderBy('id')
          .paginate(perPage: 2);
      expect(page.total, 6);
      expect(page.items.map((item) => item['parts_count']), [2, 1]);
    });
  });
}
