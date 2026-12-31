import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Speaks to no server: one row, as MySQL's REPEATABLE READ shows it. A plain
/// read sees the row of the snapshot, a write and a locking read the one that
/// is there now, and an update that changes nothing counts none.
final class _Driver implements DatabaseDriver {
  /// The status of the row that is there now; null for none.
  String? now;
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
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const [],
  ]) async {
    sent.add('select');
    final found = !sql.contains('FOR UPDATE') || now != null;
    return [
      {'exists': found ? 1 : 0},
    ];
  }

  @override
  Future<int> execute(String sql, [List<Object?> bindings = const []]) async {
    final isInsert = sql.startsWith('INSERT');
    sent.add(isInsert ? 'insert' : 'update');
    final value = '${bindings[isInsert ? 1 : 0]}';
    if (!isInsert && (now == null || now == value)) {
      return 0;
    }
    now = value;
    return 1;
  }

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

  Future<bool> pay() =>
      db.table('jobs').updateOrInsert({'id': 7}, {'status': 'paid'});

  test('updateOrInsert() inserts a row that only the snapshot has', () async {
    expect(await pay(), isTrue);
    expect(driver.now, 'paid');
    expect(driver.sent.last, 'insert');
  });

  test('and updates one that holds the values already once', () async {
    driver.now = 'paid';
    expect(await pay(), isTrue);
    expect(driver.sent, ['select', 'update', 'select']);
  });

  test('and another as ever', () async {
    driver.now = 'open';
    expect(await pay(), isTrue);
    expect(driver.now, 'paid');
    expect(driver.sent, ['select', 'update']);
  });
}
