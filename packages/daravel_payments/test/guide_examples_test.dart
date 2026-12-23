// The regions between `// #region name` and `// #endregion name` are copied
// into docs/guide/payments.md by `dart run tool/docs/generate.dart`: they
// compile and run here, so the guide never shows code that does not work.
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_payments/daravel_payments.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

final class User extends Model with AuthenticatableModel {
  static final ModelDefinition<User> definition = ModelDefinition<User>(
    table: 'users',
    factory: User.new,
    fillable: ['name', 'email'],
  );

  @override
  ModelDefinition<User> get modelDefinition => User.definition;

  static Future<User> create(Map<String, Object?> attributes) =>
      definition.query().create(attributes);

  int get id => getAttr('id');
  String get name => getAttr('name');
  String get email => getAttr('email');
}

final class Order extends Model {
  static final ModelDefinition<Order> definition = ModelDefinition<Order>(
    table: 'orders',
    factory: Order.new,
    fillable: ['id', 'number', 'title', 'total', 'status'],
  );

  @override
  ModelDefinition<Order> get modelDefinition => Order.definition;

  static ModelQuery<Order> query() => definition.query();
  static Future<Order> findOrFail(Object id) => query().findOrFail(id);
  static Future<Order> create(Map<String, Object?> attributes) =>
      query().create(attributes);
  static ModelQuery<Order> where(
    Object column, [
    Object? operatorOrValue = QueryBuilder.absent,
    Object? value = QueryBuilder.absent,
  ]) => query().where(column, operatorOrValue, value);

  static const cols = (
    id: ModelColumn<Order, int>('id'),
    number: ModelColumn<Order, String>('number'),
    status: ModelColumn<Order, String>('status'),
  );

  String get number => getAttr('number');
  String get title => getAttr('title');
  int get total => getAttr('total');
  String get status => getAttr('status');
}

// #region payments-checkout
// routes/api.dart
void checkoutRoutes(Router router) {
  router.post('/checkout', (request) async {
    final user = await request.user<User>() ?? abort(401);
    final data = await request.validate({
      'order_id': Rules.required().integer(),
    });
    final order = await Order.findOrFail(data.integer('order_id'));
    final checkout = await Payment.checkout(
      PaymentRequest(
        orderId: order.number, // unique: gateways key on it
        amount: order.total, // 150000 rupiah, 19.99 dollars
        items: [PaymentItem(name: order.title, price: order.total)],
        customer: PaymentCustomer(name: user.name, email: user.email),
        methods: ['qris', 'gopay'], // the gateway's own names
        successUrl: 'https://shop.example/thanks',
      ),
      gateway: 'midtrans', // PAYMENT_GATEWAY when left out
    );
    return checkout.toJson(); // redirect_url, token (Snap.js)
  });
}
// #endregion payments-checkout

// #region payments-listeners
// bootstrap/app.dart: .withEvents(paymentListeners)
void paymentListeners(EventDispatcher events) {
  events
    ..listen<PaymentPaid>((paid) async {
      await Order.where(Order.cols.number.eq(paid.payment.orderId))
          .update({'status': 'paid'});
    })
    ..listen<PaymentAmountMismatch>(
      (e) =>
          Log.error('Amount mismatch', context: {'order': e.payment.orderId}),
    );
}
// #endregion payments-listeners

final class CreateTables extends Migration {
  const CreateTables();

  @override
  String get name => '2026_01_01_000000_create_test_tables';

  @override
  Future<void> up(SchemaBuilder schema) async {
    await schema.create('users', (table) {
      table.id();
      table.string('name');
      table.string('email');
      table.timestamps();
    });
    await schema.create('orders', (table) {
      table.id();
      table.string('number');
      table.string('title');
      table.integer('total');
      table.string('status');
      table.timestamps();
    });
  }

  @override
  Future<void> down(SchemaBuilder schema) async {
    await schema.dropIfExists('orders');
    await schema.dropIfExists('users');
  }
}

void main() {
  late Directory dir;
  late Application app;
  late TestClient client;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('daravel_payments_guide_');
    app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': '${dir.path}/app.sqlite',
          'LOG_CHANNEL': 'null', // Log.spy() reads the records
        })
        .withPayments()
        .withMigrations(const [CreateTables(), CreatePaymentTables()])
        .withEvents(paymentListeners)
        .withAuth(
          (auth) => auth.register(
            'token',
            ClosureGuard<User>(
              name: 'token',
              resolver: (request) async {
                final token = request.bearerToken();
                return token == null
                    ? null
                    : User.definition.query().find(int.parse(token));
              },
            ),
          ),
        )
        .withRouting(apiPrefix: '', api: checkoutRoutes)
        .create();
    await app.boot();
    await app.run(() async {
      await App.make<Migrator>().run();
      final user = await User.create({
        'name': 'Ana',
        'email': 'ana@example.test',
      });
      await Order.create({
        'id': 42,
        'number': 'ORDER-42',
        'title': 'Annual plan',
        'total': 150000,
        'status': 'pending',
      });
      client = TestClient(app).withToken('${user.id}');
    });
  });

  tearDown(() async {
    await app.shutdown();
    dir.deleteSync(recursive: true);
  });

  Future<String> status() =>
      app.run(() async => (await Order.findOrFail(42)).status);

  test('the testing example: checkout, then paid', () async {
    await app.run(() async {
      // #region payments-testing
      final fake = Payment.fake();
      (await client.post('/checkout', json: {'order_id': 42})).assertOk();
      fake.assertCreated((request) => request.amount == 150000);

      // What the application does once paid:
      await Payment.manager.apply(
        fake.named('midtrans').event('ORDER-42', PaymentStatus.paid),
      );
      // #endregion payments-testing
      final [request] = fake.named('midtrans').created;
      expect(request.orderId, 'ORDER-42');
      expect(request.customer?.email, 'ana@example.test');
      expect(request.methods, ['qris', 'gopay']);
      expect((await Payment.find('ORDER-42'))?.status, PaymentStatus.paid);
    });
    expect(await status(), 'paid');
  });

  test(
    'the checkout answers the redirect URL and records it as pending',
    () async {
      await app.run(() async {
        Payment.fake();
        final response = await client.post('/checkout', json: {'order_id': 42});
        expect(
          response.jsonMap['redirect_url'],
          startsWith('https://payments.fake.test/'),
        );
        expect((await Payment.find('ORDER-42'))?.status, PaymentStatus.pending);
      });
    },
  );

  test('a guest is a 401, an unknown order a 404, no order a 422', () async {
    await app.run(() async {
      final fake = Payment.fake();
      (await TestClient(
        app,
      ).post('/checkout', json: {'order_id': 42})).assertUnauthorized();
      (await client.post('/checkout', json: {'order_id': 7})).assertNotFound();
      (await client.post(
        '/checkout',
        json: <String, Object?>{},
      )).assertJsonValidationErrors(['order_id']);
      expect(fake.created, isEmpty, reason: 'no gateway was called');
    });
  });

  test('another amount logs a mismatch and leaves the order', () async {
    await app.run(() async {
      final log = Log.spy();
      final fake = Payment.fake();
      await client.post('/checkout', json: {'order_id': 42});
      await Payment.manager.apply(
        fake.named('midtrans').event('ORDER-42', PaymentStatus.paid, amount: 1),
      );
      log.assertLogged(LogLevel.error, 'Amount mismatch');
      // Beside the line of the package itself.
      final own = log.records.singleWhere(
        (record) => record.message == 'Amount mismatch',
      );
      expect(own.context['order'], 'ORDER-42');
    });
    expect(await status(), 'pending');
  });
}
