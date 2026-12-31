import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A value of the `process` cache whose coordinator is in this isolate, as in
/// a server of one: read without a call, and in all else as with one.
void main() {
  late Coordinator coordinator;
  late CacheRepository cache;
  late DateTime now;

  /// A cache of [service], whose store has room for [entries].
  CacheRepository over(String service, {int entries = 10, Duration? near}) {
    coordinator.register(
      ProcessCacheService(
        MemoryStore(maxEntries: entries, clock: () => now),
        service,
      ),
    );
    return CacheRepository(
      ProcessStore(
        LocalCoordinatorChannel(coordinator),
        service: service,
        l1Ttl: near,
      ),
      prefix: 'app:',
    );
  }

  int handled() => coordinator.stats()['handled']! as int;

  setUp(() {
    now = DateTime.utc(2027);
    coordinator = Coordinator();
    cache = over(ProcessCacheService.serviceName);
  });
  tearDown(() => coordinator.close());

  Never computed() => fail('computed again');

  test('each caller gets a value of its own', () async {
    const ttl = Duration(minutes: 1);
    await cache.put('user', <String, Object?>{
      'roles': <Object?>['a'],
    }, ttl: ttl);
    final one = await cache.get<Map<String, Object?>>('user');
    (one!['roles']! as List<Object?>).add('b');
    one['name'] = 'changed';
    final other = await cache.remember<Map<String, Object?>>(
      'user',
      ttl,
      computed,
    );
    expect(other, {
      'roles': ['a'],
    });
    (other['roles']! as List<Object?>).clear();
    expect(await cache.get<Object>('user'), {
      'roles': ['a'],
    });
  });

  test('a value is there until its time, or until it is forgotten', () async {
    await cache.put('n', 1, ttl: const Duration(seconds: 1));
    now = now.add(const Duration(milliseconds: 999));
    expect(await cache.get<int>('n'), 1);
    now = now.add(const Duration(milliseconds: 1));
    expect(await cache.get<int>('n'), isNull);
    expect(await cache.remember('n', const Duration(seconds: 1), () => 2), 2);
    await cache.forget('n');
    expect(await cache.get<int>('n'), isNull);
    expect(await cache.get<int>('n', 7), 7);
    // Of another type than the one asked for.
    await cache.put('n', 'text');
    expect(await cache.get<int>('n'), isNull);
  });

  test('a value that was read is not the next one to go', () async {
    final small = over('small', entries: 2);
    await small.put('a', 1);
    await small.put('b', 2);
    expect(await small.get<int>('a'), 1);
    await small.put('c', 3);
    expect(await small.get<int>('a'), 1);
    expect(await small.get<int>('b'), isNull);
  });

  test('the coordinator has handled each read', () async {
    await cache.put('n', 1);
    final before = handled();
    await cache.get<int>('n');
    await cache.remember<int>('n', const Duration(minutes: 1), computed);
    expect(handled(), before + 2);
    await cache.get<int>('none');
    expect(handled(), before + 3);
  });

  test('a near copy is read first, and kept', () async {
    final near = over('near', near: const Duration(minutes: 5));
    await near.put('n', 1);
    expect(await near.get<int>('n'), 1);
    final before = handled();
    expect(await near.get<int>('n'), 1);
    expect(handled(), before);
  });

  test('a hit and a miss are counted as such', () async {
    await cache.put('n', 1);
    await cache.get<int>('n');
    await cache.get<int>('none');
    await cache.remember<int>('n', const Duration(minutes: 1), computed);
    expect([cache.stats.hits, cache.stats.misses], [2, 1]);
  });
}
