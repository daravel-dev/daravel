@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

/// `DARAVEL_TEST_MYSQL_SOCKET=/tmp/mysql/mysqld.sock`: the socket of the
/// server of `DARAVEL_TEST_MYSQL` (MySQL or MariaDB); skipped without both.
final String? _socket = Platform.environment['DARAVEL_TEST_MYSQL_SOCKET'];
final String? _url = Platform.environment['DARAVEL_TEST_MYSQL'];

MySqlDriver _driver(Map<String, String> env) {
  final config = DatabaseConfig.fromEnv(
    Env.fromMap({'DB_CONNECTION': 'mysql', ...env}),
    basePath: '.',
  );
  return MySqlDriver.fromConfig('mysql', config.connections['mysql']!);
}

void main() {
  test('DB_SOCKET is the unix_socket of Laravel: it wins over DB_HOST, and an '
      'empty one is none', () {
    expect(_driver({'DB_SOCKET': '/s'}).unixSocket, '/s');
    expect(_driver({'DB_HOST': 'db', 'DB_SOCKET': '/s'}).unixSocket, '/s');
    expect(_driver({'DB_SOCKET': ''}).unixSocket, isNull);
    expect(_driver({'DB_SOCKET': ' '}).unixSocket, isNull);
    expect(
      _driver({'DB_URL': 'mysql://app@localhost/shop?unix_socket=/run/s.sock'})
          .unixSocket,
      '/run/s.sock',
    );
    // Also a connection made from a URL alone, as `db:transfer` makes it.
    String? alone(String url) => ConnectionConfig.fromUrl(url).unixSocket;
    expect(alone('mysql://app@localhost/shop?unix_socket=/s'), '/s');
    expect(alone('mariadb://app@localhost/shop?unix_socket=/s'), '/s');
    expect(alone('mysql://app@localhost/shop'), isNull);
  });

  test('a socket has no TLS for a CA alone, and has it when asked for', () {
    final ca = {'DB_SOCKET': '/s', 'MYSQL_ATTR_SSL_CA': '/ca.pem'};
    expect(_driver(ca).secure, isFalse);
    expect(_driver({...ca, 'DB_SSLMODE': 'require'}).secure, isTrue);
    expect(_driver({'MYSQL_ATTR_SSL_CA': '/ca.pem'}).secure, isTrue);
  });

  test('no socket at the path: the error names it, not a CA file that the '
      'socket does not use', () async {
    final driver = _driver({
      'DB_SOCKET': '/nowhere/mysqld.sock',
      'MYSQL_ATTR_SSL_CA': '/nowhere/ca.pem',
    });
    addTearDown(driver.close);
    await expectLater(
      driver.connect(),
      throwsA(
        isA<SocketException>().having(
          (e) => '$e',
          'text',
          allOf(
            contains('No such file or directory'),
            contains('/nowhere/mysqld.sock'),
          ),
        ),
      ),
    );
  }, testOn: '!windows');

  final skip = (_url ?? '').isEmpty || (_socket ?? '').isEmpty
      ? 'DARAVEL_TEST_MYSQL or DARAVEL_TEST_MYSQL_SOCKET is not set'
      : null;
  group('live', skip: skip, () {
    late MySqlDriver driver;

    MySqlDriver open([Map<String, String> env = const {}, String query = '']) {
      final driver = _driver({
        // The port is nobody's: only the socket gets there.
        'DB_URL':
            '${_url!.split('?').first.replaceFirst(RegExp(r':\d+/'), ':1/')}'
            '$query',
        'DB_SOCKET': _socket!,
        'DB_POOL_SIZE': '2',
        ...env,
      });
      addTearDown(driver.close);
      return driver;
    }

    setUp(() async => await (driver = open()).connect());

    Future<Object?> one(
      String sql, [
      List<Object?> bindings = const [],
    ]) async => (await driver.select(sql, bindings)).single.values.single;

    test('the server sees a local connection', () async {
      final host = await one(
        'select host from information_schema.processlist where '
        'id = connection_id()',
      );
      expect(host, 'localhost');
    });

    test('statements, a transaction, and values longer than the system takes '
        'at once', () async {
      expect(await one('select ? + 1 as n', [41]), 42);
      await driver.execute('create temporary table unix_rows (body longtext)');
      final body = 'x' * (3 << 20);
      expect(await one('select ? as body', [body]), body);
      await driver.transaction((tx) async {
        expect((await tx.select('select 1 as n')).single['n'], 1);
      });
    });

    test('a statement over its time is stopped at the server, over a second '
        'connection', () async {
      final short = open({
        'DB_QUERY_TIMEOUT': '1',
      }, '?statement_timeout_mode=client');
      await short.connect();
      final watch = Stopwatch()..start();
      await expectLater(
        short.select('select sleep(20) as unix_sleep'),
        throwsA(anything),
      );
      Future<Object?> running() => one(
        'select count(*) as n from information_schema.processlist where '
        "info like 'select sleep(20) as unix_sleep%'",
      );
      while (await running() != 0) {
        expect(watch.elapsed, lessThan(const Duration(seconds: 8)));
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    });

    test('a session that the server ends: the pool opens another', () async {
      final other = open({'DB_POOL_SIZE': '1'});
      await other.connect();
      Future<Object?> id() async =>
          (await other.select('select connection_id() as id')).single['id'];
      final before = await id();
      await driver.execute('kill $before');
      Object? after;
      for (var i = 0; i < 20 && after == null; i++) {
        // The statement that meets the end may fail; no later one.
        after = await id().then<Object?>((id) => id, onError: (_) => null);
      }
      expect(after, allOf(isNotNull, isNot(before)));
    });
  });
}
