import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `DatabaseManager.obstruct`, which `Storm` of daravel_test stands on.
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
    addTearDown(db.closeAll);
  });

  test('runs before statements, transactions and savepoints, and says who '
      'holds a connection', () async {
    final met = <(String, bool)>[];
    final remove = db.obstruct((name, {required holdsConnection}) async {
      met.add((name, holdsConnection));
    });
    await db.select('select 1');
    await db.transaction(() async {
      await db.select('select 1');
      await db.transaction(() async {});
    });
    expect(met, [
      ('sqlite', false),
      ('sqlite', false),
      ('sqlite', true),
      ('sqlite', true),
    ]);
    remove();
    await db.select('select 1');
    expect(met, hasLength(4));
  });

  test('what it throws reaches the caller; a transaction does not begin, its '
      'rollback callbacks run and it can be retried', () async {
    await db.statement('create table t (n integer)');
    final events = <TransactionEvent>[];
    db.listenTransactions(events.add);
    final remove = db.obstruct(
      (name, {required holdsConnection}) async =>
          throw PoolExhaustedException(name, Duration.zero),
    );
    var ran = false;
    await expectLater(
      db.transaction(() async => ran = true, attempts: 3),
      throwsA(isA<PoolExhaustedException>()),
    );
    await expectLater(
      db.select('select 1'),
      throwsA(isA<PoolExhaustedException>()),
    );
    expect(ran, isFalse);
    expect(events, isEmpty);
    remove();
    await db.transaction(() => db.statement('insert into t values (1)'));
    expect(await db.select('select * from t'), hasLength(1));
  });
}
