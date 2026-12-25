import 'dart:io';

import 'package:daravel/daravel.dart';
// The framework's own wiring, which the application sets up.
import 'package:daravel/src/database/query_executor.dart' show PoolWaitMetrics;
import 'package:daravel/src/support/cache_facade.dart'
    show EventDispatcherCacheSink;
import 'package:test/test.dart';

/// #689: database pool gauges and cache operation counters on /metrics.
void main() {
  group('series a metric reads at render time', () {
    test('a gauge and a counter collect labelled series', () {
      final registry = MetricsRegistry();
      var inUse = 2.0;
      registry
        ..gauge(
          'db_pool_connections',
          'Pool connections.',
          collectSeries: () => [
            ({'connection': 'pgsql', 'state': 'in_use'}, inUse),
            ({'connection': 'pgsql', 'state': 'idle'}, 3),
          ],
        )
        ..counter(
          'cache_operations_total',
          'Cache operations.',
          collectSeries: () => [
            ({'store': 'memory', 'result': 'hit'}, 5),
          ],
        );
      inUse = 4;
      final text = registry.render();
      expect(
        text,
        contains('db_pool_connections{connection="pgsql",state="in_use"} 4'),
      );
      expect(
        text,
        contains('db_pool_connections{connection="pgsql",state="idle"} 3'),
      );
      expect(
        text,
        contains('cache_operations_total{result="hit",store="memory"} 5'),
      );
    });

    test('merged across workers: a series with a worker label stays one per '
        'worker, one without is summed', () {
      Map<String, Object?> worker(String name, double inUse) {
        final registry = MetricsRegistry()
          ..gauge(
            'db_pool_connections',
            'Pool connections.',
            collectSeries: () => [
              (
                {'connection': 'pgsql', 'state': 'in_use', 'worker': name},
                inUse,
              ),
            ],
          )
          ..counter(
            'cache_operations_total',
            'Cache operations.',
            collectSeries: () => [
              ({'store': 'memory', 'result': 'hit'}, 2),
            ],
          );
        return registry.snapshot();
      }

      final text = MetricsRegistry.renderSnapshot(
        MetricsRegistry.merge([worker('w1', 3), worker('w2', 1)]),
      );
      expect(text, contains('state="in_use",worker="w1"} 3'));
      expect(text, contains('state="in_use",worker="w2"} 1'));
      expect(
        text,
        contains('cache_operations_total{result="hit",store="memory"} 4'),
      );
    });
  });

  group('cache operation counts', () {
    test('reads count a hit or a miss, writes and forgets count too, and a '
        'tagged repository counts with its store', () async {
      final cache = CacheRepository(MemoryStore());
      final stats = cache.stats;
      expect(await cache.get<int>('a'), isNull);
      await cache.put('a', 1);
      expect(await cache.get<int>('a'), 1);
      expect(await cache.has('a'), isTrue);
      expect(await cache.has('b'), isFalse);
      expect(await cache.many(['a', 'b', 'c']), {'a': 1, 'b': null, 'c': null});
      await cache.putMany({'b': 2, 'c': 3});
      await cache.forever('d', 4);
      expect(await cache.add('e', 5), isTrue);
      expect(await cache.add('e', 6), isFalse);
      expect(await cache.remember('f', null, () => 6), 6);
      expect(await cache.remember('f', null, () => 7), 6);
      expect(await cache.forget('a'), isTrue);
      expect(await cache.forget('zz'), isFalse);
      // get, has and many: a hit for a value, a miss for none; remember
      // reads once (a miss, then a hit) and writes on a miss.
      expect(stats.hits, 1 + 1 + 1 + 1);
      expect(stats.misses, 1 + 1 + 2 + 1);
      // put, putMany (two keys), forever, an add that wrote, remember.
      expect(stats.writes, 1 + 2 + 1 + 1 + 1);
      expect(stats.forgets, 1);

      final tagged = cache.tags(['t']);
      await tagged.put('x', 1);
      await tagged.get<int>('x');
      expect(stats.hits, 5, reason: 'counted with its store');
      expect(stats.writes, 7);

      // flexible: a miss that writes, then a fresh hit.
      const window = (Duration(minutes: 1), Duration(minutes: 2));
      expect(await cache.flexible('g', window, () => 1), 1);
      expect(await cache.flexible('g', window, () => 2), 1);
      expect((stats.hits, stats.misses, stats.writes), (6, 6, 8));
      // A stale hit, and the background refresh writes.
      Clock.freeze();
      addTearDown(Clock.restore);
      expect(await cache.flexible('h', window, () => 1), 1);
      Clock.travel(const Duration(seconds: 90));
      expect(await cache.flexible('h', window, () => 2), 1);
      await pumpEventQueue();
      expect((stats.hits, stats.misses, stats.writes), (7, 7, 10));
    });

    test('the manager gives the counts of every store it made', () async {
      final manager = CacheManager(config: const CacheConfig(), prefix: '')
        ..extend('memory', MemoryStore.new);
      await manager.store('memory').get<int>('a');
      expect(manager.statistics.keys, ['memory']);
      expect(manager.statistics['memory']!.misses, 1);
    });
  });

  group('CacheHit and CacheMissed', () {
    test('a read dispatches them while one is listened to, with the store '
        'name, the key without the prefix and the tags', () async {
      final events = EventDispatcher();
      final cache = CacheRepository.wired(
        MemoryStore(),
        prefix: 'app:',
        name: 'memory',
        events: EventDispatcherCacheSink(events),
      );
      await cache.put('a', 1);
      // Nobody listens yet: nothing to hear.
      await cache.get<int>('a');
      final heard = <CacheEvent>[];
      events
        ..listen<CacheHit>(heard.add)
        ..listen<CacheMissed>(heard.add);
      await cache.get<int>('a');
      await cache.get<int>('b');
      expect(await cache.has('a'), isTrue);
      await cache.many(['a', 'b']);
      await cache.remember('c', null, () => 3);
      await cache.flexible('d', (
        const Duration(minutes: 1),
        const Duration(minutes: 2),
      ), () => 4);
      expect(
        [for (final e in heard) '${e.runtimeType} ${e.storeName} ${e.key}'],
        [
          'CacheHit memory a',
          'CacheMissed memory b',
          'CacheHit memory a',
          'CacheHit memory a',
          'CacheMissed memory b',
          'CacheMissed memory c',
          'CacheMissed memory d',
        ],
      );
      expect((heard.first as CacheHit).value, 1);

      // flexible keeps its value with the time it was made; the event
      // carries the value only.
      heard.clear();
      await cache.flexible('d', (
        const Duration(minutes: 1),
        const Duration(minutes: 2),
      ), () => 5);
      expect((heard.single as CacheHit).value, 4);

      heard.clear();
      expect(await cache.has('none'), isFalse);
      expect(heard.single, isA<CacheMissed>());

      heard.clear();
      final tagged = cache.tags(['posts', 'users']);
      await tagged.put('x', 1);
      await tagged.get<int>('x');
      expect(heard.single.tags, ['posts', 'users']);
      expect(heard.single.storeName, 'memory');

      events
        ..forget<CacheHit>()
        ..forget<CacheMissed>();
      heard.clear();
      await cache.many(['a', 'b']);
      await cache.get<int>('a');
      expect(heard, isEmpty, reason: 'nobody listens any more');
    });

    test('a listener of CacheEvent hears both, a stream listener and a fake '
        'are heard too', () async {
      final events = EventDispatcher();
      final cache = CacheRepository.wired(
        MemoryStore(),
        events: EventDispatcherCacheSink(events),
      );
      final heard = <CacheEvent>[];
      events.listen<CacheEvent>(heard.add);
      await cache.get<int>('a');
      expect(heard.single, isA<CacheMissed>());
      events.forget<CacheEvent>();

      final streamed = <CacheHit>[];
      await cache.put('a', 1);
      final subscription = events.on<CacheHit>().listen(streamed.add);
      await cache.get<int>('a');
      await pumpEventQueue();
      expect(streamed, hasLength(1));
      await subscription.cancel();

      final fake = events.fake();
      await cache.get<int>('a');
      expect(fake.dispatched.single, isA<CacheHit>());
      events.restore();
    });

    test('many and flexible hear of a listener registered since the last '
        'read', () async {
      final events = EventDispatcher();
      final cache = CacheRepository.wired(
        MemoryStore(),
        events: EventDispatcherCacheSink(events),
      );
      await cache.get<int>('a');
      final heard = <CacheEvent>[];
      events.listen<CacheMissed>(heard.add);
      await cache.many(['a']);
      expect(heard, hasLength(1));
    });

    test('a listener registered once is forgotten after its event, and the '
        'reads after it dispatch nothing', () async {
      final events = EventDispatcher();
      final cache = CacheRepository.wired(
        MemoryStore(),
        events: EventDispatcherCacheSink(events),
      );
      var calls = 0;
      events.listen<CacheMissed>((_) => calls++, once: true);
      final before = events.revision;
      await cache.get<int>('a');
      expect(events.revision, isNot(before));
      await cache.get<int>('a');
      expect(calls, 1);
    });

    test('the revision changes with every kind of listener, with a stream '
        'listener and with the fake', () async {
      final events = EventDispatcher();
      final seen = <int>{events.revision};
      void changed(String what) =>
          expect(seen.add(events.revision), isTrue, reason: what);
      events.listen<CacheHit>((_) {});
      changed('listen');
      events.listenQueued<CacheMissed>(const _QueuedMiss());
      changed('listenQueued');
      final subscription = events.on<CacheHit>().listen((_) {});
      changed('stream listen');
      await subscription.cancel();
      changed('stream cancel');
      events.fake();
      changed('fake');
      events.restore();
      changed('restore');
      events.forget<CacheHit>();
      changed('forget');
      final before = events.revision;
      events.on<CacheMissed>();
      expect(events.revision, before, reason: 'a stream nobody listens to');
    });

    test('the application dispatches them from its stores', () async {
      final app = Application.configure(basePath: Directory.systemTemp.path)
          .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
          .create();
      await app.boot();
      addTearDown(app.shutdown);
      final heard = <CacheEvent>[];
      app.container.make<EventDispatcher>().listen<CacheMissed>(heard.add);
      await app.run(() => Cache.get<int>('nothing'));
      expect(heard.single.storeName, 'process');
      expect(heard.single.key, 'nothing');
      expect(
        app.container.resolved<PoolWaitMetrics>(),
        isNull,
        reason: '/metrics is off: PostgreSQL measures no wait',
      );
    });
  });

  group('database pools', () {
    test('the manager gives the usage of the open connections whose driver '
        'reports it', () async {
      final manager = DatabaseManager(
        const DatabaseConfig(
          defaultConnection: 'pooled',
          connections: {
            'pooled': ConnectionConfig(driver: 'pooled', database: ''),
            'plain': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
            'idle': ConnectionConfig(driver: 'pooled', database: ''),
          },
        ),
        drivers: {'pooled': (name, _) => _PooledDriver()},
      );
      addTearDown(manager.closeAll);
      expect(manager.poolUsage(), isEmpty);
      await manager.connection('pooled');
      await manager.connection('plain');
      expect(manager.poolUsage().keys, ['pooled']);
      expect(manager.poolUsage()['pooled']!.waiting, 3);
    });

    test('/metrics shows the pools by worker, idle only where the driver '
        'sees it, and the cache counts by store', () async {
      final metrics = AppMetrics(MetricsRegistry());
      // Counted by a repository's own operations: read-only to others.
      final cache = CacheRepository(MemoryStore());
      final stats = cache.stats;
      await cache.put('a', 1);
      for (var i = 0; i < 3; i++) {
        await cache.get<int>('a');
      }
      await cache.get<int>('b');
      await cache.get<int>('c');
      var pools = <String, PoolUsage>{
        'pgsql': const PoolUsage(inUse: 2, waiting: 1, readsSentAgain: 7),
        'mysql': const PoolUsage(inUse: 1, idle: 4, waiting: 0),
      };
      metrics.watchResources(
        pools: () => pools,
        caches: () => {'redis': stats},
        health: () => const {},
      );
      var text = metrics.registry.render();
      final worker = RegExp(
        r'db_pool_waiting\{connection="pgsql",worker="([^"]+)"\} 1',
      ).firstMatch(text)!.group(1)!;
      for (final line in [
        'db_pool_connections{connection="pgsql",state="in_use",'
            'worker="$worker"} 2',
        'db_pool_connections{connection="mysql",state="in_use",'
            'worker="$worker"} 1',
        'db_pool_connections{connection="mysql",state="idle",'
            'worker="$worker"} 4',
        'db_pool_waiting{connection="mysql",worker="$worker"} 0',
        'db_pool_reads_sent_again_total{connection="pgsql"} 7',
        'cache_operations_total{result="hit",store="redis"} 3',
        'cache_operations_total{result="miss",store="redis"} 2',
        'cache_operations_total{result="write",store="redis"} 1',
        'cache_operations_total{result="forget",store="redis"} 0',
      ]) {
        expect(text, contains(line));
      }
      expect(text, isNot(contains('connection="pgsql",state="idle"')));
      // MySQL shares no connections.
      expect(text, isNot(contains('sent_again_total{connection="mysql"')));
      // Read at render time.
      pools = {};
      for (var i = 0; i < 6; i++) {
        await cache.get<int>('a');
      }
      text = metrics.registry.render();
      expect(text, isNot(contains('connection="pgsql"')));
      expect(
        text,
        contains('cache_operations_total{result="hit",store="redis"} 9'),
      );
    });
  });

  group('the application', () {
    test('/metrics shows the cache operations of every store and the waits '
        'of the pools', () async {
      final app = Application.configure(basePath: Directory.systemTemp.path)
          .withEnv({
            'APP_ENV': 'testing',
            'DB_DATABASE': ':memory:',
            'METRICS_ENABLED': 'true',
          })
          .create();
      await app.boot();
      addTearDown(app.shutdown);
      await app.run(() async {
        await Cache.put('a', 1);
        await Cache.get<int>('a');
        await Cache.get<int>('b');
      });
      app.container.make<PoolWaitMetrics>().forConnection('pgsql')(
        const Duration(milliseconds: 2),
      );
      final text = await app.container.make<AppMetrics>().render();
      expect(
        text,
        contains(
          'db_pool_wait_seconds_bucket{connection="pgsql",le="0.0025"} 1',
        ),
      );
      expect(
        text,
        contains(
          'db_pool_wait_seconds_bucket{connection="pgsql",le="0.001"} 0',
        ),
      );
      expect(
        text,
        contains('cache_operations_total{result="hit",store="process"} 1'),
      );
      expect(
        text,
        contains('cache_operations_total{result="miss",store="process"} 1'),
      );
      expect(
        text,
        contains('cache_operations_total{result="write",store="process"} 1'),
      );
    });
  });
}

/// A pooled driver that reports three waiting queries and runs nothing.
final class _PooledDriver implements PoolReportingDriver {
  @override
  PoolUsage? poolUsage() => const PoolUsage(inUse: 0, waiting: 3);

  @override
  bool isConnected = false;

  @override
  Future<void> connect() async => isConnected = true;

  @override
  Future<void> close() async => isConnected = false;

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A queued listener of misses, never run.
final class _QueuedMiss extends QueuedListener<CacheMissed> {
  const _QueuedMiss();

  @override
  Future<void> handle(CacheMissed event) async {}

  @override
  Map<String, Object?> eventToJson(CacheMissed event) => {'key': event.key};

  @override
  CacheMissed eventFromJson(Map<String, Object?> json) =>
      CacheMissed(null, json['key']! as String);
}
