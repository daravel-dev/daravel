@Tags(['conformance'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha1;
import 'package:daravel/daravel.dart';
import 'package:daravel_test/conformance.dart';
import 'package:test/test.dart';

/// A job named as its Laravel class, so both applications build the same
/// keys (ADR-041).
final class SendInvoice extends Job {
  const SendInvoice(this.invoice);

  final String invoice;

  @override
  String get jobName => 'send-invoice';

  @override
  String get displayName => r'App\Jobs\SendInvoice';

  @override
  String? get uniqueId => invoice;

  @override
  Map<String, Object?> toJson() => {'invoice': invoice};

  @override
  Future<void> handle(JobContext ctx) async {}
}

/// A job whose Laravel class defines `displayName()`: Laravel names its
/// unique lock by the XXH3-128 of that name.
final class SendInvoiceNamed extends Job {
  const SendInvoiceNamed(this.invoice);

  final String invoice;

  @override
  String get jobName => 'send-invoice-named';

  @override
  String get displayName => 'Send invoice to customer #42';

  @override
  bool get uniqueKeyHashesDisplayName => true;

  @override
  String? get uniqueId => invoice;

  @override
  Map<String, Object?> toJson() => {'invoice': invoice};

  @override
  Future<void> handle(JobContext ctx) async {}
}

/// A debounced job.
final class SyncStock extends Job {
  const SyncStock(this.product);

  final String product;

  static int runs = 0;

  @override
  String get jobName => 'sync-stock';

  @override
  String get displayName => r'App\Jobs\SyncStock';

  @override
  Duration? get debounceFor => const Duration(seconds: 30);

  @override
  String get debounceId => product;

  @override
  Map<String, Object?> toJson() => {'product': product};

  @override
  Future<void> handle(JobContext ctx) async => runs++;
}

/// ADR-041: the unique, overlap and debounce keys are Laravel's, and since
/// 1.31 the only ones (#842).
void main() {
  group("Laravel's key formats", () {
    test('unique: laravel_unique_job:<class>:<id> (UniqueLock::getKey)', () {
      expect(
        QueueLockKeys.unique(r'App\Jobs\SendInvoice', '42'),
        LaravelContract.uniqueJobLock(r'App\Jobs\SendInvoice', '42'),
      );
    });

    test('overlap: laravel-queue-overlap:[<class>:]<key> '
        '(WithoutOverlapping::getLockKey)', () {
      expect(
        QueueLockKeys.overlap(r'App\Jobs\SendInvoice', 'k'),
        LaravelContract.overlapLock(r'App\Jobs\SendInvoice', 'k'),
      );
      expect(
        QueueLockKeys.overlap(r'App\Jobs\SendInvoice', 'k', shared: true),
        LaravelContract.overlapLock(r'App\Jobs\SendInvoice', 'k', shared: true),
      );
    });

    test('debounce: laravel_debounced_job:<class>:<id> (13.x '
        'DebounceLock::getKey)', () {
      expect(
        QueueLockKeys.debounce(r'App\Jobs\SendInvoice', 'd'),
        LaravelContract.debouncedJobKey(r'App\Jobs\SendInvoice', 'd'),
      );
      expect(
        '${QueueLockKeys.debounce(r'App\Jobs\SendInvoice', 'd')}'
        ':first_dispatched_at',
        LaravelContract.debouncedJobFirstDispatch(r'App\Jobs\SendInvoice', 'd'),
      );
    });

    test("unique, a job class with displayName(): hash('xxh128', "
        r"$job->displayName()) (UniqueLock::getKey), the value PHP gives", () {
      expect(
        QueueLockKeys.unique(
          'Send invoice to customer #42',
          '42',
          hashed: true,
        ),
        LaravelContract.uniqueJobLockHashedSample,
      );
    });
  });

  group('the lock store sees one key per lock, Laravel\'s (#842)', () {
    late Application app;
    late _RecordingStore store;

    setUp(() async {
      store = _RecordingStore();
      app =
          Application.configure(
                basePath: Directory.systemTemp
                    .createTempSync('daravel_lock_keys_')
                    .path,
              )
              .withEnv(const {
                'APP_ENV': 'testing',
                'DB_DATABASE': ':memory:',
                'QUEUE_CONNECTION': 'memory',
                'QUEUE_UNIQUE_LOCK_STORE': 'recorded',
                'CACHE_PREFIX': '',
              })
              .withCacheStore('recorded', (_) => store)
              .withJobs([
                JobDefinition(
                  'send-invoice',
                  (j) => SendInvoice(j['invoice']! as String),
                ),
                JobDefinition(
                  'send-invoice-named',
                  (j) => SendInvoiceNamed(j['invoice']! as String),
                ),
                JobDefinition(
                  'sync-stock',
                  (j) => SyncStock(j['product']! as String),
                ),
              ])
              .create();
      await app.boot();
      store.clearKeys();
    });
    tearDown(() => app.shutdown());

    QueueManager queues() => app.container.make<QueueManager>();
    Future<int> size() => queues().connection('memory').size('default');
    Future<void> work() =>
        QueueWorker(queues())
            .runNextJob(queues().connection('memory'), const WorkerOptions());

    test('unique: taken at dispatch, given back by the worker', () async {
      const key = r'laravel_unique_job:App\Jobs\SendInvoice:42';
      await app.run(() async {
        await queues().push(const SendInvoice('42'));
        expect(store.held, {key});
        await queues().push(const SendInvoice('42'));
        expect(await size(), 1, reason: 'a second dispatch is refused');
        expect(store.held, {key});
        await work();
        expect(store.held, isEmpty);
        await queues().push(const SendInvoice('42'));
        expect(await size(), 1, reason: 'accepted again');
        expect(store.lockKeys, {key});
      });
    });

    test('unique with uniqueKeyHashesDisplayName: the hashed key', () async {
      const key = 'laravel_unique_job:fea1a00a16e1af75dea119255a9a933a:42';
      await app.run(() async {
        await queues().push(const SendInvoiceNamed('42'));
        expect(store.held, {key});
        await work();
        expect(store.held, isEmpty);
        expect(store.lockKeys, {key});
      });
    });

    test('unique: a push that fails gives the one key back', () async {
      await app.run(() async {
        await expectLater(
          queues().push(const SendInvoice('43'), connection: 'missing'),
          throwsA(anything),
        );
        expect(store.held, isEmpty);
        expect(
          store.lockKeys.difference({
            r'laravel_unique_job:App\Jobs\SendInvoice:43',
          }),
          isEmpty,
        );
      });
    });

    test('unique: a job still queued by 1.27 or earlier gives back the key '
        'its payload names', () async {
      const old = 'unique:send-invoice:44';
      await app.run(() async {
        await store.acquireLock(old, 'release-1.27', const Duration(days: 1));
        await queues()
            .connection('memory')
            .push(
              JobPayload.forJob(const SendInvoice('44'), uniqueKey: old),
              queue: 'default',
            );
        await work();
        expect(store.held, isEmpty);
      });
    });

    test('unique: a lock under the old name refuses nothing', () async {
      await app.run(() async {
        await store.acquireLock(
          'unique:send-invoice:45',
          'release-1.27',
          const Duration(days: 1),
        );
        await queues().push(const SendInvoice('45'));
        expect(await size(), 1);
      });
    });

    test('overlap: own and shared', () async {
      Future<bool> runs(WithoutOverlapping middleware) async {
        var ran = false;
        await middleware.handle(
          JobContext(
            id: '1',
            attempt: 1,
            queue: 'default',
            connection: 'memory',
            payload: const {},
            maxTries: null,
          ),
          const SendInvoice('1'),
          () async => ran = true,
        );
        return ran;
      }

      await app.run(() async {
        expect(await runs(const WithoutOverlapping('k')), isTrue);
        expect(store.lockKeys, {
          r'laravel-queue-overlap:App\Jobs\SendInvoice:k',
        });
        store.clearKeys();
        expect(await runs(const WithoutOverlapping('k', shared: true)), isTrue);
        expect(store.lockKeys, {'laravel-queue-overlap:k'});
        expect(store.held, isEmpty);
      });
    });

    test('debounce: only the last dispatch runs, under one owner', () async {
      const key = r'laravel_debounced_job:App\Jobs\SyncStock:7';
      SyncStock.runs = 0;
      Clock.freeze();
      addTearDown(Clock.restore);
      await app.run(() async {
        await queues().push(const SyncStock('7'));
        await queues().push(const SyncStock('7'));
        Clock.travel(const Duration(minutes: 1));
        await work();
        await work();
        expect(SyncStock.runs, 1);
        expect(store.lockKeys, {
          key,
          '$key:first_dispatched_at',
          // Daravel's own: the order of the dispatches, until when an older
          // one is delayed, and the owner once more for the workers of 1.28
          // to 1.30.
          'laravel_debounced_job_order:'
              '${sha1.convert(utf8.encode(key))}',
          '$key:last_due_at',
          'debounced_job:sync-stock:7',
        });
      });
    });
  });
}

/// A [MemoryStore] that keeps every key it was asked about.
final class _RecordingStore implements CacheStore {
  final MemoryStore _inner = MemoryStore();

  /// Every key and lock name read or written.
  final Set<String> keys = {};

  /// [keys] without the flag of a paused queue, which a worker reads.
  Set<String> get lockKeys => {
    for (final key in keys)
      if (!key.startsWith('daravel:queue:paused:')) key,
  };

  void clearKeys() => keys.clear();

  /// The locks held now.
  final Set<String> held = {};

  @override
  StateScope get scope => _inner.scope;

  @override
  Future<Object?> get(String key) {
    keys.add(key);
    return _inner.get(key);
  }

  @override
  Future<Map<String, Object?>> many(List<String> keys) {
    this.keys.addAll(keys);
    return _inner.many(keys);
  }

  @override
  Future<void> put(String key, Object? value, {Duration? ttl}) {
    keys.add(key);
    return _inner.put(key, value, ttl: ttl);
  }

  @override
  Future<void> putMany(Map<String, Object?> values, {Duration? ttl}) {
    keys.addAll(values.keys);
    return _inner.putMany(values, ttl: ttl);
  }

  @override
  Future<bool> add(String key, Object? value, {Duration? ttl}) {
    keys.add(key);
    return _inner.add(key, value, ttl: ttl);
  }

  @override
  Future<int> increment(String key, [int by = 1]) {
    keys.add(key);
    return _inner.increment(key, by);
  }

  @override
  Future<int> decrement(String key, [int by = 1]) {
    keys.add(key);
    return _inner.decrement(key, by);
  }

  @override
  Future<void> forever(String key, Object? value) {
    keys.add(key);
    return _inner.forever(key, value);
  }

  @override
  Future<bool> forget(String key) {
    keys.add(key);
    return _inner.forget(key);
  }

  @override
  Future<void> flush() => _inner.flush();

  @override
  Future<bool> acquireLock(String name, String owner, Duration ttl) async {
    keys.add(name);
    final taken = await _inner.acquireLock(name, owner, ttl);
    if (taken) {
      held.add(name);
    }
    return taken;
  }

  @override
  Future<bool> releaseLock(String name, String owner) async {
    keys.add(name);
    final released = await _inner.releaseLock(name, owner);
    if (released) {
      held.remove(name);
    }
    return released;
  }

  @override
  Future<void> forceReleaseLock(String name) {
    keys.add(name);
    held.remove(name);
    return _inner.forceReleaseLock(name);
  }

  @override
  Future<String?> lockOwner(String name) {
    keys.add(name);
    return _inner.lockOwner(name);
  }
}
