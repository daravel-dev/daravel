import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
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
              'pool': 1,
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
    for (final table in ['lock_a', 'lock_b', 'migrations']) {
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
    final holding = Migrator(release(), const []).locked(() => gate.future);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final second = Migrator(release(wait: '1'), [_Table('lock_a', [])]);
    await expectLater(second.run(), throwsA(isA<MigrationLockException>()));
    gate.complete();
    await holding;
    expect(await second.run(), ['lock_a']);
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
    final holding = Migrator(admin, const []).locked(() => gate.future);
    await Future<void>.delayed(const Duration(milliseconds: 300));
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
        _Table(
          'lock_a',
          log,
          then: () async {
            final holder = await admin.select(
              "SELECT IS_USED_LOCK(CONCAT('daravel:migrate:', "
              'LEFT(SHA1(DATABASE()), 32))) AS id',
            );
            await admin.unprepared('KILL CONNECTION ${holder.single['id']}');
          },
        ),
        _Table('lock_b', log),
      ]).run(),
      throwsA(isA<MigrationLockException>()),
    );
    expect(log, ['lock_a']);
  });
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
        .._forward(client, upstream, onDone: proxy._left.complete)
        .._forward(upstream, client);
    });
    return proxy;
  }

  final ServerSocket _server;
  final Completer<void> _left = Completer<void>();

  bool silent = false;

  int get port => _server.port;

  /// The client closed its connection.
  Future<void> get left => _left.future;

  void _forward(Socket from, Socket to, {void Function()? onDone}) =>
      from.listen(
        (bytes) {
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
