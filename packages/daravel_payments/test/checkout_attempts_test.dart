import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:daravel_payments/commands.dart';
import 'package:daravel_payments/daravel_payments.dart';
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';

/// What `Payment.checkout` leaves behind when the gateway answers late,
/// twice or never, or the process ends in between: a record that its
/// notification and `payment:check` find, and one payment for the order.
///
/// On SQLite, and on the servers of `DARAVEL_TEST_PG` and
/// `DARAVEL_TEST_MYSQL`.
void main() {
  final environment = Platform.environment;
  final mysql = Uri.parse(environment['DARAVEL_TEST_MYSQL'] ?? 'mysql://');
  final databases = <String, (bool, Map<String, String>)>{
    'SQLite': (true, {'DB_CONNECTION': 'sqlite'}),
    'PostgreSQL': (
      environment['DARAVEL_TEST_PG'] != null,
      {
        'DB_CONNECTION': 'pgsql',
        'DB_URL': environment['DARAVEL_TEST_PG'] ?? '',
      },
    ),
    'MySQL': (
      environment['DARAVEL_TEST_MYSQL'] != null,
      {'DB_CONNECTION': 'mysql', 'DB_URL': '$mysql'},
    ),
  };
  for (final MapEntry(key: name, value: (available, env))
      in databases.entries) {
    group(
      name,
      () => _tests(env),
      skip: available ? false : 'no $name server given',
    );
  }
}

/// A request the gateway got.
typedef _Asked = ({String method, Uri uri, String? key, String body});

void _tests(Map<String, String> env) {
  late Directory dir;
  late HttpServer gateway;
  late Application app;
  late List<_Asked> asked;
  late List<Object> events;

  /// The gateway's answer to the [n]th request, a status and a body; null
  /// drops the connection.
  late FutureOr<(int, Object?)?> Function(int n, _Asked request) answer;

  (int, Object?) session(int n) =>
      (200, {'id': 'cs_$n', 'url': 'https://checkout.stripe.com/c/$n'});

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('daravel_payments_');
    asked = [];
    events = [];
    answer = (n, _) => session(n);
    gateway = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    gateway.listen((request) async {
      final body = await utf8.decodeStream(request);
      final got = (
        method: request.method,
        uri: request.uri,
        key: request.headers.value('idempotency-key'),
        body: body,
      );
      asked.add(got);
      final said = await answer(asked.length, got);
      if (said == null) {
        final socket = await request.response.detachSocket(writeHeaders: false);
        return socket.destroy();
      }
      request.response
        ..statusCode = said.$1
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(said.$2));
      await request.response.close();
    });
    app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'LOG_CHANNEL': 'null',
          'PAYMENT_GATEWAY': 'stripe',
          'DB_DATABASE': '${dir.path}/app.sqlite',
          ...env,
        })
        .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
        .withPayments()
        .withEvents(
          (listen) => listen
            ..listen<PaymentPaid>(events.add)
            ..listen<PaymentPaidTwice>(events.add)
            ..listen<PaymentAmountMismatch>(events.add)
            ..listen<PaymentFailed>(events.add),
        )
        .create();
    await app.boot();
    await app.run(() async {
      final schema = await Schema.builder();
      await const CreatePaymentTables().down(schema);
      await const CreatePaymentTables().up(schema);
      final baseUrl = 'http://127.0.0.1:${gateway.port}';
      Payment.manager
        ..register(
          StripeGateway(
            secretKey: 'sk_test',
            webhookSecret: 'whsec_test',
            baseUrl: baseUrl,
          ),
        )
        ..register(
          XenditGateway(
            secretKey: 'xnd_dev',
            callbackToken: 'tok',
            baseUrl: baseUrl,
          ),
        );
    });
  });
  tearDown(() async {
    Clock.restore();
    await app.run(
      () async => const CreatePaymentTables().down(await Schema.builder()),
    );
    await app.shutdown();
    await gateway.close(force: true);
    Container.setRoot(null);
    await deleteTempDirectory(dir);
  });

  Future<PaymentCheckout> checkout({
    num amount = 50000,
    String gateway = 'stripe',
    String orderId = 'ORDER-1',
  }) => app.run(
    () => Payment.checkout(
      PaymentRequest(
        orderId: orderId,
        amount: amount,
        metadata: const {'cart': 7},
      ),
      gateway: gateway,
    ),
  );
  Future<PaymentRecord?> find() => app.run(() => Payment.find('ORDER-1'));
  Future<List<String>> starting() async => [
    for (final payment in await app.run(() => Payment.manager.starting()))
      payment.orderId,
  ];
  Future<PaymentOutcome> reconcile() =>
      app.run(() => Payment.manager.reconcile('ORDER-1'));
  Future<PaymentOutcome> notify(PaymentStatus status, {String id = 'evt_1'}) =>
      app.run(
        () => Payment.manager.apply(
          PaymentEvent(
            gateway: 'stripe',
            eventId: id,
            orderId: 'ORDER-1',
            status: status,
            amount: 50000,
            currency: 'IDR',
            reference: 'cs_1',
          ),
        ),
      );

  test('the record is there while the gateway is asked, and a notification '
      'that comes before the answer applies', () async {
    final asking = Completer<void>();
    final free = Completer<void>();
    answer = (n, _) async {
      asking.complete();
      await free.future;
      return session(n);
    };
    final started = checkout();
    await asking.future;

    final before = (await find())!;
    expect(before.starting, isTrue);
    expect(before.reference, isNull);
    expect(before.status, PaymentStatus.pending);
    expect(before.metadata, {'cart': 7});
    expect(await notify(PaymentStatus.paid), PaymentOutcome.applied);

    free.complete();
    expect((await started).reference, 'cs_1');
    final after = (await find())!;
    expect(after.status, PaymentStatus.paid, reason: 'not taken back');
    expect(after.reference, 'cs_1');
    expect(after.starting, isFalse);
    expect(after.metadata, {'cart': 7});
    expect(events.whereType<PaymentPaid>().single.payment.reference, 'cs_1');
  });

  test('no answer: the order sent again asks Stripe with the same key, and '
      'then not at all', () async {
    answer = (n, _) => n == 1 ? null : session(1);
    await expectLater(checkout(), throwsA(anything));
    expect((await find())!.starting, isTrue);

    final second = await checkout();
    expect(second.reference, 'cs_1');
    expect(asked, hasLength(2));
    expect(asked[0].key, allOf(isNotNull, hasLength(lessThan(255))));
    expect(asked[1].key, asked[0].key);

    final third = await checkout();
    expect(asked, hasLength(2));
    expect(third.toJson(), second.toJson());
  });

  Map<String, Object?> invoice(int n, {num amount = 50000}) => {
    'id': 'inv-$n',
    'external_id': 'ORDER-1',
    'invoice_url': 'https://checkout.xendit.co/web/inv-$n',
    'status': 'PENDING',
    'amount': amount,
    'currency': 'IDR',
  };

  for (final name in ['stripe', 'xendit']) {
    test('$name: two at once ask the gateway once', () async {
      answer = (n, _) async {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        return name == 'stripe' ? session(n) : (200, invoice(n));
      };
      final both = await Future.wait([
        checkout(gateway: name),
        checkout(gateway: name),
      ]);
      expect({for (final one in both) one.reference}, hasLength(1));
      expect(asked, hasLength(1));
      expect((await find())!.reference, both.first.reference);
    });
  }

  test('one at the same time with another amount is refused', () async {
    final asking = Completer<void>();
    final free = Completer<void>();
    answer = (n, _) async {
      asking.complete();
      await free.future;
      return session(n);
    };
    final first = checkout();
    await asking.future;
    final second = expectLater(
      checkout(amount: 60000),
      throwsA(isA<UniqueConstraintViolationException>()),
    );
    await Future<void>.delayed(const Duration(milliseconds: 300));
    free.complete();
    expect((await first).reference, 'cs_1');
    await second;
    expect(asked, hasLength(1));
  });

  test('PostgreSQL: one that waits reads the row, and does not insert again '
      'and again', () async {
    answer = (n, _) async {
      await Future<void>.delayed(const Duration(seconds: 1));
      return session(n);
    };
    await Future.wait([checkout(), checkout()]);
    expect(asked, hasLength(1));
    // A refused insert takes an id too.
    final next = await app.run(
      () => DB.select(
        "SELECT nextval(pg_get_serial_sequence('"
        "${PaymentManager.transactionsTable}', 'id')) AS id",
      ),
    );
    expect(next.single['id'], 3);
    // Null, not false: that would run it where the group is skipped.
  }, skip: env['DB_CONNECTION'] == 'pgsql' ? null : 'PostgreSQL only');

  for (final amount in [50000, 60000]) {
    test('an answer that comes after another call took over does not hand '
        'out its page (then $amount)', () async {
      Clock.fake(DateTime.utc(2026, 12, 23, 8));
      final asking = Completer<void>();
      final free = Completer<void>();
      answer = (n, _) async {
        if (n == 1) {
          asking.complete();
          await free.future;
        }
        return (200, invoice(n, amount: amount));
      };
      final first = checkout(gateway: 'xendit').then<Object>(
        (made) => made.reference,
        onError: (Object error) => error,
      );
      await asking.future;
      Clock.travel(const Duration(seconds: 41));
      // Xendit does not list the one it is still making.
      final late = answer;
      answer = (n, request) =>
          request.method == 'GET' ? (200, <Object?>[]) : late(n, request);
      final second = await checkout(gateway: 'xendit', amount: amount);
      free.complete();
      expect(second.reference, 'inv-3');
      expect(
        await first,
        amount == 50000
            ? 'inv-3'
            : isA<DaravelException>().having(
                (error) => error.message,
                'message',
                contains('inv-1'),
              ),
      );
      expect((await find())!.reference, 'inv-3');
    });
  }

  group('an order id that the database takes for another:', () {
    final loose = env['DB_CONNECTION'] == 'mysql';
    final others = ['order-1', 'ORDER-1 ', 'ÓRDER-1'];
    late MemoryHandler log;

    setUp(() async {
      log = MemoryHandler();
      app.container.make<Logger>().addHandler(log);
      await checkout();
    });

    test('a notification of it is not applied to that one', () async {
      Future<PaymentOutcome> paid(String orderId) => app.run(
        () => Payment.manager.apply(
          PaymentEvent(
            gateway: 'stripe',
            // As a gateway may make it: of the order's id.
            eventId: '$orderId:paid',
            orderId: orderId,
            status: PaymentStatus.paid,
            amount: 50000,
            currency: 'IDR',
            reference: 'cs_9',
            checkoutReference: 'cs_9',
          ),
        ),
      );
      Future<void> unknown() async {
        for (final other in others) {
          expect(await paid(other), PaymentOutcome.unknownOrder, reason: other);
        }
      }

      await unknown();
      expect((await find())!.status, PaymentStatus.pending);
      expect(events, isEmpty);
      expect(await paid('ORDER-1'), PaymentOutcome.applied);
      await unknown();
      expect(
        await paid('ORDER-1'),
        // The log has room for one of two ids that are alike.
        loose ? PaymentOutcome.unchanged : PaymentOutcome.duplicate,
      );
      expect(events, hasLength(1));
      final alerts = [
        for (final record in log.records)
          if (record.level == LogLevel.error)
            (record.context['order_id'], record.context['order_on_record']),
      ];
      expect(alerts, [
        if (loose)
          for (final other in [...others, ...others]) (other, 'ORDER-1'),
      ]);
    });

    test('its checkout is refused before the gateway is asked, and nothing '
        'finds the other', () async {
      for (final other in others) {
        final started = checkout(orderId: other);
        if (!loose) {
          expect((await started).orderId, other);
          continue;
        }
        await expectLater(
          started,
          throwsA(
            isA<DaravelException>().having(
              (error) => error.message,
              'message',
              allOf(
                contains('[$other]'),
                contains('[ORDER-1]'),
                contains('not asked'),
              ),
            ),
          ),
        );
        expect(await app.run(() => Payment.find(other)), isNull);
        expect(
          await app.run(() => Payment.manager.reconcile(other)),
          PaymentOutcome.unknownOrder,
        );
      }
      expect(asked, hasLength(loose ? 1 : 4));
      expect((await find())!.reference, 'cs_1');
    });
  });

  test('a notification that says nothing of the payment leaves the record '
      'without a reference', () async {
    answer = (_, _) => null;
    await expectLater(checkout(), throwsA(anything));
    for (final (status, amount) in [(null, 50000), (PaymentStatus.paid, 1)]) {
      await app.run(
        () => Payment.manager.apply(
          PaymentEvent(
            gateway: 'stripe',
            eventId: 'evt_$amount',
            orderId: 'ORDER-1',
            status: status,
            amount: amount,
            currency: 'IDR',
            reference: 'pi_1',
          ),
        ),
      );
      expect((await find())!.starting, isTrue);
    }
  });

  test('a duplicate without a row of the order is thrown, not tried for '
      'ever', () async {
    await app.run(
      () => DB.statement(
        'CREATE UNIQUE INDEX one_name ON '
        '${PaymentManager.transactionsTable} (payer_name)',
      ),
    );
    Future<Object?> order(String id) => app.run(
      () => Payment.checkout(
        PaymentRequest(
          orderId: id,
          amount: 1,
          customer: const PaymentCustomer(name: 'Ivy'),
        ),
      ),
    );
    await order('ORDER-1');
    await expectLater(
      order('ORDER-2').timeout(const Duration(seconds: 5)),
      throwsA(isA<UniqueConstraintViolationException>()),
    );
    expect(asked, hasLength(1));
  });

  test('another gateway was asked after one gave no answer: its payment is '
      'found, and the order does not fail', () async {
    Clock.fake(DateTime.utc(2026, 12, 23, 8));
    answer = (n, request) => request.key == null ? (200, invoice(n)) : null;
    await expectLater(checkout(), throwsA(anything));
    await checkout(gateway: 'xendit');
    expect((await find())!.gateway, 'xendit');
    Clock.travel(const Duration(hours: 26));
    await app.run(
      () => Payment.manager.reconcile('ORDER-1', gateway: 'stripe'),
    );
    final stripe = await app.run(
      () => Payment.manager.find('ORDER-1', gateway: 'stripe'),
    );
    expect(stripe!.status, PaymentStatus.failed);
    expect(events, isEmpty);
    expect((await find())!.gateway, 'xendit');
  });

  test('other fields, or another amount: another key', () async {
    answer = (n, _) => n == 1 ? null : session(n);
    await expectLater(checkout(), throwsA(anything));
    expect((await checkout(amount: 60000)).reference, 'cs_2');
    expect(asked[1].key, isNot(asked[0].key));
    expect((await find())!.amount, 60000);
  });

  test('a refusal leaves no record; an error of the gateway does, and the '
      'next try has a new key', () async {
    answer = (n, _) => (400, {'error': 'no'});
    await expectLater(checkout(), throwsA(isA<PaymentGatewayException>()));
    expect(await find(), isNull);

    answer = (n, _) => (500, {'error': 'oops'});
    await expectLater(checkout(), throwsA(isA<PaymentGatewayException>()));
    expect((await find())!.starting, isTrue);
    answer = (n, _) => session(n);
    await checkout();
    expect(asked[2].key, isNot(asked[1].key));
  });

  test('an order that is paid, or has another amount, is refused before '
      'the gateway is asked', () async {
    await checkout();
    await expectLater(
      checkout(amount: 1),
      throwsA(isA<UniqueConstraintViolationException>()),
    );
    await notify(PaymentStatus.paid);
    await expectLater(
      checkout(),
      throwsA(isA<UniqueConstraintViolationException>()),
    );
    expect(asked, hasLength(1));
  });

  test('payment:check: a payment without an answer waits a day and an hour, '
      'is failed then, can be paid all the same, or started again', () async {
    answer = (n, _) => n == 1 ? null : session(n);
    final start = DateTime.utc(2026, 12, 23, 8);
    Clock.fake(start);
    await expectLater(checkout(), throwsA(anything));
    expect(await reconcile(), PaymentOutcome.unchanged);
    Clock.fake(start.add(const Duration(hours: 24, minutes: 59)));
    expect(await starting(), ['ORDER-1']);
    expect(await reconcile(), PaymentOutcome.unchanged);
    Clock.fake(start.add(const Duration(hours: 25, minutes: 1)));
    expect(await reconcile(), PaymentOutcome.applied);
    expect((await find())!.status, PaymentStatus.failed);
    expect(events.whereType<PaymentFailed>(), hasLength(1));
    expect(asked, hasLength(1), reason: 'Stripe needs the session id');
    expect(await starting(), isEmpty);

    // The end of the page nobody heard of leaves the order free.
    expect(
      await app.run(
        () => Payment.manager.apply(
          const PaymentEvent(
            gateway: 'stripe',
            eventId: 'evt_0',
            orderId: 'ORDER-1',
            status: PaymentStatus.expired,
            amount: 50000,
            currency: 'IDR',
            reference: 'cs_1',
            checkoutReference: 'cs_1',
          ),
        ),
      ),
      PaymentOutcome.ignored,
    );
    expect((await find())!.reference, isNull);
    expect((await checkout()).reference, 'cs_2');
    expect(asked[1].key, isNot(asked[0].key));
    expect((await find())!.status, PaymentStatus.pending);
    expect(await notify(PaymentStatus.paid), PaymentOutcome.applied);
  });

  test('payment:check: an answer of Midtrans that cannot be read does not end '
      'a payment', () async {
    Clock.fake(DateTime.utc(2026, 12, 23, 8));
    await app.run(() async {
      Payment.manager.register(MidtransGateway(serverKey: 'SB-Mid-server-x'));
      Http.fake({
        'app.sandbox.midtrans.com/*': Http.response(<String, Object?>{}, 500),
        'api.sandbox.midtrans.com/*': Http.response({
          'status_code': '200',
          'order_id': 'ORDER-1',
          'transaction_id': 'trx-1',
          'transaction_status': 'settlement',
          'gross_amount': '50000.00',
          'fraud_status': 1,
        }),
      });
      await expectLater(checkout(gateway: 'midtrans'), throwsA(anything));
      Clock.travel(const Duration(hours: 26));
      await expectLater(
        reconcile(),
        throwsA(
          isA<PaymentGatewayException>()
              .having((e) => e.status, 'status', 200)
              .having((e) => e.message, 'message', contains('fraud_status')),
        ),
      );
      expect((await find())!.status, PaymentStatus.pending);
      expect(events, isEmpty);
    });
  });

  test('PostgreSQL: payment:check does not end an attempt that began while '
      'it judged the one before', () async {
    Clock.fake(DateTime.utc(2026, 12, 23, 8));
    answer = (_, _) => null;
    await expectLater(checkout(), throwsA(anything));
    Clock.fake(DateTime.utc(2026, 12, 24, 10));
    final outcome = await app.run(() async {
      final locked = Completer<void>();
      final free = Completer<void>();
      // As another checkout: a new attempt, here with its answer at once.
      final again = DB.transaction(() async {
        await DB.table(PaymentManager.transactionsTable).update({
          'gateway_reference': 'cs_9',
          'metadata': jsonEncode({
            '_checkout': {
              'key': 'another',
              'at': Clock.now().toIso8601String(),
              'url': 'https://checkout.stripe.com/c/9',
            },
          }),
          'updated_at': Clock.now().toUtc(),
        });
        locked.complete();
        await free.future;
      });
      await locked.future;
      // Reads the old attempt, and waits for the row.
      final judged = reconcile();
      await Future<void>.delayed(const Duration(milliseconds: 400));
      free.complete();
      await again;
      return judged;
    });
    expect(outcome, PaymentOutcome.unchanged);
    expect((await find())!.status, PaymentStatus.pending);
    expect(events, isEmpty);
  }, skip: env['DB_CONNECTION'] == 'pgsql' ? null : 'PostgreSQL only');

  test('Xendit: an invoice it made and could not tell of is found, not '
      'made again', () async {
    answer = (_, request) =>
        request.method == 'POST' ? null : (200, [invoice(1)]);
    await expectLater(checkout(gateway: 'xendit'), throwsA(anything));
    expect((await checkout(gateway: 'xendit')).reference, 'inv-1');
    expect([for (final one in asked) one.method], ['POST', 'GET']);
    expect(asked.last.uri.queryParameters, {'external_id': 'ORDER-1'});
  });

  group('Xendit, asked again: ', () {
    /// The requests that would make an invoice.
    int made() => asked.where((one) => one.method == 'POST').length;

    for (final (status, listed) in [('PAID', 1), ('SETTLED', 2)]) {
      test('an invoice that is $status is recorded, and no other is '
          'made', () async {
        answer = (n, request) => request.method == 'GET'
            // The newest first: one that is still open beside the paid one.
            ? (
                200,
                [
                  if (listed == 2) invoice(9),
                  {...invoice(1), 'status': status},
                ],
              )
            : (200, invoice(n));
        for (var i = 0; i < 2; i++) {
          await expectLater(
            checkout(gateway: 'xendit'),
            throwsA(isA<UniqueConstraintViolationException>()),
            reason: 'as for any order that is paid',
          );
        }
        expect(made(), 1, reason: 'the one without an answer');
        final payment = (await find())!;
        expect(
          (payment.status, payment.reference),
          (PaymentStatus.paid, 'inv-1'),
        );
        expect((events.single as PaymentPaid).payment.reference, 'inv-1');
      });
    }

    test('an invoice paid with another amount: an alert, and no other is '
        'made', () async {
      answer = (n, request) => request.method == 'GET'
          ? (
              200,
              [
                {...invoice(1, amount: 60000), 'status': 'PAID'},
              ],
            )
          : (200, invoice(n));
      for (var i = 0; i < 2; i++) {
        await expectLater(
          checkout(gateway: 'xendit').timeout(const Duration(seconds: 5)),
          throwsA(
            isA<DaravelException>().having(
              (error) => error.message,
              'message',
              allOf(contains('ORDER-1'), contains('amountMismatch')),
            ),
          ),
        );
      }
      expect(made(), 1);
      expect(events, everyElement(isA<PaymentAmountMismatch>()));
      expect(events, hasLength(2));
      expect((await find())!.starting, isTrue);
    });

    setUp(() async {
      Clock.fake(DateTime.utc(2026, 12, 23, 8));
      answer = (_, _) => null;
      await expectLater(checkout(gateway: 'xendit'), throwsA(anything));
    });

    test('the search does not use up the time of the invoice', () async {
      final making = Completer<void>();
      final free = Completer<void>();
      answer = (n, request) async {
        if (request.method == 'GET') {
          Clock.travel(const Duration(seconds: 25));
          return (200, <Object?>[]);
        }
        if (!making.isCompleted) {
          making.complete();
          await free.future;
        }
        return (200, invoice(n));
      };
      final first = checkout(gateway: 'xendit');
      await making.future;
      Clock.travel(const Duration(seconds: 16));
      final second = checkout(gateway: 'xendit');
      await Future<void>.delayed(const Duration(milliseconds: 400));
      free.complete();
      expect((await first).reference, (await second).reference);
      expect(made(), 2, reason: 'one without an answer, and one');
    });

    test('a search that another call overtakes makes no invoice', () async {
      final searching = Completer<void>();
      final free = Completer<void>();
      answer = (n, request) async {
        if (request.method == 'GET') {
          if (!searching.isCompleted) {
            searching.complete();
            await free.future;
          }
          return (200, <Object?>[]);
        }
        return (200, invoice(n));
      };
      final first = checkout(gateway: 'xendit');
      await searching.future;
      Clock.travel(const Duration(seconds: 41));
      final second = await checkout(gateway: 'xendit');
      free.complete();
      expect((await first).reference, second.reference);
      expect(made(), 2, reason: 'one without an answer, and one');
    });
  });

  group('a notification about another payment of the order:', () {
    late MemoryHandler log;

    setUp(() async {
      log = MemoryHandler();
      app.container.make<Logger>().addHandler(log);
      answer = (_, _) => (200, invoice(7));
      await checkout(gateway: 'xendit');
    });

    /// As the callback of Xendit.
    Future<String> tell(String status, int n, {num amount = 50000}) async {
      final response = await app.handle(
        Request.fake(
          method: 'POST',
          path: '/payments/webhook/xendit',
          headers: {'x-callback-token': 'tok'},
          body: jsonEncode({...invoice(n, amount: amount), 'status': status}),
        ),
      );
      expect(response.status, 200);
      final body = jsonDecode(await response.bodyText()) as Map;
      return '${body['status']}';
    }

    Future<(PaymentStatus, String?)> onRecord() async {
      final payment = (await find())!;
      return (payment.status, payment.reference);
    }

    List<String> errors() => [
      for (final record in log.records)
        if (record.level == LogLevel.error)
          '${record.message.split(':').first}: '
              '${record.context['event_reference']}, on record '
              '${record.context['reference']}',
    ];

    test('its end changes nothing, whatever its amount', () async {
      expect(await tell('EXPIRED', 6), 'ignored');
      expect(await tell('EXPIRED', 5, amount: 60000), 'ignored');
      expect(await onRecord(), (PaymentStatus.pending, 'inv-7'));
      expect(await tell('EXPIRED', 7), 'applied');
      expect(await onRecord(), (PaymentStatus.expired, 'inv-7'));
      expect(errors(), isEmpty);
    });

    test('paid first: it is the payment on record', () async {
      expect(await tell('PAID', 6), 'applied');
      expect(await onRecord(), (PaymentStatus.paid, 'inv-6'));
      expect((events.single as PaymentPaid).payment.reference, 'inv-6');
      expect(await tell('EXPIRED', 7), 'ignored');
      expect(await onRecord(), (PaymentStatus.paid, 'inv-6'));
      expect(errors(), isEmpty);
    });

    test('paid as well: an event and an error, once', () async {
      expect(await tell('PAID', 7), 'applied');
      events.clear();
      expect(await tell('PAID', 6), 'unchanged');
      expect(await onRecord(), (PaymentStatus.paid, 'inv-7'));
      final twice = events.single as PaymentPaidTwice;
      expect(twice.payment.reference, 'inv-7');
      expect(twice.event.checkoutReference, 'inv-6');
      expect(await tell('PAID', 6), 'duplicate');
      expect(await tell('PAID', 7), 'duplicate');
      expect(events, hasLength(1));
      expect(errors(), ['Order paid twice: inv-6, on record inv-7']);
    });

    test('paid with another amount: an event and an error', () async {
      expect(await tell('PAID', 6, amount: 60000), 'amountMismatch');
      expect(await onRecord(), (PaymentStatus.pending, 'inv-7'));
      expect(events.single, isA<PaymentAmountMismatch>());
      expect(errors(), [
        'Payment notification with another amount or currency: '
            'inv-6, on record inv-7',
      ]);
    });
  });

  test('Xendit: the first invoice is paid while the second is made: both '
      'are seen', () async {
    answer = (_, _) => null;
    await expectLater(checkout(gateway: 'xendit'), throwsA(anything));
    PaymentEvent paid(String reference) => PaymentEvent(
      gateway: 'xendit',
      eventId: '$reference:PAID',
      orderId: 'ORDER-1',
      status: PaymentStatus.paid,
      amount: 50000,
      currency: 'IDR',
      reference: reference,
      checkoutReference: reference,
    );
    Future<PaymentOutcome> tell(String reference) =>
        app.run(() => Payment.manager.apply(paid(reference)));
    answer = (n, request) async {
      if (request.method == 'GET') {
        return (200, <Object?>[]);
      }
      expect(await tell('inv-1'), PaymentOutcome.applied);
      return (200, invoice(n));
    };
    await checkout(gateway: 'xendit');
    expect((await find())!.status, PaymentStatus.paid);
    expect((await find())!.reference, 'inv-1');
    expect(await tell('inv-3'), PaymentOutcome.unchanged);
    expect(events.last, isA<PaymentPaidTwice>());
  });

  test('without a checkoutReference the order alone decides', () async {
    answer = (_, _) => (200, invoice(7));
    await checkout(gateway: 'xendit');
    Future<PaymentOutcome> tell(PaymentStatus status, String reference) =>
        app.run(
          () => Payment.manager.apply(
            PaymentEvent(
              gateway: 'xendit',
              eventId: '$reference:${status.name}',
              orderId: 'ORDER-1',
              status: status,
              amount: 50000,
              reference: reference,
            ),
          ),
        );
    expect(await tell(PaymentStatus.failed, 'tx-1'), PaymentOutcome.applied);
    expect(await tell(PaymentStatus.paid, 'tx-2'), PaymentOutcome.applied);
    expect((await find())!.reference, 'inv-7');
    expect(await tell(PaymentStatus.paid, 'tx-3'), PaymentOutcome.unchanged);
    expect(events.whereType<PaymentPaidTwice>(), isEmpty);
  });

  /// A checkout that is cancelled once its first transaction has committed.
  Future<void> cancelled() => app.run(() async {
    final token = CancellationToken();
    final remove = DB.listenTransactions((event) {
      if (event is DbTransactionCommitted) {
        token.cancel();
      }
    });
    try {
      await expectLater(
        token.run(
          () => Payment.checkout(
            const PaymentRequest(orderId: 'ORDER-1', amount: 50000),
          ),
        ),
        throwsA(isA<OperationCancelledException>()),
      );
    } finally {
      remove();
    }
  });

  test('cancelled before the gateway is asked: no record', () async {
    await cancelled();
    expect(asked, isEmpty);
    expect(await find(), isNull);
  });

  test('cancelled while the gateway is asked: recorded all the same', () async {
    final token = CancellationToken();
    answer = (n, _) {
      token.cancel();
      return session(n);
    };
    await token.run(checkout);
    expect((await find())!.reference, 'cs_1');
  });

  test('the answer cannot be recorded: the customer gets the page, and the '
      'log what finds the payment', () async {
    final log = MemoryHandler();
    app.container.make<Logger>().addHandler(log);
    answer = (n, _) async {
      await app.run(
        () => DB.statement('DROP TABLE ${PaymentManager.transactionsTable}'),
      );
      return session(n);
    };
    expect((await checkout()).reference, 'cs_1');
    final line = log.records.singleWhere((r) => r.level == LogLevel.error);
    expect(line.message, startsWith('Payment started'));
    expect(line.context, {
      ...line.context,
      'gateway': 'stripe',
      'order_id': 'ORDER-1',
      'reference': 'cs_1',
    });
    expect('${line.context} ${line.error}', isNot(contains('sk_test')));
  });

  test('the answer cannot be recorded and the turn is over: no page beside '
      'that of the call that took over', () async {
    final log = MemoryHandler();
    app.container.make<Logger>().addHandler(log);
    Clock.fake(DateTime.utc(2026, 12, 23, 8));
    final asking = Completer<void>();
    final free = Completer<void>();
    answer = (n, _) async {
      if (n == 1) {
        asking.complete();
        await free.future;
      }
      return session(n);
    };
    final first = expectLater(
      checkout(),
      throwsA(
        isA<DaravelException>().having(
          (error) => error.message,
          'message',
          allOf(contains('ORDER-1'), contains('cs_1')),
        ),
      ),
    );
    await asking.future;
    Clock.travel(const Duration(seconds: 41));
    expect((await checkout(amount: 60000)).reference, 'cs_2');
    await app.run(
      () => DB.statement('DROP TABLE ${PaymentManager.transactionsTable}'),
    );
    free.complete();
    await first;
    final line = log.records.singleWhere((r) => r.level == LogLevel.error);
    expect(line.message, startsWith('Payment started'));
    expect(line.context['reference'], 'cs_1');
  });

  test('cancelled before the gateway is asked again: nobody waits', () async {
    answer = (_, _) => null;
    await expectLater(checkout(), throwsA(anything));
    await cancelled();
    expect(asked, hasLength(1));
    expect((await find())!.starting, isTrue);
    answer = (n, _) => session(n);
    await checkout().timeout(const Duration(seconds: 5));
    expect({for (final one in asked) one.key}, hasLength(1));
  });

  test(
    'payment:check finds the invoice of a payment without an answer',
    () async {
      answer = (_, _) => null;
      await expectLater(checkout(gateway: 'xendit'), throwsA(anything));
      answer = (_, _) => (200, <Object?>[]);
      expect(await reconcile(), PaymentOutcome.unchanged);
      answer = (_, _) => (
        200,
        [
          {
            'id': 'inv-1',
            'external_id': 'ORDER-1',
            'status': 'PAID',
            'amount': 50000,
            'currency': 'IDR',
          },
        ],
      );
      expect(await reconcile(), PaymentOutcome.applied);
      expect((await find())!.status, PaymentStatus.paid);
      expect((await find())!.reference, 'inv-1');
    },
  );

  test(
    'payment:check --starting: one that fails does not stop the others',
    () async {
      answer = (_, _) => null;
      Clock.fake(DateTime.utc(2026, 12, 23, 8));
      await expectLater(checkout(gateway: 'xendit'), throwsA(anything));
      await expectLater(checkout(), throwsA(anything));
      Clock.fake(DateTime.utc(2026, 12, 24, 10));
      // Xendit is still down.
      answer = (_, _) => (503, 'down');
      final code = await DartisanRunner(
        () => app,
        commands: paymentCommands,
      ).run(['payment:check', '--starting']);
      expect(code, 1);
      Future<PaymentRecord?> of(String gateway) =>
          app.run(() => Payment.manager.find('ORDER-1', gateway: gateway));
      expect((await of('stripe'))!.status, PaymentStatus.failed);
      expect((await of('xendit'))!.starting, isTrue);
    },
  );

  test('a record of 1.30 is as it was: no second checkout, and '
      'payment:check asks', () async {
    await app.run(
      () => DB.table(PaymentManager.transactionsTable).insert({
        'order_id': 'ORDER-1',
        'gateway': 'stripe',
        'gateway_reference': 'cs_1',
        'amount': 50000,
        'currency': 'IDR',
        'status': 'pending',
        'metadata': null,
      }),
    );
    expect((await find())!.starting, isFalse);
    await expectLater(
      checkout(),
      throwsA(isA<UniqueConstraintViolationException>()),
    );
    expect(asked, isEmpty);
    answer = (_, _) => (
      200,
      {
        'id': 'cs_1',
        'client_reference_id': 'ORDER-1',
        'status': 'complete',
        'payment_status': 'paid',
        'amount_total': 5000000,
        'currency': 'idr',
      },
    );
    expect(await reconcile(), PaymentOutcome.applied);
  });
}
