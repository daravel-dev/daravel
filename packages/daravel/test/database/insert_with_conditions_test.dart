import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// An insert or upsert writes the rows it is given; a condition of the query
/// has no say in which. A builder that holds one refuses, and says what to
/// do. The scopes of a model are not on its builder and never refuse.
final class Item extends Model {
  static final ModelDefinition<Item> definition = ModelDefinition<Item>(
    table: 'items',
    factory: Item.new,
    guarded: [],
    timestamps: false,
    softDeletes: true,
    globalScopes: [(query) => query.where('shop_id', 1)],
    namedGlobalScopes: {'named': (query) => query.whereNotNull('name')},
    relations: {
      'parts': () => HasMany<Item>(() => definition, foreignKey: 'parent_id'),
    },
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
      'CREATE TABLE items (id INTEGER PRIMARY KEY, shop_id INTEGER, '
      'parent_id INTEGER, name TEXT, deleted_at TEXT)',
    );
    await db.table('items').insert({'id': 7, 'shop_id': 2, 'name': 'old'});
  });
  tearDown(() => db.closeAll());

  Future<Object?> rows() => db.table('items').orderBy('id').get();

  final writes = <String, Future<Object?> Function(QueryBuilder)>{
    'insert': (q) => q.insert({'id': 8, 'name': 'new'}),
    'insertOrIgnore': (q) => q.insertOrIgnore([
      {'id': 8, 'name': 'new'},
    ]),
    'insertGetId': (q) => q.insertGetId({'name': 'new'}),
    'upsert': (q) => q.upsert({'id': 7, 'name': 'new'}, ['id']),
  };

  final conditions = <String, QueryBuilder Function(QueryBuilder)>{
    'where': (q) => q.where('shop_id', 1),
    'join': (q) => q.join('items as o', 'o.id', '=', 'items.id'),
    'having': (q) => q.having('id', '>', 1),
    'limit': (q) => q.limit(1),
    'offset': (q) => q.offset(1),
    'union': (q) => q.union(db.table('items')),
    'fromSub': (q) => q.fromSub(db.table('items'), 'items'),
  };

  for (final MapEntry(key: write, value: run) in writes.entries) {
    for (final MapEntry(key: name, value: add) in conditions.entries) {
      test('$write on a query with $name refuses and writes nothing', () async {
        final before = await rows();
        await expectLater(
          run(add(db.table('items'))),
          throwsA(
            isA<UnsupportedError>().having(
              (e) => e.message,
              'message',
              allOf(
                startsWith('$write() '),
                contains('$name '),
                contains('Put the value into the row, or use update()'),
              ),
            ),
          ),
        );
        expect(await rows(), before);
      });
    }

    test('$write takes no notice of what limits no rows', () async {
      await run(
        db.table('items').select(['id']).orderBy('id').distinct().groupBy([
          'id',
        ]).lockForUpdate(),
      );
      expect(await db.table('items').where('name', 'new').count(), 1);
    });

    test('$write through a model with scopes writes', () async {
      await run(Item.definition.query(db: db).builder);
      expect(await db.table('items').where('name', 'new').count(), 1);
    });
  }

  test('a model with scopes is created, also after a condition', () async {
    Item.definition.query(db: db);
    await Item.definition.query(db: db).create({'id': 1, 'shop_id': 1});
    await Item.definition.query(db: db).where('shop_id', 1).create({'id': 2});
    await Item.definition
        .query(db: db)
        .where('shop_id', 1)
        .firstOrCreate({'id': 3}, {'shop_id': 1});
    await (Item()..attachDatabase(db)).forceFill({'id': 4}).save();
    expect(await db.table('items').orderBy('id').pluck('id'), [1, 2, 3, 4, 7]);
  });

  test('updateOrInsert with a condition looks by it and inserts', () async {
    final shop = db.table('items').where('shop_id', 1);
    await shop.updateOrInsert({'name': 'x'}, {'shop_id': 1, 'parent_id': 5});
    await shop.updateOrInsert({'name': 'x'}, {'parent_id': 6});
    expect(await db.table('items').where('name', 'x').pluck('parent_id'), [6]);
  });

  test('the builder of a relation refuses: it holds the parent key', () async {
    final item = Item()
      ..attachDatabase(db)
      ..setAttr('id', 7);
    await expectLater(
      item.relatedQuery<Item>('parts').builder.insert({'id': 8}),
      throwsUnsupportedError,
    );
    expect(await db.table('items').count(), 1);
  });
}
