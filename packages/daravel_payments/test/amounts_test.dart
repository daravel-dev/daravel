import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_payments/daravel_payments.dart';
import 'package:test/test.dart';

void main() {
  late Application app;
  setUp(() async {
    app = Application.configure(basePath: Directory.systemTemp.path).withEnv({
      'APP_ENV': 'testing',
      'DB_DATABASE': ':memory:',
      'LOG_LEVEL': 'error',
    }).create();
    await app.boot();
  });
  tearDown(() async {
    await app.shutdown();
    Container.setRoot(null);
  });

  final gateways = <PaymentGateway>[
    MidtransGateway(serverKey: 'SB-Mid-server-x'),
    StripeGateway(secretKey: 'sk_test_x', webhookSecret: 'whsec_x'),
    XenditGateway(secretKey: 'xnd_x', callbackToken: 't'),
  ];
  HttpFake fake() => Http.fake({
    'app.sandbox.midtrans.com/*': Http.response({
      'token': 'snap-token',
      'redirect_url': 'https://app.sandbox.midtrans.com/snap/v4/x',
    }, 201),
    'api.stripe.com/*': Http.response({
      'id': 'cs_1',
      'url': 'https://checkout.stripe.com/c/cs_1',
    }),
    'api.xendit.co/*': Http.response({
      'id': 'inv-1',
      'invoice_url': 'https://checkout-staging.xendit.co/web/inv-1',
    }),
  });

  PaymentRequest order(String currency, num amount, [num? price]) =>
      PaymentRequest(
        orderId: 'ORDER-1',
        amount: amount,
        currency: currency,
        items: [
          if (price != null)
            PaymentItem(name: 'Kopi', price: price, quantity: 2),
        ],
      );

  for (final gateway in gateways) {
    test('${gateway.name} is not asked for a price that nobody can pay, and '
        'the error names it', () async {
      const kopi = 'price of "Kopi"';
      final refused = [
        if (gateway is MidtransGateway) ...[
          ('IDR', 1000.004, null, 'amount'),
          ('IDR', 5001, 2500.5, kopi),
          ('IDR', 5000, 2500.004, kopi),
          ('IDR', 2, 1.2345, kopi),
          // Doubles are 0.0002 apart there: this one is a fraction.
          ('IDR', 2000000000000.001, null, 'amount'),
        ] else ...[
          ('USD', 20.005, null, 'amount'),
          ('USD', 20.01, 10.005, kopi),
          ('USD', 2.47, 1.2345, kopi),
          ('USD', 2000000000000.001, null, 'amount'),
          ('VND', 10000.4, null, 'amount'),
          ('VND', 20001, 10000.5, kopi),
          // The order's column has two decimals.
          ('KWD', 1.234, null, 'amount'),
        ],
        if (gateway is StripeGateway) ...[
          ('UGX', 5000.004, null, 'amount'),
          ('UGX', 5001, 2500.5, kopi),
          ('ISK', 5001, 2500.5, kopi),
        ],
        (
          gateway is MidtransGateway ? 'IDR' : 'USD',
          double.nan,
          null,
          'amount',
        ),
      ];
      await app.run(() async {
        final http = fake();
        for (final (currency, amount, price, name) in refused) {
          await expectLater(
            () => gateway.create(order(currency, amount, price)),
            throwsA(isA<ArgumentError>().having((e) => e.name, 'name', name)),
            reason: '$currency $amount $price',
          );
        }
        expect(http.recorded, isEmpty);
      });
    });
  }

  test('what doubles leave behind is not a fraction', () async {
    await app.run(() async {
      final http = fake();
      for (final (amount, sent) in [
        (19.99 * 3, 5997), // 59.97 or 59.969999999999995
        (1000000.1 - 1000000, 10),
        (100000000.10 - 100000000, 10), // 0.09999999403953552
        (100000000 * 1.11, 11100000000),
        (100000000000 * 1.11, 11100000000000), // 111000000000.00002
      ]) {
        await gateways[1].create(order('USD', amount));
        final form = Uri.splitQueryString(http.recorded.last.body);
        expect(form['line_items[0][price_data][unit_amount]'], '$sent');
        await gateways[2].create(order('USD', amount));
        final json =
            jsonDecode(http.recorded.last.body) as Map<String, Object?>;
        expect(json['amount'], sent / 100);
      }
    });
  });
}
