import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `chunkById` and `cursorPaginate` go on after the last row they gave. Over
/// a union that bound holds for the rows of every branch.
final class Item extends Model {
  static final ModelDefinition<Item> definition = ModelDefinition<Item>(
    table: 'items',
    factory: Item.new,
    guarded: [],
    timestamps: false,
    globalScopes: [(query) => query.where('hidden', 0)],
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
    await db.statement(
      'CREATE TABLE items (id INTEGER PRIMARY KEY, grade INTEGER, '
      'hidden INTEGER DEFAULT 0)',
    );
    await db.table('items').insert([
      for (var id = 1; id <= 7; id++) {'id': id, 'grade': id ~/ 3},
    ]);
  });
  tearDown(() => db.closeAll());

  /// 1, 4, 7 and 2, 3, 5, 6: each branch holds rows between the other's.
  QueryBuilder union() => db
      .table('items')
      .whereIn('id', [1, 4, 7])
      .union(db.table('items').whereIn('id', [2, 3, 5, 6]));

  Future<List<Object?>> walk(
    QueryBuilder query,
    int size, {
    String column = 'id',
  }) async {
    final seen = <Object?>[];
    await query.chunkById(size, (rows) {
      seen.addAll([for (final row in rows) row['id']]);
      return seen.length < 20;
    }, column: column);
    return seen;
  }

  Future<List<Object?>> pages(QueryBuilder query, int size) async {
    final seen = <Object?>[];
    Cursor? cursor;
    do {
      final page = await query.cursorPaginate(
        perPage: size,
        cursor: cursor,
        path: '/items',
      );
      seen.addAll([for (final row in page.items) row['id']]);
      cursor = page.nextCursor;
    } while (cursor != null && seen.length < 20);
    return seen;
  }

  for (final size in [1, 2, 3, 7, 10]) {
    test('chunkById($size) gives each row once, in order', () async {
      expect(await walk(union(), size), [1, 2, 3, 4, 5, 6, 7]);
      expect(await walk(union(), size, column: 'items.id'), [
        1, 2, 3, 4, 5, 6, 7, //
      ]);
    });

    test('cursorPaginate($size) does, up and down', () async {
      expect(await pages(union().orderBy('id'), size), [1, 2, 3, 4, 5, 6, 7]);
      expect(await pages(union().orderByDesc('id'), size), [
        7, 6, 5, 4, 3, 2, 1, //
      ]);
      expect(await pages(union().orderByDesc('grade').orderBy('id'), size), [
        6, 7, 3, 4, 5, 1, 2, //
      ]);
    });
  }

  test('back by the previous cursor', () async {
    final query = union().orderBy('id');
    final first = await query.cursorPaginate(perPage: 3, path: '/');
    final second = await query.cursorPaginate(
      perPage: 3,
      path: '/',
      cursor: first.nextCursor,
    );
    final back = await query.cursorPaginate(
      perPage: 3,
      path: '/',
      cursor: second.previousCursor,
    );
    expect([for (final row in second.items) row['id']], [4, 5, 6]);
    expect([for (final row in back.items) row['id']], [1, 2, 3]);
  });

  test('a row that two branches hold comes once, or twice with '
      'unionAll', () async {
    QueryBuilder low() => db.table('items').where('id', '<', 3);
    expect(await walk(low().union(low()), 1), [1, 2]);
    expect(await walk(low().unionAll(low()), 10), [1, 1, 2, 2]);
  });

  test('of a model too, whose scopes hold for its own branch', () async {
    await db.table('items').where('id', 4).update({'hidden': 1});
    ModelQuery<Item> query() {
      final query = Item.definition.query(db: db).where('id', '<', 5);
      query.builder.union(db.table('items').where('id', '>', 5));
      return query;
    }

    final seen = <Object?>[];
    await query().chunkById(2, (models) {
      seen.addAll([for (final model in models) model.key]);
      return seen.length < 20;
    });
    expect(seen, [1, 2, 3, 6, 7]);

    final page = await query()
        .orderBy('id')
        .cursorPaginate(
          perPage: 2,
          path: '/',
          cursor: Cursor({'id': 2}, pointsToNext: true),
        );
    expect([for (final model in page.items) model.key], [3, 6]);
  });
}
