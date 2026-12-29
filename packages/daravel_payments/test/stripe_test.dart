import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_payments/commands.dart';
import 'package:daravel_payments/daravel_payments.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:test/test.dart';

const secret = 'whsec_test';

/// Stripe behind a whole application: the form it is asked with, and its
/// signed events at the webhook route.
void main() {
  late Directory dir;
  late Application app;
  late HttpFake http;
  var down = false;
  Object? session;

  setUp(() async {
    down = false;
    dir = Directory.systemTemp.createTempSync('daravel_payments_stripe_');
    app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'LOG_LEVEL': 'emergency',
          'PAYMENT_GATEWAY': 'stripe',
          'STRIPE_SECRET': 'sk_test_1',
          'STRIPE_WEBHOOK_SECRET': secret,
        })
        .withPayments()
        .withMigrations(const [CreatePaymentTables()])
        .create();
    await app.boot();
    await app.run(() async {
      await App.make<Migrator>().run();
      http = Http.fake({
        'api.stripe.com/v1/checkout/sessions/cs_1': (ClientRequest request) =>
            Http.response(session),
        'api.stripe.com/v1/checkout/sessions': (ClientRequest request) => down
            ? Http.response('', 503)
            : Http.response({
                'id': 'cs_1',
                'url': 'https://checkout.stripe.com/c/pay/cs_1',
              }),
      });
    });
  });
  tearDown(() async {
    await app.shutdown();
    Container.setRoot(null);
    dir.deleteSync(recursive: true);
  });

  Future<PaymentRecord?> record() =>
      app.run<PaymentRecord?>(() => Payment.find('ORDER-1'));

  Future<(int, String)> notify(Map<String, Object?> event) async {
    final payload = jsonEncode(event);
    final t = Clock.now().millisecondsSinceEpoch ~/ 1000;
    final response = await app.handle(
      Request.fake(
        method: 'POST',
        path: '/payments/webhook/stripe',
        headers: {
          'content-type': 'application/json',
          'stripe-signature': 't=$t,v1=${hmacSha256Hex(secret, '$t.$payload')}',
        },
        body: payload,
      ),
    );
    return (response.status, await response.bodyText());
  }

  Map<String, Object?> completed({
    String paymentStatus = 'paid',
    int total = 1999,
    int? created,
  }) => {
    'id': 'evt_1',
    'type': 'checkout.session.completed',
    'created': ?created,
    'data': {
      'object': {
        'id': 'cs_1',
        'client_reference_id': 'ORDER-1',
        'status': 'complete',
        'payment_status': paymentStatus,
        'amount_total': total,
        'payment_method_types': ['card'],
        'currency': 'usd',
      },
    },
  };

  test('items that do not add up to the amount are refused before Stripe is '
      'asked', () async {
    // Stripe charges the sum of the lines: 24 dollars here, not 19.99, and the
    // notification is then an amountMismatch of a customer who has paid.
    PaymentRequest order(num total) => PaymentRequest(
      orderId: 'ORDER-1',
      amount: total,
      currency: 'USD',
      items: const [
        PaymentItem(name: 'Shirt', price: 9.5, quantity: 2),
        PaymentItem(name: 'Shipping', price: 5),
      ],
    );
    await app.run(() async {
      await expectLater(Payment.checkout(order(19.99)), throwsArgumentError);
    });
    expect(http.recorded, isEmpty);
    expect(await record(), isNull);

    await app.run(() => Payment.checkout(order(24)));
    expect(http.recorded, hasLength(1));
  });

  test(
    'an order that costs nothing is paid when its session is completed',
    () async {
      await app.run(
        () => Payment.checkout(
          const PaymentRequest(orderId: 'ORDER-1', amount: 0, currency: 'USD'),
        ),
      );
      final answer = await notify(
        completed(paymentStatus: 'no_payment_required', total: 0),
      );
      expect(answer, (200, '{"status":"applied"}'));
      expect((await record())!.status, PaymentStatus.paid);
      expect((await record())!.paymentType, isNull, reason: 'nobody paid');
    },
  );

  test(
    'an event that says nothing about a payment is not asked for again',
    () async {
      // The endpoint gets every event it is set to, and Stripe sends one with
      // another answer than 2xx for three days.
      final customer = await notify({
        'id': 'evt_2',
        'type': 'customer.created',
        'data': {
          // Of another program: nothing in it is meant for this one.
          'object': {
            'id': 'cus_1',
            'object': 'customer',
            'currency': 5,
            'metadata': {'order_id': 'x' * 256},
          },
        },
      });
      expect(customer, (200, '{"status":"ignored"}'));
      // One that does, for an order not stored yet, still is.
      expect(await notify(completed()), (409, '{"status":"unknownOrder"}'));
    },
  );

  test('paid_at is when it was paid, not when the notification came', () async {
    await app.run(
      () => Payment.checkout(
        const PaymentRequest(
          orderId: 'ORDER-1',
          amount: 19.99,
          currency: 'USD',
        ),
      ),
    );
    // Stripe sent it again until the application was back, two days later.
    final paid = DateTime.utc(2026, 12, 30, 23, 50);
    Clock.fake(paid.add(const Duration(days: 2)));
    addTearDown(Clock.restore);
    await notify(completed(created: paid.millisecondsSinceEpoch ~/ 1000));
    expect((await record())!.paidAt, paid);
  });

  test('payment:check leaves a payment alone that was given up and that Stripe '
      'cannot look up', () async {
    await app.run(() async {
      down = true;
      await expectLater(
        Payment.checkout(
          const PaymentRequest(
            orderId: 'ORDER-1',
            amount: 19.99,
            currency: 'USD',
          ),
        ),
        throwsA(isA<PaymentGatewayException>()),
      );
      Clock.travel(const Duration(hours: 26));
      addTearDown(Clock.restore);
      final manager = Payment.manager;
      expect(await manager.reconcile('ORDER-1'), PaymentOutcome.applied);
      expect(await manager.reconcile('ORDER-1'), PaymentOutcome.unchanged);
    });
    expect((await record())!.status, PaymentStatus.failed);
  });

  for (final (allowed, type) in [
    (['card'], 'card'),
    // One of the two, and the event does not say which.
    (['card', 'us_bank_account'], null),
  ]) {
    test('payment_type of a session that takes $allowed is $type', () async {
      await app.run(
        () => Payment.checkout(
          const PaymentRequest(
            orderId: 'ORDER-1',
            amount: 19.99,
            currency: 'USD',
          ),
        ),
      );
      final event = completed();
      ((event['data']! as Map<String, Object?>)['object']!
              as Map<String, Object?>)['payment_method_types'] =
          allowed;
      expect(await notify(event), (200, '{"status":"applied"}'));
      expect((await record())!.paymentType, type);
    });
  }

  test('a session that asked for no payment is paid only when it costs '
      'nothing', () async {
    await app.run(
      () => Payment.checkout(
        const PaymentRequest(
          orderId: 'ORDER-1',
          amount: 19.99,
          currency: 'USD',
        ),
      ),
    );
    final event = completed(paymentStatus: 'no_payment_required');
    expect(await notify(event), (200, '{"status":"unchanged"}'));
    expect((await record())!.status, PaymentStatus.pending);

    // The same answer to payment:check.
    session = (event['data']! as Map<String, Object?>)['object'];
    final outcome = await app.run(() => Payment.manager.reconcile('ORDER-1'));
    expect(outcome, PaymentOutcome.unchanged);
    expect((await record())!.status, PaymentStatus.pending);
  });

  test('a fraction of a shilling or a krona is refused before Stripe is '
      'asked', () async {
    // docs.stripe.com/currencies, special cases: sent in hundredths that are
    // always 00. "You can't charge fractions of ISK", nor of UGX.
    PaymentRequest order(String currency, num amount, [num? price]) =>
        PaymentRequest(
          orderId: 'ORDER-1',
          amount: amount,
          currency: currency,
          items: [
            if (price != null)
              PaymentItem(name: 'Half', price: price, quantity: 2),
          ],
        );
    for (final currency in ['UGX', 'isk']) {
      for (final refused in [
        order(currency, 5000.5),
        order(currency, 5001, 2500.5),
      ]) {
        await app.run(
          () => expectLater(Payment.checkout(refused), throwsArgumentError),
        );
      }
    }
    expect(http.recorded, isEmpty);
    expect(await record(), isNull);

    await app.run(() => Payment.checkout(order('ISK', 5000)));
    final form = Uri.splitQueryString(http.recorded.single.body);
    expect(form['line_items[0][price_data][unit_amount]'], '500000');
  });

  test('an order that expired unpaid has no payment_type', () async {
    await app.run(
      () => Payment.checkout(
        const PaymentRequest(
          orderId: 'ORDER-1',
          amount: 19.99,
          currency: 'USD',
        ),
      ),
    );
    await notify({
      ...completed(paymentStatus: 'unpaid'),
      'type': 'checkout.session.expired',
    });
    expect((await record())!.status, PaymentStatus.expired);
    expect((await record())!.paymentType, isNull);
  });

  test('payment:check hides no other error of a gateway than the missing '
      'reference', () async {
    // Given up without a reference, once and while it is still starting.
    for (final givenUp in const [false, true]) {
      await app.run(() async {
        final manager = Payment.manager..register(_Misconfigured());
        final id = 'ORDER-$givenUp';
        await expectLater(
          Payment.checkout(
            PaymentRequest(orderId: id, amount: 1000),
            gateway: 'own',
          ),
          throwsA(isA<PaymentGatewayException>()),
        );
        if (givenUp) {
          await DB
              .table(PaymentManager.transactionsTable)
              .where('order_id', id)
              .update({'status': PaymentStatus.failed.name});
        }
        await expectLater(
          manager.reconcile(id),
          throwsA(
            isA<ArgumentError>().having((e) => e.name, 'name', 'merchant'),
          ),
        );
      });
    }
  });

  test(
    'payment:check --starting goes on after an error of one gateway',
    () async {
      Clock.fake(DateTime.utc(2026, 12, 23, 8));
      addTearDown(Clock.restore);
      down = true;
      await app.run(() async {
        Payment.manager.register(_Misconfigured());
        for (final gateway in ['own', 'stripe']) {
          await expectLater(
            Payment.checkout(
              const PaymentRequest(orderId: 'ORDER-1', amount: 1000),
              gateway: gateway,
            ),
            throwsA(isA<PaymentGatewayException>()),
          );
        }
      });
      Clock.travel(const Duration(hours: 26));
      final code = await DartisanRunner(
        () => app,
        commands: paymentCommands,
      ).run(['payment:check', '--starting']);
      expect(code, 1);
      Future<PaymentRecord?> of(String gateway) =>
          app.run(() => Payment.manager.find('ORDER-1', gateway: gateway));
      expect((await of('stripe'))!.status, PaymentStatus.failed);
      expect((await of('own'))!.starting, isTrue);
    },
  );
}

/// A gateway that finds a payment by the order, and is set up wrongly.
final class _Misconfigured implements PaymentGateway {
  @override
  String get name => 'own';

  @override
  Future<PaymentCheckout> create(PaymentRequest request) async =>
      throw const PaymentGatewayException('down', status: 503);

  @override
  Future<PaymentEvent> status(String orderId, {String? reference}) async =>
      throw ArgumentError.value('', 'merchant', 'is empty');

  @override
  Future<PaymentEvent> parseWebhook(Request request) async =>
      throw UnimplementedError();
}
