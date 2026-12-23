import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:sqlite3/sqlite3.dart' show SqliteException;
import 'package:test/test.dart';

/// One pending dispatch per id.
final class Only extends Job {
  const Only(this.id);
  final String id;
  @override
  String get jobName => 'only';
  @override
  String? get uniqueId => id;
  @override
  Map<String, Object?> toJson() => {'id': id};
  @override
  Future<void> handle(JobContext ctx) async {}
}

final List<JobDefinition> brokenLevelJobs = [
  JobDefinition('only', (json) => Only(json['id']! as String)),
];

/// Breaks the transaction of the default connection this runs in: a savepoint
/// of it cannot roll back, the body catches that, and goes on. The server (or
/// SQLite) has ended the transaction, as at a deadlock or a full disk.
Future<void> breakTransaction() async {
  await expectLater(
    DB.transaction(() async {
      await DB.unprepared('ROLLBACK');
      throw const FormatException('the savepoint');
    }),
    throwsFormatException,
  );
  expect(DB.manager.transactionUsableOn(), isFalse, reason: 'it is broken');
}

/// [store], whose locks are rows on the connection of the broken transaction:
/// what names that connection in a transaction on another one inside it is part
/// of it, so no dispatch there can take a lock, on any database.
void brokenLevelStoreTest(String store, Future<Application> Function() boot) =>
    test('$store of the broken transaction: the dispatch fails, and is not '
        'skipped', () async {
      final app = await boot();
      addTearDown(app.shutdown);
      await app.run(() async {
        Future<int> queued() => app.container
            .make<QueueManager>()
            .connection('database')
            .size('default');
        await expectLater(
          DB.transaction(() async {
            await breakTransaction();
            for (var i = 0; i < 2; i++) {
              await expectLater(
                DB.transaction(
                  () => Queue.dispatch(const Only('7')),
                  connection: 'legacy',
                ),
                throwsA(
                  isA<StateError>().having(
                    (error) => error.message,
                    'message',
                    contains('The transaction can no longer be used'),
                  ),
                ),
              );
            }
          }),
          throwsStateError,
        );
        expect(await queued(), 0);
        await Queue.dispatch(const Only('7'));
        expect(await queued(), 1, reason: 'no lock was left behind');
      });
    });

/// A transaction on `legacy` is tried again inside a broken one: its unique
/// job is queued, once. For every store of the locks that a second try can
/// reach; [boot] gives an application with the `database` queue and its tables
/// on the default connection, a SQLite connection `legacy`, and
/// [brokenLevelJobs]. `daravel_mysql` and `daravel_redis` run these too.
void brokenLevelLockTests(Future<Application> Function() boot) {
  late Application app;
  setUp(() async => app = await boot());
  tearDown(() => app.shutdown());

  Future<int> queued() =>
      app.container.make<QueueManager>().connection('database').size('default');

  /// [body] in a transaction that is broken before it.
  Future<void> inBroken(Future<void> Function() body) => expectLater(
    DB.transaction(() async {
      await breakTransaction();
      await body();
    }),
    throwsStateError,
  );

  Future<void> busy() async =>
      throw SqliteException(extendedResultCode: 5, message: 'busy');

  /// The one job that is queued has the lock, and gives it back.
  Future<void> expectOne() async {
    expect(await queued(), 1);
    await Queue.dispatch(const Only('7'));
    expect(await queued(), 1, reason: 'the lock is held');
    final queue = app.container.make<QueueManager>();
    final job = await queue.connection('database').pop('default');
    await queue.processor.process(queue.connection('database'), job!);
    expect(await queued(), 0);
    await Queue.dispatch(const Only('7'));
    expect(await queued(), 1, reason: 'the job gave the lock back');
  }

  test('tried again by attempts:', () async {
    await app.run(() async {
      var tries = 0;
      await inBroken(() async {
        await DB.transaction(
          () async {
            await Queue.dispatch(const Only('7'));
            if (++tries < 3) {
              await busy();
            }
          },
          connection: 'legacy',
          attempts: 3,
        );
      });
      expect(tries, 3);
      await expectOne();
    });
  });

  test('tried again by the body', () async {
    await app.run(() async {
      await inBroken(() async {
        Future<void> attempt(Future<void> Function() end) =>
            DB.transaction(() async {
              await Queue.dispatch(const Only('7'));
              await end();
            }, connection: 'legacy');
        await expectLater(attempt(busy), throwsA(isA<SqliteException>()));
        await attempt(() async {});
      });
      await expectOne();
    });
  });

  test('every try fails: the lock is free once all has ended', () async {
    await app.run(() async {
      await inBroken(
        () => expectLater(
          DB.transaction(
            () async {
              await Queue.dispatch(const Only('7'));
              await busy();
            },
            connection: 'legacy',
            attempts: 3,
          ),
          throwsA(isA<SqliteException>()),
        ),
      );
      expect(await queued(), 0);
      await Queue.dispatch(const Only('7'));
      await expectOne();
    });
  });

  test('a lock that another dispatch took anew stays its own', () async {
    await app.run(() async {
      final locks = app.container.make<QueueManager>().lockStore!;
      late Lock other;
      await inBroken(() async {
        await expectLater(
          DB.transaction(() async {
            await Queue.dispatch(const Only('7'));
            await busy();
          }, connection: 'legacy'),
          throwsA(isA<SqliteException>()),
        );
        // As when the lock ran out meanwhile. On another connection than the
        // broken one's: that is what another process does.
        other = locks.lock(
          QueueLockKeys.unique(const Only('7').displayName, '7'),
          ttl: const Duration(minutes: 5),
        );
        await DB.transaction(() async {
          await other.forceRelease();
          expect(await other.acquire(), isTrue);
        }, connection: 'legacy');
      });
      expect(await other.currentOwner(), other.owner);
      await Queue.dispatch(const Only('7'));
      expect(await queued(), 0, reason: 'the other one has the lock');
    });
  });
}
