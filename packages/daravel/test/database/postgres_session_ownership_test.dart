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

  test('a configured application_name that is not ASCII keeps its session '
      'listed, and ended (#981)', () async {
    final uri = Uri.parse(_url!);
    final user = uri.userInfo.split(':');
    PostgresDriver driver(String applicationName) => PostgresDriver(
      name: 'pgsql',
      host: uri.host,
      port: uri.port,
      database: uri.pathSegments.first,
      username: Uri.decodeComponent(user.first),
      password: user.length > 1 ? Uri.decodeComponent(user[1]) : null,
      applicationName: applicationName,
    );
    for (final (configured, shown) in [
      ('café', 'caf? #'),
      ('naïve\tapp 🚀', 'na?ve?app ? #'),
      ('é' * 80, '${'?' * 49} #'),
    ]) {
      final driven = driver(configured);
      addTearDown(driven.close);
      await driven.connect();
      final id = driven.sessionIds().single;
      expect(_parts(id).name, startsWith(shown));
      expect(await killer.terminateSession('pgsql', id), isTrue);
      await until(() async => !await alive(_parts(id).pid), 'it gone');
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
          // Not whose it is now: the message is logged (#981).
          allOf(contains(pid), isNot(contains(name)), isNot(contains('#'))),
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

  // #1015: a server may refuse a statement that identifies the session. The
  // privileges are taken from PUBLIC in a database of this test's own, so
  // no other test meets them; `daravel` is a superuser and keeps them.
  group('a server that refuses to identify the session', () {
    const database = 'daravel_untagged';
    const role = 'daravel_untagged';

    Future<void> asAdmin(
      Future<void> Function(QueryExecutor admin) body, {
      String? inDatabase,
    }) async {
      final config = _databases().connections['pgsql']!;
      final driver = PostgresDriver(
        host: config.host!,
        port: config.port!,
        database: inDatabase ?? config.database,
        username: config.username,
        password: config.password,
        maxConnections: 1,
      );
      await driver.connect();
      try {
        await body(driver);
      } finally {
        await driver.close();
      }
    }

    Future<void> drop() => asAdmin((admin) async {
      await admin.execute('DROP DATABASE IF EXISTS $database WITH (FORCE)');
      await admin.execute('DROP ROLE IF EXISTS $role');
    });

    setUp(() async {
      if (skip != null) {
        return;
      }
      await drop();
      await asAdmin((admin) async {
        await admin.execute("CREATE ROLE $role LOGIN PASSWORD 'secret'");
        await admin.execute('CREATE DATABASE $database');
      });
    });
    tearDown(() async {
      if (skip == null) {
        await drop();
      }
    });

    late List<String> warnings;
    PostgresDriver refused({
      int pool = 2,
      void Function(String message)? onWarning,
    }) {
      final config = _databases().connections['pgsql']!;
      warnings = [];
      final driver = PostgresDriver.fromConfig(
        'pgsql',
        ConnectionConfig(
          driver: 'pgsql',
          host: config.host,
          port: config.port,
          database: database,
          username: role,
          password: 'secret',
          options: {'pool': pool},
        ),
        onWarning: onWarning ?? warnings.add,
      );
      addTearDown(driver.close);
      return driver;
    }

    for (final (what, statement) in [
      (
        'the tag',
        'REVOKE EXECUTE ON FUNCTION set_config(text, text, boolean) '
            'FROM PUBLIC',
      ),
      (
        'the read of its backend',
        'REVOKE SELECT ON pg_stat_activity FROM PUBLIC',
      ),
    ]) {
      test('$what refused: the connection is used, its session is not '
          'listed, and one warning says so', () async {
        await asAdmin(
          (admin) => admin.execute(statement),
          inDatabase: database,
        );
        final driver = refused();
        await driver.connect();
        // A second connection, and a reset (a dirty session), which
        // identify again.
        await driver.transaction((tx) async {
          await tx.select('SELECT 1');
          expect(await driver.select('SELECT 1 AS n'), [
            {'n': 1},
          ]);
        });
        await driver.execute('SET statement_timeout = 12345');
        expect(await driver.select('SELECT 2 AS n'), [
          {'n': 2},
        ]);
        expect(driver.sessionIds(), isEmpty);
        expect(warnings, hasLength(1));
        expect(
          warnings.single,
          allOf(
            startsWith('[pgsql] '),
            contains('42501'),
            contains('is not ended'),
          ),
        );
      }, skip: skip);
    }

    test('a LISTEN connection receives all the same', () async {
      await asAdmin(
        (admin) => admin.execute(
          'REVOKE EXECUTE ON FUNCTION set_config(text, text, boolean) '
          'FROM PUBLIC',
        ),
        inDatabase: database,
      );
      final driver = refused();
      await driver.connect();
      final received = Completer<String>();
      final subscription = driver
          .listen('daravel_untagged')
          .listen(
            (payload) {
              // A slow machine may deliver a second one before the cancel.
              if (!received.isCompleted) {
                received.complete(payload);
              }
            },
            onError: (Object error) {
              if (!received.isCompleted) {
                received.completeError(error);
              }
            },
          );
      addTearDown(subscription.cancel);
      // LISTEN is under way once onListen returned; notify until it arrives.
      final notifying = Timer.periodic(
        const Duration(milliseconds: 100),
        (_) => unawaited(
          driver.execute("SELECT pg_notify('daravel_untagged', 'hello')"),
        ),
      );
      addTearDown(notifying.cancel);
      expect(
        await received.future.timeout(const Duration(seconds: 10)),
        'hello',
      );
      notifying.cancel();
      expect(driver.sessionIds(), isEmpty);
    }, skip: skip);

    test('a connection lost while it is identified still fails', () async {
      PostgresDriver.debugAfterNaming = (run) =>
          run('SELECT pg_terminate_backend(pg_backend_pid())');
      addTearDown(() => PostgresDriver.debugAfterNaming = null);
      final driver = refused();
      await expectLater(driver.connect(), throwsA(anything));
      expect(driver.isConnected, isFalse);
      expect(warnings, isEmpty);
    }, skip: skip);

    /// Fails the identification of every connection from now on with
    /// SQLSTATE [code], as a server or a proxy that refuses with it.
    void refuseWith(String code, {String message = 'refused'}) =>
        PostgresDriver.debugAfterNaming = (run) => run(
          "DO \$\$ BEGIN RAISE EXCEPTION E'$message' "
          "USING ERRCODE = '$code'; END \$\$",
        );
    void resetHook() =>
        addTearDown(() => PostgresDriver.debugAfterNaming = null);

    /// Makes the pool reset its connection, which identifies it again.
    Future<void> identifyAgain(PostgresDriver driver) async {
      await driver.execute('SET statement_timeout = 12345');
      await driver.select('SELECT 1');
    }

    test('each SQLSTATE is told once, on one line: a cancelled statement '
        'does not hide a refusal that comes later', () async {
      resetHook();
      final driver = refused(pool: 1);
      refuseWith('57014', message: r'canceled\nsecond line');
      await driver.connect();
      await identifyAgain(driver);
      expect(warnings, hasLength(1));
      expect(warnings.single, contains('57014: canceled)'));
      expect(warnings.single, isNot(contains('\n')));

      refuseWith('42501');
      await identifyAgain(driver);
      await identifyAgain(driver);
      expect(warnings, hasLength(2));
      expect(warnings.last, contains('42501'));
    }, skip: skip);

    test('a server with ever new codes is told a few times only', () async {
      resetHook();
      final driver = refused(pool: 1);
      refuseWith('XX100');
      await driver.connect();
      for (var i = 101; i < 112; i++) {
        refuseWith('XX$i');
        await identifyAgain(driver);
      }
      expect(warnings, hasLength(5));
    }, skip: skip);

    test(
      'a warning that cannot be told does not fail the connection',
      () async {
        resetHook();
        refuseWith('42501');
        final driver = refused(
          onWarning: (_) => throw StateError('nobody to tell'),
        );
        await driver.connect();
        expect(await driver.select('SELECT 1 AS n'), [
          {'n': 1},
        ]);
      },
      skip: skip,
    );

    /// A refusal that leaves the connection inside a failed transaction, as
    /// a proxy that opens one of its own might.
    Future<void> refuseInTransaction() async {
      await asAdmin(
        (admin) =>
            admin.execute('REVOKE SELECT ON pg_stat_activity FROM PUBLIC'),
        inDatabase: database,
      );
      resetHook();
      PostgresDriver.debugAfterNaming = (run) => run('BEGIN');
    }

    test('a refusal that leaves a transaction open fails the connection: '
        'its queries would fail', () async {
      await refuseInTransaction();
      final driver = refused();
      await expectLater(driver.connect(), throwsA(anything));
      expect(driver.isConnected, isFalse);
      expect(warnings, isEmpty);
    }, skip: skip);

    for (final paused in [false, true]) {
      test('a LISTEN connection that fails so is closed'
          '${paused ? ', also while its listener is paused' : ''}', () async {
        await refuseInTransaction();
        final driver = refused();
        final failed = Completer<Object>();
        final subscription = driver
            .listen('daravel_untagged')
            .listen((_) {}, onError: failed.complete);
        addTearDown(subscription.cancel);
        if (paused) {
          subscription.pause();
          // Its backend is there, then the refusal comes.
          await Future<void>.delayed(const Duration(milliseconds: 300));
        } else {
          await failed.future.timeout(const Duration(seconds: 10));
        }
        // The administrator's own connection is not to be refused.
        PostgresDriver.debugAfterNaming = null;
        await asAdmin(
          (admin) => until(
            () async => (await admin.select(
              r'SELECT 1 FROM pg_stat_activity WHERE datname = $1',
              [database],
            )).isEmpty,
            'the LISTEN backend gone',
          ),
        );
      }, skip: skip);
    }
  });
}
