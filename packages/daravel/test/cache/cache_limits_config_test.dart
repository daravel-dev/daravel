import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

void main() {
  for (final (name, bad) in [
    // With 0 a revoked token was accepted again at once.
    ('JWT_DENYLIST_MAX_ENTRIES', '0'),
    ('JWT_DENYLIST_MAX_ENTRIES', '-1'),
    // Every write failed.
    ('CACHE_MAX_ENTRIES', '-1'),
    ('CACHE_PROCESS_MAX_ENTRIES', '-1'),
  ]) {
    test('$name=$bad is refused by name', () {
      expect(
        () => CacheConfig.fromEnv(Env.fromMap({name: bad})),
        throwsA(
          isA<ConfigException>().having(
            (e) => e.message,
            'message',
            allOf(contains(name), contains('got $bad')),
          ),
        ),
      );
    });
  }

  test('a cache of 0 entries keeps nothing, as before', () {
    final config = CacheConfig.fromEnv(
      Env.fromMap(const {
        'CACHE_MAX_ENTRIES': '0',
        'CACHE_PROCESS_MAX_ENTRIES': '0',
      }),
    );
    expect(config.maxEntries, 0);
    expect(config.processMaxEntries, 0);
  });
}
