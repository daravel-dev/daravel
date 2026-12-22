import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_payments/daravel_payments.dart';
import 'package:test/test.dart';

/// `Payment.checkout` in a transaction with `attempts:` whose COMMIT fails
/// with an error that is worth another attempt. The next one makes its own
/// payment and record; only the last one leaves a record behind.
///
/// On SQLite by a driver that fails, on PostgreSQL (`DARAVEL_TEST_PG`) by
/// two transactions that cannot be put in an order.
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
  late MemoryHandler log;
  late _Gateway gateway;
  late _FailingCommit driver;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('daravel_payments_');
    log = MemoryHandler();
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
            'DB_POOL_SIZE': '2',
          },
        })
        .withDatabaseDriver(
          'sqlite',
          (name, connection) => driver = _FailingCommit(
            SqliteDriver.fromConfig(name, connection),
          ),
        )
        .withPayments()
        .create();
    await app.boot();
    app.container.make<Logger>().addHandler(log);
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
    dir.deleteSync(recursive: true);
  });

  /// Runs [checkout] after an order was saved, in a transaction of two
  /// attempts. The COMMIT of those in [failing] fails.
  Future<void> order(
    Set<int> failing,
    Future<void> Function(int attempt) checkout,
  ) async {
    final outside = Zone.current;
    var attempt = 0;

    /// Reads what the transaction writes, and writes what it reads.
    Future<void> read() async {
      if (postgres != null) {
        await DB.statement('SET TRANSACTION ISOLATION LEVEL SERIALIZABLE');
        await DB.table('shop_orders').count();
      }
    }

    await DB.transaction(() async {
      attempt++;
      await read();
      await DB.table('shop_orders').insert({'number': 'ORDER-1'});
      await checkout(attempt);
      if (!failing.contains(attempt)) {
        return;
      }
      if (postgres == null) {
        driver.fails = true;
      } else {
        await outside.run(
          () => DB.transaction(() async {
            await read();
            await DB.table('shop_orders').insert({'number': 'other'});
          }),
        );
      }
    }, attempts: 2);
  }

  Future<PaymentCheckout> checkout([num amount = 50000]) =>
      Payment.checkout(PaymentRequest(orderId: 'ORDER-1', amount: amount));

  Future<int> orders() =>
      DB.table('shop_orders').where('number', 'ORDER-1').count();

  /// The lines about a payment.
  List<String> lines() => [
    for (final record in log.records)
      if (record.message.startsWith('Payment ')) record.message,
  ];
  const notUsed =
      'Payment not used: the transaction that started it is tried again';

  for (final (name, amount) in [
    ('the same amount', 50000),
    ('another amount', 60000),
  ]) {
    test('the second attempt, of $name, makes its own payment and '
        'commits', () async {
      await app.run(() async {
        await order({1}, (attempt) => checkout(attempt == 1 ? 50000 : amount));
        expect(gateway.asked, 2);
        final payment = await Payment.find('ORDER-1');
        expect(payment?.reference, 'pay-2');
        expect(payment?.amount, amount);
        expect(await orders(), 1);
        expect(lines(), [notUsed]);
      });
    });
  }

  test('the body of the second attempt throws: no record', () async {
    await app.run(() async {
      await expectLater(
        order({1}, (attempt) async {
          await checkout();
          if (attempt == 2) {
            throw const FormatException('out of stock');
          }
        }),
        throwsFormatException,
      );
      expect(await Payment.find('ORDER-1'), isNull);
      expect(await orders(), 0);
    });
  });

  test('the last attempt fails too: its payment is recorded', () async {
    await app.run(() async {
      await expectLater(order({1, 2}, (_) => checkout()), throwsA(anything));
      expect(gateway.asked, 2);
      expect((await Payment.find('ORDER-1'))?.reference, 'pay-2');
      expect(await orders(), 0);
      expect(lines(), [notUsed, startsWith('Payment recorded')]);
    });
  });

  test('cancelled while the commit fails, so no second attempt comes: '
      'recorded', () async {
    final token = CancellationToken();
    await app.run(() async {
      driver.failing = token.cancel;
      await expectLater(
        token.run(() => order({1}, (_) => checkout())),
        throwsA(isA<OperationCancelledException>()),
      );
      expect(gateway.asked, 1);
      expect((await Payment.find('ORDER-1'))?.reference, 'pay-1');
      expect(lines(), hasLength(1));
    });
  }, skip: postgres == null ? null : 'needs the driver of SQLite');

  test('cancelled between the attempts: the payment of the first is '
      'recorded', () async {
    final token = CancellationToken();
    await app.run(() async {
      final remove = DB.listenTransactions((event) {
        if (event is DbTransactionRolledBack) {
          token.cancel();
        }
      });
      addTearDown(remove);
      await expectLater(
        token.run(() => order({1}, (_) => checkout())),
        throwsA(isA<OperationCancelledException>()),
      );
      expect(gateway.asked, 1);
      expect((await Payment.find('ORDER-1'))?.reference, 'pay-1');
      expect(lines(), [startsWith('Payment recorded')]);
    });
  });

  test('cancelled as the second attempt begins, before its body: the payment '
      'of the first is recorded', () async {
    final token = CancellationToken();
    await app.run(() async {
      var rolledBack = false;
      final remove = DB.listenTransactions((event) {
        if (event is DbTransactionRolledBack) {
          rolledBack = true;
        } else if (event is DbTransactionBeginning && rolledBack) {
          token.cancel();
        }
      });
      addTearDown(remove);
      await expectLater(
        token.run(() => order({1}, (_) => checkout())),
        throwsA(isA<OperationCancelledException>()),
      );
      expect(gateway.asked, 1);
      expect((await Payment.find('ORDER-1'))?.reference, 'pay-1');
      expect(lines(), [startsWith('Payment recorded')]);
    });
  });

  test('the second attempt gets no transaction: the payment of the first is '
      'recorded', () async {
    await app.run(() async {
      driver.failing = () => driver.refuses = true;
      await expectLater(
        order({1}, (_) => checkout()),
        throwsA(isA<PoolExhaustedException>()),
      );
      expect(gateway.asked, 1);
      expect((await Payment.find('ORDER-1'))?.reference, 'pay-1');
      expect(lines(), [startsWith('Payment recorded')]);
    });
  }, skip: postgres == null ? null : 'needs the driver of SQLite');

  test('a savepoint given up in the first attempt: the second makes its own '
      'payment', () async {
    await app.run(() async {
      await order({1}, (attempt) async {
        if (attempt == 2) {
          await checkout(60000);
          return;
        }
        await expectLater(
          DB.transaction(() async {
            await checkout();
            await Completer<void>().future;
          }, timeout: const Duration(milliseconds: 200)),
          throwsA(isA<TransactionTimeoutException>()),
        );
      });
      expect((await Payment.find('ORDER-1'))?.reference, 'pay-2');
      expect(await orders(), 1);
      expect(lines(), [notUsed]);
    });
  });
}

/// Counts what it is asked, and answers at once.
final class _Gateway implements PaymentGateway {
  int asked = 0;

  @override
  String get name => 'counting';

  @override
  Future<PaymentCheckout> create(PaymentRequest request) async =>
      PaymentCheckout(
        gateway: name,
        orderId: request.orderId,
        reference: 'pay-${++asked}',
        redirectUrl: 'https://pay.example/$asked',
      );

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A COMMIT that was refused, but may go through another time.
final class _Refused implements Exception {}

/// SQLite, whose next transaction fails after its body when [fails].
final class _FailingCommit
    implements DatabaseDriver, QueryErrors, RetryableErrors {
  _FailingCommit(this._inner);

  final SqliteDriver _inner;
  bool fails = false;

  /// Whether the next transaction does not begin.
  bool refuses = false;

  /// Called as it fails.
  void Function() failing = () {};

  @override
  Future<T> transaction<T>(Future<T> Function(QueryExecutor tx) body) async {
    if (refuses) {
      refuses = false;
      throw PoolExhaustedException(name, const Duration(seconds: 1));
    }
    return _inner.transaction((tx) async {
      final result = await body(tx);
      if (fails) {
        fails = false;
        failing();
        throw _Refused();
      }
      return result;
    });
  }

  @override
  bool isRetryableError(Object error) => error is _Refused;
  @override
  bool isUniqueConstraintError(Object error) =>
      _inner.isUniqueConstraintError(error);
  @override
  SqlDialect get dialect => _inner.dialect;
  @override
  String get name => _inner.name;
  @override
  bool get isConnected => _inner.isConnected;
  @override
  Future<void> connect() => _inner.connect();
  @override
  Future<void> close() => _inner.close();
  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _inner.select(sql, bindings);
  @override
  Future<int> execute(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _inner.execute(sql, bindings);
  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _inner.insertGetId(sql, bindings);
}
