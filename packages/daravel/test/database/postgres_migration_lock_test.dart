@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// The migration lock on PostgreSQL. Runs only when `DARAVEL_TEST_PG` is
/// set (see `postgres_integration_test.dart`); with `DARAVEL_TEST_PGBOUNCER`,
/// the same URL through a PgBouncer in transaction mode that serves every
/// database of the server (`* = ...`), the exclusion is tested through it
/// too.
void main() {
  final shared = Platform.environment['DARAVEL_TEST_PG'];
  if (shared == null || shared.isEmpty) {
    test(
      'postgres migration lock (skipped: DARAVEL_TEST_PG not set)',
      () {},
      skip: true,
    );
    return;
  }

  // Every test drops all tables and counts the advisory locks of its
  // database, which other files hold too.
  final pooler = Platform.environment['DARAVEL_TEST_PGBOUNCER'];
  late final String url;
  late final String bouncer;
  setUpAll(() async {
    url = await ownPostgresDatabase(shared, 'postgres_migration_lock');
    if (pooler != null && pooler.isNotEmpty) {
      bouncer = Uri.parse(pooler).replace(path: Uri.parse(url).path).toString();
    }
  });

  DatabaseManager connect(
    String url, {
    String wait = '10',
    String? searchPath,
    int? timeout,
  }) {
    final uri = Uri.parse(url);
    final user = uri.userInfo.split(':');
    final db = DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'pgsql',
        connections: {
          'pgsql': ConnectionConfig(
            driver: 'pgsql',
            database: uri.path.substring(1),
            host: uri.host,
            port: uri.port,
            username: user.first,
            password: user.last,
            options: {
              'pool': 1,
              'migration_lock_timeout': wait,
              'search_path': ?searchPath,
              'connect_timeout': ?timeout,
              'query_timeout': ?timeout,
            },
          ),
        },
      ),
    );
    addTearDown(db.closeAll);
    return db;
  }

  setUp(() async {
    await SchemaBuilder(await connect(url).executor()).dropAllTables();
  });

  /// Gives the sessions that are opened from now on [setting], until the test
  /// ends. On this file's database and not on the role, which every file that
  /// runs beside it logs in with.
  Future<void> forNewSessions(String setting, String value) async {
    final database = Uri.parse(url).path.substring(1);
    await connect(url)
        .statement("ALTER DATABASE $database SET $setting = '$value'");
    addTearDown(
      () => connect(url).statement('ALTER DATABASE $database RESET $setting'),
    );
  }

  test(
    'a migration with a COMMIT of its own goes on, and is recorded',
    () async {
      for (final up in <Future<void> Function(DatabaseManager db)>[
        // What `pg_dump` in one transaction, or an older script, holds.
        (db) => db.unprepared(
          'BEGIN; CREATE TABLE dumped (n INT); '
          'INSERT INTO dumped VALUES (1); COMMIT;',
        ),
        (db) async {
          await db.statement('CREATE TABLE dumped (n INT)');
          await db.statement('COMMIT');
          await db.statement('INSERT INTO dumped VALUES (1)');
        },
      ]) {
        final db = connect(url);
        Future<List<String>> migrate() =>
            Migrator(db, [_Do('create_dumped', () => up(db))]).run();
        expect(await migrate(), ['create_dumped']);
        expect(await db.table('dumped').count(), 1);
        expect(await db.table('migrations').count(), 1);
        expect(await migrate(), isEmpty);
        await SchemaBuilder(await db.executor()).dropAllTables();
      }
    },
  );

  const holders =
      "FROM pg_locks WHERE locktype = 'advisory' AND granted AND database = "
      '(SELECT oid FROM pg_database WHERE datname = current_database())';

  Future<int> held(DatabaseManager db) async =>
      (await db.select('SELECT count(*)::int AS n $holders')).single['n']!
          as int;

  /// Ends the session that holds the lock of a run, not the one it migrates
  /// on.
  Future<void> loseLock(DatabaseManager db) async {
    final key = PostgresDriver.advisoryKey('migrate', 'public');
    final ended = await db.select(
      'SELECT pg_terminate_backend(pid) $holders '
      'AND (classid::bigint << 32) + objid::bigint = $key',
    );
    expect(ended, hasLength(1));
  }

  test('CREATE INDEX CONCURRENTLY runs while a second release waits', () async {
    final log = <String>[];
    Migrator release() {
      final db = connect(url);
      return Migrator(db, [
        const _Items(),
        _Do('index', () async {
          log.add('index');
          // The second release has started to wait by then.
          await Future<void>.delayed(const Duration(milliseconds: 500));
          await db.statement(
            'CREATE INDEX CONCURRENTLY items_name ON items (name)',
          );
        }, withinTransaction: false),
      ]);
    }

    final ran = await Future.wait([release().run(), release().run()])
        .timeout(const Duration(seconds: 20));
    expect(ran.expand((names) => names), ['items', 'index']);
    expect(log, ['index']);
  });

  group('schemas of one database', () {
    setUp(() async {
      final admin = connect(url);
      for (final schema in ['lock_one', 'lock_two']) {
        await admin.unprepared('DROP SCHEMA IF EXISTS $schema CASCADE');
        await admin.unprepared('CREATE SCHEMA $schema');
        addTearDown(
          () => connect(url).unprepared('DROP SCHEMA $schema CASCADE'),
        );
      }
    });

    /// Runs [body] while a release on [searchPath] holds its lock.
    Future<void> whileHeld(
      String? searchPath,
      Future<void> Function() body,
    ) async {
      final held = Completer<void>();
      final gate = Completer<void>();
      final holding = Migrator(connect(url, searchPath: searchPath), const [])
          .locked(() {
            held.complete();
            return gate.future;
          });
      await held.future;
      try {
        await body();
      } finally {
        gate.complete();
        await holding;
      }
    }

    Future<List<String>> migrate(String? searchPath) => Migrator(
      connect(url, wait: '0', searchPath: searchPath),
      const [_Items()],
    ).run();

    test('do not wait for each other', () async {
      await whileHeld('lock_one', () async {
        expect(await migrate('lock_two'), ['items']);
        expect(await migrate(null), ['items']);
      });
      expect(await migrate('lock_one'), ['items']);
    });

    test('exclude each other when their migrations table is one', () async {
      await whileHeld('lock_one', () async {
        // The schema that holds `migrations` counts, not how the path that
        // leads to it is written.
        for (final path in ['lock_one, public', 'not_there, lock_one']) {
          await expectLater(
            migrate(path),
            throwsA(isA<MigrationLockException>()),
            reason: path,
          );
        }
      });
      await whileHeld(null, () async {
        await expectLater(
          migrate('public'),
          throwsA(isA<MigrationLockException>()),
        );
      });
    });
  });

  test(
    'the idle and transaction timeouts of the server do not end it',
    () async {
      final admin = connect(url);
      await forNewSessions('idle_in_transaction_session_timeout', '300ms');
      final db = connect(url);
      await Migrator(db, const []).locked(() async {
        await Future<void>.delayed(const Duration(milliseconds: 900));
        expect(await held(admin), 1);
      });
      expect(await held(admin), 0);
    },
  );

  PostgresDriver through(_Proxy proxy) {
    final uri = Uri.parse(url);
    final user = uri.userInfo.split(':');
    return PostgresDriver(
      host: '127.0.0.1',
      port: proxy.port,
      database: uri.path.substring(1),
      username: user.first,
      password: user.last,
      queryTimeout: const Duration(seconds: 1),
    );
  }

  test('a host that vanished loses the lock, a silent run does not', () async {
    AdvisoryLock.debugKeepAlive = const Duration(milliseconds: 200);
    addTearDown(() => AdvisoryLock.debugKeepAlive = null);
    final proxy = await _Proxy.start(Uri.parse(url).host, Uri.parse(url).port);
    final lock = (await through(proxy)
        .advisoryLock('migrate', wait: Duration.zero))!;
    // Twice as long as the server waits: the keep-alive holds it.
    await Future<void>.delayed(AdvisoryLock.silenceLimit * 2);
    expect(await lock.isHeld(), isTrue);
    await expectLater(
      Migrator(connect(url, wait: '0'), const []).run(),
      throwsA(isA<MigrationLockException>()),
    );
    // The connection stays open, and nothing comes through it any more.
    proxy.silent = true;
    expect(await Migrator(connect(url, wait: '6'), const []).run(), isEmpty);
    await lock.release();
  });

  test('a lost lock stops the run before the next migration', () async {
    final admin = connect(url);
    final ran = <String>[];
    await expectLater(
      Migrator(connect(url), [
        _Do('first', () async {
          ran.add('first');
          await loseLock(admin);
        }),
        _Do('second', () async => ran.add('second')),
      ]).run(),
      throwsA(
        isA<MigrationLockException>().having(
          (e) => e.message,
          'message',
          contains('lost'),
        ),
      ),
    );
    expect(ran, ['first']);
    // What ran is recorded, and the next run goes on from there.
    final log = <String>[];
    await Migrator(connect(url), [
      _Do('first', () async => log.add('first')),
      _Do('second', () async => log.add('second')),
    ]).run();
    expect(log, ['second']);
  });

  group('a lock lost in the middle of a migration', () {
    late DatabaseManager admin;
    late Completer<void> lost;
    late Completer<void> gate;

    setUp(() async {
      admin = connect(url);
      await admin.unprepared('CREATE TABLE counted (n int)');
      lost = Completer<void>();
      gate = Completer<void>();
    });

    Future<int> counted() => admin.table('counted').count();

    /// `count` changes data; the first release to run it loses its lock there
    /// and goes on until [gate].
    List<Migration> migrations(DatabaseManager db, List<String> log) => [
      _Do('count', () async {
        log.add('count');
        await db.table('counted').insert({'n': 1});
        if (!lost.isCompleted) {
          await loseLock(admin);
          lost.complete();
          await gate.future;
        }
      }),
      _Do('next', () async => log.add('next')),
    ];

    for (final isolation in ['read committed', 'repeatable read']) {
      for (final empty in [true, false]) {
        test('the next release waits, and leaves it out: $isolation, '
            '`migrations` ${empty ? 'empty' : 'filled'}', () async {
          await forNewSessions('default_transaction_isolation', isolation);
          if (!empty) {
            await Migrator(admin, [_Do('before', () async {})]).run();
          }
          final log = <String>[];
          final (one, two) = (connect(url), connect(url));
          final first = Migrator(one, migrations(one, log)).run();
          final stopped = expectLater(
            first,
            throwsA(isA<MigrationLockException>()),
          );
          await lost.future;
          final waits = Completer<void>();
          final skipped = <String>[];
          final second = Migrator(two, migrations(two, log));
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
          expect(await held(admin), 0);
        });
      }
    }

    test('a rollback that waited for it does not take back an older one '
        'instead', () async {
      await Migrator(admin, [_Do('before', () async {})]).run();
      final (one, two) = (connect(url), connect(url));
      final before = _Do('before', () async {});
      final first = Migrator(one, [before, ...migrations(one, [])]).run();
      final stopped = expectLater(
        first,
        throwsA(isA<MigrationLockException>()),
      );
      await lost.future;
      final waits = Completer<void>();
      final second = Migrator(two, [before, ...migrations(two, [])]);
      final refused = expectLater(
        second.locked(second.rollback, onWait: waits.complete),
        throwsA(
          isA<MigrationLockException>().having(
            (e) => e.message,
            'message',
            allOf(contains('[count]'), contains('[before]')),
          ),
        ),
      );
      await waits.future.timeout(const Duration(seconds: 5));
      gate.complete();
      await stopped;
      await refused;
      expect(await second.rollback(), ['count']);
      expect(await second.rollback(), ['before']);
    });

    test('the wait for it is bounded, and says so', () async {
      final one = connect(url);
      final first = Migrator(one, migrations(one, [])).run();
      final stopped = expectLater(
        first,
        throwsA(isA<MigrationLockException>()),
      );
      await lost.future;
      final two = connect(url, wait: '0');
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

    test('a release that waits for the lock and then for the migration says '
        'so once', () async {
      final (one, two) = (connect(url), connect(url));
      final first = Migrator(one, [
        _Do('slow', () async {
          lost.complete();
          await gate.future;
          await loseLock(admin);
          await Future<void>.delayed(const Duration(seconds: 2));
        }),
      ]).run();
      await lost.future;
      var waits = 0;
      final second = Migrator(two, [_Do('slow', () async {})]);
      final ran = second.locked(second.run, onWait: () => waits++);
      while (waits == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      gate.complete();
      expect(await ran, isEmpty);
      expect(waits, 1);
      expect(await first, ['slow']);
    });

    test('one that fails is run by the next release', () async {
      final (one, two) = (connect(url), connect(url));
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

  test('a pooler with one server connection fails early, by name', () async {
    final uri = Uri.parse(url);
    final proxy = await _Proxy.start(uri.host, uri.port);
    proxy.oneAtATime = true;
    final through = uri.replace(host: '127.0.0.1', port: proxy.port);
    final watch = Stopwatch()..start();
    await expectLater(
      Migrator(connect('$through'), const [_Items()]).run(),
      throwsA(
        isA<MigrationLockException>().having(
          (e) => e.message,
          'message',
          allOf(
            contains('PgBouncer'),
            contains('DB_MIGRATION_LOCK_TIMEOUT=off'),
          ),
        ),
      ),
    );
    expect(watch.elapsed, lessThan(const Duration(seconds: 15)));
    expect(await held(connect(url)), 0);
    // What the message says to do.
    expect(
      await Migrator(connect('$through', wait: 'off'), const [_Items()]).run(),
      ['items'],
    );
  });

  for (final (what, set) in <(String, void Function(_Proxy proxy))>[
    ('login', (proxy) => proxy.firstOnly = true),
    // What a pooler does: it answers the login itself.
    ('first statement', (proxy) => proxy.firstQueries = true),
  ]) {
    test('a pooler that gives the lock no connection is named too: '
        '$what', () async {
      // In session mode the pool keeps the only one from its first query on.
      final uri = Uri.parse(url);
      final proxy = await _Proxy.start(uri.host, uri.port);
      set(proxy);
      final db = connect(
        '${uri.replace(host: '127.0.0.1', port: proxy.port)}',
        timeout: 1,
        wait: '1',
      );
      await expectLater(
        Migrator(db, const [_Items()]).run(),
        throwsA(
          isA<MigrationLockException>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('PgBouncer'),
              contains('DB_MIGRATION_LOCK_TIMEOUT=off'),
            ),
          ),
        ),
      );
    });
  }

  test(
    'through PgBouncer in transaction mode one release migrates at a time, '
    'and no lock stays behind',
    () async {
      final log = <String>[];
      _Do slow(String name) => _Do(name, () async {
        log.add(name);
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      final migrations = [slow('a'), slow('b')];
      final ran = await Future.wait([
        for (var i = 0; i < 3; i++)
          Migrator(connect(bouncer), migrations).run(),
      ]);
      expect(ran.expand((names) => names), ['a', 'b']);
      expect(log, ['a', 'b']);
      expect(await held(connect(url)), 0);

      // Held while others use the pooler's server connections.
      final gate = Completer<void>();
      final holding = Migrator(
        connect(bouncer),
        const [],
      ).locked(() => gate.future);
      final other = connect(bouncer);
      for (var i = 0; i < 20; i++) {
        await other.select('SELECT 1');
      }
      await expectLater(
        Migrator(connect(bouncer, wait: '0'), migrations).run(),
        throwsA(isA<MigrationLockException>()),
      );
      gate.complete();
      await holding;
      expect(
        await Migrator(connect(bouncer, wait: '0'), migrations).run(),
        isEmpty,
      );
    },
    skip: pooler == null || pooler.isEmpty
        ? 'DARAVEL_TEST_PGBOUNCER not set'
        : false,
  );
}

final class _Items extends Migration {
  const _Items();

  @override
  String get name => 'items';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('items', (t) {
    t.id();
    t.string('name');
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('items');
}

/// Runs [work] as its `up`.
final class _Do extends Migration {
  const _Do(this.name, this.work, {this.withinTransaction = true});

  @override
  final String name;
  final Future<void> Function() work;

  @override
  final bool withinTransaction;

  @override
  Future<void> up(SchemaBuilder schema) => work();

  @override
  Future<void> down(SchemaBuilder schema) async {}
}

/// A TCP proxy to a server, which can go silent as a network does when a host
/// vanishes: its connections stay open, and nothing passes. Or give one
/// connection at a time to the server, as a pooler does with one to give:
/// what the others send waits until the newest one has left.
final class _Proxy {
  _Proxy._(this._server);

  static Future<_Proxy> start(String host, int port) async {
    final proxy = _Proxy._(
      await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
    );
    addTearDown(proxy._server.close);
    proxy._server.listen((client) async {
      final upstream = await Socket.connect(host, port);
      addTearDown(upstream.destroy);
      proxy
        .._open.add(client)
        .._forward(
          client,
          upstream,
          onDone: () {
            proxy._open.remove(client);
            if (!proxy._left.isCompleted) {
              proxy._left.complete();
            }
          },
        )
        .._forward(upstream, client);
    });
    return proxy;
  }

  final ServerSocket _server;
  final Completer<void> _left = Completer<void>();

  bool silent = false;
  bool oneAtATime = false;

  /// The oldest connection keeps the server's only one: session mode.
  bool firstOnly = false;

  /// As [firstOnly], from the first simple query of the others on.
  bool firstQueries = false;
  final List<Socket> _open = [];

  int get port => _server.port;

  /// The client closed its connection.
  Future<void> get left => _left.future;

  void _forward(Socket from, Socket to, {void Function()? onDone}) =>
      from.listen(
        (bytes) async {
          while (_open.contains(from) &&
              (oneAtATime && _open.last != from ||
                  firstOnly && _open.first != from ||
                  // `Q`: the login of the lock's connection has none.
                  firstQueries && _open.first != from && bytes.first == 0x51)) {
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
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
