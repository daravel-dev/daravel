import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_payments/daravel_payments.dart';
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';

/// `Payment.checkout` is refused inside a transaction of the application,
/// before the gateway is asked; after it, and in `afterCommit`, it works.
///
/// On SQLite, and with `DARAVEL_TEST_PG` on PostgreSQL with one connection.
void main() {
  group('SQLite', () => _tests(null));
  final url = Platform.environment['DARAVEL_TEST_PG'];
  group(
    'PostgreSQL',
    () => _tests(url),
    skip: url == null ? 'no PostgreSQL server given' : false,
  );
}

void _tests(String? postgres) {
  late Directory dir;
  late Application app;
  late _Gateway gateway;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('daravel_payments_');
    gateway = _Gateway();
    app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'LOG_CHANNEL': 'null',
          'PAYMENT_GATEWAY': 'counting',
          if (postgres == null)
            'DB_DATABASE': '${dir.path}/app.sqlite'
          else ...{
            'DB_CONNECTION': 'pgsql',
            'DB_URL': postgres,
            'DB_POOL_SIZE': '1',
          },
        })
        .withDatabaseConnection(
          'shop',
          (_) => ConnectionConfig(
            driver: 'sqlite',
            database: '${dir.path}/shop.sqlite',
          ),
        )
        .withPayments()
        .create();
    await app.boot();
    await app.run(() async {
      final schema = await Schema.builder();
      await const CreatePaymentTables().down(schema);
      await const CreatePaymentTables().up(schema);
      await DB.statement('DROP TABLE IF EXISTS shop_orders');
      await DB.statement('CREATE TABLE shop_orders (number VARCHAR(40))');
      Payment.manager.register(gateway);
    });
  });
  tearDown(() async {
    await app.run(() async {
      await const CreatePaymentTables().down(await Schema.builder());
      await DB.statement('DROP TABLE IF EXISTS shop_orders');
    });
    await app.shutdown();
    Container.setRoot(null);
    await deleteTempDirectory(dir);
  });

  Future<PaymentCheckout> checkout() =>
      Payment.checkout(const PaymentRequest(orderId: 'ORDER-1', amount: 50000));
  Future<void> order() => DB.table('shop_orders').insert({'number': 'ORDER-1'});
  Future<int> orders() => DB.table('shop_orders').count();
  Future<int> payments() => DB.table(PaymentManager.transactionsTable).count();

  final refused = throwsA(
    isA<StateError>().having(
      (error) => error.message,
      'message',
      allOf(
        contains('after the transaction has returned'),
        contains('DB.afterCommit('),
      ),
    ),
  );

  group('refused, and the transaction can go on:', () {
    for (final (name, around) in <(String, Future<void> Function())>[
      ('in a transaction', () => expectLater(checkout(), refused)),
      (
        'in a nested one',
        () => DB.transaction(() => expectLater(checkout(), refused)),
      ),
      (
        'in one on another connection inside it',
        () => DB.transaction(
          () => expectLater(checkout(), refused),
          connection: 'shop',
        ),
      ),
    ]) {
      test(name, () async {
        await app.run(() async {
          await DB.transaction(() async {
            await order();
            await around();
          });
          expect(gateway.asked, 0);
          expect(await payments(), 0);
          expect(await orders(), 1);
        });
      });
    }

    test('in one on another connection only', () async {
      await app.run(() async {
        await DB.transaction(
          () => expectLater(checkout(), refused),
          connection: 'shop',
        );
        expect(gateway.asked, 0);
        expect(await payments(), 0);
      });
    });

    test('in a transaction of the code under a refreshDatabase test', () async {
      await app.run(
        () => DB.manager.rollbackAfter(
          () => DB.transaction(() => expectLater(checkout(), refused)),
        ),
      );
      expect(gateway.asked, 0);
    });
  });

  group('works', () {
    /// What came of a checkout that began in [body].
    Future<void> recorded(Future<void> Function() body) async {
      await body();
      expect(gateway.asked, 1);
      expect((await Payment.find('ORDER-1'))?.reference, 'pay-1');
      expect(await orders(), 1);
    }

    /// An order in a transaction, whose payment begins after the commit.
    Future<void> late({Duration? timeout, bool nested = false}) =>
        DB.transaction(() async {
          await order();
          Future<void> register() => DB.afterCommit(checkout);
          await (nested ? DB.transaction(register) : register());
          expect(gateway.asked, 0);
        }, timeout: timeout);

    test('after the transaction', () async {
      await app.run(
        () => recorded(() async {
          await DB.transaction(order);
          await checkout();
        }),
      );
    });

    test('in afterCommit outside any transaction, at once', () async {
      await app.run(
        () => recorded(() async {
          await order();
          await DB.afterCommit(checkout);
        }),
      );
    });

    for (final nested in [false, true]) {
      final where = nested ? ', registered in a nested transaction' : '';
      test('in afterCommit$where', () async {
        await app.run(() => recorded(() => late(nested: nested)));
      });

      test('in afterCommit$where, in a refreshDatabase test', () async {
        await app.run(
          () => DB.manager.rollbackAfter(
            () => recorded(() => late(nested: nested)),
          ),
        );
      });
    }

    test('in the body of a refreshDatabase test', () async {
      await app.run(
        () => DB.manager.rollbackAfter(
          () => recorded(() async {
            await order();
            await checkout();
          }),
        ),
      );
    });

    test('in afterCommit, when the timeout of the transaction passes while '
        'the gateway is asked', () async {
      gateway.answers = const Duration(milliseconds: 500);
      await app.run(
        () => recorded(() => late(timeout: const Duration(milliseconds: 300))),
      );
    });

    test('in afterCommit, when the work is cancelled after the '
        'commit', () async {
      final token = CancellationToken();
      await app.run(() async {
        final remove = DB.listenTransactions((event) {
          if (event is DbTransactionCommitted) {
            token.cancel();
          }
        });
        addTearDown(remove);
        await recorded(() => token.run(late));
      });
    });

    test('in afterCommit, when the work is cancelled while the gateway is '
        'asked', () async {
      final token = CancellationToken();
      gateway.asking = token.cancel;
      await app.run(() => recorded(() => token.run(late)));
    });
  });

  group('in work that outlives its transaction', () {
    /// What came of a checkout in work that goes on after [around] has
    /// returned.
    Future<Object> outlives(
      Future<void> Function(Future<void> Function() body) around, {
      Future<PaymentCheckout> Function()? pay,
    }) async {
      final came = Completer<Object>();
      await around(() async {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        came.complete(
          await (pay ?? checkout)().then<Object>(
            (made) => made,
            onError: (Object error) => error,
          ),
        );
      });
      return came.future;
    }

    for (final connection in [null, 'shop']) {
      final where = connection == null ? '' : ', on another connection';

      test('refused after its timeout$where', () async {
        await app.run(() async {
          final came = await outlives(
            (body) => expectLater(
              DB.transaction(
                body,
                connection: connection,
                timeout: const Duration(milliseconds: 100),
              ),
              throwsA(anything),
            ),
          );
          await expectLater(Future<Object>.error(came), refused);
          expect(gateway.asked, 0);
          expect(await payments(), 0);
        });
      });

      test('refused after a cancel$where', () async {
        await app.run(() async {
          final token = CancellationToken();
          Timer(const Duration(milliseconds: 100), token.cancel);
          final came = await outlives(
            (body) => expectLater(
              token.run(() => DB.transaction(body, connection: connection)),
              throwsA(anything),
            ),
            pay: () => CancellationToken.uncancellable(checkout),
          );
          await expectLater(Future<Object>.error(came), refused);
          expect(gateway.asked, 0);
        });
      });
    }

    for (final nested in [false, true]) {
      test('works after the commit on another connection'
          '${nested ? ', in a nested one' : ''}', () async {
        await app.run(() async {
          final came = await outlives(
            (body) => DB.transaction(() async {
              if (nested) {
                await DB.transaction(
                  () async => unawaited(body()),
                  connection: 'shop',
                );
              } else {
                unawaited(body());
              }
            }, connection: 'shop'),
          );
          expect(came, isA<PaymentCheckout>());
          expect((await Payment.find('ORDER-1'))?.reference, 'pay-1');
        });
      });
    }
  });

  test('a transaction that rolls back starts no payment', () async {
    await app.run(() async {
      await expectLater(
        DB.transaction(() async {
          await DB.afterCommit(checkout);
          throw const FormatException('out of stock');
        }),
        throwsFormatException,
      );
      expect(gateway.asked, 0);
      expect(await payments(), 0);
    });
  });
}

/// Counts what it is asked.
final class _Gateway implements PaymentGateway {
  int asked = 0;
  Duration answers = Duration.zero;
  void Function() asking = () {};

  @override
  String get name => 'counting';

  @override
  Future<PaymentCheckout> create(PaymentRequest request) async {
    final n = ++asked;
    asking();
    await Future<void>.delayed(answers);
    return PaymentCheckout(
      gateway: name,
      orderId: request.orderId,
      reference: 'pay-$n',
      redirectUrl: 'https://pay.example/$n',
    );
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
