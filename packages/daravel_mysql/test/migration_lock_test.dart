import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:daravel_mysql/src/wire/src/mysql_protocol/mysql_packet.dart'
    show sha1;
import 'package:test/test.dart';

/// The migration lock on MySQL and MariaDB (`GET_LOCK`). Runs only when
/// `DARAVEL_TEST_MYSQL` is set (see `mysql_integration_test.dart`).
void main() {
  final url = Platform.environment['DARAVEL_TEST_MYSQL'];
  if (url == null || url.isEmpty) {
    test(
      'mysql migration lock (skipped: DARAVEL_TEST_MYSQL not set)',
      () {},
      skip: true,
    );
    return;
  }
  final uri = Uri.parse(url);
  final user = uri.userInfo.split(':');

  DatabaseManager release({
    String wait = '10',
    String? database,
    List<String> initCommands = const [],
    int pool = 1,
  }) {
    final db = DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'mysql',
        connections: {
          'mysql': ConnectionConfig(
            driver: 'mysql',
            database: database ?? uri.path.substring(1),
            host: uri.host,
            port: uri.hasPort ? uri.port : 3306,
            username: user.first,
            password: user.length > 1 ? Uri.decodeComponent(user[1]) : null,
            // The migrations have one connection: the lock takes none of it.
            options: {
              'pool': pool,
              'migration_lock_timeout': wait,
              'init_commands': initCommands,
            },
          ),
        },
      ),
      drivers: const {'mysql': MySqlDriver.fromConfig},
    );
    addTearDown(db.closeAll);
    return db;
  }

  Future<void> clean() async {
    final schema = SchemaBuilder(await release().executor());
    for (final table in ['lock_a', 'lock_b', 'counted', 'migrations']) {
      await schema.dropIfExists(table);
    }
  }

  MySqlDriver through(_Proxy proxy) => MySqlDriver(
    host: '127.0.0.1',
    port: proxy.port,
    database: uri.path.substring(1),
    username: user.first,
    password: user.length > 1 ? Uri.decodeComponent(user[1]) : null,
  );

  setUp(clean);
  tearDown(clean);

  /// The name of the lock, as every release since 1.31 has it.
  String lockName(String name) {
    final hash = [
      for (final byte in sha1(utf8.encode(uri.path.substring(1))))
        byte.toRadixString(16).padLeft(2, '0'),
    ].join();
    return 'daravel:$name:${hash.substring(0, 32)}';
  }

  Future<Object?> holder(DatabaseManager db, String name) async =>
      (await db.select("SELECT IS_USED_LOCK('${lockName(name)}') AS id"))
          .single['id'];

  /// Ends the session that holds the lock of a run.
  Future<void> loseLock(DatabaseManager db) async =>
      db.unprepared('KILL CONNECTION ${await holder(db, 'migrate')}');

  test(
    'two runs at once migrate once, through the implicit commits of DDL',
    () async {
      final log = <String>[];
      final migrations = [_Table('lock_a', log), _Table('lock_b', log)];
      final ran = await Future.wait([
        Migrator(release(), migrations).run(),
        Migrator(release(), migrations).run(),
      ]);
      expect(ran.expand((names) => names), ['lock_a', 'lock_b']);
      expect(log, ['lock_a', 'lock_b']);
    },
  );

  test('the wait is bounded, and the lock is free after its holder', () async {
    final gate = Completer<void>();
    final held = Completer<void>();
    final holding = Migrator(release(), const []).locked(() {
      held.complete();
      return gate.future;
    });
    await held.future;
    final second = Migrator(release(wait: '1'), [_Table('lock_a', [])]);
    await expectLater(second.run(), throwsA(isA<MigrationLockException>()));
    gate.complete();
    await holding;
    expect(await second.run(), ['lock_a']);
  });

  test('the lock asks the server for no SHA1(), which MySQL 9.7 does not have, '
      'and has the name of the releases before', () async {
    final proxy = await _Proxy.start(uri.host, uri.hasPort ? uri.port : 3306);
    final db = through(proxy);
    addTearDown(db.close);
    await db.connect();
    final lock = (await db.advisoryLock('migrate', wait: Duration.zero))!;
    addTearDown(lock.release);
    expect(await holder(release(), 'migrate'), isNotNull);
    final sent = proxy.sent.toString().toUpperCase();
    expect(sent, contains('GET_LOCK('));
    expect(sent, isNot(contains('SHA1(')));
    final String made;
    try {
      made = await release()
          .select(
            "SELECT CONCAT('daravel:migrate:', LEFT(SHA1(DATABASE()), 32)) "
            'AS name',
          )
          .then((rows) => '${rows.single['name']}');
    } on QueryException {
      return; // A server without SHA1().
    }
    expect(lockName('migrate'), made);
  });

  test('another database of the server is not locked', () async {
    final admin = release();
    try {
      await admin.unprepared('CREATE DATABASE IF NOT EXISTS daravel_lock_two');
    } on QueryException catch (error) {
      markTestSkipped('this user may not create a database: $error');
      return;
    }
    addTearDown(
      () => release().unprepared('DROP DATABASE IF EXISTS daravel_lock_two'),
    );
    final gate = Completer<void>();
    final held = Completer<void>();
    final holding = Migrator(admin, const []).locked(() {
      held.complete();
      return gate.future;
    });
    await held.future;
    final other = release(wait: '0', database: 'daravel_lock_two');
    expect(await Migrator(other, [_Table('lock_a', [])]).run(), ['lock_a']);
    gate.complete();
    await holding;
  });

  test('the database an init command moves to is the one locked', () async {
    final admin = release();
    try {
      await admin.unprepared('CREATE DATABASE IF NOT EXISTS daravel_lock_two');
    } on QueryException catch (error) {
      markTestSkipped('this user may not create a database: $error');
      return;
    }
    addTearDown(
      () => release().unprepared('DROP DATABASE IF EXISTS daravel_lock_two'),
    );
    final entered = Completer<void>();
    final gate = Completer<void>();
    final holding =
        Migrator(
          release(initCommands: ['USE daravel_lock_two']),
          const [],
        ).locked(() {
          entered.complete();
          return gate.future;
        });
    await entered.future;
    await expectLater(
      Migrator(
        release(wait: '0', database: 'daravel_lock_two'),
        const [],
      ).run(),
      throwsA(isA<MigrationLockException>()),
    );
    expect(await Migrator(release(wait: '0'), const []).run(), isEmpty);
    gate.complete();
    await holding;
  });

  test(
    'a release while the keep-alive is under way ends the session',
    () async {
      final proxy = await _Proxy.start(uri.host, uri.hasPort ? uri.port : 3306);
      final driver = through(proxy);
      final lock = (await driver.advisoryLock('migrate', wait: Duration.zero))!;
      // What the keep-alive asks, still without its answer.
      proxy.silent = true;
      unawaited(lock.isHeld());
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await lock.release();
      await proxy.left.timeout(const Duration(seconds: 5));
      expect(await Migrator(release(wait: '2'), const []).run(), isEmpty);
    },
  );

  test('a host that vanished loses the lock, a silent run does not', () async {
    AdvisoryLock.debugKeepAlive = const Duration(milliseconds: 200);
    addTearDown(() => AdvisoryLock.debugKeepAlive = null);
    final proxy = await _Proxy.start(uri.host, uri.hasPort ? uri.port : 3306);
    final lock = (await through(proxy)
        .advisoryLock('migrate', wait: Duration.zero))!;
    // Twice as long as the server waits: the keep-alive holds it.
    await Future<void>.delayed(AdvisoryLock.silenceLimit * 2);
    expect(await lock.isHeld(), isTrue);
    await expectLater(
      Migrator(release(wait: '0'), const []).run(),
      throwsA(isA<MigrationLockException>()),
    );
    // The connection stays open, and nothing comes through it any more.
    proxy.silent = true;
    expect(await Migrator(release(wait: '6'), const []).run(), isEmpty);
    await lock.release();
  });

  test('a lost lock stops the run before the next migration', () async {
    final admin = release();
    final log = <String>[];
    await expectLater(
      Migrator(release(), [
        _Table('lock_a', log, then: () => loseLock(admin)),
        _Table('lock_b', log),
      ]).run(),
      throwsA(isA<MigrationLockException>()),
    );
    expect(log, ['lock_a']);
  });

  test(
    'a name that only the collation takes for a recorded one runs',
    () async {
      final db = release();
      await Migrator(db, [_Do('Done', (_) async {})]).run();
      expect(await Migrator(db, [_Do('done', (_) async {})]).run(), ['done']);
    },
  );

  group('a lock lost in the middle of a migration', () {
    late DatabaseManager admin;
    late Completer<void> lost;
    late Completer<void> gate;

    setUp(() async {
      admin = release();
      await admin.unprepared('CREATE TABLE counted (n int)');
      lost = Completer<void>();
      gate = Completer<void>();
    });

    Future<int> counted() => admin.table('counted').count();

    /// `count` changes data, with [ddl] after an implicit commit; the first
    /// release to run it loses its lock there and goes on until [gate].
    List<Migration> migrations(
      DatabaseManager db,
      List<String> log, {
      bool ddl = false,
    }) => [
      _Do('count', (schema) async {
        log.add('count');
        if (ddl) {
          await schema.dropIfExists('lock_a');
        }
        await db.table('counted').insert({'n': 1});
        if (!lost.isCompleted) {
          await loseLock(admin);
          lost.complete();
          await gate.future;
        }
      }),
      _Do('next', (_) async => log.add('next')),
    ];

    for (final ddl in [false, true]) {
      for (final empty in [true, false]) {
        test('the next release waits, and leaves it out: '
            '${ddl ? 'DDL and data' : 'data'}, '
            '`migrations` ${empty ? 'empty' : 'filled'}', () async {
          if (!empty) {
            await Migrator(admin, [_Do('before', (_) async {})]).run();
          }
          final log = <String>[];
          final (one, two) = (release(), release());
          final first = Migrator(one, migrations(one, log, ddl: ddl)).run();
          final stopped = expectLater(
            first,
            throwsA(isA<MigrationLockException>()),
          );
          await lost.future;
          final waits = Completer<void>();
          final skipped = <String>[];
          final second = Migrator(two, migrations(two, log, ddl: ddl));
          final ran = second.locked(
            second.run,
            onWait: waits.complete,
            onSkipped: skipped.add,
          );
          await waits.future.timeout(const Duration(seconds: 5));
          // Others go on with the table meanwhile.
          await admin
              .table('migrations')
              .insert({'migration': 'of_laravel', 'batch': 1})
              .timeout(const Duration(seconds: 2));
          await Migrator(admin, const []).status();
          gate.complete();
          expect(await ran, ['next']);
          expect(skipped, ['count']);
          await stopped;
          expect(log, ['count', 'next']);
          expect(await counted(), 1);
          expect(
            await admin.table('migrations').where('migration', 'count').count(),
            1,
          );
          // Given back, although the sessions are in their pools.
          expect(await holder(admin, 'migrate+'), isNull);
        });
      }
    }

    test('the wait for it is bounded, and says so', () async {
      final one = release();
      final first = Migrator(one, migrations(one, [])).run();
      final stopped = expectLater(
        first,
        throwsA(isA<MigrationLockException>()),
      );
      await lost.future;
      final two = release(wait: '0');
      await expectLater(
        Migrator(two, migrations(two, [])).run(),
        throwsA(
          isA<MigrationLockException>().having(
            (e) => e.message,
            'message',
            allOf(contains('[count]'), contains('DB_MIGRATION_LOCK_TIMEOUT')),
          ),
        ),
      );
      gate.complete();
      await stopped;
      expect(await counted(), 1);
    });

    test('another transaction whose connection breaks does not keep the lock '
        'of the migration', () async {
      final db = release(pool: 2);
      final zone = Zone.current;
      await Migrator(db, [
        _Do('count', (_) async {
          final broken = zone.run(
            () => db.transaction(() async {
              final id = (await db.select('SELECT CONNECTION_ID() AS id'))
                  .single['id'];
              await admin.unprepared('KILL CONNECTION $id');
              await db.select('SELECT 1');
            }),
          );
          await expectLater(broken, throwsA(anything));
        }),
      ]).run();
      expect(await holder(admin, 'migrate+'), isNull);
    });

    test('one that fails is run by the next release', () async {
      final (one, two) = (release(), release());
      final first = Migrator(one, migrations(one, [])).run();
      final failed = expectLater(first, throwsA(isA<StateError>()));
      await lost.future;
      final second = Migrator(two, migrations(two, [])).run();
      await Future<void>.delayed(const Duration(milliseconds: 200));
      gate.completeError(StateError('broken'));
      expect(await second, ['count', 'next']);
      await failed;
      expect(await counted(), 1);
    });
  });
}

/// Runs [work] as its `up`.
final class _Do extends Migration {
  const _Do(this.name, this.work);

  @override
  final String name;
  final Future<void> Function(SchemaBuilder schema) work;

  @override
  Future<void> up(SchemaBuilder schema) => work(schema);

  @override
  Future<void> down(SchemaBuilder schema) async {}
}

/// Creates the table [name], slowly, then runs [then].
final class _Table extends Migration {
  const _Table(this.name, this.log, {this.then});

  @override
  final String name;
  final List<String> log;
  final Future<void> Function()? then;

  @override
  Future<void> up(SchemaBuilder schema) async {
    log.add(name);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await schema.create(name, (t) => t.id());
    await then?.call();
  }

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists(name);
}

/// A TCP proxy to a server, which can go silent as a network does when a host
/// vanishes: its connections stay open, and nothing passes.
final class _Proxy {
  _Proxy._(this._server);

  static Future<_Proxy> start(String host, int port) async {
    final proxy = _Proxy._(
      await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
    );
    addTearDown(proxy._server.close);
    proxy._server.listen((client) async {
      final upstream = await Socket.connect(host, port);
      // MariaDB ends a silent session with a reset.
      upstream.done.ignore();
      addTearDown(upstream.destroy);
      proxy
        .._forward(
          client,
          upstream,
          sent: proxy.sent,
          onDone: () {
            if (!proxy._left.isCompleted) proxy._left.complete();
          },
        )
        .._forward(upstream, client);
    });
    return proxy;
  }

  final ServerSocket _server;
  final Completer<void> _left = Completer<void>();

  bool silent = false;

  /// What the clients sent.
  final StringBuffer sent = StringBuffer();

  int get port => _server.port;

  /// The client closed its connection.
  Future<void> get left => _left.future;

  void _forward(
    Socket from,
    Socket to, {
    StringBuffer? sent,
    void Function()? onDone,
  }) => from.listen(
    (bytes) {
      sent?.write(latin1.decode(bytes));
      if (!silent) {
        to.add(bytes);
      }
    },
    onError: (_) {},
    onDone: () {
      to.destroy();
      onDone?.call();
    },
  );
}
