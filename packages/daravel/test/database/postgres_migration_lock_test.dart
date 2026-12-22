import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// The migration lock on PostgreSQL. Runs only when `DARAVEL_TEST_PG` is
/// set (see `postgres_integration_test.dart`); with `DARAVEL_TEST_PGBOUNCER`,
/// the same URL through a PgBouncer in transaction mode, the exclusion is
/// tested through it too.
void main() {
  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url == null || url.isEmpty) {
    test(
      'postgres migration lock (skipped: DARAVEL_TEST_PG not set)',
      () {},
      skip: true,
    );
    return;
  }

  DatabaseManager connect(String url, {String wait = '10'}) {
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
            options: {'pool': 1, 'migration_lock_timeout': wait},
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

  const holders =
      "FROM pg_locks WHERE locktype = 'advisory' AND granted AND database = "
      '(SELECT oid FROM pg_database WHERE datname = current_database())';

  Future<int> held(DatabaseManager db) async =>
      (await db.select('SELECT count(*)::int AS n $holders')).single['n']!
          as int;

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

  test(
    'the idle and transaction timeouts of the server do not end it',
    () async {
      final admin = connect(url);
      await admin.statement(
        "ALTER ROLE CURRENT_USER SET idle_in_transaction_session_timeout = '300ms'",
      );
      addTearDown(
        () => connect(url).statement(
          'ALTER ROLE CURRENT_USER RESET idle_in_transaction_session_timeout',
        ),
      );
      final db = connect(url);
      await Migrator(db, const []).locked(() async {
        await Future<void>.delayed(const Duration(milliseconds: 900));
        expect(await held(admin), 1);
      });
      expect(await held(admin), 0);
    },
  );

  test('a lost lock stops the run before the next migration', () async {
    final admin = connect(url);
    final ran = <String>[];
    await expectLater(
      Migrator(connect(url), [
        _Do('first', () async {
          ran.add('first');
          await admin.select('SELECT pg_terminate_backend(pid) $holders');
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

  final bouncer = Platform.environment['DARAVEL_TEST_PGBOUNCER'];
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
          Migrator(connect(bouncer!), migrations).run(),
      ]);
      expect(ran.expand((names) => names), ['a', 'b']);
      expect(log, ['a', 'b']);
      expect(await held(connect(url)), 0);

      // Held while others use the pooler's server connections.
      final gate = Completer<void>();
      final holding = Migrator(
        connect(bouncer!),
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
    skip: bouncer == null || bouncer.isEmpty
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
