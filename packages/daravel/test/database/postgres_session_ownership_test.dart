// #207: a session id a killed worker reported may name another session by
// the time it is ended: a backend pid the server gave again after the
// session ended, or a backend a pooler such as PgBouncer hands to other
// clients. It is ended only while it is still the session reported.
@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `DARAVEL_TEST_PG=postgres://daravel:secret@127.0.0.1:5432/daravel_test`; skipped without it.
final String? _url = Platform.environment['DARAVEL_TEST_PG'];

DatabaseConfig _databases() {
  final uri = Uri.parse(_url!);
  final user = uri.userInfo.split(':');
  return DatabaseConfig(
    defaultConnection: 'pgsql',
    connections: {
      'pgsql': ConnectionConfig(
        driver: 'pgsql',
        host: uri.host,
        port: uri.port,
        database: uri.pathSegments.first,
        username: Uri.decodeComponent(user.first),
        password: user.length > 1 ? Uri.decodeComponent(user[1]) : null,
      ),
    },
  );
}

/// A session id: the backend pid, its start, and its application name.
({String pid, String started, String name}) _parts(String id) {
  final parts = id.split(':');
  return (pid: parts[0], started: parts[1], name: parts.skip(2).join(':'));
}

void main() {
  final skip = (_url ?? '').isEmpty ? 'DARAVEL_TEST_PG is not set' : null;

  late DatabaseManager victim;
  late DatabaseManager killer;
  setUp(() {
    if (skip != null) {
      return;
    }
    victim = DatabaseManager(_databases());
    killer = DatabaseManager(_databases());
  });
  tearDown(() async {
    if (skip == null) {
      await victim.closeAll();
      await killer.closeAll();
    }
  });

  Future<SessionTerminatingDriver> opened(DatabaseManager db) async {
    final driver = await db.connection();
    await driver.select('SELECT 1');
    return driver as SessionTerminatingDriver;
  }

  Future<bool> alive(String pid) async =>
      (await (await killer.connection()).select(
        r'SELECT 1 FROM pg_stat_activity WHERE pid = $1::int',
        [int.parse(pid)],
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

  test('each connection is told apart in application_name, after the '
      'configured one, and its id names its backend pid and start', () async {
    final driver = await opened(victim);
    // A second connection: the first is held by the transaction.
    await driver.transaction((tx) async {
      await tx.select('SELECT 1');
      await driver.select('SELECT 1');
    });
    final ids = driver.sessionIds();
    expect(ids, hasLength(2));
    final names = {for (final id in ids) _parts(id).name};
    expect(names, hasLength(2), reason: 'one tag per connection');
    for (final id in ids) {
      final (:pid, :started, :name) = _parts(id);
      expect(name, startsWith('daravel #'));
      final rows = await (await killer.connection()).select(
        r'SELECT application_name AS name, '
        r'extract(epoch from backend_start)::text AS started '
        r'FROM pg_stat_activity WHERE pid = $1::int',
        [int.parse(pid)],
      );
      expect(rows.single['name'], name);
      expect(rows.single['started'], started);
    }
  }, skip: skip);

  test('a backend read back under a name that is not the tag set ends '
      'nothing: its session is not listed', () async {
    // A transaction pooler hands the read to another backend, which carries
    // its own name.
    PostgresDriver.debugAfterNaming = (run) =>
        run("SELECT set_config('application_name', 'another client', false)");
    addTearDown(() => PostgresDriver.debugAfterNaming = null);
    final driver = await opened(victim);
    expect(driver.sessionIds(), isEmpty);
  }, skip: skip);

  test('an id whose backend started at another time (its pid given again) '
      'ends nothing', () async {
    final (:pid, :started, :name) = _parts(
      (await opened(victim)).sessionIds().single,
    );
    expect(
      await killer.terminateSession('pgsql', '$pid:${started}1:$name'),
      isFalse,
    );
    expect(await alive(pid), isTrue);
  }, skip: skip);

  test('an id whose backend now carries another application_name (a pooler '
      'gave it to another client) ends nothing, and says so', () async {
    final (:pid, :started, name: _) = _parts(
      (await opened(victim)).sessionIds().single,
    );
    await expectLater(
      killer.terminateSession('pgsql', '$pid:$started:daravel #other'),
      throwsA(isA<SessionReassignedException>()),
    );
    expect(await alive(pid), isTrue);
  }, skip: skip);

  test('a reassignment is told from the statement that finds it: nothing '
      'after it can hold it back past the supervisor\'s wait', () async {
    final (:pid, :started, :name) = _parts(
      (await opened(victim)).sessionIds().single,
    );
    // Any further statement stalls, as a server that stopped answering.
    final stalled = Completer<void>();
    PostgresDriver.debugBeforeFurtherStatement = () => stalled.future;
    addTearDown(() {
      PostgresDriver.debugBeforeFurtherStatement = null;
      stalled.complete();
    });
    await expectLater(
      killer
          .terminateSession('pgsql', '$pid:$started:daravel #other')
          .timeout(const Duration(seconds: 3)),
      throwsA(
        isA<SessionReassignedException>().having(
          (e) => e.message,
          'message',
          contains('"$name"'),
        ),
      ),
    );
    expect(await alive(pid), isTrue);
  }, skip: skip);

  test('its own id ends the session', () async {
    final id = (await opened(victim)).sessionIds().single;
    expect(await killer.terminateSession('pgsql', id), isTrue);
    await until(() async => !await alive(_parts(id).pid), 'the session gone');
  }, skip: skip);

  test('the connection a LISTEN holds is listed, and can be ended', () async {
    final driver = await opened(victim) as PostgresDriver;
    final pooled = driver.sessionIds().single;
    final ended = Completer<void>();
    final subscription = driver
        .listen('daravel_session_ownership')
        .listen(
          (_) {},
          onError: (Object _) {
            if (!ended.isCompleted) {
              ended.complete();
            }
          },
          onDone: () {
            if (!ended.isCompleted) {
              ended.complete();
            }
          },
        );
    addTearDown(subscription.cancel);
    await until(
      () async => driver.sessionIds().length == 2,
      'the LISTEN connection listed',
    );
    final listening = driver.sessionIds().firstWhere((id) => id != pooled);
    expect(await killer.terminateSession('pgsql', listening), isTrue);
    await ended.future.timeout(const Duration(seconds: 10));
    await until(
      () async => driver.sessionIds().length == 1,
      'the ended LISTEN connection no longer listed',
    );
  }, skip: skip);

  test('a session reset (a dirty session: DISCARD ALL, then the setup '
      'again) keeps the connection\'s tag, and so its id', () async {
    final driver = await opened(victim);
    final before = driver.sessionIds().single;
    // A session-level SET makes the session dirty: the pool resets it when
    // it comes back, and runs the connection setup again.
    await driver.execute('SET statement_timeout = 12345');
    await driver.select('SELECT 1');
    await driver.select('SELECT 1');
    expect(
      (await driver.select('SHOW statement_timeout')).single.values.single,
      isNot('12345ms'),
      reason: 'the reset ran',
    );
    expect(driver.sessionIds(), [before]);
    final (:pid, started: _, :name) = _parts(before);
    final rows = await (await killer.connection()).select(
      r'SELECT application_name AS name FROM pg_stat_activity '
      r'WHERE pid = $1::int',
      [int.parse(pid)],
    );
    expect(rows.single['name'], name);
  }, skip: skip);

  test('a LISTEN connection stays in openSessions after closeAll, until '
      'its subscription is cancelled', () async {
    final driver = await opened(victim) as PostgresDriver;
    final subscription = driver
        .listen('daravel_session_ownership_close')
        .listen((_) {}, onError: (Object _) {});
    var cancelled = false;
    addTearDown(() => cancelled ? null : subscription.cancel());
    await until(
      () async => driver.sessionIds().length == 2,
      'the LISTEN connection listed',
    );
    await victim.closeAll();
    final listed = victim.openSessions()['pgsql'];
    expect(listed, hasLength(1), reason: 'the pool is closed, the LISTEN not');
    expect(driver.sessionIds(), listed);
    cancelled = true;
    await subscription.cancel();
    await until(
      () async => victim.openSessions().isEmpty,
      'the LISTEN connection no longer listed',
    );
  }, skip: skip);

  test('the driver asks proceed before the end: false ends nothing', () async {
    final id = (await opened(victim)).sessionIds().single;
    var asked = 0;
    expect(
      await ((await killer.connection()) as SessionTerminatingDriver)
          .terminateSession(
            id,
            proceed: () {
              asked++;
              return false;
            },
          ),
      isFalse,
    );
    expect(asked, greaterThan(0));
    expect(await alive(_parts(id).pid), isTrue);
  }, skip: skip);
}
