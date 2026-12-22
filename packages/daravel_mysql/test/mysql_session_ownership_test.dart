// #207: a connection id a killed worker reported may name another session
// by the time it is ended: MySQL and MariaDB give ids again from the start
// after a restart, and another server may answer at the same address. It is
// killed only while it is still the session reported: the same server, the
// connection's own tag, the same user; the checks and the KILL run on one
// connection. Without a tag (performance_schema off) it is never killed.
@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

/// `DARAVEL_TEST_MYSQL=mysql://daravel:secret@127.0.0.1:3306/daravel_test`;
/// skipped without it. `DARAVEL_TEST_MYSQL_ROOT` (a user that may create
/// users and read performance_schema) adds the tests that need one.
final String? _url = Platform.environment['DARAVEL_TEST_MYSQL'];
final String? _rootUrl = Platform.environment['DARAVEL_TEST_MYSQL_ROOT'];

DatabaseConfig _databases([String? url]) {
  final uri = Uri.parse(url ?? _url!);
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

/// A session id: the connection id, the server's identity, the
/// connection's tag and the user.
({String id, String server, String tag, String user}) _parts(String id) {
  final parts = id.split(':');
  return (
    id: parts[0],
    server: parts[1],
    tag: parts[2],
    user: parts.skip(3).join(':'),
  );
}

String _id(({String id, String server, String tag, String user}) parts) =>
    '${parts.id}:${parts.server}:${parts.tag}:${parts.user}';

/// Forwards connections to the server at [_url], and drops the first
/// packet a client sends that holds [drop]'s text once it is set: the
/// server never sees it, and never answers. Counts the connections opened
/// through it.
final class _Proxy {
  _Proxy._(this._server, this._target);

  static Future<_Proxy> start() async {
    final target = Uri.parse(_url!);
    final proxy = _Proxy._(
      await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
      target,
    );
    proxy._server.listen(proxy._forward);
    return proxy;
  }

  final ServerSocket _server;
  final Uri _target;
  final List<Socket> _sockets = [];
  int connections = 0;
  String? drop;

  int get port => _server.port;

  Future<void> _forward(Socket client) async {
    connections++;
    final upstream = await Socket.connect(_target.host, _target.port);
    _sockets.addAll([client, upstream]);
    upstream.listen(
      client.add,
      onDone: client.destroy,
      onError: (_) => client.destroy(),
    );
    client.listen(
      (data) {
        final marker = drop;
        if (marker != null && String.fromCharCodes(data).contains(marker)) {
          drop = null;
          return;
        }
        upstream.add(data);
      },
      onDone: upstream.destroy,
      onError: (_) => upstream.destroy(),
    );
  }

  Future<void> close() async {
    await _server.close();
    for (final socket in _sockets) {
      socket.destroy();
    }
  }
}

DatabaseManager _manager([String? url]) => DatabaseManager(
  _databases(url),
  drivers: {'mysql': MySqlDriver.fromConfig},
);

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

  /// A session of [victim] whose tag the server shows; null, and the test
  /// skipped, where it does not (performance_schema off): such a session
  /// is never killed.
  Future<String?> tagged() async {
    final id = await session();
    if (_parts(id).tag == '-') {
      markTestSkipped('the server does not show connection attributes');
      return null;
    }
    return id;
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

  test('an id is the connection id, the server\'s identity, the '
      'connection\'s tag and the user', () async {
    final parts = _parts(await session());
    final db = await victim.connection();
    final row = (await db.select(
      'SELECT CONNECTION_ID() AS id, VERSION() AS v, (SELECT USER FROM '
      'information_schema.PROCESSLIST WHERE ID = CONNECTION_ID()) AS user',
    )).single;
    expect(parts.id, '${row['id']}');
    expect(parts.user, '${row['user']}');
    final mariadb = '${row['v']}'.toLowerCase().contains('mariadb');
    final server = (await db.select(
      mariadb ? 'SELECT @@server_uid AS s' : 'SELECT @@server_uuid AS s',
    )).single['s'];
    expect(parts.server, '$server');
    final schema = (await db.select('SELECT @@performance_schema AS p'))
        .single['p'];
    if ('$schema' == '1') {
      expect(parts.tag, matches(RegExp(r'^[0-9a-f]{12}$')));
      final shown = await db.select(
        'SELECT ATTR_VALUE AS v FROM '
        'performance_schema.session_account_connect_attrs WHERE '
        "PROCESSLIST_ID = ? AND ATTR_NAME = 'daravel_tag'",
        [int.parse(parts.id)],
      );
      expect(shown.single['v'], parts.tag);
    } else {
      expect(parts.tag, '-', reason: 'performance_schema is off');
    }
  }, skip: skip);

  test('each connection carries a tag of its own', () async {
    final driver = await victim.connection();
    await driver.transaction((tx) async {
      await tx.select('SELECT 1');
      await driver.select('SELECT 1');
    });
    final ids = (driver as SessionTerminatingDriver).sessionIds();
    expect(ids, hasLength(2));
    final tags = {for (final id in ids) _parts(id).tag};
    if (!tags.contains('-')) {
      expect(tags, hasLength(2));
    }
  }, skip: skip);

  test('an id with a tag another connection carries ends nothing', () async {
    final parts = _parts(await session());
    if (parts.tag == '-') {
      markTestSkipped('the server does not show connection attributes');
      return;
    }
    final other = (
      id: parts.id,
      server: parts.server,
      tag: 'ffffffffffff',
      user: parts.user,
    );
    expect(await killer.terminateSession('mysql', _id(other)), isFalse);
    expect(await alive(parts.id), isTrue);
  }, skip: skip);

  test('an id of another server ends nothing', () async {
    final parts = _parts(await session());
    final other = (
      id: parts.id,
      server: 'another-server',
      tag: parts.tag,
      user: parts.user,
    );
    expect(await killer.terminateSession('mysql', _id(other)), isFalse);
    expect(await alive(parts.id), isTrue);
  }, skip: skip);

  test('an id now held by another user ends nothing', () async {
    final parts = _parts(await session());
    final other = (
      id: parts.id,
      server: parts.server,
      tag: parts.tag,
      user: 'someone_else',
    );
    expect(await killer.terminateSession('mysql', _id(other)), isFalse);
    expect(await alive(parts.id), isTrue);
  }, skip: skip);

  test('its own id ends the session', () async {
    final own = await tagged();
    if (own == null) {
      return;
    }
    expect(await killer.terminateSession('mysql', own), isTrue);
    await until(() async => !await alive(_parts(own).id), 'it gone');
  }, skip: skip);

  test('the driver asks proceed before the KILL: false ends nothing', () async {
    final own = await tagged();
    if (own == null) {
      return;
    }
    var asked = 0;
    expect(
      await ((await killer.connection()) as SessionTerminatingDriver)
          .terminateSession(
            own,
            proceed: () {
              asked++;
              return false;
            },
          ),
      isFalse,
    );
    expect(asked, greaterThan(0));
    expect(await alive(_parts(own).id), isTrue);
  }, skip: skip);

  test('the driver asks proceed again right before the KILL: a close during '
      'the checks ends nothing', () async {
    final own = await tagged();
    if (own == null) {
      return;
    }
    var asked = 0;
    expect(
      await ((await killer.connection()) as SessionTerminatingDriver)
          .terminateSession(own, proceed: () => ++asked == 1),
      isFalse,
    );
    expect(asked, 2);
    expect(await alive(_parts(own).id), isTrue);
  }, skip: skip);

  test('an id without a tag ends nothing, even of this very server run, and '
      'says ownership could not be proven', () async {
    // Without the tag, the same id, user and server may name another
    // client's connection: the server restarted and gave the id again.
    final warnings = <String>[];
    final warned = DatabaseManager(
      _databases(),
      drivers: {
        'mysql': (name, connection) =>
            MySqlDriver.fromConfig(name, connection, onWarning: warnings.add),
      },
    );
    addTearDown(warned.closeAll);
    final parts = _parts(await session());
    final untagged = (
      id: parts.id,
      server: parts.server,
      tag: '-',
      user: parts.user,
    );
    expect(await warned.terminateSession('mysql', _id(untagged)), isFalse);
    expect(await alive(parts.id), isTrue);
    expect(
      warnings,
      contains(allOf(contains(parts.id), contains('could not be proven'))),
    );
  }, skip: skip);

  test('a close while the KILL waits for its turn ends nothing: proceed is '
      'asked once more as the KILL is written', () async {
    final own = await tagged();
    if (own == null) {
      return;
    }
    var asked = 0;
    // The checks pass; the close comes after the last of them, while the
    // KILL is on its way (it used to be prepared first, and a prepare that
    // stalled past the supervisor's wait was followed by the KILL anyway).
    final ended =
        await ((await killer.connection()) as SessionTerminatingDriver)
            .terminateSession(own, proceed: () => ++asked <= 2);
    expect(ended, isFalse);
    expect(asked, 3);
    expect(await alive(_parts(own).id), isTrue);
  }, skip: skip);

  group('through a server that stops answering', () {
    late _Proxy proxy;
    late DatabaseManager slow;
    setUp(() async {
      if (skip != null) {
        return;
      }
      proxy = await _Proxy.start();
      final config = _databases().connections['mysql']!;
      slow = DatabaseManager(
        DatabaseConfig(
          defaultConnection: 'mysql',
          connections: {
            'mysql': ConnectionConfig(
              driver: 'mysql',
              host: '127.0.0.1',
              port: proxy.port,
              database: config.database,
              username: config.username,
              password: config.password,
              // The client's timeout, which interrupts a statement with a
              // KILL QUERY from a second connection.
              options: const {
                'query_timeout': 1,
                'statement_timeout_mode': 'client',
              },
            ),
          },
        ),
        drivers: {'mysql': MySqlDriver.fromConfig},
      );
      // The pool's connection is open, and identified, before the server
      // stops answering.
      await (await slow.connection()).select('SELECT 1');
    });
    tearDown(() async {
      if (skip == null) {
        await slow.closeAll();
        await proxy.close();
      }
    });

    test('a check with no answer closes its connection after the statement '
        'timeout and 5 s, and sends no KILL QUERY from another', () async {
      final own = await tagged();
      if (own == null) {
        return;
      }
      final before = proxy.connections;
      proxy.drop = 'PROCESSLIST WHERE ID';
      await expectLater(
        slow
            .terminateSession('mysql', own)
            .timeout(const Duration(seconds: 15)),
        throwsA(
          isA<TimeoutException>().having(
            (e) => e.duration,
            'the bound, not the test\'s',
            const Duration(seconds: 6),
          ),
        ),
      );
      expect(proxy.drop, isNull, reason: 'the check was held back');
      expect(proxy.connections, before, reason: 'no second connection');
      expect(await alive(_parts(own).id), isTrue);
    }, skip: skip);

    test('a KILL with no answer is given up after the statement timeout and '
        '5 s, its connection closed', () async {
      final own = await tagged();
      if (own == null) {
        return;
      }
      final before = proxy.connections;
      proxy.drop = 'KILL CONNECTION';
      await expectLater(
        slow
            .terminateSession('mysql', own)
            .timeout(const Duration(seconds: 15)),
        throwsA(
          isA<TimeoutException>().having(
            (e) => e.duration,
            'the bound',
            const Duration(seconds: 6),
          ),
        ),
      );
      expect(proxy.drop, isNull, reason: 'the KILL was held back');
      expect(proxy.connections, before, reason: 'no second connection');
      expect(await alive(_parts(own).id), isTrue);
    }, skip: skip);
  });

  group('with a user that may create users', () {
    final rootSkip =
        skip ??
        ((_rootUrl ?? '').isEmpty
            ? 'DARAVEL_TEST_MYSQL_ROOT is not set'
            : null);
    late DatabaseManager root;
    setUp(() {
      if (rootSkip == null) {
        root = _manager(_rootUrl);
      }
    });
    tearDown(() async {
      if (rootSkip == null) {
        await root.closeAll();
      }
    });

    test('a user whose name holds an @ (service@tenant) is compared whole: '
        'its own id ends its session', () async {
      final db = await root.connection() as MySqlDriver;
      const name = 'svc@tenant';
      await db.unprepared("DROP USER IF EXISTS '$name'@'%'");
      await db.unprepared("CREATE USER '$name'@'%' IDENTIFIED BY 'secret'");
      addTearDown(() async {
        final db = await root.connection() as MySqlDriver;
        await db.unprepared("DROP USER IF EXISTS '$name'@'%'");
      });
      final database = Uri.parse(_url!).pathSegments.first;
      await db.unprepared("GRANT ALL ON `$database`.* TO '$name'@'%'");
      final base = Uri.parse(_url!);
      final url = base
          .replace(userInfo: '${Uri.encodeComponent(name)}:secret')
          .toString();
      final tenant = _manager(url);
      final tenantKiller = _manager(url);
      addTearDown(tenant.closeAll);
      addTearDown(tenantKiller.closeAll);
      final driver = await tenant.connection();
      await driver.select('SELECT 1');
      final own = (driver as SessionTerminatingDriver).sessionIds().single;
      expect(_parts(own).user, name);
      // Asked of the server, not read off the id: a tag lost by a mistake
      // must fail here, not skip.
      final Object? shown;
      try {
        shown = (await driver.select(
          'SELECT COUNT(*) AS n FROM '
          'performance_schema.session_account_connect_attrs '
          'WHERE PROCESSLIST_ID = CONNECTION_ID()',
        )).single['n'];
      } on QueryException {
        markTestSkipped('the account may not read connection attributes');
        return;
      }
      if ('$shown' == '0') {
        markTestSkipped('the server does not show connection attributes');
        return;
      }
      expect(_parts(own).tag, isNot('-'));
      expect(await tenantKiller.terminateSession('mysql', own), isTrue);
      await until(() async => !await alive(_parts(own).id), 'it gone');
    }, skip: rootSkip);

    test('the checks and the KILL run on one connection', () async {
      final db = await root.connection();
      final schema = (await db.select('SELECT @@performance_schema AS p'))
          .single['p'];
      if ('$schema' != '1') {
        markTestSkipped('performance_schema is off');
        return;
      }
      final own = await session();
      expect(await killer.terminateSession('mysql', own), isTrue);
      // The thread that ran the KILL: its last statements (the history
      // keeps 10 per thread) hold the checks too, the user's, the tag's
      // and the server's identity, all as text.
      final killId = _parts(own).id;
      final events = await db.select(
        'SELECT h.EVENT_NAME AS e, h.SQL_TEXT AS q FROM '
        'performance_schema.events_statements_history h WHERE h.THREAD_ID = '
        '(SELECT THREAD_ID FROM performance_schema.events_statements_history '
        "WHERE SQL_TEXT = 'KILL CONNECTION $killId' LIMIT 1) "
        'ORDER BY h.EVENT_ID',
      );
      final names = [for (final row in events) '${row['e']}'];
      expect(names.last, 'statement/sql/kill', reason: '$events');
      final texts = [for (final row in events) '${row['q']}'];
      expect(
        texts,
        containsAll([
          contains('information_schema.PROCESSLIST WHERE ID = $killId'),
          contains('session_account_connect_attrs'),
          'SELECT @@server_uuid AS s',
        ]),
        reason: 'the checks, on the same connection: $events',
      );
    }, skip: rootSkip);
  });
}
