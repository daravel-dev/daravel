// #207: a connection id a killed worker reported may name another session
// by the time it is ended: MySQL and MariaDB give ids again from the start
// after a restart. It is killed only while it is still the session
// reported: same server run, same user.
@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

/// `DARAVEL_TEST_MYSQL=mysql://root:secret@127.0.0.1:3306/daravel_test`; skipped without it.
final String? _url = Platform.environment['DARAVEL_TEST_MYSQL'];

DatabaseConfig _databases() {
  final uri = Uri.parse(_url!);
  final user = uri.userInfo.split(':');
  return DatabaseConfig(
    defaultConnection: 'mysql',
    connections: {
      'mysql': ConnectionConfig(
        driver: 'mysql',
        host: uri.host,
        port: uri.port,
        database: uri.pathSegments.first,
        username: Uri.decodeComponent(user.first),
        password: user.length > 1 ? Uri.decodeComponent(user[1]) : null,
      ),
    },
  );
}

/// A session id: the connection id, the server's start (Unix seconds),
/// and the user.
({String id, String boot, String user}) _parts(String id) {
  final parts = id.split(':');
  return (id: parts[0], boot: parts[1], user: parts.skip(2).join(':'));
}

DatabaseManager _manager() =>
    DatabaseManager(_databases(), drivers: {'mysql': MySqlDriver.fromConfig});

void main() {
  final skip = (_url ?? '').isEmpty ? 'DARAVEL_TEST_MYSQL is not set' : null;

  late DatabaseManager victim;
  late DatabaseManager killer;
  setUp(() {
    if (skip != null) {
      return;
    }
    victim = _manager();
    killer = _manager();
  });
  tearDown(() async {
    if (skip == null) {
      await victim.closeAll();
      await killer.closeAll();
    }
  });

  Future<String> session() async {
    final driver = await victim.connection();
    await driver.select('SELECT 1');
    return (driver as SessionTerminatingDriver).sessionIds().single;
  }

  Future<bool> alive(String id) async =>
      (await (await killer.connection()).select(
        'SELECT 1 FROM information_schema.PROCESSLIST WHERE ID = ?',
        [int.parse(id)],
      )).isNotEmpty;

  Future<void> until(Future<bool> Function() done, String what) async {
    final deadline = DateTime.now().add(const Duration(seconds: 20));
    while (!await done()) {
      if (DateTime.now().isAfter(deadline)) {
        fail('timed out waiting for $what');
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  test(
    'an id is the connection id, the server\'s start and the user',
    () async {
      final (:id, :boot, :user) = _parts(await session());
      final row = (await (await victim.connection()).select(
        'SELECT CONNECTION_ID() AS id, SUBSTRING_INDEX(USER(), \'@\', 1) '
        'AS user',
      )).single;
      expect(id, '${row['id']}');
      expect(user, '${row['user']}');
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      expect(int.parse(boot), lessThanOrEqualTo(now + 2));
    },
    skip: skip,
  );

  test('an id of another server run (given again after a restart) ends '
      'nothing', () async {
    final (:id, :boot, :user) = _parts(await session());
    final earlier = int.parse(boot) - 1000;
    expect(
      await killer.terminateSession('mysql', '$id:$earlier:$user'),
      isFalse,
    );
    expect(await alive(id), isTrue);
  }, skip: skip);

  test('an id now held by another user ends nothing', () async {
    final (:id, :boot, user: _) = _parts(await session());
    expect(
      await killer.terminateSession('mysql', '$id:$boot:someone_else'),
      isFalse,
    );
    expect(await alive(id), isTrue);
  }, skip: skip);

  test('its own id ends the session', () async {
    final own = await session();
    expect(await killer.terminateSession('mysql', own), isTrue);
    await until(() async => !await alive(_parts(own).id), 'it gone');
  }, skip: skip);
}
