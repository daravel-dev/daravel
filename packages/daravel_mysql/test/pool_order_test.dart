// Who waits for a connection gets one in the order of asking, also when each
// connection is closed after its use: one that went to the end of the queue
// waited until its pool counted as exhausted.
import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:daravel/database_driver.dart' show SavepointExecutor;
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:daravel_mysql/src/wire/mysql_dart.dart'
    show MySQLConnectionPool;
import 'package:test/test.dart';

/// `DARAVEL_TEST_MYSQL=mysql://daravel:secret@127.0.0.1:3306/daravel_test`
/// (MySQL or MariaDB); skipped without it.
final String? _url = Platform.environment['DARAVEL_TEST_MYSQL'];

MySqlDriver _driver({required int pool}) {
  final url = Uri.parse(_url!);
  final [user, password] = url.userInfo.split(':');
  return MySqlDriver(
    host: url.host,
    port: url.port,
    database: url.pathSegments.first,
    username: user,
    password: password,
    maxConnections: pool,
    onWarning: (_) {},
  );
}

typedef _Use = Future<Object?> Function(MySqlDriver driver);

final _uses = <String, _Use>{
  'given back': (driver) => driver.select('SELECT 1'),
  'closed for its foreign key checks': (driver) =>
      driver.transaction((tx) => tx.execute('SET foreign_key_checks = 0')),
  'closed for a transaction opened again': (driver) =>
      driver.transaction<Object?>((tx) async {
        await SavepointExecutor.set(tx, 'daravel_sp_2');
        await tx.execute('CREATE TABLE IF NOT EXISTS pool_order (n INT)');
        await SavepointExecutor.set(tx, 'daravel_sp_3');
        return tx.execute('SET foreign_key_checks = 0');
      }),
  'closed for autocommit': (driver) => driver.execute('SET autocommit = 0'),
  'closed for a transaction left open': (driver) => driver
      .execute('START TRANSACTION')
      .then<Object?>((_) => fail('left open'), onError: (_) => null),
  'closed after an error': (driver) => driver
      .unprepared('BEGIN; SELECT nothing')
      .then<Object?>((_) => fail('it ran'), onError: (_) => null),
};

void main() {
  final skip = (_url ?? '').isEmpty ? 'DARAVEL_TEST_MYSQL is not set' : null;

  group('with a connection', skip: skip, tags: ['integration'], () {
    tearDownAll(() async {
      final driver = _driver(pool: 1);
      await driver.connect();
      await driver.execute('DROP TABLE IF EXISTS pool_order');
      await driver.close();
    });

    for (final MapEntry(key: how, value: use) in _uses.entries) {
      test('$how: those who wait keep their order', () async {
        final driver = _driver(pool: 1);
        addTearDown(driver.close);
        await driver.connect();
        final order = <int>[];
        await Future.wait([
          for (var i = 0; i < 12; i++)
            use(driver).whenComplete(() => order.add(i)),
        ]);
        expect(order, [for (var i = 0; i < 12; i++) i]);
      });
    }

    // The place in the queue, not how many others run first: a connection
    // that is slow to open is passed by those behind it, on the other places
    // of the pool, however fair the queue is.
    for (final size in [1, 3]) {
      test('closed each time, 30 callers on a pool of $size: each gets the '
          'next connection in the order of asking', () async {
        final url = Uri.parse(_url!);
        final [user, password] = url.userInfo.split(':');
        var opened = 0;
        final pool = MySQLConnectionPool(
          host: url.host,
          port: url.port,
          userName: user,
          password: password,
          databaseName: url.pathSegments.first,
          maxConnections: size,
          secure: false,
          allowPublicKeyRetrieval: true,
          // Asked once per connection, when it begins to open.
          connectAttributes: () => {'turn': '${opened++}'},
        );
        addTearDown(pool.close);
        var asked = 0;
        final turns = <int>[];
        var most = 0;
        await Future.wait([
          for (var caller = 0; caller < 30; caller++)
            () async {
              for (var i = 0; i < 20; i++) {
                final place = asked++;
                await pool.withConnection((connection) async {
                  final turn = connection.connectAttributes['turn']!;
                  turns.add(int.parse(turn) - place);
                  most = max(most, pool.allConnectionsQty);
                  connection.closeOnRelease = true;
                  await connection.execute('SELECT 1');
                });
              }
            }(),
        ]);
        expect(turns, List.filled(600, 0));
        expect(most, lessThanOrEqualTo(size));
      });
    }
  });

  test(
    'a server that hangs up: those who wait are told in their order',
    () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((client) => client.destroy());
      addTearDown(server.close);
      final pool = MySQLConnectionPool(
        host: '127.0.0.1',
        port: server.port,
        userName: 'dart',
        password: 'dart',
        maxConnections: 1,
        secure: false,
      );
      final order = <int>[];
      await Future.wait([
        for (var i = 0; i < 12; i++)
          pool
              .execute('SELECT 1')
              .then<void>(
                (_) => fail('no server'),
                onError: (_) => order.add(i),
              ),
      ]).timeout(const Duration(seconds: 20));
      expect(order, [for (var i = 0; i < 12; i++) i]);
      expect(pool.status().pendingConnections, 0);
    },
  );
}
