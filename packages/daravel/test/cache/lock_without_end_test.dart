import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Laravel's `Cache::lock($name, 0)`, the default there, is held until it is
/// released.
void main() {
  late Directory dir;

  setUp(() => dir = Directory.systemTemp.createTempSync('daravel_lock_end'));
  tearDown(() => dir.deleteSync(recursive: true));

  for (final name in ['process', 'memory', 'file']) {
    test('a lock of no time is held until its release ($name)', () async {
      final app = Application.configure(basePath: dir.path).withEnv({
        'APP_ENV': 'testing',
        'DB_DATABASE': ':memory:',
        'CACHE_STORE': name,
      }).create();
      await app.boot();
      addTearDown(app.shutdown);
      await app.run(() async {
        final first = Cache.lock('import', ttl: Duration.zero);
        expect(await first.acquire(), isTrue);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        final second = Cache.lock('import', ttl: Duration.zero);
        expect(await second.acquire(), isFalse);
        expect(await first.release(), isTrue);
        expect(await second.acquire(), isTrue);
      });
    });
  }

  test('a remember with no time for its lock still keeps nobody out', () async {
    final cache = CacheRepository(MemoryStore());
    final free = await cache.remember('n', null, () async {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      return cache.lock('remember:n').acquire();
    }, lockTimeout: Duration.zero);
    expect(free, isTrue);
  });
}
