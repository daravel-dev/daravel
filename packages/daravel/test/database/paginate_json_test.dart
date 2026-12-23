import 'dart:convert';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/column_rows.dart';
import 'package:test/test.dart';

void main() {
  late DatabaseManager db;

  setUp(() async {
    db = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'sqlite',
        connections: {
          'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        },
      ),
    );
    await db.statement(
      'CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT, price REAL, '
      'secret TEXT, payload BLOB)',
    );
    await db.statement("""INSERT INTO items VALUES
      (1, 'é🚗', 1.25, 'private', X'00ff'),
      (2, NULL, -1, 'private', NULL),
      (3, 'quote " and newline
', 0, 'private', X'0102')""");
  });
  tearDown(() => db.closeAll());

  Future<void> compare(
    QueryBuilder builder,
    List<String> columns, {
    int page = 1,
    int perPage = 10,
  }) async {
    const path = '/café';
    const query = {'search': 'a & b'};
    final expected = await builder
        .clone()
        .select(columns)
        .paginate(
          page: page,
          perPage: perPage,
          path: path,
          query: query,
          pageName: 'p',
        );
    final response = await builder.paginateJson(
      columns: columns,
      page: page,
      perPage: perPage,
      path: path,
      query: query,
      pageName: 'p',
    );
    expect(response.status, 200);
    expect(response.headers.contentType, 'application/json');
    final bytes = await response.bodyBytes();
    expect(bytes, utf8.encode(Response.encodeJson(expected.toJson())));
    expect(utf8.decode(bytes), isNot(contains('private')));
  }

  test('matches projected pages and links, including empty pages', () async {
    final builder = db.table('items').select(['secret']).orderBy('id');
    final sql = builder.toSql();
    const columns = ['payload', 'items.name', 'id', 'price'];
    await compare(builder, columns);
    await compare(builder, columns, page: 2, perPage: 1);
    await compare(builder, columns, page: 999);
    await compare(builder, columns, page: -1, perPage: 0);
    expect(builder.toSql(), sql);
    await compare(builder.where('id', '>', 100), columns);
  });

  test('snapshots projection and query before awaiting the count', () async {
    final columns = ['id'];
    final builder = db.table('items').orderBy('id');
    final response = builder.paginateJson(columns: columns);
    columns[0] = 'secret';
    builder.where('id', '>', 100);
    final body = await (await response).bodyText();
    expect(body, contains('"data":[{"id":1},{"id":2},{"id":3}]'));
    expect(body, isNot(contains('private')));
  });

  test(
    'no implicit wildcard, expression or independent union projection',
    () async {
      final events = <QueryExecuted>[];
      db.listen(events.add);
      for (final columns in const <List<String>>[
        [],
        ['*'],
        ['items.*'],
        ['id as name'],
        ['name,secret'],
        ['1'],
      ]) {
        await expectLater(
          db.table('items').paginateJson(columns: columns),
          throwsArgumentError,
        );
      }
      await expectLater(
        db
            .table('items')
            .unionAll(db.table('items').select(['secret']))
            .paginateJson(columns: ['name']),
        throwsStateError,
      );
      expect(events, isEmpty);
    },
  );

  test(
    'duplicate labels keep normal last-value and key order semantics',
    () async {
      await compare(
        db
            .table('items as a')
            .join('items as b', 'a.id', '<', 'b.id')
            .orderBy('a.id')
            .orderBy('b.id'),
        ['a.id', 'a.name', 'b.id'],
      );
    },
  );

  test(
    'listeners see data and count with bindings, and errors are guarded',
    () async {
      final events = <QueryExecuted>[];
      db.listen(events.add);
      await db
          .table('items')
          .where('id', '>', 1)
          .paginateJson(columns: ['name'], perPage: 2);
      expect(events, hasLength(2));
      expect(events.first.sql, contains('SELECT "name"'));
      expect(events.first.bindings, [1, 2]);
      expect(events.last.sql, contains('COUNT('));
      expect(events.last.bindings, [1]);
      await expectLater(
        db.table('items').paginateJson(columns: ['items.missing']),
        throwsA(isA<QueryException>()),
      );
    },
  );

  test('the positional result is confined to the JSON path', () async {
    db.listen((_) {});
    final executor = await db.executor();
    const sql = 'SELECT name FROM items';
    final cells = await ColumnSelect.run(executor, sql, []);
    expect(cells, isA<ColumnRows>());
    final rows = await executor.select(sql);
    expect(rows, isNot(isA<ColumnRows>()));
    expect(cells, rows);
    rows.first['name'] = 'changed';
    expect(cells.first['name'], 'é🚗');
  });

  test(
    'transaction fallback reads uncommitted writes and respects rollback',
    () async {
      await expectLater(
        db.transaction(() async {
          await db.table('items').insert({'id': 4, 'name': 'pending'});
          final builder = db.table('items').where('id', 4);
          await compare(builder, ['name']);
          final page = await builder.paginateJson(columns: ['name']);
          expect(await page.bodyText(), contains('pending'));
          throw StateError('rollback');
        }),
        throwsStateError,
      );
      expect(await db.table('items').count(), 3);
    },
  );

  test('seeded mixed rows match the regular serializer', () async {
    final random = Random(750);
    const words = ['a"b', 'café', '東京', '🚗', '\r\n', '\\', '\u0001', ''];
    await db.table('items').insert([
      for (var n = 0; n < 200; n++)
        {
          'name': words[random.nextInt(words.length)] * random.nextInt(30),
          'price': random.nextDouble() * 1000,
          'secret': 'private',
        },
    ]);
    for (var i = 0; i < 12; i++) {
      final columns = ['id', 'name', 'price', 'payload']..shuffle(random);
      await compare(
        db.table('items').orderBy('id'),
        columns,
        page: i + 1,
        perPage: 19,
      );
    }
  });
}
