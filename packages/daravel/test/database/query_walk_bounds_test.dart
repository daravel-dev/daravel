import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

// A walk (chunk, chunkById, lazy, cursorPaginate) reads the rows of its
// query: the limit and the offset the caller gave are those of the whole
// walk, and a size that cannot end it is refused before anything is read.

void main() => forEachDatabase(walkBoundTests);

/// The walks over the rows of a query keep to its bounds.
void walkBoundTests(DatabaseOpener open) {
  late DatabaseManager db;

  setUp(() async {
    db = open();
    addTearDown(db.closeAll);
    final schema = await freshSchema(db, ['wb_jobs']);
    addTearDown(() => schema.dropIfExists('wb_jobs'));
    await schema.create('wb_jobs', (t) {
      t.integer('id').primary();
    });
    await db.table('wb_jobs').insert([
      for (var id = 1; id <= 7; id++) {'id': id},
    ]);
  });

  QueryBuilder jobs() => db.table('wb_jobs').orderBy('id');

  Future<List<Object?>> chunked(QueryBuilder query, int size) async {
    final seen = <Object?>[];
    await query.chunk(size, (rows, page) {
      seen.addAll(rows.map((row) => row['id']));
      return seen.length < 50;
    });
    return seen;
  }

  Future<List<Object?>> chunkedById(QueryBuilder query, int size) async {
    final seen = <Object?>[];
    await query.chunkById(size, (rows) {
      seen.addAll(rows.map((row) => row['id']));
      return seen.length < 50;
    });
    return seen;
  }

  Future<List<Object?>> lazily(QueryBuilder query, int size) =>
      query.lazy(size).map((row) => row['id']).take(50).toList();

  final walks = {'chunk': chunked, 'chunkById': chunkedById, 'lazy': lazily};

  for (final MapEntry(key: name, value: walk) in walks.entries) {
    group('$name()', () {
      test('keeps to the limit and the offset of its query', () async {
        for (final size in [1, 2, 3, 100]) {
          expect(await walk(jobs().offset(2).limit(2), size), [3, 4]);
          expect(await walk(jobs().limit(5), size), [1, 2, 3, 4, 5]);
          expect(await walk(jobs().offset(1), size), [2, 3, 4, 5, 6, 7]);
          expect(await walk(jobs().limit(0), size), isEmpty);
          expect(await walk(jobs().limit(100), size), hasLength(7));
          expect(await walk(jobs().offset(9), size), isEmpty);
          expect(await walk(jobs(), size), [1, 2, 3, 4, 5, 6, 7]);
        }
      });

      test('keeps to those of a union', () async {
        final both = db
            .table('wb_jobs')
            .where('id', '<', 3)
            .union(db.table('wb_jobs').where('id', '>', 4))
            .orderBy('id');
        expect(await walk(both.clone().offset(1).limit(3), 2), [2, 5, 6]);
        expect(await walk(both, 2), [1, 2, 5, 6, 7]);
      });

      test('reads no page beyond its limit', () async {
        final read = <String>[];
        db.listen((query) => read.add(query.sql));
        expect(await walk(jobs().limit(4), 2), [1, 2, 3, 4]);
        expect(read, hasLength(2));
      });

      test('refuses a size below 1 before it reads', () async {
        final read = <String>[];
        db.listen((query) => read.add(query.sql));
        for (final size in [0, -1]) {
          await expectLater(
            () async => walk(jobs(), size),
            throwsA(isA<ArgumentError>().having((e) => e.name, 'name', 'size')),
          );
        }
        expect(read, isEmpty);
      });
    });
  }

  test('cursorPaginate() skips the offset of its query once', () async {
    final query = jobs().offset(1);
    final seen = <Object?>[];
    Cursor? cursor;
    for (var page = 0; page < 9; page++) {
      final rows = await query.cursorPaginate(perPage: 2, cursor: cursor);
      seen.addAll(rows.items.map((row) => row['id']));
      cursor = rows.nextCursor;
      if (cursor == null) {
        break;
      }
    }
    expect(seen, [2, 3, 4, 5, 6, 7]);
  });

  test('the page before a cursor holds the rows right before it', () async {
    final query = jobs().offset(1);
    final first = await query.cursorPaginate(perPage: 2);
    final second = await query.cursorPaginate(
      perPage: 2,
      cursor: first.nextCursor,
    );
    final back = await query.cursorPaginate(
      perPage: 2,
      cursor: second.previousCursor,
    );
    expect(back.items.map((row) => row['id']), [2, 3]);
    // The row that the offset passes over is no page before it.
    expect(back.previousCursor, isNull);
    expect(back.nextCursor?.values, {'id': 3});
  });

  test('a page before a cursor holds no row that the offset skips', () async {
    final page = await jobs()
        .offset(2)
        .cursorPaginate(
          perPage: 3,
          cursor: Cursor(const {'id': 5}, pointsToNext: false),
        );
    expect(page.items.map((row) => row['id']), [3, 4]);
    expect(page.previousCursor, isNull);
    final full = await jobs().cursorPaginate(
      perPage: 3,
      cursor: Cursor(const {'id': 5}, pointsToNext: false),
    );
    expect(full.items.map((row) => row['id']), [2, 3, 4]);
    expect(full.previousCursor?.values, {'id': 2});
  });

  test('nor one when all before the cursor are skipped', () async {
    for (final (offset, before, size) in [
      (10, 5, 3), // past the last row
      (10, 8, 3), // and with a full page
      (2, 3, 3), // the first row of the query itself
      (3, 2, 3), // a row before it
      (5, 5, 2), // a full page of such rows
    ]) {
      final page = await jobs()
          .offset(offset)
          .cursorPaginate(
            perPage: size,
            cursor: Cursor({'id': before}, pointsToNext: false),
          );
      final reason = 'offset $offset, before $before, $size a page';
      expect(page.items, isEmpty, reason: reason);
      expect(page.previousCursor, isNull, reason: reason);
      expect(page.nextCursor, isNull, reason: reason);
    }
  });

  test('going back over full pages ends at the first row', () async {
    final seen = <Object?>[];
    Cursor? cursor = Cursor(const {'id': 7}, pointsToNext: false);
    while (cursor != null && seen.length < 9) {
      final page = await jobs()
          .offset(2)
          .cursorPaginate(perPage: 1, cursor: cursor);
      seen.addAll(page.items.map((row) => row['id']));
      cursor = page.previousCursor;
    }
    expect(seen, [6, 5, 4, 3]);
  });

  test('only a full page going back asks where the query begins', () async {
    var asked = 0;
    db.listen((query) => asked += query.sql.contains('wb_jobs') ? 1 : 0);
    for (final (offset, before, queries) in [
      (0, 5, 1),
      (2, 1, 1),
      (2, 4, 1),
      (2, 5, 2),
    ]) {
      asked = 0;
      await jobs()
          .offset(offset)
          .cursorPaginate(
            perPage: 3,
            cursor: Cursor({'id': before}, pointsToNext: false),
          );
      expect(asked, queries, reason: 'offset $offset, before $before');
    }
  });
}
