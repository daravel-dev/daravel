import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:daravel_payments/commands.dart';
import 'package:daravel_payments/daravel_payments.dart';
import 'package:test/test.dart';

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
    dir.deleteSync(recursive: true);
  });

  Future<PaymentCheckout> checkout({
    num amount = 50000,
    String gateway = 'stripe',
  }) => app.run(
    () => Payment.checkout(
      PaymentRequest(
        orderId: 'ORDER-1',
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

  test('one in a transaction does not wait for one outside, whose answer is '
      'recorded', () async {
    final asking = Completer<void>();
    final free = Completer<void>();
    answer = (n, _) async {
      asking.complete();
      await free.future;
      return session(n);
    };
    final first = checkout();
    await asking.future;
    final watch = Stopwatch()..start();
    await expectLater(
      app.run(
        () => DB.transaction(
          () => Payment.checkout(
            const PaymentRequest(orderId: 'ORDER-1', amount: 50000),
          ),
          timeout: const Duration(seconds: 5),
        ),
      ),
      throwsA(isA<UniqueConstraintViolationException>()),
    );
    expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
    free.complete();
    expect((await first).reference, 'cs_1');
    expect((await find())!.reference, 'cs_1');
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

  test('tried again in a transaction that is given up: the record of the '
      'first try gets the answer', () async {
    answer = (_, _) => null;
    await expectLater(checkout(), throwsA(anything));
    answer = (n, _) async {
      await Future<void>.delayed(const Duration(milliseconds: 300));
      return session(n);
    };
    await expectLater(
      app.run(
        () => DB.transaction(
          () => Payment.checkout(
            const PaymentRequest(orderId: 'ORDER-1', amount: 50000),
          ),
          timeout: const Duration(milliseconds: 150),
        ),
      ),
      throwsA(isA<TransactionTimeoutException>()),
    );
    final watch = Stopwatch()..start();
    while ((await find())!.reference == null &&
        watch.elapsed < const Duration(seconds: 5)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect((await find())!.reference, 'cs_2');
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

  test('PostgreSQL, REPEATABLE READ: the order of a transaction that '
      'committed since is a duplicate', () async {
    final started = Completer<void>();
    final commit = Completer<void>();
    Future<void> pay() =>
        Payment.checkout(const PaymentRequest(orderId: 'ORDER-1', amount: 1));
    final first = app.run(
      () => DB.transaction(() async {
        await pay();
        started.complete();
        await commit.future;
      }),
    );
    await started.future;
    final second = expectLater(
      app
          .run(
            () => DB.transaction(() async {
              await DB.statement(
                'SET TRANSACTION ISOLATION LEVEL REPEATABLE READ',
              );
              await DB.table(PaymentManager.transactionsTable).count();
              await pay();
            }),
          )
          .timeout(const Duration(seconds: 5)),
      throwsA(isA<UniqueConstraintViolationException>()),
    );
    await Future<void>.delayed(const Duration(milliseconds: 300));
    commit.complete();
    await first;
    await second;
    expect(asked, hasLength(1));
  }, skip: env['DB_CONNECTION'] == 'pgsql' ? null : 'PostgreSQL only');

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

    expect((await checkout()).reference, 'cs_2');
    expect(asked[1].key, isNot(asked[0].key));
    expect((await find())!.status, PaymentStatus.pending);
    expect(await notify(PaymentStatus.paid), PaymentOutcome.applied);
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

  test('the end of an invoice that is not on record is not that of the '
      'payment', () async {
    answer = (n, _) => (200, invoice(7));
    await checkout(gateway: 'xendit');
    Future<PaymentOutcome> tell(PaymentStatus status, String reference) =>
        app.run(
          () => Payment.manager.apply(
            PaymentEvent(
              gateway: 'xendit',
              eventId: '$reference:$status',
              orderId: 'ORDER-1',
              status: status,
              amount: 50000,
              currency: 'IDR',
              reference: reference,
            ),
          ),
        );
    expect(await tell(PaymentStatus.expired, 'inv-6'), PaymentOutcome.ignored);
    expect((await find())!.status, PaymentStatus.pending);
    expect(await tell(PaymentStatus.expired, 'inv-7'), PaymentOutcome.applied);
    // Money that came is money that came.
    expect(await tell(PaymentStatus.paid, 'inv-6'), PaymentOutcome.applied);
  });

  /// A checkout that is cancelled once its first transaction has committed.
  Future<void> cancelled({bool inTransaction = false}) => app.run(() async {
    final token = CancellationToken();
    final remove = DB.listenTransactions((event) {
      if (event is DbTransactionCommitted) {
        token.cancel();
      }
    });
    try {
      await expectLater(
        token.run(() {
          Future<PaymentCheckout> start() => Payment.checkout(
            PaymentRequest(orderId: 'ORDER-1', amount: 50000),
            gateway: 'stripe',
          );
          return inTransaction ? DB.transaction(start) : start();
        }),
        throwsA(isA<OperationCancelledException>()),
      );
    } finally {
      remove();
    }
  });

  for (final inTransaction in [false, true]) {
    test('cancelled before the gateway is asked'
        '${inTransaction ? ', in a transaction' : ''}: no record', () async {
      final log = MemoryHandler();
      app.container.make<Logger>().addHandler(log);
      await cancelled(inTransaction: inTransaction);
      expect(asked, isEmpty);
      expect(await find(), isNull);
      expect([
        for (final record in log.records)
          if (record.message.contains('payment')) record.message,
      ], isEmpty);
    });
  }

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
