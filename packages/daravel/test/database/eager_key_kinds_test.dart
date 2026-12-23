import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A foreign key kept as text that points at a whole number, or the other way
/// round: the database matches them, so an eager load does, as a query of the
/// relation and a [MorphTo] do.
base class _Row extends Model {
  _Row(this.modelDefinition);

  @override
  final ModelDefinition<Model> modelDefinition;
}

final class Shop extends _Row {
  Shop() : super(definition);

  static final ModelDefinition<Shop> definition = ModelDefinition<Shop>(
    table: 'shops',
    factory: Shop.new,
    guarded: [],
    timestamps: false,
    relations: {
      'orders': () => HasMany<Order>(
        () => Order.definition,
        foreignKey: 'shop_id',
        localKey: 'code',
      ),
      'order': () => HasOne<Order>(
        () => Order.definition,
        foreignKey: 'shop_id',
        localKey: 'code',
      ),
      'notes': () => MorphMany<Order>(
        () => Order.definition,
        morphName: 'about',
        localKey: 'code',
      ),
      'tags': () => BelongsToMany<Tag>(
        () => Tag.definition,
        pivotTable: 'shop_tag',
        foreignPivotKey: 'shop_id',
        relatedPivotKey: 'tag_id',
        parentKey: 'code',
      ),
      'lines': () => HasManyThrough<Tag>(
        () => Tag.definition,
        through: () => Order.definition,
        firstKey: 'shop_id',
        secondKey: 'order_id',
        localKey: 'code',
      ),
      'line': () => HasOneThrough<Tag>(
        () => Tag.definition,
        through: () => Order.definition,
        firstKey: 'shop_id',
        secondKey: 'order_id',
        localKey: 'code',
      ),
    },
  );
}

final class Order extends _Row {
  Order() : super(definition);

  static final ModelDefinition<Order> definition = ModelDefinition<Order>(
    table: 'orders',
    factory: Order.new,
    guarded: [],
    timestamps: false,
    relations: {
      'shop': () => BelongsTo<Shop>(
        () => Shop.definition,
        foreignKey: 'shop_id',
        ownerKey: 'code',
      ),
    },
  );
}

final class Tag extends _Row {
  Tag() : super(definition);

  static final ModelDefinition<Tag> definition = ModelDefinition<Tag>(
    table: 'tags',
    factory: Tag.new,
    guarded: [],
    timestamps: false,
  );
}

void main() {
  late DatabaseManager db;

  setUp(() {
    db = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'sqlite',
        connections: {
          'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        },
      ),
    );
  });
  tearDown(() => db.closeAll());

  /// The tables, with the shops' `code` of the type [code] and the columns
  /// that point at it of the type [foreign].
  Future<void> tables(String code, String foreign) async {
    await db.statement(
      'CREATE TABLE shops (id INTEGER PRIMARY KEY, code $code)',
    );
    await db.statement(
      'CREATE TABLE orders (id INTEGER PRIMARY KEY, shop_id $foreign, '
      'about_id $foreign, about_type TEXT)',
    );
    await db.statement(
      'CREATE TABLE tags (id INTEGER PRIMARY KEY, order_id INTEGER)',
    );
    await db.statement(
      'CREATE TABLE shop_tag (shop_id $foreign, tag_id INTEGER)',
    );
  }

  Future<void> fill(List<Object?> codes, List<Object?> foreign) async {
    final type = Relation.morphClassOf(Shop.definition);
    for (final (i, code) in codes.indexed) {
      await db.table('shops').insert({'id': 100 + i, 'code': code});
    }
    for (final (i, key) in foreign.indexed) {
      final id = i + 1;
      await db.table('orders').insert({
        'id': id,
        'shop_id': key,
        'about_id': key,
        'about_type': type,
      });
      await db.table('tags').insert({'id': id, 'order_id': id});
      await db.table('shop_tag').insert({'shop_id': key, 'tag_id': id});
    }
  }

  const relations = ['orders', 'order', 'notes', 'tags', 'lines', 'line'];

  Object? ids(Object? loaded) => switch (loaded) {
    final List<Model> models => [for (final m in models) m.key],
    final Model model => model.key,
    _ => null,
  };

  /// What each shop has, by relation, loaded with the others and one by one.
  Future<(Object, Object)> loaded() async {
    final eager = await Shop.definition
        .query(db: db)
        .with_(relations)
        .orderBy('id')
        .get();
    return (
      [
        for (final shop in eager)
          {for (final r in relations) r: ids(shop.related<Object?>(r))},
      ],
      [
        for (final shop in eager)
          {
            for (final r in relations)
              r: switch (await shop
                  .relatedQuery<Model>(r)
                  .orderBy('id')
                  .get()) {
                final rows when r != 'order' && r != 'line' => ids(rows),
                final rows => rows.isEmpty ? null : rows.first.key,
              },
          },
      ],
    );
  }

  for (final (name, code, foreign, values) in [
    ('whole numbers, pointed at by text', 'INTEGER', 'TEXT', [7, 8]),
    ('text, pointed at by whole numbers', 'TEXT', 'INTEGER', ['7', '8']),
    ('both whole numbers', 'INTEGER', 'INTEGER', [7, 8]),
    ('both text', 'TEXT', 'TEXT', ['7', '8']),
  ]) {
    test('$name: an eager load finds what the relation does', () async {
      await tables(code, foreign);
      await fill(values, [7, 8, 7]);
      final (eager, single) = await loaded();
      expect(eager, single);
      expect(eager, [
        {
          'orders': [1, 3],
          'order': 1,
          'notes': [1, 3],
          'tags': [1, 3],
          'lines': [1, 3],
          'line': 1,
        },
        {
          'orders': [2],
          'order': 2,
          'notes': [2],
          'tags': [2],
          'lines': [2],
          'line': 2,
        },
      ]);

      final orders = await Order.definition
          .query(db: db)
          .with_(['shop'])
          .orderBy('id')
          .get();
      expect(
        [for (final o in orders) o.related<Shop?>('shop')?.key],
        [100, 101, 100],
      );
    });
  }

  test('text that only reads as the number is another key', () async {
    await tables('INTEGER', 'TEXT');
    await fill([7], ['07', '7', '7.0', ' 7', 'x7']);
    final (eager, single) = await loaded();
    expect(eager, single);
    expect((eager as List).single, containsPair('orders', [2]));
  });

  test('keys of both kinds in one column, over more than one batch: each '
      'row once', () async {
    await db.statement('CREATE TABLE shops (id INTEGER PRIMARY KEY, code)');
    await db.statement(
      'CREATE TABLE orders (id INTEGER PRIMARY KEY, shop_id TEXT)',
    );
    await db.table('shops').insert([
      for (var i = 0; i < 600; i++) {'id': i, 'code': i},
      {'id': 600, 'code': '3'},
      {'id': 601, 'code': 'x'},
    ]);
    await db.table('orders').insert([
      {'id': 1, 'shop_id': '3'},
      {'id': 2, 'shop_id': 'x'},
      {'id': 3, 'shop_id': '3'},
      {'id': 4, 'shop_id': '599'},
    ]);
    final shops = await Shop.definition
        .query(db: db)
        .with_(['orders'])
        .orderBy('id')
        .get();
    expect(
      {
        for (final shop in shops)
          if (shop.related<List<Order>>('orders') case final orders
              when orders.isNotEmpty)
            shop.key: ids(orders),
      },
      {
        3: [1, 3],
        599: [4],
        600: [1, 3],
        601: [2],
      },
    );
  });
}
