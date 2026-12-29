import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

const _uuid = '0190b2f4-6b0a-7cc3-98c4-dc0c0c07398f';
const _ulid = '01J5S1V9E8T3Q6W2Y4Z7A9B0CD';

/// A UUID key and a ULID column.
final class Order extends Model {
  static final ModelDefinition<Order> definition = ModelDefinition<Order>(
    table: 'orders',
    factory: Order.new,
    timestamps: false,
    guarded: [],
    keyType: .uuid,
    uniqueIds: {'code': .ulid},
  );
  @override
  ModelDefinition<Order> get modelDefinition => definition;
}

extension type const PaperId(String value) implements String {}

/// A ULID key with a typed id, whose parser takes any text.
final class Paper extends Model {
  static final ModelDefinition<Paper> definition = ModelDefinition<Paper>(
    table: 'papers',
    factory: Paper.new,
    timestamps: false,
    guarded: [],
    keyType: .ulid,
    idType: IdType.string(PaperId.new),
  );
  @override
  ModelDefinition<Paper> get modelDefinition => definition;
}

/// `HasUniqueStringIds::resolveRouteBindingQuery`: an id that is malformed is
/// a 404, and the database is not asked.
void main() {
  late Directory base;
  late Application app;
  late TestClient client;
  final queries = <String>[];

  setUp(() async {
    base = Directory.systemTemp.createTempSync('unique_id_binding');
    app = Application.configure(basePath: base.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withRouting(
          web: (router) {
            router
              ..bindModel('order', Order.definition)
              ..bindModel('paper', Paper.definition);
            Object show(Request r) => {'id': r.binding<Order>('order').key};
            router.get('/orders/{order}', show);
            router.get('/codes/{order:code}', show);
            router.get('/names/{order:name}', show);
            router
                .get('/lost/{order}', show)
                .missing((_) => Response.text('lost', status: 410));
            router.get('/papers/{paper}', (_) => 'ok');
          },
        )
        .create();
    await app.boot();
    client = TestClient(app);
    await app.run(() async {
      await Schema.create('orders', (t) {
        t.uuid('id').primary();
        t.string('code');
        t.string('name');
      });
      await Schema.create('papers', (t) => t.string('id').primary());
      await DB.table('orders').insert({
        'id': _uuid,
        'code': _ulid,
        'name': 'first',
      });
      await DB.table('papers').insert({'id': _ulid});
      DB.listen((query) => queries.add(query.sql));
    });
    queries.clear();
  });

  tearDown(() async {
    await app.shutdown();
    base.deleteSync(recursive: true);
  });

  test('a well-formed id is looked up', () async {
    for (final path in [
      '/orders/$_uuid',
      '/codes/$_ulid',
      '/names/first',
      '/papers/$_ulid',
    ]) {
      expect((await client.get(path)).status, 200, reason: path);
    }
    const other = '0190b2f4-6b0a-7cc3-98c4-dc0c0c073990';
    expect((await client.get('/orders/$other')).status, 404);
  });

  test('an upper-case ULID of before is found as a new one is', () async {
    // What `.ulid` wrote before it wrote lower case, as Laravel does.
    expect(_ulid, _ulid.toUpperCase());
    late final Paper paper;
    late final Order order;
    await app.run(() async {
      paper = await Paper.definition.query().create({});
      order = await Order.definition.query().create({'name': 'second'});
    });
    for (final (path, id) in [
      ('/papers', _ulid),
      ('/papers', '${paper.key}'),
      ('/codes', _ulid),
      ('/codes', '${order['code']}'),
    ]) {
      expect((await client.get('$path/$id')).status, 200, reason: '$path/$id');
    }
    expect((await client.get('/codes/$_ulid')).json, {'id': _uuid});
    expect('${paper.key}', '${paper.key}'.toLowerCase());
  });

  test('a malformed one is a 404 without a query', () async {
    for (final (path, value, model) in [
      ('/orders/7', '7', 'Order'),
      ('/orders/$_ulid', _ulid, 'Order'),
      ('/orders/{$_uuid}', '{$_uuid}', 'Order'),
      ('/codes/$_uuid', _uuid, 'Order'),
      // Its first character is at most 7, and it has no U.
      ('/codes/8${_ulid.substring(1)}', '8${_ulid.substring(1)}', 'Order'),
      ('/codes/U${_ulid.substring(1)}', 'U${_ulid.substring(1)}', 'Order'),
      ('/papers/x', 'x', 'Paper'),
    ]) {
      final answer = await client.get(path);
      expect(answer.status, 404, reason: path);
      expect(answer.json, {
        'message': 'No query results for model [App\\Models\\$model] $value',
      });
      expect(queries, isEmpty, reason: path);
    }
    expect((await client.get('/lost/7')).status, 410);
    expect(queries, isEmpty);
  });

  test('route:explain says that it is refused', () {
    final router = app.container.make<Router>();
    final route = router.routes.firstWhere((r) => r.path.startsWith('/codes'));
    expect(
      router.explainBindings(route, {'order': 'x'}).single.refused,
      isTrue,
    );
    expect(
      router.explainBindings(route, {'order': _ulid}).single.refused,
      isFalse,
    );
  });
}
