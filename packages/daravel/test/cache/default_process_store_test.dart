import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// The default store, `process`, in an application of one isolate: a
/// console command, a test, a server of one isolate. Its coordinator is
/// the application's own; what the memory store did still works.
void main() {
  late Application app;
  late CacheRepository cache;

  setUp(() async {
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .create();
    await app.boot();
    cache = app.container.make<CacheManager>().store();
  });

  tearDown(() => app.shutdown());

  test('is the process store, on the application\'s own coordinator', () {
    expect(cache.store, isA<ProcessStore>());
    expect(
      app.container.make<CoordinatorChannel>(),
      isA<LocalCoordinatorChannel>(),
    );
  });

  test('a JSON-shaped value read back is a fresh object', () async {
    final settings = jsonDecode('{"theme": "dark", "sizes": [1, 2]}');
    await cache.put('settings', settings);
    final first = await cache.get<Map<String, dynamic>>('settings');
    final second = await cache.get<Map<String, dynamic>>('settings');
    expect(first, settings);
    expect(identical(first, settings), isFalse);
    expect(identical(first, second), isFalse);
  });

  test('a typed value keeps its type: get<T> finds it', () async {
    await cache.put('counts', <String, int>{'a': 1, 'b': 2});
    await cache.put('names', <String>['ada', 'alan']);
    await cache.put('nested', <String, Map<String, List<int>>>{
      'x': {
        'y': [1, 2],
      },
    });
    expect(await cache.get<Map<String, int>>('counts'), {'a': 1, 'b': 2});
    expect(await cache.get<List<String>>('names'), ['ada', 'alan']);
    expect(await cache.get<Map<String, Map<String, List<int>>>>('nested'), {
      'x': {
        'y': [1, 2],
      },
    });
  });

  test('remember computes a typed value once', () async {
    var calls = 0;
    Future<T> once<T>(String key, T value) =>
        cache.remember<T>(key, const Duration(minutes: 1), () {
          calls++;
          return value;
        });
    for (var round = 0; round < 2; round++) {
      expect(await once('counts', <String, int>{'a': 1}), {'a': 1});
      expect(await once('names', <String>['ada']), ['ada']);
      expect(
        await once('nested', <String, Map<String, int>>{
          'x': {'y': 1},
        }),
        {
          'x': {'y': 1},
        },
      );
    }
    expect(calls, 3);
  });

  test('a value JSON cannot encode is kept as the object', () async {
    final when = DateTime.utc(2026, 12, 20);
    await cache.put('when', when);
    expect(await cache.get<DateTime>('when'), when);
  });

  test('increment, touch, pull, forget', () async {
    expect(await cache.increment('hits'), 1);
    expect(await cache.increment('hits', 4), 5);
    expect(await cache.touch('hits', const Duration(minutes: 1)), isTrue);
    expect(await cache.get<int>('hits'), 5);
    expect(await cache.pull<int>('hits'), 5);
    expect(await cache.get<int>('hits'), isNull);
    await cache.put('gone', 'x');
    expect(await cache.forget('gone'), isTrue);
  });

  test('locks are exclusive and released', () async {
    final first = cache.lock('report', owner: 'a');
    final second = cache.lock('report', owner: 'b');
    expect(await first.acquire(), isTrue);
    expect(await second.acquire(), isFalse);
    expect(await first.release(), isTrue);
    expect(await second.acquire(), isTrue);
  });

  test('tags flush what they hold', () async {
    await cache.tags(['people']).put('ada', 'Ada');
    await cache.put('kept', 'yes');
    await cache.tags(['people']).flush();
    expect(await cache.tags(['people']).get<String>('ada'), isNull);
    expect(await cache.get<String>('kept'), 'yes');
  });

  test('remember computes once', () async {
    var calls = 0;
    Future<String> load() async {
      calls++;
      return 'value';
    }

    expect(
      await cache.remember('r', const Duration(minutes: 1), load),
      'value',
    );
    expect(
      await cache.remember('r', const Duration(minutes: 1), load),
      'value',
    );
    expect(calls, 1);
  });
}
