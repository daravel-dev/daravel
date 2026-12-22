// ignore_for_file: invalid_use_of_internal_member (the limit of a callback)
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:daravel_payments/daravel_payments.dart';
import 'package:test/test.dart';

/// A payment the gateway has made is on record, also when the transaction
/// around `Payment.checkout` was given up by a cancel or a timeout: its
/// notification would find no order otherwise.
///
/// On SQLite, and with `DARAVEL_TEST_PG` and `DARAVEL_TEST_MYSQL` (as
/// webhook_concurrency_test.dart) on those, with a single connection each:
/// the record must not wait for the transaction it replaces.
Map<String, String> _mysql(String url) {
  final uri = Uri.parse(url);
  final user = uri.userInfo.split(':');
  return {
    'DB_CONNECTION': 'mysql',
    'DB_HOST': uri.host,
    'DB_PORT': '${uri.hasPort ? uri.port : 3306}',
    'DB_DATABASE': uri.pathSegments.isEmpty ? '' : uri.pathSegments.first,
    'DB_USERNAME': user.first,
    'DB_PASSWORD': user.length > 1 ? user[1] : '',
  };
}

final class _Receipt extends Job {
  const _Receipt();

  @override
  String get jobName => 'receipt';

  @override
  String get uniqueId => 'ORDER-1';

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) async {}
}

void main() {
  final environment = Platform.environment;
  final databases = <String, (bool, Map<String, String> Function(String dir))>{
    'SQLite': (true, (dir) => {'DB_DATABASE': '$dir/app.sqlite'}),
    'PostgreSQL': (
      environment['DARAVEL_TEST_PG'] != null,
      (_) => {
        'DB_CONNECTION': 'pgsql',
        'DB_URL': environment['DARAVEL_TEST_PG']!,
        'DB_POOL_SIZE': '1',
      },
    ),
    'MySQL': (
      environment['DARAVEL_TEST_MYSQL'] != null,
      (_) => {
        ..._mysql(environment['DARAVEL_TEST_MYSQL']!),
        'DB_POOL_SIZE': '1',
      },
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
  // A second transaction on the default connection needs a second one.
  final (available, env) = databases['PostgreSQL']!;
  group(
    'PostgreSQL, two connections',
    () => _tests(
      (dir) => {
        ...env(dir),
        'DB_DATABASE': '$dir/other.sqlite',
        'DB_POOL_SIZE': '2',
      },
      nested: true,
    ),
    skip: available ? false : 'no PostgreSQL server given',
  );
}

/// With [nested], only the test of transactions on two connections.
void _tests(
  Map<String, String> Function(String dir) env, {
  bool nested = false,
}) {
  late Directory dir;
  late HttpServer gateway;
  late Application app;
  late MemoryHandler log;
  late List<PaymentPaid> paid;

  /// How often the gateway was.
  late int asked;

  /// Completed by a test: the gateway answers then.
  late Completer<void> answer;

  /// Completed by a test: a body that has its checkout goes on then.
  late Completer<void> goOn;

  /// What `Payment.checkout` ended with, null for a checkout.
  late Completer<Object?> ended;

  Future<void> checkout() async {
    try {
      await Payment.checkout(
        const PaymentRequest(orderId: 'ORDER-1', amount: 50000),
      );
      ended.complete(null);
    } on Object catch (error) {
      ended.complete(error);
      rethrow;
    }
  }

  Future<void> order() => DB.table('shop_orders').insert({'number': 'ORDER-1'});

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('daravel_payments_');
    log = MemoryHandler();
    paid = [];
    asked = 0;
    answer = Completer<void>();
    goOn = Completer<void>();
    ended = Completer<Object?>();
    gateway = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    gateway.listen((request) async {
      asked++;
      await request.drain<void>();
      await answer.future;
      request.response
        ..headers.contentType = ContentType.json
        ..write(
          jsonEncode({
            'id': 'inv-1',
            'invoice_url': 'https://checkout.xendit.co/web/inv-1',
            'status': 'PENDING',
          }),
        );
      await request.response.close();
    });
    void route(Router router, String path, Future<void> Function() body) =>
        router
            .post(path, (Request request) async {
              await body();
              return Response.noContent();
            })
            .timeout(const Duration(milliseconds: 300));
    app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'LOG_CHANNEL': 'null',
          'PAYMENT_GATEWAY': 'xendit',
          'HTTP_CANCEL_ON_TIMEOUT': 'enforce',
          'QUEUE_CONNECTION': 'memory',
          'QUEUE_UNIQUE_LOCK_STORE': 'database',
          ...env(dir.path),
        })
        .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
        .withPayments()
        .withEvents((events) => events.listen<PaymentPaid>(paid.add))
        .withRouting(
          apiPrefix: '',
          api: (router) {
            route(router, '/plain', checkout);
            route(
              router,
              '/transaction',
              () => DB.transaction(() async {
                await order();
                await checkout();
                await goOn.future;
              }),
            );
            route(
              router,
              '/savepoint',
              () => DB.transaction(() async {
                await order();
                await DB.transaction(checkout);
                await goOn.future;
              }),
            );
          },
        )
        .create();
    await app.boot();
    app.container.make<Logger>().addHandler(log);
    await app.run(() async {
      final schema = await Schema.builder();
      await const CreatePaymentTables().down(schema);
      await const CreatePaymentTables().up(schema);
      await DB.statement('DROP TABLE IF EXISTS shop_orders');
      await DB.statement('CREATE TABLE shop_orders (number VARCHAR(40))');
      Payment.manager.register(
        XenditGateway(
          secretKey: 'xnd_dev',
          callbackToken: 'tok',
          baseUrl: 'http://127.0.0.1:${gateway.port}',
        ),
      );
    });
  });
  tearDown(() async {
    for (final held in [answer, goOn]) {
      if (!held.isCompleted) {
        held.complete();
      }
    }
    await app.run(() async {
      await const CreatePaymentTables().down(await Schema.builder());
      await DB.statement('DROP TABLE IF EXISTS shop_orders');
    });
    await app.shutdown();
    await gateway.close(force: true);
    Container.setRoot(null);
    dir.deleteSync(recursive: true);
  });

  Future<PaymentRecord?> find() =>
      app.run<PaymentRecord?>(() => Payment.find('ORDER-1'));

  Future<void> until(FutureOr<bool> Function() condition, int seconds) async {
    final watch = Stopwatch()..start();
    while (!await condition()) {
      if (watch.elapsed > Duration(seconds: seconds)) {
        fail('not within $seconds s');
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  Future<int> orders() => app.run(() => DB.table('shop_orders').count());

  /// The lines about a payment that needs a person.
  List<LogRecord> lines(LogLevel level) => [
    for (final record in log.records)
      if (record.level == level && record.message.startsWith('Payment '))
        record,
  ];

  const named = {
    'gateway': 'xendit',
    'order_id': 'ORDER-1',
    'reference': 'inv-1',
  };

  Future<(int, String)> notifyPaid() async {
    final response = await app.handle(
      Request.fake(
        method: 'POST',
        path: '/payments/webhook/xendit',
        headers: {'x-callback-token': 'tok'},
        body: jsonEncode({
          'id': 'inv-1',
          'external_id': 'ORDER-1',
          'status': 'PAID',
          'amount': 50000,
          'currency': 'IDR',
        }),
      ),
    );
    return (response.status, await response.bodyText());
  }

  Future<int> post(String path) async =>
      (await app.handle(Request.fake(method: 'POST', path: path))).status;

  if (nested) {
    test('around the one that ran past its timeout, one on another '
        'connection and one on this: recorded', () async {
      await app.run(
        () => DB.transaction(() async {
          await order();
          await DB.transaction(() async {
            try {
              await DB.transaction(
                checkout,
                timeout: const Duration(milliseconds: 100),
              );
            } on TransactionTimeoutException {
              answer.complete();
              await ended.future;
            }
            await until(() => log.records.isNotEmpty, 3);
          }, connection: 'sqlite');
        }),
      );
      expect(lines(.warning).single.context, named);
      expect((await find())?.reference, 'inv-1');
      expect(await orders(), 1);
    });
    return;
  }

  test('no transaction: recorded, nothing to say', () async {
    expect(await post('/plain'), 503);
    answer.complete();
    expect(await ended.future, isNull);
    expect((await find())?.reference, 'inv-1');
    expect(lines(.warning) + lines(.error), isEmpty);
  });

  for (final path in ['/transaction', '/savepoint']) {
    test('$path, cancelled while the gateway is asked: recorded after the '
        'rollback, and the notification applies', () async {
      expect(await post(path), 503);
      answer.complete();
      expect(await ended.future, isA<OperationCancelledException>());
      // Less than SQLite waits for a lock: it does not wait for itself.
      await until(() => lines(.warning).isNotEmpty, 3);

      expect((await find())?.reference, 'inv-1');
      expect(
        lines(.warning).single.context,
        containsPair('order_id', 'ORDER-1'),
      );
      expect(
        lines(.warning).single.context,
        containsPair('reference', 'inv-1'),
      );
      expect(lines(.error), isEmpty);
      expect(await orders(), 0, reason: 'rolled back');
      expect(await notifyPaid(), (200, '{"status":"applied"}'));
      expect((await find())?.status, PaymentStatus.paid);
      expect(paid.single.payment.orderId, 'ORDER-1');
    });

    test('$path, cancelled after the checkout, before the commit: recorded '
        'all the same', () async {
      answer.complete();
      expect(await post(path), 503);
      expect(await ended.future, isNull);
      await until(() => lines(.warning).isNotEmpty, 3);
      expect((await find())?.reference, 'inv-1');
      expect(await orders(), 0);
    });
  }

  test('the transaction ran past its own timeout meanwhile', () async {
    await app.run(
      () => expectLater(
        DB.transaction(() async {
          await order();
          await checkout();
        }, timeout: const Duration(milliseconds: 100)),
        throwsA(isA<TransactionTimeoutException>()),
      ),
    );
    answer.complete();
    await until(() => lines(.warning).isNotEmpty, 3);
    expect((await find())?.reference, 'inv-1');
    expect(await orders(), 0);
  });

  test('the transaction ran past its own timeout after the checkout: recorded '
      'all the same', () async {
    answer.complete();
    await app.run(
      () => expectLater(
        DB.transaction(() async {
          await checkout();
          await goOn.future;
        }, timeout: const Duration(milliseconds: 500)),
        throwsA(isA<TransactionTimeoutException>()),
      ),
    );
    expect(await ended.future, isNull);
    await until(() => lines(.warning).isNotEmpty, 3);
    expect((await find())?.reference, 'inv-1');
  });

  // The transaction of a callback is given up when it runs no query while
  // other work waits for it: the gateway, or what follows the checkout, is
  // slower than that.
  for (final slow in ['gateway', 'work after the checkout']) {
    for (final waiting in ['a query', 'a savepoint']) {
      test('in a callback of a savepoint, with a slow $slow, while $waiting '
          'waits: recorded', () async {
        final limit = DatabaseManager.callbackWaitLimit;
        DatabaseManager.callbackWaitLimit = const Duration(milliseconds: 300);
        addTearDown(() => DatabaseManager.callbackWaitLimit = limit);
        if (slow != 'gateway') {
          answer.complete();
        }
        final began = Completer<void>();
        await app.run(
          () => DB.transaction(() async {
            final inner = DB
                .transaction<void>(() async {
                  DB.afterRollback(
                    () => DB.transaction(() async {
                      began.complete();
                      await checkout();
                      await goOn.future;
                    }),
                  );
                  throw const FormatException('out of stock');
                })
                .catchError(
                  (Object _) {},
                  test: (error) => error is FormatException,
                );
            if (waiting == 'a query') {
              await began.future;
              await order();
            } else {
              await DB.transaction(order);
            }
            await inner;
          }),
        );
        if (slow == 'gateway') {
          answer.complete();
        }
        await until(() => lines(.warning).isNotEmpty, 3);
        expect((await find())?.reference, 'inv-1');
        expect(await orders(), 1);
        expect(lines(.error), isEmpty);
        expect((await notifyPaid()).$1, 200);
        expect((await find())?.status, PaymentStatus.paid);
      });
    }
  }

  final rules = <String, (void Function(), Matcher)>{
    'a nested transaction left open': (
      () => DB.transaction(() => goOn.future).ignore(),
      isStateError,
    ),
    // There is no table for the locks.
    'a unique lock that cannot be taken': (
      () => unawaited(Queue.dispatch(const _Receipt())),
      isA<QueryException>(),
    ),
  };
  for (final MapEntry(key: rule, value: (breaks, error)) in rules.entries) {
    test('the framework rolls back after the checkout, for $rule: '
        'recorded', () async {
      answer.complete();
      await app.run(
        () => expectLater(
          DB.transaction(() async {
            await checkout();
            breaks();
          }),
          throwsA(error),
        ),
      );
      await until(() => lines(.warning).isNotEmpty, 3);
      expect((await find())?.reference, 'inv-1');
    });
  }

  test('the commit fails: recorded', () async {
    answer.complete();
    await app.run(() async {
      if ((await DB.manager.executor()).dialect == SqlDialect.mysql) {
        markTestSkipped('MySQL checks no constraint at the commit');
        return;
      }
      await DB.statement('DROP TABLE IF EXISTS shop_lines');
      await DB.statement('DROP TABLE IF EXISTS shop_items');
      await DB.statement('CREATE TABLE shop_items (id INTEGER PRIMARY KEY)');
      await DB.statement(
        'CREATE TABLE shop_lines (item INTEGER REFERENCES shop_items (id) '
        'DEFERRABLE INITIALLY DEFERRED)',
      );
      await expectLater(
        DB.transaction(() async {
          await checkout();
          await DB.table('shop_lines').insert({'item': 7});
        }),
        throwsA(anything),
      );
      expect(await ended.future, isNull);
      expect(await DB.table('shop_lines').count(), 0);
      await until(() => lines(.warning).isNotEmpty, 3);
      expect((await find())?.reference, 'inv-1');
      await DB.statement('DROP TABLE shop_lines');
      await DB.statement('DROP TABLE shop_items');
    });
  });

  test('the transaction ran past its timeout before the checkout: the '
      'gateway is not asked', () async {
    answer.complete();
    await app.run(
      () => expectLater(
        DB.transaction(() async {
          await goOn.future;
          await checkout();
        }, timeout: const Duration(milliseconds: 100)),
        throwsA(isA<TransactionTimeoutException>()),
      ),
    );
    goOn.complete();
    expect(await ended.future, isNotNull);
    expect(asked, 0);
    expect(await find(), isNull);
  });

  for (final commits in [true, false]) {
    test('only a savepoint ran past its timeout: recorded once the '
        'transaction around it has ${commits ? 'committed' : 'failed'}, '
        'which it does not touch', () async {
      Future<void> outer() => DB.transaction(() async {
        try {
          await DB.transaction(
            checkout,
            timeout: const Duration(milliseconds: 100),
          );
        } on TransactionTimeoutException {
          answer.complete();
          await ended.future;
        }
        await order();
        expect(lines(.warning), isEmpty);
        if (!commits) {
          throw const FormatException('out of stock');
        }
      });
      await app.run(
        () => commits ? outer() : expectLater(outer(), throwsFormatException),
      );
      await until(() => lines(.warning).isNotEmpty, 3);
      expect((await find())?.reference, 'inv-1');
      expect(await orders(), commits ? 1 : 0);
      expect(lines(.error), isEmpty);
    });
  }

  test('the order has a payment on record already: the same checkout, and '
      'the transaction around it goes on', () async {
    answer.complete();
    await app.run(checkout);
    ended = Completer<Object?>();
    await app.run(
      () => DB.transaction(() async {
        await checkout();
        await order();
      }),
    );
    expect(await ended.future, isNull);
    expect(asked, 1);
    expect(await orders(), 1);
    expect(lines(.warning) + lines(.error), isEmpty);
  });

  test('a transaction that commits, or that its body rolls back, is left '
      'alone: the order can be paid again', () async {
    answer.complete();
    await app.run(
      () => expectLater(
        DB.transaction(() async {
          await checkout();
          throw const FormatException('out of stock');
        }),
        throwsFormatException,
      ),
    );
    expect(await find(), isNull);

    ended = Completer<Object?>();
    await app.run(() => DB.transaction(checkout));
    expect((await find())?.reference, 'inv-1');
    expect(lines(.warning) + lines(.error), isEmpty);
  });

  test('a record that cannot be written is one error with what finds the '
      'payment', () async {
    expect(await post('/transaction'), 503);
    await app.run(
      () => DB.statement('DROP TABLE ${PaymentManager.transactionsTable}'),
    );
    answer.complete();
    await until(() => lines(.error).isNotEmpty, 3);
    final line = lines(.error).single;
    expect(line.context, {...line.context, ...named});
    expect(
      '${line.message} ${line.context} ${line.error}',
      isNot(contains('xnd_dev')),
    );
    expect(lines(.warning), isEmpty);
  });

  test('a database that does not answer: given up after ten seconds, with '
      'the same error', () async {
    expect(await post('/transaction'), 503);
    // Somebody has the only connection.
    final free = Completer<void>();
    final taken = Completer<void>();
    final other = app.run(
      () => DB.transaction(() async {
        await order();
        taken.complete();
        await free.future;
      }),
    );
    await taken.future;
    answer.complete();
    await until(() => lines(.error).isNotEmpty, 14);
    expect(lines(.error).single.context, containsPair('reference', 'inv-1'));
    free.complete();
    await other;
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(await find(), isNull, reason: 'not written later, unsaid');
  });
}
