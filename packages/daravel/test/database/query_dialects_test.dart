import 'dart:convert';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

final class _Post extends Model {
  static final ModelDefinition<_Post> definition = ModelDefinition<_Post>(
    table: 'qd_posts',
    factory: _Post.new,
    guarded: [],
  );
  @override
  ModelDefinition<_Post> get modelDefinition => _Post.definition;
}

/// What the grammar of one database has to write in its own way for a query
/// to mean the same on each. Also run on MySQL and MariaDB
/// (`daravel_mysql/test/orm_matrix_test.dart`).
void queryDialectTests(DatabaseOpener open) {
  late DatabaseManager db;

  setUp(() async {
    db = open();
    addTearDown(db.closeAll);
    final schema = await freshSchema(db, ['qd_posts']);
    addTearDown(() => schema.dropIfExists('qd_posts'));
    await schema.create('qd_posts', (t) {
      t.id();
      t.string('title');
      t.string('note').nullable();
      t.integer('votes').defaultTo(0);
      t.json('meta').nullable();
      t.timestamps();
    });
    await db.table('qd_posts').insert([
      for (var i = 1; i <= 12; i++)
        {
          'title': 'p$i',
          'votes': i * 10,
          'meta': jsonEncode({
            'on': i.isEven,
            'tags': ['t$i', 'x'],
          }),
        },
    ]);
  });

  QueryBuilder posts() => db.table('qd_posts');
  Future<Object?> ids(QueryBuilder query) => query.orderBy('id').pluck('id');

  group('an update that names a column with its table', () {
    Future<Map<String, Object?>> post(int id) async {
      final row = (await posts().where('id', id).first())!;
      final meta = row['meta'];
      return {...row, 'meta': meta is String ? jsonDecode(meta) : meta};
    }

    test('writes the column', () async {
      expect(
        await posts().where('qd_posts.id', 1).update({
          'qd_posts.title': 'a',
          'qd_posts.meta->on': 'yes',
        }),
        1,
      );
      final row = await post(1);
      expect(row['title'], 'a');
      expect(row['meta'], {
        'on': 'yes',
        'tags': ['t1', 'x'],
      });
      // The same statement again, whose text is kept.
      await posts().where('id', 2).update({'qd_posts.title': 'b'});
      await posts().where('id', 3).update({'qd_posts.title': 'c'});
      expect((await post(2))['title'], 'b');
      expect((await post(3))['title'], 'c');
    });

    test('or with its alias', () async {
      await db.table('qd_posts as p').where('p.id', 1).update({
        'p.title': 'a',
        'note': 'n',
      });
      expect((await post(1))['title'], 'a');
      await posts().where('id', 1).increment('qd_posts.votes', 5);
      expect((await post(1))['votes'], 15);
    });

    test('of a model too, its updated_at once', () async {
      final query = _Post.definition.query(db: db).where('id', 1);
      await query.update({
        'qd_posts.title': 'a',
        'qd_posts.updated_at': '2020-01-02 03:04:05',
      });
      await query.increment('qd_posts.votes', 1, {
        'qd_posts.updated_at': '2021-01-02 03:04:05',
        'qd_posts.note': 'n',
      });
      final row = await post(1);
      expect([row['title'], row['votes'], row['note']], ['a', 11, 'n']);
      expect('${row['updated_at']}', startsWith('2021-01-02'));
    });

    test('of another table fails, with nothing written', () async {
      await expectLater(
        posts().where('id', 1).update({'users.title': 'a'}),
        throwsA(isA<QueryException>()),
      );
      expect((await post(1))['title'], 'p1');
    });
  });

  group('LIKE on a column that is no text compares its text', () {
    test('in a where', () async {
      expect(await ids(posts().where('id', 'like', '1%')), [1, 10, 11, 12]);
      expect(
        await ids(posts().where('qd_posts.votes', 'not like', '%0')),
        <Object?>[],
      );
      expect(await ids(posts().whereAny(['id', 'votes'], 'like', '12%')), [12]);
    });

    test('in a whereLike, with case and without', () async {
      for (final caseSensitive in [false, true]) {
        expect(
          await ids(
            posts().whereLike('id', '1_', caseSensitive: caseSensitive),
          ),
          [10, 11, 12],
        );
        expect(
          await ids(
            posts().whereNotLike('votes', '1%', caseSensitive: caseSensitive),
          ),
          [2, 3, 4, 5, 6, 7, 8, 9],
        );
      }
    });

    test('in a join', () async {
      expect(
        await db
            .table('qd_posts')
            .join(
              'qd_posts as other',
              (JoinBuilder join) => join
                  .on('other.id', '=', 'qd_posts.id')
                  .where('other.votes', 'like', '3%'),
            )
            .pluck('qd_posts.title'),
        ['p3'],
      );
    });

    test('and leaves what is text, at a JSON path too', () async {
      expect(await ids(posts().where('title', 'like', 'p1%')), [1, 10, 11, 12]);
      // An index into an array is a number, which a cast would take.
      expect(await ids(posts().where('meta->tags[0]', 'like', 't1_')), [
        10,
        11,
        12,
      ]);
      expect(await ids(posts().whereLike('meta->tags[0]', 'T1_')), [
        10,
        11,
        12,
      ]);
    });
  });

  test('an offset without a limit skips rows', () async {
    expect(await ids(posts().offset(9)), [10, 11, 12]);
    expect(await posts().orderBy('id').offset(11).exists(), true);
    expect(await posts().orderBy('id').offset(12).exists(), false);
    final both = posts()
        .select(['id'])
        .where('id', '<', 4)
        .union(posts().select(['id']).where('id', '>', 10))
        .orderBy('id')
        .offset(3);
    expect([for (final row in await both.get()) row['id']], [11, 12]);
  });

  group("'<=>' is equal, or both null:", () {
    setUp(() async {
      await posts().where('id', '<', 3).update({'note': 'p1'});
      await posts().where('id', '>', 4).delete();
    });

    test('a column and a value', () async {
      expect(await ids(posts().where('note', '<=>', null)), [3, 4]);
      expect(await ids(posts().where('note', '<=>', 'p1')), [1, 2]);
      expect(await ids(posts().where('id', 1).orWhere('note', '<=>', null)), [
        1,
        3,
        4,
      ]);
    });

    test('two columns, also in a join', () async {
      expect(await ids(posts().whereColumn('note', '<=>', 'title')), [1]);
      expect(
        await db
            .table('qd_posts')
            .join(
              'qd_posts as other',
              (JoinBuilder join) => join
                  .on('other.note', '<=>', 'qd_posts.note')
                  .where('other.note', '<=>', null),
            )
            .where('other.id', 3)
            .orderBy('qd_posts.id')
            .pluck('qd_posts.title'),
        ['p3', 'p4'],
      );
    });

    test('a group and a length', () async {
      expect(
        await posts()
            .select(['note'])
            .groupBy(['note'])
            .having('note', '<=>', null)
            .pluck('note'),
        [null],
      );
      expect(await ids(posts().whereJsonLength('meta->tags', '<=>', 2)), [
        1,
        2,
        3,
        4,
      ]);
    });
  });

  test('a raw JSON path compared with a bool', () async {
    final on = db.raw(switch (db.dialectOf(null)) {
      SqlDialect.postgres => "(meta->>'on')::boolean",
      _ => r"json_extract(meta, '$.on')",
    });
    expect(await ids(posts().where(on, true)), [2, 4, 6, 8, 10, 12]);
    expect(await ids(posts().where(on, false).where('id', '<', 6)), [1, 3, 5]);
    expect(await ids(posts().where(on, '<>', true).where('id', '<', 4)), [
      1,
      3,
    ]);
    // Any other condition compared with one is as before.
    expect(await ids(posts().where(db.raw('(id > 10)'), true)), [11, 12]);
  });
}

void main() => forEachDatabase(queryDialectTests);
