import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A query runs as it was when it was called, and a subquery counts as it was
/// when it was given: what the caller does to a builder afterwards, for its
/// next query, is no part of either.
final class Item extends Model {
  static final ModelDefinition<Item> definition = ModelDefinition<Item>(
    table: 'items',
    factory: Item.new,
    guarded: [],
    timestamps: false,
  );

  @override
  ModelDefinition<Item> get modelDefinition => definition;
}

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
    for (final table in ['items', 'others']) {
      await db.statement(
        'CREATE TABLE $table (id INTEGER PRIMARY KEY, shop_id INTEGER, '
        'name TEXT UNIQUE)',
      );
    }
    await db.table('items').insert([
      for (var id = 1; id <= 6; id++)
        {'id': id, 'shop_id': id.isOdd ? 1 : 2, 'name': 'n$id'},
    ]);
  });
  tearDown(() => db.closeAll());

  /// The items of shop 1, in order: 1, 3, 5.
  QueryBuilder shop() =>
      db.table('items').where('shop_id', 1).orderBy('id').select(['id']);

  List<Object?> ids(Iterable<Object?> rows) => [
    for (final row in rows)
      row is Model ? row.key : (row! as Map<String, Object?>)['id'],
  ];

  /// What a caller may do to a builder it goes on with.
  void reuse(QueryBuilder query) => query
    ..orWhere('shop_id', 2)
    ..reorder('id', 'desc')
    ..limit(1)
    ..offset(1)
    ..from('others');

  /// A second query is asked where the rows do not have what `select()` named
  /// with a star.
  test('a column that the rows lack is read as called', () async {
    await db.table('others').insert([
      for (var id = 1; id <= 6; id++) {'id': id, 'shop_id': id, 'name': 'o$id'},
    ]);
    await db.statement('ALTER TABLE others ADD COLUMN mail TEXT');
    await db.statement("UPDATE others SET mail = 'm' || id");
    for (final (read, answer)
        in <(Future<Object?> Function(QueryBuilder), Object?)>[
          ((q) => q.pluck('mail'), ['m1', 'm3', 'm5']),
          ((q) => q.pluck('mail', 'items.id'), {1: 'm1', 3: 'm3', 5: 'm5'}),
          ((q) => q.value<String>('mail'), 'm1'),
        ]) {
      final query = db
          .table('items')
          .join('others', 'others.id', '=', 'items.id')
          .where('items.shop_id', 1)
          .orderBy('items.id')
          .select(['items.*']);
      final reading = read(query);
      query
        ..orWhere('items.shop_id', 2)
        ..reorder('items.id', 'desc')
        ..offset(1);
      expect(await reading, answer);
    }
  });

  group('a read runs as called:', () {
    final reads = <String, (Future<Object?> Function(QueryBuilder), Object?)>{
      'get': ((q) async => ids(await q.get()), [1, 3, 5]),
      'first': ((q) async => (await q.first())?['id'], 1),
      'value': ((q) => q.value<int>('id'), 1),
      'pluck': ((q) => q.pluck('id'), [1, 3, 5]),
      'exists': ((q) => q.exists(), true),
      'doesntExist': ((q) => q.doesntExist(), false),
      'count': ((q) => q.count(), 3),
      'max': ((q) => q.max('id'), 5),
      'paginate': (
        (q) async {
          final page = await q.paginate(page: 1, perPage: 2);
          return (ids(page.items), page.total);
        },
        ([1, 3], 3),
      ),
      'a later page': (
        (q) async {
          final page = await q.paginate(page: 2, perPage: 2);
          return (ids(page.items), page.total);
        },
        ([5], 3),
      ),
      'simplePaginate': (
        (q) async => ids((await q.simplePaginate(page: 1, perPage: 2)).items),
        [1, 3],
      ),
      'cursorPaginate': (
        (q) async {
          final page = await q.cursorPaginate(perPage: 2);
          return (ids(page.items), page.nextCursor?.values);
        },
        ([1, 3], {'id': 3}),
      ),
      'cursorPaginate from a cursor': (
        (q) async => ids(
          (await q.cursorPaginate(
            perPage: 2,
            cursor: Cursor({'id': 3}, pointsToNext: true),
          )).items,
        ),
        [5],
      ),
      'lazy': ((q) async => ids(await q.lazy(2).toList()), [1, 3, 5]),
      'streamJson': (
        (q) async => String.fromCharCodes(
          (await q.streamJson(chunk: 2).toList()).expand((b) => b),
        ),
        '[{"id":1},{"id":3},{"id":5}]',
      ),
      'chunk': (
        (q) async {
          final seen = <Object?>[];
          await q.chunk(2, (rows, _) => seen.addAll(ids(rows)));
          return seen;
        },
        [1, 3, 5],
      ),
      'chunkById': (
        (q) async {
          final seen = <Object?>[];
          await q.chunkById(2, (rows) => seen.addAll(ids(rows)));
          return seen;
        },
        [1, 3, 5],
      ),
    };
    for (final MapEntry(key: name, value: (read, expected)) in reads.entries) {
      test(name, () async {
        final query = shop();
        final pending = read(query);
        reuse(query);
        final result = await pending;
        switch ((result, expected)) {
          case (
            (final List<Object?> a, final b),
            (final List<Object?> x, final y),
          ):
            expect([a, b], [x, y]);
          default:
            expect(result, expected);
        }
      });
    }

    test('a stream, though it is listened to later', () async {
      final query = shop();
      final rows = query.lazy(2);
      final model = Item.definition.query(db: db).where('shop_id', 1);
      final models = model.lazy(2);
      reuse(query);
      model.orWhere('shop_id', 2);
      expect(ids(await rows.toList()), [1, 3, 5]);
      expect(ids(await models.toList()), [1, 3, 5]);
    });

    test('a walk, whatever its callback does to the builder', () async {
      final query = shop();
      final seen = <Object?>[];
      await query.chunk(1, (rows, _) {
        seen.addAll(ids(rows));
        query.orWhere('shop_id', 2);
        return true;
      });
      expect(seen, [1, 3, 5]);
    });

    // A caller that keeps the future and awaits it later, or gives it to
    // Future.wait, hears of the error there and nowhere before.
    test('one that cannot be written as SQL fails in its future', () async {
      final reads = <Future<Object?> Function()>[
        () => db.table('items').select(['']).get(),
        () => db.table('items').select(['']).getRows(),
        () => Item.definition.query(db: db).select(['']).get(),
        () => Item.definition.query(db: db).select(['']).first(),
      ];
      for (final read in reads) {
        late final Future<Object?> answer;
        expect(() => answer = read(), returnsNormally);
        await expectLater(answer, throwsArgumentError);
      }
    });
  });

  group('a write goes to the table it was called on:', () {
    final writes = <String, Future<Object?> Function(QueryBuilder)>{
      'insert': (q) => q.insert({'id': 7, 'name': 'new'}),
      'insertOrIgnore': (q) => q.insertOrIgnore({'id': 7, 'name': 'new'}),
      'insertGetId': (q) => q.insertGetId({'id': 7, 'name': 'new'}),
      'upsert': (q) => q.upsert({'id': 7, 'name': 'new'}, ['id']),
      'updateOrInsert': (q) => q.updateOrInsert({'id': 7}, {'name': 'new'}),
    };
    for (final MapEntry(key: name, value: write) in writes.entries) {
      test(name, () async {
        final query = db.table('items');
        final pending = write(query);
        query
          ..from('others')
          ..where('id', 1);
        await pending;
        expect(
          await db.table('items').where('id', 7).value<String>('name'),
          'new',
        );
        expect(await db.table('others').count(), 0);
      });

      test('$name, with the row as it was given', () async {
        final row = <String, Object?>{'id': 7, 'name': 'new'};
        final query = db.table('items');
        final pending = switch (name) {
          'insert' => query.insert(row),
          'insertOrIgnore' => query.insertOrIgnore([row]),
          'insertGetId' => query.insertGetId(row),
          'upsert' => query.upsert([row], ['id']),
          _ => query.updateOrInsert(row),
        };
        row['id'] = 8;
        await pending;
        expect(await db.table('items').where('name', 'new').pluck('id'), [7]);
      });
    }

    test('update, with the values as they were given, also when it is what '
        'opens the connection', () async {
      final dir = Directory.systemTemp.createTempSync('daravel_update');
      addTearDown(() => dir.deleteSync(recursive: true));
      DatabaseManager open() {
        final db = DatabaseManager(
          DatabaseConfig(
            defaultConnection: 'sqlite',
            connections: {
              'sqlite': ConnectionConfig(
                driver: 'sqlite',
                database: '${dir.path}/a.sqlite',
              ),
            },
          ),
        );
        addTearDown(db.closeAll);
        return db;
      }

      final first = open();
      await first.statement('CREATE TABLE items (id INTEGER, name TEXT)');
      await first.table('items').insert([
        {'id': 1, 'name': 'n1'},
        {'id': 2, 'name': 'n2'},
      ]);
      await first.closeAll();

      final db = open();
      for (final (id, name) in [(1, 'new'), (2, 'newer')]) {
        final values = <String, Object?>{'name': name};
        final query = db.table('items').where('id', id);
        final pending = query.update(values);
        query.where('id', 3 - id);
        values['name'] = 'later';
        expect(await pending, 1);
      }
      expect(await db.table('items').orderBy('id').pluck('name'), [
        'new',
        'newer',
      ]);
    });

    test('truncate', () async {
      await db.table('others').insert({'id': 1});
      final query = db.table('others');
      final pending = query.truncate();
      query.from('items');
      await pending;
      expect(await db.table('items').count(), 6);
      expect(await db.table('others').count(), 0);
    });

    test('firstOrCreate, createOrFirst, firstOrNew and updateOrCreate, with '
        'the attributes as they were given', () async {
      ModelQuery<Item> query() => Item.definition.query(db: db);
      final key = <String, Object?>{'name': 'n1'};
      final values = <String, Object?>{'shop_id': 9};
      final pending = [
        query().firstOrCreate(key, values),
        query().createOrFirst(key, values),
        query().firstOrNew(key, values),
        query().updateOrCreate(key, values),
      ];
      key['name'] = 'n2';
      values['shop_id'] = 8;
      expect(ids(await Future.wait(pending)), [1, 1, 1, 1]);
      expect(await db.table('items').orderBy('id').limit(2).pluck('shop_id'), [
        9,
        2,
      ]);
    });
  });

  group('a subquery counts as it was given:', () {
    QueryBuilder sub() => db.table('items').select(['id']).where('shop_id', 1);
    final uses = <String, QueryBuilder Function(QueryBuilder)>{
      'whereIn': (s) => db.table('items').whereIn('id', s),
      'whereExists': (s) => db
          .table('items as i')
          .select(['i.id'])
          .whereExists(s..whereColumn('items.id', '=', 'i.id')),
      'fromSub': (s) => db.table('items').fromSub(s, 's'),
      'joinSub': (s) => db
          .table('items')
          .select(['items.id'])
          .joinSub(s, 's', 's.id', '=', 'items.id'),
      'union': (s) => db.table('others').select(['id']).union(s),
      'inside a nested group': (s) =>
          db.table('items').where((QueryBuilder q) => q.whereIn('id', s)),
    };
    for (final MapEntry(key: name, value: use) in uses.entries) {
      test(name, () async {
        final inner = sub();
        final outer = use(inner);
        final copy = outer.clone();
        inner.orWhere('shop_id', 2);
        expect(ids(await copy.get()), unorderedEquals([1, 3, 5]));
        expect(ids(await outer.get()), unorderedEquals([1, 3, 5]));
      });
    }

    test('selectSub', () async {
      final inner = db.table('items').selectRaw('COUNT(*)').where('shop_id', 1);
      final outer = db.table('items').limit(1).selectSub(inner, 'n');
      inner.orWhere('shop_id', 2);
      expect((await outer.get()).single['n'], 3);
    });

    test('a nested group whose builder was kept', () async {
      late QueryBuilder kept;
      final outer = db.table('items').where((QueryBuilder q) {
        kept = q.where('shop_id', 1);
      });
      kept.orWhere('shop_id', 2);
      expect(await outer.count(), 3);
    });

    test('a delete through a copy', () async {
      final inner = sub();
      final copy = db.table('items').whereIn('id', inner).clone();
      inner.orWhere('shop_id', 2);
      expect(await copy.delete(), 3);
      expect(await db.table('items').orderBy('id').pluck('id'), [2, 4, 6]);
    });
  });
}
