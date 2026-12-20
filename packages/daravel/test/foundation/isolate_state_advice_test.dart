import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

void main() {
  Future<Application> booted(
    Map<String, String> env, {
    ApplicationBuilder Function(ApplicationBuilder builder)? configure,
  }) async {
    var builder = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          // Shared: with APP_ENV=testing the default is the array store,
          // which would be named too (server_sizing_boot_test pins it).
          'PENNANT_STORE': 'database',
          ...env,
        });
    if (configure != null) {
      builder = configure(builder);
    }
    final app = builder.create();
    await app.boot();
    addTearDown(app.shutdown);
    return app;
  }

  List<String> settings(Application app, int isolates) => [
    for (final kept in app.isolateLocalState(isolates)) kept.setting,
  ];

  test('the memory store with several HTTP isolates: entries and locks of '
      'each', () async {
    final app = await booted(const {'CACHE_STORE': 'memory'});
    expect(app.isolateLocalState(4).single, (
      setting: 'CACHE_STORE=memory',
      advice:
          'With 4 HTTP isolates, CACHE_STORE=memory is kept in each: a value '
          'cached in one is not seen by another, and two of them can hold '
          'the same Cache.lock(). Use CACHE_STORE=process on one machine, or '
          'database or redis for several.',
      scope: StateScope.isolate,
    ));
  });

  test('one HTTP isolate: nothing to say', () async {
    final app = await booted(const {'CACHE_STORE': 'memory'});
    expect(app.isolateLocalState(1), isEmpty);
    expect(app.isolateLocalState(0), isEmpty);
  });

  test('array is the memory store', () async {
    final app = await booted(const {'CACHE_STORE': 'array'});
    expect(settings(app, 2), ['CACHE_STORE=memory']);
  });

  test(
    'the process and file stores, and the default limiter, are shared',
    () async {
      for (final store in ['process', 'file']) {
        final app = await booted({'CACHE_STORE': store});
        expect(app.isolateLocalState(4), isEmpty, reason: store);
      }
    },
  );

  test('a limiter in memory counts in each isolate', () async {
    final app = await booted(const {
      'CACHE_STORE': 'file',
      'CACHE_LIMITER': 'memory',
    });
    expect(app.isolateLocalState(3).single, (
      setting: 'CACHE_LIMITER=memory',
      advice:
          'With 3 HTTP isolates, CACHE_LIMITER=memory counts rate limits in '
          'each, so a client can get up to 3 times its limit. Leave '
          'CACHE_LIMITER unset (the coordinator counts for every isolate) or '
          'set it to process.',
      scope: StateScope.isolate,
    ));
  });

  test('unique locks are not named: a store of one isolate is refused '
      'when the server starts', () async {
    final app = await booted(const {
      'CACHE_STORE': 'file',
      'QUEUE_UNIQUE_LOCK_STORE': 'memory',
    });
    expect(app.isolateLocalState(4), isEmpty);
  });

  test('by what a store keeps, not by its name', () async {
    final local = await booted(
      const {'CACHE_STORE': 'local'},
      configure: (builder) =>
          builder.withCacheStore('local', (c) => MemoryStore()),
    );
    expect(settings(local, 2), ['CACHE_STORE=local']);
    final shared = await booted(
      const {'CACHE_STORE': 'file', 'CACHE_LIMITER': 'array'},
      configure: (builder) => builder.withCacheStore(
        'array',
        (c) => FileStore(Directory.systemTemp.path),
      ),
    );
    expect(shared.isolateLocalState(2), isEmpty);
  });

  test('entries and locks, each by its own store', () async {
    for (final (name, factory, locks, advice) in [
      (
        'near',
        MemoryStore.new,
        FileStore(Directory.systemTemp.path),
        'With 2 HTTP isolates, CACHE_STORE=near is kept in each: a value '
            'cached in one is not seen by another. Use',
      ),
      (
        'split',
        () => FileStore(Directory.systemTemp.path),
        MemoryStore(),
        'With 2 HTTP isolates, CACHE_STORE=split locks are kept in each: two '
            'of them can hold the same Cache.lock(). Use',
      ),
    ]) {
      final app = await booted({'CACHE_STORE': name});
      app.container.make<CacheManager>().extend(
        name,
        factory,
        lockStore: locks,
      );
      expect(
        app.isolateLocalState(2).single.advice,
        startsWith(advice),
        reason: name,
      );
    }
  });

  test('CACHE_LIMITER=process is the coordinator\'s, whatever store has '
      'that name', () async {
    final app = await booted(
      const {'CACHE_STORE': 'file', 'CACHE_LIMITER': 'process'},
      configure: (builder) =>
          builder.withCacheStore('process', (c) => MemoryStore()),
    );
    expect(app.isolateLocalState(2), isEmpty);
  });

  test(
    'a store that cannot be built is built once, and nothing is said',
    () async {
      var built = 0;
      final app = await booted(
        const {'CACHE_STORE': 'broken', 'CACHE_LIMITER': 'broken'},
        configure: (builder) => builder.withCacheStore('broken', (c) {
          built++;
          throw StateError('down');
        }),
      );
      expect(app.isolateLocalState(2), isEmpty);
      expect(built, 1);
    },
  );

  test('array, when it is the memory store, is built as that store', () async {
    var built = 0;
    final app = await booted(
      const {'CACHE_STORE': 'memory', 'CACHE_LIMITER': 'array'},
      configure: (builder) => builder.withCacheStore('memory', (c) {
        built++;
        throw StateError('down');
      }),
    );
    expect(app.isolateLocalState(2), isEmpty);
    expect(built, 1);
  });
}
