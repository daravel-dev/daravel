import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// What a registered factory throws when it is called: no test here opens
/// a connection to a server.
final class _FactoryCalled implements Exception {
  const _FactoryCalled(this.name);

  final String name;
}

void main() {
  /// A manager whose connections are [connections], with a factory for
  /// every server driver that records the connection it was asked for.
  (DatabaseManager, List<String>) manager(
    Map<String, ConnectionConfig> connections, {
    String defaultConnection = 'sqlite',
    bool factories = true,
  }) {
    final called = <String>[];
    DatabaseDriver factory(String name, ConnectionConfig connection) {
      called.add(name);
      throw _FactoryCalled(name);
    }

    return (
      DatabaseManager(
        DatabaseConfig(
          defaultConnection: defaultConnection,
          connections: connections,
        ),
        drivers: factories
            ? {
                for (final driver in ['mysql', 'mariadb', 'pgsql'])
                  driver: factory,
              }
            : const {},
      ),
      called,
    );
  }

  group('a server connection whose database is :memory:', () {
    for (final driver in ['mysql', 'mariadb', 'pgsql']) {
      test('$driver is refused before its driver is made', () async {
        final (db, called) = manager({
          'sqlite': const ConnectionConfig(
            driver: 'sqlite',
            database: ':memory:',
          ),
          driver: ConnectionConfig(
            driver: driver,
            database: ':memory:',
            host: '127.0.0.1',
          ),
        }, defaultConnection: driver);
        addTearDown(db.closeAll);
        for (final name in [null, driver]) {
          await expectLater(
            db.connection(name),
            throwsA(
              isA<ConfigException>().having(
                (e) => e.message,
                'message',
                allOf(
                  contains('[$driver] ($driver)'),
                  contains('`:memory:`'),
                  contains('DB_DATABASE'),
                  contains('which a $driver server does not serve'),
                  contains(
                    'In a test, where testEnv() sets DB_DATABASE=:memory:, '
                    'DB_URL=sqlite::memory:',
                  ),
                ),
              ),
            ),
          );
        }
        expect(called, isEmpty);
      });
    }

    test('a connection under another name is refused too', () async {
      final (db, called) = manager({
        'reporting': const ConnectionConfig(
          driver: 'pgsql',
          database: ':memory:',
        ),
      }, defaultConnection: 'reporting');
      addTearDown(db.closeAll);
      await expectLater(
        db.connection('reporting'),
        throwsA(
          isA<ConfigException>().having(
            (e) => e.message,
            'message',
            contains('[reporting] (pgsql)'),
          ),
        ),
      );
      expect(called, isEmpty);
    });

    test('MySQL without its driver registered is refused the same way', () {
      final (db, _) = manager(
        {
          'mysql': const ConnectionConfig(
            driver: 'mysql',
            database: ':memory:',
          ),
        },
        defaultConnection: 'mysql',
        factories: false,
      );
      addTearDown(db.closeAll);
      expect(db.connection(), throwsA(isA<ConfigException>()));
    });
  });

  test('a server connection with a database name reaches its driver', () {
    final (db, called) = manager({
      'mysql': const ConnectionConfig(
        driver: 'mysql',
        database: 'app_test',
        host: '127.0.0.1',
      ),
    }, defaultConnection: 'mysql');
    addTearDown(db.closeAll);
    expect(db.connection(), throwsA(isA<_FactoryCalled>()));
  });

  test('a driver registered under another name may use :memory:', () async {
    final made = <String>[];
    final db = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'inproc',
        connections: {
          'inproc': ConnectionConfig(driver: 'inproc', database: ':memory:'),
        },
      ),
      drivers: {
        'inproc': (name, connection) {
          made.add(name);
          return SqliteDriver(path: connection.database, name: name);
        },
      },
    );
    addTearDown(db.closeAll);
    expect(await db.connection(), isA<SqliteDriver>());
    expect(made, ['inproc']);
  });

  test('SQLite in memory opens', () async {
    final (db, called) = manager({
      'sqlite': const ConnectionConfig(driver: 'sqlite', database: ':memory:'),
    });
    addTearDown(db.closeAll);
    final rows = await db.select('SELECT 1 AS one');
    expect(rows.single['one'], 1);
    expect(called, isEmpty);
  });
}
