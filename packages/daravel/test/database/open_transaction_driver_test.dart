import 'package:daravel/daravel.dart';
import 'package:daravel/database_driver.dart';
import 'package:test/test.dart';

/// A driver that tells whether its transaction has ended ([OpenTransaction]),
/// and not how ([SeenEnds]): that of a package written for 1.33, and
/// `daravel_mysql` 1.33, which runs with a later `daravel`. This one speaks to
/// no server; it has the text decide, and `CALL settle()` ends a transaction.
final class _Driver implements DatabaseDriver {
  /// What it has sent at the end of the transaction itself.
  final List<String> sent = [];

  @override
  SqlDialect get dialect => SqlDialect.mysql;
  @override
  String get name => 'mysql';
  @override
  bool get isConnected => true;
  @override
  Future<void> connect() async {}
  @override
  Future<void> close() async {}

  @override
  Future<T> transaction<T>(Future<T> Function(QueryExecutor tx) body) async {
    try {
      final result = await body(_Executor());
      sent.add('COMMIT');
      return result;
    } catch (_) {
      sent.add('ROLLBACK');
      rethrow;
    }
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Executor
    implements QueryExecutor, UnpreparedExecutor, OpenTransaction {
  @override
  SqlDialect get dialect => SqlDialect.mysql;

  /// Also when another one is open by now.
  @override
  bool hasEnded = false;
  @override
  bool get isStillOpen => !hasEnded;

  Future<void> _run(String sql, {bool isScript = false}) async {
    final effect = TransactionEffect.of(sql, dialect, isScript: isScript);
    hasEnded =
        hasEnded ||
        effect.commits ||
        effect == TransactionEffect.rollsBack ||
        sql == 'CALL settle()';
  }

  @override
  Future<int> execute(String sql, [List<Object?> bindings = const []]) async {
    await _run(sql);
    return 0;
  }

  @override
  Future<void> unprepared(String sql) => _run(sql, isScript: true);

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late _Driver driver;
  late DatabaseManager db;

  setUp(() {
    driver = _Driver();
    db = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'mysql',
        connections: {
          'mysql': ConnectionConfig(driver: 'mysql', database: 'x'),
        },
      ),
      drivers: {'mysql': (name, connection) => driver},
    );
  });
  tearDown(() => db.closeAll());

  /// What a body of [sql] is told, and what the driver sent behind it.
  Future<String> end(String sql, {bool isScript = false}) async {
    driver.sent.clear();
    String told;
    try {
      await db.transaction(
        () => isScript ? db.unprepared(sql) : db.statement(sql),
      );
      told = 'done';
    } on StateError catch (error) {
      expect(error.message, contains('ended the transaction itself'));
      told = 'ended';
    }
    return '$told, ${driver.sent.join(' ')}';
  }

  test('a COMMIT that begins another transaction saves, and so does what '
      'follows', () async {
    expect(await end('COMMIT AND CHAIN'), 'done, COMMIT');
    expect(await end('COMMIT; BEGIN', isScript: true), 'done, COMMIT');
  });

  test('an end that the text tells', () async {
    expect(await end('COMMIT'), 'done, COMMIT');
    expect(await end('CREATE TABLE a (n INT)'), 'done, COMMIT');
    expect(await end('ROLLBACK'), 'ended, ROLLBACK');
    expect(await end('ROLLBACK AND CHAIN'), 'ended, ROLLBACK');
    expect(
      await end('COMMIT; BEGIN; ROLLBACK', isScript: true),
      startsWith('ended'),
    );
  });

  test('an end that only the driver tells may have lost the work', () async {
    expect(await end('CALL settle()'), 'ended, ROLLBACK');
    expect(await end('CALL count_up()'), 'done, COMMIT');
  });
}
