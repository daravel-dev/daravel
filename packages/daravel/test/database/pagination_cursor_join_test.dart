import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

// A cursor holds the values of the ordered columns. Over a join a row may
// have another table's column under the same name: a cursor made of that
// leads back to the same page, and the walk does not end.

void main() => forEachDatabase(cursorJoinTests);

/// A cursor over a join holds the ordered column.
void cursorJoinTests(DatabaseOpener open) {
  late DatabaseManager db;

  setUp(() async {
    db = open();
    addTearDown(db.closeAll);
    final schema = await freshSchema(db, ['cj_posts', 'cj_authors']);
    addTearDown(() async {
      await schema.dropIfExists('cj_posts');
      await schema.dropIfExists('cj_authors');
    });
    await schema.create('cj_authors', (t) {
      t.integer('id').primary();
      t.string('name');
    });
    await schema.create('cj_posts', (t) {
      t.integer('id').primary();
      t.integer('author_id');
    });
    await db.table('cj_authors').insert({'id': 1, 'name': 'Ana'});
    await db.table('cj_posts').insert([
      {'id': 10, 'author_id': 1},
      {'id': 20, 'author_id': 1},
      {'id': 30, 'author_id': 1},
    ]);
  });

  QueryBuilder posts([List<Object> columns = const []]) {
    final query = db
        .table('cj_posts')
        .join('cj_authors', 'cj_authors.id', '=', 'cj_posts.author_id')
        .orderBy('cj_posts.id');
    return columns.isEmpty ? query : query.select(columns);
  }

  Future<int> walked(QueryBuilder query) async {
    var pages = 0;
    Cursor? cursor;
    do {
      final page = await query.cursorPaginate(perPage: 1, cursor: cursor);
      cursor = page.nextCursor;
      pages++;
    } while (cursor != null && pages < 9);
    return pages;
  }

  final another = {
    'its column alone': ['cj_authors.id', 'cj_authors.name'],
    'after all of the table': ['cj_posts.*', 'cj_authors.id'],
    'in raw SQL': [const RawExpression('cj_authors.name, cj_authors.id')],
    'before a function': [
      'cj_authors.id',
      const RawExpression('length(cj_authors.name)'),
    ],
  };
  for (final MapEntry(key: name, value: columns) in another.entries) {
    test("the id of another table is refused at once: $name", () async {
      await expectLater(
        posts(columns).cursorPaginate(perPage: 1),
        throwsA(
          isA<CursorOrderError>().having(
            (e) => e.message,
            'message',
            contains('[cj_posts.id]'),
          ),
        ),
      );
    });
  }

  test('where only the database knows whose id it is, the walk that stands '
      'still ends', () async {
    await expectLater(walked(posts()), throwsA(isA<CursorOrderError>()));
  });

  test('a raw entry that may have the name is left alone', () async {
    for (final sql in [
      'cj_posts.id + 0 as id',
      if (db.grammarFor().dialect == SqlDialect.postgres) ...[
        'cast(cj_posts.id as integer)',
        '(cj_posts.id)',
      ],
    ]) {
      final query = posts(['cj_authors.id', RawExpression(sql)]);
      expect(await walked(query), 3, reason: sql);
    }
  });

  test('a column that the join holds equal stands for the other', () async {
    final query = db
        .table('cj_authors')
        .join('cj_posts', 'cj_posts.id', '=', 'cj_authors.id')
        .select(['cj_authors.id'])
        .orderBy('cj_posts.id');
    await db.table('cj_authors').insert([
      {'id': 10, 'name': 'Bo'},
      {'id': 20, 'name': 'Cy'},
    ]);
    expect(await walked(query), 2);
  });

  group('a table without that column', () {
    QueryBuilder titles(List<Object> columns) => db
        .table('cj_titles')
        .join('cj_posts', 'cj_posts.author_id', '=', 'cj_titles.code')
        .select(columns);

    setUp(() async {
      final schema = await freshSchema(db, ['cj_titles']);
      addTearDown(() => schema.dropIfExists('cj_titles'));
      await schema.create('cj_titles', (t) => t.integer('code').primary());
      await db.table('cj_titles').insert({'code': 1});
    });

    test('leaves its bare name to the one that has it', () async {
      for (final columns in <List<Object>>[
        ['id'],
        ['code', const RawExpression('id')],
        [const RawExpression('id AS id, code')],
      ]) {
        expect(await walked(titles(columns).orderBy('cj_posts.id')), 3);
        final done = <Object?>[];
        await titles(columns).chunkById(1, (rows) {
          done.addAll(rows.map((row) => row['id']));
          return true;
        }, column: 'cj_posts.id');
        expect(done, [10, 20, 30]);
      }
    });
  });

  test('a walk that goes in a circle over text ends', () async {
    final schema = await freshSchema(db, ['cj_words', 'cj_names']);
    addTearDown(() async {
      await schema.dropIfExists('cj_words');
      await schema.dropIfExists('cj_names');
    });
    await schema.create('cj_words', (t) => t.string('id').primary());
    await schema.create('cj_names', (t) {
      t.string('id').primary();
      t.string('word');
    });
    const ids = {'10': '15', '20': '05', '30': '01'};
    for (final MapEntry(key: word, value: name) in ids.entries) {
      await db.table('cj_words').insert({'id': word});
      await db.table('cj_names').insert({'id': name, 'word': word});
    }
    var chunks = 0;
    await expectLater(
      db
          .table('cj_words')
          .join('cj_names', 'cj_names.word', '=', 'cj_words.id')
          .chunkById(1, (rows) => ++chunks < 40, column: 'cj_words.id'),
      throwsStateError,
    );
    expect(chunks, lessThan(9));
  });

  test('a cursor that goes back in numbers is refused', () async {
    await db.table('cj_authors').insert({'id': 5, 'name': 'Bo'});
    await db.table('cj_posts').where('id', 10).update({'author_id': 5});
    // Of the post 10 the author 5, of the post 20 the author 1.
    final first = await posts().cursorPaginate(perPage: 1);
    expect(first.nextCursor!.values, {'cj_posts.id': 5});
    await expectLater(walked(posts()), throwsA(isA<CursorOrderError>()));
    final by = Cursor(const {'cj_posts.id': 20});
    await expectLater(
      posts().cursorPaginate(perPage: 1, cursor: by),
      throwsA(isA<CursorOrderError>()),
    );
  });

  group('over two columns', () {
    setUp(() async {
      final schema = await freshSchema(db, ['cj_tags']);
      addTearDown(() => schema.dropIfExists('cj_tags'));
      await schema.create('cj_tags', (t) {
        t.integer('id').primary();
        t.integer('post');
      });
      await db.table('cj_tags').insert([
        {'id': 15, 'post': 10},
        {'id': 5, 'post': 20},
      ]);
    });

    QueryBuilder tagged(String direction) => db
        .table('cj_posts')
        .join('cj_tags', 'cj_tags.post', '=', 'cj_posts.id')
        .orderBy('cj_posts.author_id')
        .orderBy('cj_posts.id', direction);

    test('a circle in the second is refused', () async {
      // Of the post 10 the tag 15, of the post 20 the tag 5.
      await expectLater(
        walked(tagged('asc')),
        throwsA(isA<CursorOrderError>()),
      );
      final by = Cursor(const {
        'cj_posts.author_id': 1,
        'cj_posts.id': 12,
      }, pointsToNext: false);
      await expectLater(
        tagged('asc').cursorPaginate(perPage: 1, cursor: by),
        throwsA(isA<CursorOrderError>()),
      );
    });

    test('and one that goes on in the first is not', () async {
      await db.table('cj_authors').insert({'id': 2, 'name': 'Bo'});
      await db.table('cj_posts').where('id', 10).update({'author_id': 2});
      for (final direction in ['asc', 'desc']) {
        final query = tagged(direction).select(['cj_posts.*', 'cj_tags.post']);
        expect(await walked(query), 2, reason: direction);
        final second = await query.cursorPaginate(
          perPage: 1,
          cursor: (await query.cursorPaginate(perPage: 1)).nextCursor,
        );
        final back = await query.cursorPaginate(
          perPage: 1,
          cursor: second.previousCursor,
        );
        expect(back.items.single['id'], 20, reason: direction);
      }
    });
  });

  group('chunkById() over a join', () {
    Future<List<Object?>> worked(
      QueryBuilder query, {
      int size = 1,
      String column = 'cj_posts.id',
      String? alias,
    }) async {
      final done = <Object?>[];
      await query.chunkById(
        size,
        (rows) {
          done.addAll(rows.map((row) => row['post'] ?? row['id']));
          return done.length < 9;
        },
        column: column,
        alias: alias,
      );
      return done;
    }

    test('refuses the id of another table before any work', () async {
      for (final columns in another.values) {
        final done = <Object?>[];
        await expectLater(
          posts(columns).chunkById(1, done.addAll, column: 'cj_posts.id'),
          throwsA(isA<CursorOrderError>()),
        );
        expect(done, isEmpty);
      }
    });

    test('nor twice under an alias of another column', () async {
      for (final query in [
        posts(['cj_authors.id']),
        // Without a join, too.
        db.table('cj_posts').select(['cj_posts.author_id as id']),
      ]) {
        final done = <Object?>[];
        await expectLater(
          query.chunkById(
            1,
            (rows) => (done..addAll(rows)).length < 9,
            column: 'cj_posts.id',
            alias: 'id',
          ),
          throwsStateError,
        );
        expect(done, hasLength(1));
      }
    });

    test('does no chunk twice where only the database knows', () async {
      final done = <Object?>[];
      await expectLater(
        db
            .table('cj_posts')
            .join('cj_authors', 'cj_authors.id', '=', 'cj_posts.author_id')
            .chunkById(1, (rows) {
              done.addAll(rows);
              return done.length < 9;
            }, column: 'cj_posts.id'),
        throwsStateError,
      );
      expect(done, hasLength(1));
    });

    test('goes on by its own column, or by the alias it is told', () async {
      expect(await worked(posts(['cj_posts.id'])), [10, 20, 30]);
      expect(
        await worked(
          posts(['cj_authors.id', 'cj_posts.id as post']),
          alias: 'post',
        ),
        [10, 20, 30],
      );
    });
  });

  final own = {
    'its own column': ['cj_posts.id', 'cj_authors.name'],
    'its own after the other': ['cj_authors.id', 'cj_posts.id'],
    'all of the table after the other': ['cj_authors.id', 'cj_posts.*'],
    'the other under an alias': ['cj_posts.*', 'cj_authors.id as author'],
    'its own under its name': ['cj_authors.id as a', 'cj_posts.id as id'],
    'an expression of that name': [
      'cj_authors.name',
      const RawExpression('cj_posts.id + 0 AS id'),
    ],
  };
  for (final MapEntry(key: name, value: columns) in own.entries) {
    test('$name is followed to the end', () async {
      expect(await walked(posts(columns)), 3);
    });
  }
}
