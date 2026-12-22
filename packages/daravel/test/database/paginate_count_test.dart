import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Which statements `paginate()` runs: the count is left out where a first
/// page that is not full already tells the total, and only there.
final class Item extends Model {
  static final ModelDefinition<Item> definition = ModelDefinition<Item>(
    table: 'items',
    factory: Item.new,
    timestamps: false,
    softDeletes: true,
    relations: {'parts': () => HasMany<Part>(() => Part.definition)},
  );

  @override
  ModelDefinition<Item> get modelDefinition => Item.definition;
}

final class Part extends Model {
  static final ModelDefinition<Part> definition = ModelDefinition<Part>(
    table: 'parts',
    factory: Part.new,
    timestamps: false,
  );

  @override
  ModelDefinition<Part> get modelDefinition => Part.definition;
}

/// Answers the statements in order with [answers].
final class _Answering implements DatabaseDriver {
  _Answering(this.answers);

  final List<List<Map<String, Object?>>> answers;
  final List<String> statements = [];

  @override
  String get name => 'sqlite';

  @override
  SqlDialect get dialect => SqlDialect.sqlite;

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
    statements.add(sql);
    return answers.removeAt(0);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

const _config = DatabaseConfig(
  defaultConnection: 'sqlite',
  connections: {
    'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
  },
);

void main() {
  late DatabaseManager db;

  // Five items of kind a, b, a, b, a; the last one is soft deleted.
  setUp(() async {
    db = DatabaseManager(_config);
    await db.statement(
      'CREATE TABLE items (id INTEGER PRIMARY KEY, kind TEXT, '
      'deleted_at TEXT)',
    );
    await db.statement(
      'CREATE TABLE parts (id INTEGER PRIMARY KEY, item_id INTEGER)',
    );
    await db.statement(
      "INSERT INTO items VALUES (1, 'a', NULL), (2, 'b', NULL), "
      "(3, 'a', NULL), (4, 'b', NULL), (5, 'a', '2026-01-01 00:00:00')",
    );
    await db.statement('INSERT INTO parts VALUES (1, 1), (2, 1), (3, 2)');
  });
  tearDown(() => db.closeAll());

  QueryBuilder items() => db.table('items').orderBy('id');

  /// The page of [body], and `count` or `rows` for each of its statements.
  Future<(LengthAwarePaginator<T>, List<String>)> run<T>(
    Future<LengthAwarePaginator<T>> Function() body,
  ) async {
    final (page, queries) = await db.captureQueries(body);
    return (
      page,
      [
        for (final query in queries)
          query.sql.startsWith('SELECT COUNT(') ? 'count' : 'rows',
      ],
    );
  }

  group('a first page', () {
    test('that is not full is not counted', () async {
      final (page, statements) = await run(() => items().paginate(perPage: 6));
      expect(statements, ['rows']);
      expect(page.items, hasLength(5));
      expect(page.total, 5);
      expect(page.lastPage, 1);
    });

    test('without rows is not counted', () async {
      final (page, statements) = await run(
        () => items().where('id', '>', 9).paginate(),
      );
      expect(statements, ['rows']);
      expect(page.items, isEmpty);
      expect(page.total, 0);
      expect(page.lastPage, 1);
    });

    test('that is full is counted, also when it holds every row', () async {
      for (final perPage in [2, 5]) {
        final (page, statements) = await run(
          () => items().paginate(perPage: perPage),
        );
        expect(statements, ['rows', 'count'], reason: '$perPage a page');
        expect(page.items, hasLength(perPage));
        expect(page.total, 5);
      }
    });

    test('takes the place of the limit and offset of the query', () async {
      final query = items().limit(1).offset(3);
      final (page, statements) = await run(() => query.paginate(perPage: 6));
      expect(statements, ['rows']);
      expect(page.total, 5);
      expect(await query.pluck('id'), [4]);
    });

    test('counts the query as it was when the page was asked for', () async {
      final query = items();
      final reading = query.paginate(perPage: 2);
      query.where('id', 1);
      expect((await reading).total, 5);
    });

    test('holds no more rows than the total, when rows go away before the '
        'count', () async {
      final answering = DatabaseManager(
        _config,
        drivers: {
          'sqlite': (_, _) => _Answering([
            [
              {'id': 1},
              {'id': 2},
            ],
            [
              {'aggregate': 1},
            ],
          ]),
        },
      );
      addTearDown(answering.closeAll);
      final page = await answering.table('items').paginate(perPage: 2);
      expect(page.items, hasLength(2));
      expect(page.total, 2);
    });

    test('is read this way in a transaction too', () async {
      final (page, statements) = await run(
        () => db.transaction(() => items().paginate(perPage: 6)),
      );
      expect(statements, ['rows']);
      expect(page.total, 5);
    });
  });

  test('a later page is counted first, and not read without rows', () async {
    final (last, statements) = await run(
      () => items().paginate(page: 2, perPage: 3),
    );
    expect(statements, ['count', 'rows']);
    expect(last.total, 5);
    expect(last.items, hasLength(2));
    final (none, counted) = await run(
      () => items().where('id', '>', 9).paginate(page: 2),
    );
    expect(counted, ['count']);
    expect(none.total, 0);
  });

  // The count of these need not be the number of their rows (or, for a
  // lock, it locks): their total is what it was, the count's. That of a
  // grouped query is the first group's, which this does not hold it to.
  final counted = <String, (QueryBuilder Function(QueryBuilder), int?)>{
    'grouped': ((q) => q.select(['kind']).groupBy(['kind']), null),
    'with a raw column': ((q) => q.selectRaw('DISTINCT kind'), 5),
    'with a raw order': ((q) => q.orderByRaw('id % 2'), 5),
    'with a raw expression as an order column': (
      (q) => q.orderBy(const RawExpression('id % 2')),
      5,
    ),
    'locked': ((q) => q.lockForUpdate(), 5),
    'with a shared lock': ((q) => q.sharedLock(), 5),
  };
  for (final MapEntry(key: name, value: (shape, total)) in counted.entries) {
    test('a query $name is counted first', () async {
      final (page, statements) = await run(
        () => shape(db.table('items')).paginate(),
      );
      expect(statements, ['count', 'rows']);
      if (total != null) {
        expect(page.total, total);
      }
    });
  }

  // With canned answers, as SQLite refuses these or their count: `HAVING`
  // without a group is MySQL's, a filter of rows there, and the count of a
  // `DISTINCT` or a union is not written as a database takes it.
  for (final (name, shape) in <(String, QueryBuilder Function(QueryBuilder))>[
    ('having', (q) => q.havingRaw('id > 1')),
    ('distinct', (q) => q.select(['kind']).distinct()),
    ('union', (q) => q.union(q.clone())),
  ]) {
    test('a $name query is counted first', () async {
      final driver = _Answering([
        [
          {'aggregate': 1},
        ],
        [
          {'kind': 'a'},
        ],
      ]);
      final answering = DatabaseManager(
        _config,
        drivers: {'sqlite': (_, _) => driver},
      );
      addTearDown(answering.closeAll);
      await shape(answering.table('items')).paginate();
      expect(driver.statements, hasLength(2));
      expect(driver.statements.first, contains('COUNT('));
      expect(driver.statements.last, isNot(contains('COUNT(')));
    });
  }

  test('models: scopes, a counted relation and an eager load', () async {
    final (page, statements) = await run(
      () => Item.definition
          .query(db: db)
          .withCount(['parts'])
          .with_(['parts'])
          .orderBy('id')
          .paginate(perPage: 5),
    );
    // The items and their parts.
    expect(statements, ['rows', 'rows']);
    expect(page.total, 4);
    expect(page.items.map((item) => item['parts_count']), [2, 1, 0, 0]);
  });

  test('paginateJson() leaves the count out as well', () async {
    final (response, queries) = await db.captureQueries(
      () => items().paginateJson(columns: ['id'], perPage: 6),
    );
    expect(queries, hasLength(1));
    expect(await response.bodyText(), contains('"total":5'));
  });
}
