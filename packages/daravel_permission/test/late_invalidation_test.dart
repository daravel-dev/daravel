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

// A version is a random number of at least this, never a count from 1.
final Matcher _newVersion = greaterThanOrEqualTo(1 << 52);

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
      expect(await shared.get<int>('daravel_permission:version'), _newVersion);
    },
  );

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
        expect(await shared.get<int>(key), fail ? isNull : _newVersion);
      });
    }, timeout: const Timeout(Duration(seconds: 5)));
  }
}
