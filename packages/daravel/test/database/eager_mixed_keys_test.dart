import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

base class _Row extends Model {
  _Row(this.modelDefinition);

  @override
  final ModelDefinition<Model> modelDefinition;
}

final class _Shop extends _Row {
  _Shop() : super(d);

  static final ModelDefinition<_Shop> d = ModelDefinition<_Shop>(
    table: 'kind_shops',
    factory: _Shop.new,
    guarded: [],
    timestamps: false,
    relations: {
      'orders': () => HasMany<_Order>(
        () => _Order.d,
        foreignKey: 'shop_id',
        localKey: 'code',
      ),
      'tagged': () => BelongsToMany<_Order>(
        () => _Order.d,
        pivotTable: 'kind_pivot',
        foreignPivotKey: 'shop_id',
        relatedPivotKey: 'order_id',
        parentKey: 'code',
      ),
    },
  );
}

final class _Order extends _Row {
  _Order() : super(d);

  static final ModelDefinition<_Order> d = ModelDefinition<_Order>(
    table: 'kind_orders',
    factory: _Order.new,
    guarded: [],
    timestamps: false,
    relations: {
      'shop': () => BelongsTo<_Shop>(
        () => _Shop.d,
        foreignKey: 'shop_id',
        ownerKey: 'code',
      ),
    },
  );
}

/// Eager loads whose keys are of different kinds on the two sides, or in
/// one batch: what a server does with the `IN` list, and with a `DECIMAL`,
/// which PostgreSQL and MySQL give as text.
void eagerKeyKindTests(DatabaseOpener open) {
  late DatabaseManager db;

  Future<void> drop() async {
    for (final table in ['kind_shops', 'kind_orders', 'kind_pivot']) {
      await db.statement('DROP TABLE IF EXISTS $table');
    }
  }

  Future<void> tables(String code, String foreign) async {
    await drop();
    await db.statement(
      'CREATE TABLE kind_shops (id INTEGER PRIMARY KEY, code $code)',
    );
    await db.statement(
      'CREATE TABLE kind_orders (id INTEGER PRIMARY KEY, shop_id $foreign)',
    );
    await db.statement(
      'CREATE TABLE kind_pivot (shop_id $foreign, order_id INTEGER)',
    );
    await db.statement("INSERT INTO kind_shops VALUES (1, '1'), (2, '2')");
    await db.statement(
      "INSERT INTO kind_orders VALUES (11, '1'), (12, '2'), (13, '2')",
    );
    await db.statement("INSERT INTO kind_pivot VALUES ('1', 11), ('2', 12)");
  }

  setUp(() => db = open());
  tearDown(() async {
    await drop();
    await db.closeAll();
  });

  List<List<Object?>> ids(Iterable<_Shop> shops, String relation) => [
    for (final shop in shops)
      [for (final row in shop.related<List<Model>>(relation)) row['id']]
        ..sort((a, b) => (a! as int).compareTo(b! as int)),
  ];
  List<Object?> shopIds(Iterable<_Order> orders) => [
    for (final order in orders) order.related<_Shop?>('shop')?['id'],
  ];

  test('parents whose keys are partly numbers and partly text', () async {
    await tables('INTEGER', 'INTEGER');
    for (final keys in <List<Object>>[
      [1, '2'],
      ['1', 2],
    ]) {
      final shops = ModelCollection<_Shop>([
        for (final key in keys) _Shop()..hydrateFrom({'code': key}, db: db),
      ]);
      await shops.load(['orders', 'tagged']);
      expect(ids(shops, 'orders'), [
        [11],
        [12, 13],
      ], reason: '$keys');
      expect(ids(shops, 'tagged'), [
        [11],
        [12],
      ], reason: '$keys');
      final orders = ModelCollection<_Order>([
        for (final key in keys) _Order()..hydrateFrom({'shop_id': key}, db: db),
      ]);
      await orders.load(['shop']);
      expect(shopIds(orders), [1, 2], reason: '$keys');
    }
  });

  for (final (code, foreign) in [
    ('DECIMAL(10,0)', 'INTEGER'),
    ('DECIMAL(10,0)', 'DECIMAL(10,0)'),
    ('DECIMAL(10,2)', 'DECIMAL(10,2)'),
  ]) {
    test('a key of $code, pointed at by $foreign', () async {
      await tables(code, foreign);
      final shops = await _Shop.d.query(db: db).orderBy('id').with_([
        'orders',
        'tagged',
      ]).get();
      expect(ids(shops, 'orders'), [
        [11],
        [12, 13],
      ]);
      expect(ids(shops, 'tagged'), [
        [11],
        [12],
      ]);
      final orders = await _Order.d.query(db: db).orderBy('id').with_([
        'shop',
      ]).get();
      expect(shopIds(orders), [1, 2, 2]);
    });
  }
}

void main() => forEachDatabase(eagerKeyKindTests);
