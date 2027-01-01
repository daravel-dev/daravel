import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support/test_databases.dart';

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

final class Settle extends Job {
  const Settle();
  @override
  String get jobName => 'settle';
  @override
  Duration get debounceFor => const Duration(seconds: 30);
  @override
  Duration get debounceMaxWait => const Duration(seconds: 60);
  @override
  String get debounceId => 'one';
  @override
  Map<String, Object?> toJson() => const {};
  @override
  Future<void> handle(JobContext ctx) async {}
}

/// A queue that fails, once [before] has completed.
final class BrokenQueue implements QueueDriver {
  Future<void> before = Future.value();
  @override
  Future<Object> push(
    JobPayload payload, {
    required String queue,
    Duration? delay,
  }) async {
    await before;
    throw StateError('the queue is down');
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Log extends ServiceProvider {
  _Log(this.log);
  final MemoryHandler log;
  @override
  void register(Container container) =>
      container.instance<Logger>(Logger(handlers: [log]));
}

/// A cache store whose locks alone are in the database.
final class _Split extends ServiceProvider {
  @override
  void boot(Container container) => container.make<CacheManager>().extend(
    'split',
    MemoryStore.new,
    lockStore: DatabaseStore(container.make<DatabaseManager>()),
  );
}

/// What a transaction on `legacy` leaves for after its commit runs in the
/// transaction around it, on the default connection, which can still roll
/// back or be over already.
void main() {
  group('sqlite, locks in the process store:', () => _tests('process'));
  group('sqlite, locks in the database:', () => _tests('database'));
  group('sqlite, only the locks in the database:', () => _tests('split'));
  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url == null || url.isEmpty) {
    return;
  }
  group('pgsql, locks in the database:', () {
    late String own;
    setUpAll(
      () async => own = await ownPostgresDatabase(url, 'after_commit_inside'),
    );
    _tests('database', () => own);
  }, tags: 'integration');
}

void _tests(String store, [String Function()? url]) {
  late Application app;
  late Directory dir;
  late MemoryHandler log;
  late BrokenQueue broken;
  final boom = StateError('boom');

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('inside_transaction_');
    log = MemoryHandler();
    broken = BrokenQueue();
    app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          if (url == null)
            'DB_DATABASE': p.join(dir.path, 'main.sqlite')
          else
            'DB_URL': url(),
          'QUEUE_CONNECTION': 'database',
          'QUEUE_UNIQUE_LOCK_STORE': store,
        })
        .withDatabaseConnection(
          'legacy',
          (_) => ConnectionConfig(
            driver: 'sqlite',
            database: p.join(dir.path, 'legacy.sqlite'),
          ),
        )
        .withMigrations(const [CreateJobsTable(), CreateCacheTable()])
        .withProviders([_Log(log), _Split()])
        .withQueueDriver('broken', (_) => broken)
        .withJobs([
          JobDefinition('only', (j) => Only(j['id']! as String)),
          JobDefinition('settle', (_) => const Settle()),
        ])
        .create();
    await app.boot();
    await app.run(() async {
      await App.make<Migrator>().fresh();
      await DB.statement('drop table if exists notes');
      await DB.statement('create table notes (body text)');
    });
  });

  tearDown(() async {
    await app.shutdown();
    try {
      await dir.delete(recursive: true);
    } on FileSystemException {
      // Windows may still hold a file.
    }
  });

  Future<int> queued([String connection = 'database']) =>
      app.container.make<QueueManager>().connection(connection).size('default');
  Future<void> onLegacy(Future<void> Function() body) =>
      DB.transaction(body, connection: 'legacy');

  test('a rollback of the outer one takes the row and gives the lock '
      'back', () async {
    await app.run(() async {
      await expectLater(
        DB.transaction(() async {
          await onLegacy(() async => Queue.dispatch(const Only('a')));
          expect(await queued(), 1, reason: 'pushed when legacy committed');
          throw boom;
        }),
        throwsA(same(boom)),
      );
      expect(await queued(), 0);
      await Queue.dispatch(const Only('a'));
      expect(await queued(), 1, reason: 'the lock was given back');
    });
  });

  test('a commit of the outer one keeps both', () async {
    await app.run(() async {
      await DB.transaction(
        () => onLegacy(() async => Queue.dispatch(const Only('a'))),
      );
      expect(await queued(), 1);
      await Queue.dispatch(const Only('a'));
      expect(await queued(), 1, reason: 'the lock is still held');
    });
  });

  test('a savepoint of the outer one that rolls back gives it back', () async {
    await app.run(() async {
      await DB.transaction(() async {
        await expectLater(
          DB.transaction(() async {
            await onLegacy(() async => Queue.dispatch(const Only('a')));
            throw boom;
          }),
          throwsA(same(boom)),
        );
        await Queue.dispatch(const Only('a'));
      });
      expect(await queued(), 1);
    });
  });

  test('pushed with beforeCommit, a rollback gives the lock back', () async {
    await app.run(() async {
      await expectLater(
        DB.transaction(() async {
          await Queue.dispatch(const Only('a')).beforeCommit();
          throw boom;
        }),
        throwsA(same(boom)),
      );
      expect(await queued(), 0);
      await Queue.dispatch(const Only('a'));
      expect(await queued(), 1);
    });
  });

  test('pushed with beforeCommit inside the inner one, the lock goes with the '
      'row of the outer one', () async {
    await app.run(() async {
      Future<void> dispatch(String id) async =>
          Queue.dispatch(Only(id)).beforeCommit();
      // The inner one rolls back: the row and the lock stay.
      await DB.transaction(() async {
        await expectLater(
          onLegacy(() async {
            await dispatch('kept');
            throw boom;
          }),
          throwsA(same(boom)),
        );
        expect(await queued(), 1);
      });
      await Queue.dispatch(const Only('kept'));
      expect(await queued(), 1, reason: 'the lock is still held');

      // The outer one does: both are gone.
      await expectLater(
        DB.transaction(() async {
          await onLegacy(() => dispatch('gone'));
          throw boom;
        }),
        throwsA(same(boom)),
      );
      expect(await queued(), 1);
      await Queue.dispatch(const Only('gone'));
      expect(await queued(), 2, reason: 'the lock was given back');
    });
  });

  test('a debounced job that a rollback took away begins no burst', () async {
    await app.run(() async {
      Clock.freeze();
      addTearDown(Clock.restore);
      await expectLater(
        DB.transaction(() async {
          await onLegacy(() async => Queue.dispatch(const Settle()));
          throw boom;
        }),
        throwsA(same(boom)),
      );
      Clock.travel(const Duration(seconds: 61));
      await Queue.dispatch(const Settle());
      final due = await DB.table('jobs').value<int>('available_at');
      expect(due! - Clock.now().millisecondsSinceEpoch ~/ 1000, 30);
    });
  });

  test('a queue outside the database keeps the job, and its lock', () async {
    await app.run(() async {
      Future<void> dispatch() async =>
          Queue.dispatch(const Only('a')).onConnection('memory');
      await expectLater(
        DB.transaction(() async {
          await onLegacy(dispatch);
          throw boom;
        }),
        throwsA(same(boom)),
      );
      expect(await queued('memory'), 1);
      await dispatch();
      // A lock in the database is a row of the outer transaction, and gone
      // with it, as in Laravel. A store outside the database keeps it.
      expect(await queued('memory'), store == 'process' ? 1 : 2);
    });
  });

  /// A transaction whose timeout passes in the body of one on `legacy`, which
  /// runs [body] first and then commits.
  Future<void> outlived(Future<void> Function() body) async {
    final committed = Completer<void>();
    await expectLater(
      DB.transaction(() async {
        try {
          await onLegacy(() async {
            await body();
            await Future<void>.delayed(const Duration(milliseconds: 300));
          });
        } finally {
          committed.complete();
        }
      }, timeout: const Duration(milliseconds: 100)),
      throwsA(isA<TransactionTimeoutException>()),
    );
    await committed.future;
  }

  test('the outer one is over by its timeout: the job is queued', () async {
    await app.run(() async {
      await outlived(() async => Queue.dispatch(const Only('a')));
      expect(await queued(), 1);
      await Queue.dispatch(const Only('a'));
      expect(await queued(), 1, reason: 'the lock is held by that job');
    });
  });

  test('the outer one is over by its timeout: a callback can query', () async {
    await app.run(() async {
      await outlived(
        () => DB.afterCommit(
          () => DB.table('notes').insert({'body': 'committed'}),
        ),
      );
      expect(await DB.table('notes').count(), 1);
    });
  });

  test('the inner one rolls back after the timeout of the outer one: the lock '
      'is given back', () async {
    await app.run(() async {
      final ended = Completer<void>();
      await expectLater(
        DB.transaction(() async {
          try {
            await onLegacy(() async {
              await Queue.dispatch(const Only('a'));
              await Future<void>.delayed(const Duration(milliseconds: 300));
              throw boom;
            });
          } on StateError {
            ended.complete();
          }
        }, timeout: const Duration(milliseconds: 100)),
        throwsA(isA<TransactionTimeoutException>()),
      );
      await ended.future;
      expect(await queued(), 0);
      await Queue.dispatch(const Only('a'));
      expect(await queued(), 1);
    });
  });

  test('a push that fails once the outer one is over gives the lock back, '
      'and the log names the job', () async {
    await app.run(() async {
      final over = Completer<void>();
      final failed = Completer<void>();
      broken.before = over.future;
      await expectLater(
        DB.transaction(() async {
          try {
            await onLegacy(
              () async =>
                  Queue.dispatch(const Only('a')).onConnection('broken'),
            );
          } on StateError {
            failed.complete();
          }
        }, timeout: const Duration(milliseconds: 100)),
        throwsA(isA<TransactionTimeoutException>()),
      );
      over.complete();
      await failed.future;
      final errors = [
        for (final record in log.records)
          if (record.level == LogLevel.error) record,
      ];
      expect(errors, hasLength(1));
      expect(errors.single.message, contains('Only'));
      expect('${errors.single.error}', contains('the queue is down'));
      await Queue.dispatch(const Only('a'));
      expect(await queued(), 1);
    });
  });
}
