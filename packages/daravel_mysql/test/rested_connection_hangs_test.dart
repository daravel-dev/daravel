import 'dart:async';

import 'package:daravel_mysql/src/wire/mysql_dart.dart';
import 'package:test/test.dart';

import 'support/fake_mysql.dart';

/// A pool asks a connection that has rested for a minute `SELECT 1` before it
/// lends it: something in between may have forgotten it without a word.
void main() {
  test(
    'a rested connection whose server says nothing gives its place back',
    () async {
      final server = await FakeMySql.start();
      addTearDown(server.close);
      final pool = MySQLConnectionPool(
        host: '127.0.0.1',
        port: server.port,
        userName: 'u',
        password: 'p',
        maxConnections: 1,
        secure: false,
        timeoutMs: 300,
        idleTestThreshold: Duration.zero,
      );
      addTearDown(pool.close);
      Future<void> use() async => pool.withConnection((c) => c.execute('DO 1'));

      await use();
      final before = server.connections;
      server.other = (_, text) => text == 'SELECT 1' ? [] : null;
      await use().timeout(const Duration(seconds: 3));
      expect(server.connections, before + 1);
      expect(pool.status().activeConnections, 0);
    },
  );
}
