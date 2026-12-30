import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_permission/daravel_permission.dart';
import 'package:test/test.dart';

/// Stops between the manager closing the body and the driver's COMMIT.
final class _CommitGate implements DatabaseDriver {
  final committing = Completer<void>();
  final finish = Completer<bool>();

  @override
  Future<T> transaction<T>(Future<T> Function(QueryExecutor tx) body) async {
    final result = await body(this);
    committing.complete();
    if (!await finish.future) throw StateError('commit failed');
    return result;
  }

  @override
  Future<void> connect() async {}
  @override
  Future<void> close() async {}
  @override
  bool get isConnected => true;
  @override
  SqlDialect get dialect => SqlDialect.sqlite;
  @override
  String get name => 'sqlite';
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A coordinator that answers once [answer] completes.
final class _SlowChannel implements CoordinatorChannel {
  final answer = Completer<void>();
  final calls = <String>[];

  @override
  StateScope get scope => StateScope.process;

  @override
  bool get isRemote => true;

  @override
  Future<Object?> call(
    String service,
    String op,
    Map<String, Object?> args, {
    Duration timeout = const Duration(seconds: 1),
  }) async {
    calls.add(op);
    await answer.future;
    return null;
  }
}

void main() {
  test(
    'a standalone registrar can still invalidate its shared cache',
    () async {
      final shared = CacheRepository(MemoryStore());
      final registrar = PermissionRegistrar(
        const PermissionConfig(),
        () => shared,
      );
      await registrar.forgetCachedPermissions();
      expect(await shared.get<int>('daravel_permission:version'), isNotNull);
    },
  );

  // At shutdown while the coordinator has not answered the boot yet.
  test('a registrar closed while it subscribes leaves the channel', () async {
    final channel = _SlowChannel();
    final registrar = PermissionRegistrar(
      const PermissionConfig(),
      () => CacheRepository(MemoryStore()),
    );
    final listening = registrar.listen(Broadcaster(channel));
    await registrar.close();
    channel.answer.complete();
    await listening;
    await pumpEventQueue();
    expect(channel.calls, ['subscribe', 'unsubscribe']);
  });

  test('a registrar that listens again listens once', () async {
    final channel = _SlowChannel()..answer.complete();
    final registrar = PermissionRegistrar(
      const PermissionConfig(),
      () => CacheRepository(MemoryStore()),
    );
    await registrar.listen(Broadcaster(channel));
    await registrar.listen(Broadcaster(channel));
    await registrar.close();
    await pumpEventQueue();
    expect(channel.calls, [
      'subscribe',
      'subscribe',
      'unsubscribe',
      'unsubscribe',
    ]);
  });

  // The request timed out right after its change was written: without the new
  // version the other isolates would keep a role that was taken away.
  for (final inTransaction in [false, true]) {
    test('a change of cancelled work reaches the other isolates '
        '(in a transaction: $inTransaction)', () async {
      final dir = Directory.systemTemp.createTempSync('cancelled_permissions_');
      addTearDown(() => dir.delete(recursive: true));
      final app = Application.configure(basePath: dir.path)
          .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
          .withMigrations(const [CreateCacheTable()])
          .create();
      await app.boot();
      addTearDown(app.shutdown);
      await app.run(() async {
        await App.make<Migrator>().run();
        // Its version is a row, so writing it is a query.
        final shared = CacheRepository(DatabaseStore(DB.manager));
        final registrar = PermissionRegistrar(
          const PermissionConfig(),
          () => shared,
        );
        final token = CancellationToken();
        await token.run(() async {
          if (inTransaction) {
            await DB.transaction(() async {
              await DB.manager.afterCommit(token.cancel);
              await registrar.forgetCachedPermissions();
            });
          } else {
            token.cancel();
            await registrar.forgetCachedPermissions();
          }
        });
        expect(await shared.get<int>('daravel_permission:version'), isNotNull);
      });
    }, timeout: const Timeout(Duration(seconds: 5)));
  }

  // The roles are on the default connection, so they are committed already.
  test('a transaction on another connection does not hold it back', () async {
    final dir = Directory.systemTemp.createTempSync('other_permissions_');
    addTearDown(() => dir.delete(recursive: true));
    final app = Application.configure(basePath: dir.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withDatabaseConnection(
          'legacy',
          (_) => const ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    await app.run(() async {
      final shared = CacheRepository(MemoryStore());
      final registrar = PermissionRegistrar(
        const PermissionConfig(),
        () => shared,
      );
      await expectLater(
        DB.transaction(() async {
          await registrar.forgetCachedPermissions();
          throw StateError('no');
        }, connection: 'legacy'),
        throwsStateError,
      );
      expect(await shared.get<int>('daravel_permission:version'), isNotNull);
    });
  });

  for (final fail in [false, true]) {
    test('late invalidation waits for COMMIT (failure: $fail)', () async {
      final driver = _CommitGate();
      final dir = Directory.systemTemp.createTempSync('late_permissions_');
      addTearDown(() => dir.delete(recursive: true));
      final app = Application.configure(basePath: dir.path)
          .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
          .withDatabaseDriver('sqlite', (_, _) => driver)
          .create();
      await app.boot();
      addTearDown(app.shutdown);
      await app.run(() async {
        final shared = CacheRepository(MemoryStore());
        final registrar = PermissionRegistrar(
          const PermissionConfig(),
          () => shared,
        );
        const key = 'daravel_permission:version';
        late Future<void> invalidate;
        var rolledBack = false;
        final transaction = DB.transaction(() async {
          invalidate = driver.committing.future.then((_) {
            expect(DB.inTransaction, isFalse);
            DB.afterRollback(() => rolledBack = true);
            return registrar.forgetCachedPermissions();
          });
        });
        await driver.committing.future;
        await invalidate;
        final before = await shared.get<int>(key);
        if (fail) {
          driver.finish.complete(false);
          await expectLater(transaction, throwsStateError);
        } else {
          driver.finish.complete(true);
          await transaction;
        }
        expect(rolledBack, fail);
        expect(before, isNull, reason: 'other isolates still see old rows');
        expect(await shared.get<int>(key), fail ? isNull : isNotNull);
      });
    }, timeout: const Timeout(Duration(seconds: 5)));
  }
}
