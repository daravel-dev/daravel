import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

void main() {
  ApplicationBuilder builder([Map<String, String> env = const {}]) =>
      Application.configure(
            basePath: Directory.systemTemp.createTempSync('daravel_cl_').path,
          )
          .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:', ...env})
          .withLogLevel(LogLevel.critical);

  Matcher refuses(String name, int bad) => throwsA(
    isA<ConfigException>().having(
      (e) => e.message,
      'message',
      allOf(contains(name), contains('got $bad')),
    ),
  );

  for (final (name, bad, config) in [
    // With 0 a revoked token was accepted again at once.
    (
      'JWT_DENYLIST_MAX_ENTRIES',
      0,
      const CacheConfig(jwtDenylistMaxEntries: 0),
    ),
    (
      'JWT_DENYLIST_MAX_ENTRIES',
      -1,
      const CacheConfig(jwtDenylistMaxEntries: -1),
    ),
    // Every write failed.
    ('CACHE_MAX_ENTRIES', -1, const CacheConfig(maxEntries: -1)),
    ('CACHE_PROCESS_MAX_ENTRIES', -1, const CacheConfig(processMaxEntries: -1)),
  ]) {
    test('$name=$bad stops the start by name', () async {
      final app = builder({name: '$bad'}).create();
      addTearDown(app.shutdown);
      await expectLater(app.boot(), refuses(name, bad));
    });

    test('and so does the $bad of a CacheConfig written in Dart', () async {
      final app = builder().withConfig<CacheConfig>((_) => config).create();
      addTearDown(app.shutdown);
      await expectLater(app.boot(), refuses(name, bad));
    });
  }

  test('a cache of 0 entries keeps nothing, as before', () async {
    final app = builder(const {
      'CACHE_MAX_ENTRIES': '0',
      'CACHE_PROCESS_MAX_ENTRIES': '0',
    }).create();
    addTearDown(app.shutdown);
    await app.boot();
    await app.run(() async {
      for (final store in ['memory', 'process']) {
        await Cache.store(store).put('a', 1);
        expect(await Cache.store(store).get<int>('a'), isNull, reason: store);
      }
    });
  });
}
