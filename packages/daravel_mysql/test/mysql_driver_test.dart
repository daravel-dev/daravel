import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

void main() {
  shutdownTests();
  timeoutOptionTests();
  statementCacheTests();
  test("sql_mode as Laravel 12's MySqlConnector sets it", () {
    const strict =
        'ONLY_FULL_GROUP_BY,STRICT_TRANS_TABLES,NO_ZERO_IN_DATE,NO_ZERO_DATE,'
        'ERROR_FOR_DIVISION_BY_ZERO';
    expect(MySqlDriver.sqlModeFor(), isNull, reason: "the server's mode");
    expect(MySqlDriver.sqlModeFor(strict: false), 'NO_ENGINE_SUBSTITUTION');
    expect(
      MySqlDriver.sqlModeFor(strict: true, version: '8.4.3'),
      '$strict,NO_ENGINE_SUBSTITUTION',
    );
    expect(
      MySqlDriver.sqlModeFor(strict: true, version: '11.4.2-MariaDB-ubu2404'),
      '$strict,NO_ENGINE_SUBSTITUTION',
      reason: 'version_compare sees MariaDB 10+ as newer than 8.0.11',
    );
    expect(
      MySqlDriver.sqlModeFor(strict: true, version: '5.7.44'),
      '$strict,NO_AUTO_CREATE_USER,NO_ENGINE_SUBSTITUTION',
    );
    expect(
      MySqlDriver.sqlModeFor(strict: true, modes: ['ANSI_QUOTES']),
      'ANSI_QUOTES',
      reason: 'modes win',
    );

    final driver = MySqlDriver.fromConfig(
      'mysql',
      const ConnectionConfig(
        driver: 'mysql',
        database: 'legacy',
        options: {
          'strict': 'false',
          'isolation_level': 'READ COMMITTED',
          'modes': null,
        },
      ),
    );
    expect(driver.strict, isFalse);
    expect(driver.sessionStatements('10.6.16-MariaDB'), [
      'SET SESSION TRANSACTION ISOLATION LEVEL READ COMMITTED',
      "SET SESSION sql_mode='NO_ENGINE_SUBSTITUTION'",
    ]);
    expect(
      MySqlDriver.fromConfig(
        'mysql',
        const ConnectionConfig(
          driver: 'mysql',
          database: 'x',
          options: {'modes': 'STRICT_TRANS_TABLES, NO_ZERO_DATE'},
        ),
      ).modes,
      ['STRICT_TRANS_TABLES', 'NO_ZERO_DATE'],
    );
  });

  test('fromConfig reads the DB_* connection like Laravel', () {
    final driver = MySqlDriver.fromConfig(
      'mariadb',
      const ConnectionConfig(
        driver: 'mariadb',
        database: 'shop',
        host: 'db.internal',
        port: 3307,
        username: 'app',
        password: 'secret',
        options: {
          'pool': 4,
          'sslmode': 'require',
          'collation': 'utf8mb4_0900_ai_ci',
          'timezone': '+00:00',
        },
      ),
    );
    expect(driver.name, 'mariadb');
    expect(driver.dialect, SqlDialect.mariadb);
    expect(driver.host, 'db.internal');
    expect(driver.port, 3307);
    expect(driver.maxConnections, 4);
    expect(driver.secure, isTrue);
    expect(driver.collation, 'utf8mb4_0900_ai_ci');
    expect(driver.timeZone, '+00:00');
    expect(driver.isConnected, isFalse);

    final plain = MySqlDriver.fromConfig(
      'mysql',
      const ConnectionConfig(driver: 'mysql', database: 'shop'),
    );
    expect(plain.secure, isFalse, reason: 'DB_SSLMODE defaults to disable');
    expect(plain.timeZone, isNull, reason: "the server's zone, as Laravel");
  });

  group('DB_SSLMODE and the CA (mysql_dart 4 verifies by default)', () {
    test('every mode that names verification verifies', () {
      for (final mode in [
        'verify-full',
        'VERIFY_IDENTITY',
        'verify_identity',
        'verify-ca',
        'VERIFY_CA',
        'verifyFull',
      ]) {
        final ssl = MySqlDriver.sslOptions(mode);
        expect(
          (ssl.secure, ssl.verify, ssl.warning),
          (true, true, null),
          reason: mode,
        );
      }
    });

    test('require and its MySQL names encrypt without checking', () {
      for (final mode in ['require', 'REQUIRED', 'prefer', 'PREFERRED']) {
        final ssl = MySqlDriver.sslOptions(mode);
        expect(
          (ssl.secure, ssl.verify, ssl.warning),
          (true, false, null),
          reason: mode,
        );
      }
    });

    test('disable and DISABLED turn TLS off, as an unset mode does', () {
      for (final mode in ['disable', 'DISABLED', null, '']) {
        final ssl = MySqlDriver.sslOptions(mode);
        expect((ssl.secure, ssl.verify), (false, false), reason: '$mode');
      }
    });

    test(
      'a CA without a mode verifies, as PDO MySQL with MYSQL_ATTR_SSL_CA',
      () {
        final ssl = MySqlDriver.sslOptions(null, ca: '/etc/ssl/db-ca.pem');
        expect((ssl.secure, ssl.verify), (true, true));
        expect(
          MySqlDriver.sslOptions('require', ca: '/etc/ssl/db-ca.pem').verify,
          isTrue,
          reason: 'require with a CA checks it, as libpq and the MySQL client',
        );
        expect(MySqlDriver.sslOptions('disable', ca: '/x.pem').secure, isFalse);
      },
    );

    MySqlDriver withMode(String mode, List<String> warnings) =>
        MySqlDriver.fromConfig(
          'mysql',
          ConnectionConfig(
            driver: 'mysql',
            database: 'shop',
            options: {'sslmode': mode},
          ),
          onWarning: warnings.add,
        );

    test('a misspelt verify mode still verifies, with one warning', () {
      final warnings = <String>[];
      final driver = withMode('verify-fulll', warnings);
      expect(driver.secure, isTrue);
      expect(driver.verifyServerCertificate, isTrue);
      expect(warnings, hasLength(1));
      expect(warnings.single, contains('"verify-fulll"'));
      expect(warnings.single, contains('verify-full'));
    });

    test('another unknown mode is require, with one warning naming it', () {
      final warnings = <String>[];
      final driver = withMode('requird', warnings);
      expect(driver.secure, isTrue);
      expect(driver.verifyServerCertificate, isFalse);
      expect(warnings, hasLength(1));
      expect(warnings.single, contains('"requird"'));
    });

    test('an unreadable CA file names the connection, path and settings', () {
      final driver = MySqlDriver(
        name: 'legacy',
        host: 'h',
        database: 'd',
        secure: true,
        sslCa: 'no/such/ca.pem',
      );
      expect(
        driver.tlsContext,
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('[legacy]'),
              contains('no/such/ca.pem'),
              contains('DB_SSLROOTCERT'),
              contains('MYSQL_ATTR_SSL_CA'),
            ),
          ),
        ),
      );
    });

    test('fromConfig passes the CA and the verification to the driver', () {
      final driver = MySqlDriver.fromConfig(
        'mysql',
        const ConnectionConfig(
          driver: 'mysql',
          database: 'shop',
          options: {'sslrootcert': '/etc/ssl/db-ca.pem'},
        ),
      );
      expect(driver.secure, isTrue);
      expect(driver.verifyServerCertificate, isTrue);
      expect(driver.sslCa, '/etc/ssl/db-ca.pem');
    });

    test('a CA in a URL without sslmode verifies; sslmode=disable is none', () {
      MySqlDriver of(String url) =>
          MySqlDriver.fromConfig('mysql', ConnectionConfig.fromUrl(url));
      final driver = of('mysql://app@h/shop?sslrootcert=/ca.pem');
      expect(driver.secure, isTrue);
      expect(driver.verifyServerCertificate, isTrue);
      expect(
        of('mysql://app@h/shop?sslrootcert=/ca.pem&sslmode=disable').secure,
        isFalse,
      );
      expect(of('mysql://app@h/shop').secure, isFalse);
    });

    test('the constructor verifies by default, as mysql_dart 4', () {
      final driver = MySqlDriver(host: 'h', database: 'd', secure: true);
      expect(driver.verifyServerCertificate, isTrue);
      expect(driver.tlsContext(), isNull, reason: 'the system roots');
    });

    test(
      'DB_SSLROOTCERT, or Laravel MYSQL_ATTR_SSL_CA, reaches the options',
      () {
        ConnectionConfig mysql(Map<String, String> env) =>
            DatabaseConfig.fromEnv(
              Env.fromMap({'DB_CONNECTION': 'mysql', ...env}),
              basePath: '.',
            ).connections['mysql']!;
        expect(
          mysql({'MYSQL_ATTR_SSL_CA': '/a.pem'}).options['sslrootcert'],
          '/a.pem',
        );
        expect(
          mysql({'DB_SSLROOTCERT': '/b.pem', 'MYSQL_ATTR_SSL_CA': '/a.pem'})
              .options['sslrootcert'],
          '/b.pem',
        );
        // `DB_SSLROOTCERT=` names no file.
        final empty = mysql({
          'DB_SSLROOTCERT': '',
          'MYSQL_ATTR_SSL_CA': '/a.pem',
        });
        expect(empty.options['sslrootcert'], '/a.pem');
        expect(
          MySqlDriver.fromConfig('mysql', empty).verifyServerCertificate,
          isTrue,
        );
        expect(mysql({}).options['sslmode'], isNull);
      },
    );
  });

  test('DB_IDLE_TRANSACTION_TIMEOUT: MariaDB sets it, MySQL has none', () {
    MySqlDriver of(String driver, Map<String, Object?> options) =>
        MySqlDriver.fromConfig(
          driver,
          ConnectionConfig(driver: driver, database: 'x', options: options),
        );
    final mariadb = of('mariadb', const {'idle_transaction_timeout': '15'});
    expect(mariadb.idleTransactionTimeout, const Duration(seconds: 15));
    expect(mariadb.sessionStatements('11.4.2-MariaDB'), [
      'SET SESSION idle_transaction_timeout = 15',
    ]);
    final mysql = of('mysql', const {'idle_transaction_timeout': '15'});
    expect(mysql.idleTransactionTimeout, const Duration(seconds: 15));
    expect(mysql.sessionStatements('8.4.0'), isEmpty);
    expect(mysql.sessionStatements('11.4.2-MariaDB'), [
      'SET SESSION idle_transaction_timeout = 15',
    ], reason: 'a mysql connection on a MariaDB server');
    expect(of('mariadb', const {}).idleTransactionTimeout, isNull);
    expect(
      MySqlDriver(
        host: 'h',
        database: 'x',
        dialect: SqlDialect.mariadb,
        idleTransactionTimeout: const Duration(milliseconds: 1500),
      ).sessionStatements(null),
      ['SET SESSION idle_transaction_timeout = 2'],
      reason: 'whole seconds, rounded up',
    );
  });

  group('init_commands (#709)', () {
    MySqlDriver of(Map<String, Object?> options) => MySqlDriver.fromConfig(
      'mysql',
      ConnectionConfig(driver: 'mysql', database: 'x', options: options),
    );

    test('a list is taken statement by statement, a string is split on ;', () {
      expect(
        of(const {
          'init_commands': [
            "SET SESSION optimizer_switch = 'index_merge=off'",
            " SET @note = 'a;b' ",
            '',
            null,
          ],
        }).initCommands,
        [
          "SET SESSION optimizer_switch = 'index_merge=off'",
          "SET @note = 'a;b'",
        ],
        reason: 'a statement of a list may hold a ;',
      );
      expect(
        of(const {
          'init_commands':
              'SET SESSION group_concat_max_len = 1000000; '
              ';SET SESSION sql_safe_updates = 1;',
        }).initCommands,
        [
          'SET SESSION group_concat_max_len = 1000000',
          'SET SESSION sql_safe_updates = 1',
        ],
      );
      expect(of(const {}).initCommands, isEmpty);
      expect(of(const {'init_commands': null}).initCommands, isEmpty);
      expect(of(const {'init_commands': '  '}).initCommands, isEmpty);
    });

    test('they run on every new connection, after the session settings', () {
      final driver = of(const {
        'isolation_level': 'READ COMMITTED',
        'strict': 'false',
        'init_commands': 'SET SESSION sql_safe_updates = 1',
      });
      // _configure runs sessionStatements on each connection the pool opens.
      for (final version in [null, '8.4.3', '11.4.2-MariaDB']) {
        expect(driver.sessionStatements(version), [
          'SET SESSION TRANSACTION ISOLATION LEVEL READ COMMITTED',
          "SET SESSION sql_mode='NO_ENGINE_SUBSTITUTION'",
          'SET SESSION sql_safe_updates = 1',
        ], reason: '$version');
      }
    });

    test('DB_INIT_COMMANDS and init_commands in DB_URL reach the driver', () {
      MySqlDriver fromEnv(Map<String, String> env, String name) =>
          MySqlDriver.fromConfig(
            name,
            DatabaseConfig.fromEnv(
              Env.fromMap(env),
              basePath: '/srv',
            ).connections[name]!,
          );
      for (final name in ['mysql', 'mariadb']) {
        expect(
          fromEnv(const {
            'DB_INIT_COMMANDS':
                'SET SESSION group_concat_max_len = 1000000;'
                'SET SESSION sql_safe_updates = 1',
          }, name).initCommands,
          [
            'SET SESSION group_concat_max_len = 1000000',
            'SET SESSION sql_safe_updates = 1',
          ],
          reason: name,
        );
        expect(
          fromEnv(const {
            'DB_URL': 'mysql://u@h/db?init_commands=SET+SESSION+sql_safe_updates+%3D+1',
          }, name).initCommands,
          ['SET SESSION sql_safe_updates = 1'],
          reason: name,
        );
        expect(fromEnv(const {}, name).initCommands, isEmpty, reason: name);
      }
    });
  });

  test('deadlocks, lock wait timeouts and changed rows are retryable', () {
    final driver = MySqlDriver(host: 'x', database: 'y');
    expect(
      driver.isRetryableError(const MySQLServerException('Changed', 1020)),
      isTrue,
    );
    expect(
      driver.isRetryableError(const MySQLServerException('Deadlock', 1213)),
      isTrue,
    );
    expect(
      driver.isRetryableError(const MySQLServerException('Lock wait', 1205)),
      isTrue,
    );
    expect(
      driver.isRetryableError(const MySQLServerException('Duplicate', 1062)),
      isFalse,
    );
  });

  test('the text of a value refused for its column is told from an error '
      'of the query or of a write', () {
    final driver = MySqlDriver(host: 'x', database: 'y');
    // Truncated incorrect value, incorrect value, cannot convert string.
    for (final code in [1292, 1525, 3854, 3988]) {
      expect(
        driver.isRefusedValue(MySQLServerException('refused', code)),
        isTrue,
        reason: '$code',
      );
    }
    // Out of range for a column, incorrect value for a column, data too
    // long (writes), a value out of range in an expression, a duplicate, a
    // deadlock, a syntax error.
    for (final code in [1264, 1366, 1406, 1690, 1062, 1213, 1064]) {
      expect(
        driver.isRefusedValue(MySQLServerException('other', code)),
        isFalse,
        reason: '$code',
      );
    }
    expect(driver.isRefusedValue(const FormatException('x')), isFalse);
    // What route model binding reads as "no such row" is unchanged.
    for (final code in [1264, 1292, 1366, 1406, 1690]) {
      expect(
        driver.isDataException(MySQLServerException('data', code)),
        isTrue,
        reason: '$code',
      );
    }
    expect(
      driver.isDataException(const MySQLServerException('date', 1525)),
      isFalse,
    );
  });

  test('the code of an error is the server\'s number, without its '
      'message', () {
    final driver = MySqlDriver(host: 'x', database: 'y');
    expect(
      driver.errorCode(
        const MySQLServerException("Incorrect DATE value: 'zzz-marker'", 1525),
      ),
      '1525',
    );
    expect(driver.errorCode(const FormatException('zzz-marker')), isNull);
  });

  test('without the package registered, the error says what to add', () {
    final db = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'mysql',
        connections: {
          'mysql': ConnectionConfig(driver: 'mysql', database: 'shop'),
        },
      ),
    );
    expect(
      db.executor,
      throwsA(
        isA<UnsupportedError>().having(
          (e) => e.message,
          'message',
          contains("withDatabaseDriver('mysql', MySqlDriver.fromConfig)"),
        ),
      ),
    );
  });
}

void timeoutOptionTests() {
  test('DB_QUERY_TIMEOUT and DB_CONNECT_TIMEOUT reach the driver', () {
    MySqlDriver of(Map<String, Object?> options) => MySqlDriver.fromConfig(
      'mysql',
      ConnectionConfig(driver: 'mysql', database: 'd', options: options),
    );
    final defaults = of(const {});
    expect(defaults.queryTimeout, const Duration(seconds: 30));
    expect(defaults.connectTimeout, const Duration(seconds: 10));
    final set = of(const {'query_timeout': '5', 'connect_timeout': '2'});
    expect(set.queryTimeout, const Duration(seconds: 5));
    expect(set.connectTimeout, const Duration(seconds: 2));
    expect(of(const {'query_timeout': '0'}).queryTimeout, isNull);
  });
}

void shutdownTests() {
  test(
    'close() on a driver that never connected is a no-op; probes are bounded',
    () async {
      final driver = MySqlDriver(
        host: '127.0.0.1',
        // Nothing listens here: the probe fails within the bound.
        port: 1,
        database: 'd',
        connectTimeout: const Duration(milliseconds: 300),
      );
      expect(driver.inFlight, 0);
      expect(driver.drainTimeout, const Duration(seconds: 30));
      await driver.close();
      expect(driver.isConnected, isFalse);
      final watch = Stopwatch()..start();
      await expectLater(driver.connect(), throwsA(anything));
      expect(
        watch.elapsed,
        lessThan(const Duration(seconds: 10)),
        reason: 'connectTimeout plus the probe grace, not for ever',
      );
      expect(driver.isConnected, isFalse);
    },
  );
}

void statementCacheTests() {
  group('statement_cache_size (#781)', () {
    MySqlDriver of(Map<String, Object?> options) => MySqlDriver.fromConfig(
      'mysql',
      ConnectionConfig(driver: 'mysql', database: 'd', options: options),
    );

    test('32 by default, as before; DB_STATEMENT_CACHE_SIZE or the option '
        'replaces it', () {
      expect(MySqlDriver.defaultStatementCacheSize, 32);
      expect(of(const {}).statementCacheSize, 32);
      expect(of(const {'statement_cache_size': null}).statementCacheSize, 32);
      expect(of(const {'statement_cache_size': '128'}).statementCacheSize, 128);
      expect(of(const {'statement_cache_size': 1}).statementCacheSize, 1);
      expect(MySqlDriver(host: 'h', database: 'd').statementCacheSize, 32);
    });

    test('0, a negative number or text is a configuration error naming the '
        'connection', () {
      for (final bad in <Object>[0, -3, '0', 'lots']) {
        expect(
          () => of({'statement_cache_size': bad}),
          throwsA(
            isA<ConfigException>().having(
              (e) => e.message,
              'message',
              allOf(contains('[mysql]'), contains('DB_STATEMENT_CACHE_SIZE')),
            ),
          ),
          reason: '$bad',
        );
      }
      expect(
        () => MySqlDriver(host: 'h', database: 'd', statementCacheSize: 0),
        throwsArgumentError,
      );
    });

    test('fromConfig counts in the application\'s metrics registry', () {
      final metrics = AppMetrics(MetricsRegistry());
      final container = Container()..instance<AppMetrics>(metrics);
      expect(
        container.runBound(() => of(const {})).metrics,
        same(metrics.registry),
      );
      expect(of(const {}).metrics, isNull, reason: 'no application');
    });

    test('the warning: more than a quarter of max_prepared_stmt_count, with '
        'the numbers', () {
      expect(
        MySqlDriver.statementLimitWarning(
          'mysql',
          poolSize: 10,
          cacheSize: 32,
          maxPreparedStatements: 16382,
        ),
        isNull,
        reason: 'the defaults: 320 of 16382',
      );
      expect(
        MySqlDriver.statementLimitWarning(
          'mysql',
          poolSize: 10,
          cacheSize: 10,
          maxPreparedStatements: 400,
        ),
        isNull,
        reason: 'exactly a quarter',
      );
      final message = MySqlDriver.statementLimitWarning(
        'reports',
        poolSize: 20,
        cacheSize: 256,
        maxPreparedStatements: 16382,
      );
      expect(
        message,
        allOf([
          contains('[reports]'),
          contains('5120'),
          contains('20 connections'),
          contains('256'),
          contains('16382'),
          contains('every process'),
          contains('1461'),
          contains('DB_STATEMENT_CACHE_SIZE'),
        ]),
      );
      expect(
        MySqlDriver.statementLimitWarning(
          'mysql',
          poolSize: 1,
          cacheSize: 1,
          maxPreparedStatements: 0,
        ),
        contains('max_prepared_stmt_count (0)'),
      );
    });

    test('warnOfStatementLimit says nothing when the read fails or is not a '
        'number, and never throws', () async {
      final said = <String>[];
      Future<void> warn(Future<Object?> Function() ask) =>
          MySqlDriver.warnOfStatementLimit(
            'mysql',
            poolSize: 10,
            cacheSize: 500,
            ask: ask,
            onWarning: said.add,
          );
      await warn(() async => throw const MySQLServerException('denied', 1227));
      await warn(() async => null);
      await warn(() async => 'many');
      await warn(() => Completer<Object?>().future.timeout(Duration.zero));
      expect(said, isEmpty);
      await warn(() async => '16382');
      await warn(() async => 16382);
      expect(said, hasLength(2));
      expect(said.first, contains('5000'));
      await MySqlDriver.warnOfStatementLimit(
        'mysql',
        poolSize: 10,
        cacheSize: 500,
        ask: () async => 16382,
        onWarning: (_) => throw StateError('no log'),
      );
    });
  });
}
