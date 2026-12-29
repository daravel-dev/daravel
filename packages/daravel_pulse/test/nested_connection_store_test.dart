import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_pulse/daravel_pulse.dart';
import 'package:test/test.dart';

/// Pulse reads and writes with nested transactions and separate managers.
void main() {
  late Directory dir;
  late DatabaseManager db;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('pulse_nested_');
    db = DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'main',
        connections: {
          for (final name in ['main', 'other'])
            name: ConnectionConfig(
              driver: 'sqlite',
              database: '${dir.path}/$name.sqlite',
            ),
        },
      ),
    );
  });

  tearDown(() async {
    await db.closeAll();
    await dir.delete(recursive: true);
  });

  test('a retryable query wrapped by Pulse retries the transaction', () async {
    final second = db.forConnection(
      'main',
      ConnectionConfig(
        driver: 'sqlite',
        database: db.config.connections['main']!.database,
        options: {'busy_timeout': 0},
      ),
    );
    addTearDown(second.closeAll);
    await second.connection();
    var attempts = 0;
    await db.transaction(() async {
      if (++attempts == 1) {
        await db.statement('SAVEPOINT mine');
        await db.transaction(() async {
          // The first connection holds SQLite's write lock. Use the
          // second to get a real retryable error, then lose the savepoint
          // with the one around it, as on a MySQL deadlock.
          try {
            await second.statement('CREATE TABLE busy (id INTEGER)');
            fail('expected SQLITE_BUSY');
          } on QueryException catch (error) {
            await db.statement('RELEASE SAVEPOINT mine');
            throw PulseTransactionEndedException(['main'], error);
          }
        });
      }
    }, attempts: 2);
    expect(attempts, 2);
  });

  test('a storage on a separate manager waits for its transaction past '
      'the dashboard deadline', () async {
    final own = db.forConnection('main', db.config.connections['main']!);
    addTearDown(own.closeAll);
    final container = Container()
      ..instance(db)
      ..instance(PulseRecorder(worker: 'test'))
      ..instance<PulseStorage>(DatabasePulseStorage(own));
    await own.transaction(() async {
      var released = false;
      // The dashboard waits up to two seconds for its write. Keep its
      // read queued behind a sibling past the next five seconds too.
      final sibling = own.transaction(() async {
        await Future<void>.delayed(const Duration(seconds: 8));
        released = true;
      });
      await Pulse.reports(container);
      final waited = released;
      await sibling;
      expect(waited, isTrue);
    });
    // The detached write can finish now.
    await own.transaction(() async {});
  });

  test('a store on A inside a transaction on B, itself inside one on A, '
      'answers false at once', () async {
    final storage = DatabasePulseStorage(db, connection: 'main');
    await db.transaction(() async {
      await db.transaction(() async {
        expect(
          await storage
              .store({'instance': 'web#1', 'sequence': 1})
              .timeout(const Duration(seconds: 5)),
          isFalse,
        );
      }, connection: 'other');
    });
  });

  test('a read of an application wrapper that fails leaves nothing behind in '
      'any of the open transactions', () async {
    for (final name in ['main', 'other']) {
      await db.statement('CREATE TABLE seen (id INTEGER)', const [], name);
    }
    final container = Container()
      ..instance(db)
      ..instance(PulseRecorder(worker: 'test'))
      ..instance<PulseStorage>(_Writing(db));
    await db.transaction(() async {
      await db.transaction(() async {
        await Pulse.reports(container);
      }, connection: 'other');
    });
    for (final name in ['main', 'other']) {
      expect(await db.table('seen', connection: name).count(), 0, reason: name);
    }
  });

  test('nor in the transaction of a manager of its own, which only the wrapper '
      'knows', () async {
    // The connections of the storage have the names of the application's.
    final own = DatabaseManager(db.config);
    addTearDown(own.closeAll);
    for (final name in ['main', 'other']) {
      await own.statement('CREATE TABLE seen (id INTEGER)', const [], name);
    }
    final container = Container()
      ..instance(db)
      ..instance(PulseRecorder(worker: 'test'))
      ..instance<PulseStorage>(_Writing(own));
    await own.transaction(() async {
      await own.table('seen').insert({'id': 7});
      await own.transaction(() async {
        await Pulse.reports(container);
      }, connection: 'other');
    });
    expect(await own.table('seen').pluck('id'), [7]);
    expect(await own.table('seen', connection: 'other').count(), 0);
  });

  test('a read of an application wrapper that ends the transaction of such a '
      'manager is no failure of the dashboard alone', () async {
    final own = DatabaseManager(db.config);
    addTearDown(own.closeAll);
    final container = Container()
      ..instance(db)
      ..instance(PulseRecorder(worker: 'test'))
      ..instance<PulseStorage>(_Ending(own));
    var committed = false;
    await expectLater(
      own.transaction(() async {
        await own.afterCommit(() => committed = true);
        await Pulse.reports(container);
      }),
      throwsA(isA<PulseTransactionEndedException>()),
    );
    expect(committed, isFalse);
  });
}

/// A storage of the application whose read ends the transaction it is in, as
/// a server does on a deadlock.
final class _Ending implements PulseStorage {
  _Ending(this.db);
  final DatabaseManager db;

  @override
  Future<bool> store(Map<String, Object?> changes) async => true;

  @override
  Future<List<Map<String, Object?>>> reports({required DateTime from}) async {
    await db.statement('ROLLBACK');
    throw StateError('the read failed');
  }
}

/// A storage of the application, on two connections, whose reads fail.
final class _Writing implements PulseStorage {
  _Writing(this.db);
  final DatabaseManager db;

  @override
  Future<bool> store(Map<String, Object?> changes) async => true;

  @override
  Future<List<Map<String, Object?>>> reports({required DateTime from}) async {
    for (final name in ['main', 'other']) {
      await db.table('seen', connection: name).insert({'id': 1});
    }
    throw StateError('the read failed');
  }
}
