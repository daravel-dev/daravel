import 'dart:async';

import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

import 'support/fake_mysql.dart';

/// A pool that outlives an upgrade of its server opens its next connections
/// for the version that answers then.
void main() {
  test('a connection to a server that was upgraded meanwhile has the sql_mode '
      'of the new version', () async {
    final server = await FakeMySql.start();
    addTearDown(server.close);
    server
      ..version = '5.7.44'
      ..other = (_, text) => switch (text) {
        _ when text.contains('VERSION()') => MySqlReply.texts({
          'v': server.version,
        }),
        _
            when text.contains('NO_AUTO_CREATE_USER') &&
                server.version == '8.0.46' =>
          MySqlReply.error(
            1231,
            "Variable 'sql_mode' can't be set to the value of "
            "'NO_AUTO_CREATE_USER'",
          ),
        _ => null,
      };
    final db = MySqlDriver(
      host: '127.0.0.1',
      port: server.port,
      database: 'd',
      username: 'u',
      password: 'p',
      strict: true,
      maxConnections: 1,
      onWarning: (_) {},
    );
    addTearDown(db.close);
    await db.connect();
    expect(server.texts, contains(contains('NO_AUTO_CREATE_USER')));
    server
      ..version = '8.0.46'
      ..texts.clear()
      ..drop();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await db.execute('DO 1');
    expect(server.texts.where((text) => text.contains('sql_mode')), [
      isNot(contains('NO_AUTO_CREATE_USER')),
    ]);

    // The version is asked once, not at each connection.
    server
      ..texts.clear()
      ..drop();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await db.execute('DO 1');
    expect(server.texts.where((text) => text.contains('VERSION()')), isEmpty);
  });

  test(
    'connections that open at the same time to servers of two versions '
    'each have the sql_mode of their own, and so do those after them',
    () async {
      final server = await FakeMySql.start();
      addTearDown(server.close);
      final old = Completer<void>();
      final isAsked = Completer<void>();
      var holds = false;
      var isLate = false;
      server
        ..beforeText = (text) async {
          if (text.contains('VERSION()') && holds) {
            holds = false;
            isAsked.complete();
            await old.future;
            isLate = true;
          }
        }
        ..other = (_, text) {
          if (!text.contains('VERSION()')) {
            return null;
          }
          final version = isLate ? '5.7.44' : '8.0.46';
          isLate = false;
          return MySqlReply.texts({'v': version});
        };
      final db = MySqlDriver(
        host: '127.0.0.1',
        port: server.port,
        database: 'd',
        username: 'u',
        password: 'p',
        strict: true,
        maxConnections: 2,
        onWarning: (_) {},
      );
      addTearDown(db.close);
      List<Matcher> modes(List<bool> old) => [
        for (final it in old)
          it
              ? contains('NO_AUTO_CREATE_USER')
              : isNot(contains('NO_AUTO_CREATE_USER')),
      ];
      Iterable<String> sent() =>
          server.texts.where((text) => text.contains('sql_mode'));

      server.version = '8.0.1';
      await db.connect();
      server
        ..version = '5.7.44'
        ..texts.clear()
        ..drop();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      holds = true;
      final first = db.execute('DO 1');
      await isAsked.future;
      server.version = '8.0.46';
      final second = db.execute('DO 1');
      while (sent().isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      old.complete();
      await Future.wait([first, second]);
      expect(sent(), modes([false, true]));

      server
        ..texts.clear()
        ..drop();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await db.execute('DO 1');
      expect(sent(), modes([false]));
    },
  );
}
