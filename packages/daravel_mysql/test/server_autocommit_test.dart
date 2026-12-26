@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

/// A server that opens its sessions with autocommit off, by its own setting
/// or by its `init_connect`: each write outside `DB.transaction` was told
/// saved and rolled back when its connection closed. MySQL 8.4 says in its
/// answers that autocommit is on where `autocommit` is off for the server.
///
/// Runs when `DARAVEL_TEST_MYSQL` is set, and `DARAVEL_TEST_MYSQL_ROOT`, a
/// user that may `SET GLOBAL`.
void main() {
  final url = Platform.environment['DARAVEL_TEST_MYSQL'];
  final rootUrl = Platform.environment['DARAVEL_TEST_MYSQL_ROOT'];
  if (url == null || url.isEmpty || rootUrl == null || rootUrl.isEmpty) {
    test('skipped: DARAVEL_TEST_MYSQL_ROOT not set', () {}, skip: true);
    return;
  }

  Future<MySqlDriver> open(
    String url, {
    List<String> initCommands = const [],
  }) async {
    final uri = Uri.parse(url);
    final user = uri.userInfo.split(':');
    final made = MySqlDriver(
      name: 'mysql',
      host: uri.host,
      port: uri.hasPort ? uri.port : 3306,
      database: uri.pathSegments.first,
      username: Uri.decodeComponent(user.first),
      password: Uri.decodeComponent(user.last),
      maxConnections: 1,
      initCommands: initCommands,
    );
    await made.connect();
    addTearDown(made.close);
    return made;
  }

  for (final (name, set) in [
    ('autocommit', '0'),
    ('init_connect', "'SET autocommit = 0'"),
  ]) {
    group('a server with $name = $set', () {
      setUp(() async {
        final root = await open(rootUrl);
        await root.execute('DROP TABLE IF EXISTS server_autocommit');
        await root.execute('CREATE TABLE server_autocommit (n INT)');
        addTearDown(() => root.execute('DROP TABLE server_autocommit'));
        final [before] = await root.select('SELECT @@GLOBAL.$name AS was');
        await root.execute('SET GLOBAL $name = $set');
        addTearDown(
          () => root.execute('SET GLOBAL $name = ?', [before['was']]),
        );
      });

      Future<int> rows() async {
        final other = await open(url);
        return (await other.select('SELECT n FROM server_autocommit')).length;
      }

      test('keeps a write outside a transaction', () async {
        final db = await open(url);
        await db.execute('INSERT INTO server_autocommit VALUES (?)', [1]);
        expect(await rows(), 1, reason: 'seen by another connection');
        await db.close();
        expect(await rows(), 1, reason: 'after the connection has closed');
      });

      test('has autocommit off when an init command asks for it', () async {
        final db = await open(url, initCommands: ['SET autocommit = 0']);
        final row = (await db.select('SELECT @@autocommit AS a')).single;
        expect('${row['a']}', '0');
      });
    });
  }
}
