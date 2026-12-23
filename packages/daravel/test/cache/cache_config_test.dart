import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

void main() {
  test('CACHE_PROCESS_MAX_ENTRIES bounds the process store', () {
    final defaults = CacheConfig.fromEnv(Env.fromMap(const {}));
    expect(defaults.processMaxEntries, 10000);
    expect(
      (defaults.toMap()['stores']! as Map)['process'],
      containsPair('max_entries', 10000),
    );
    final raised = CacheConfig.fromEnv(
      Env.fromMap(const {'CACHE_PROCESS_MAX_ENTRIES': '250000'}),
    );
    expect(raised.processMaxEntries, 250000);
    final coordinator = createStandardCoordinator(
      processCacheMaxEntries: raised.processMaxEntries,
    );
    final service =
        coordinator.service(ProcessCacheService.serviceName)!
            as ProcessCacheService;
    expect(service.store.maxEntries, 250000);
  });

  test('CACHE_STORE unset is the process store', () {
    expect(CacheConfig.fromEnv(Env.fromMap(const {})).defaultStore, 'process');
    expect(const CacheConfig().defaultStore, 'process');
    expect(
      CacheConfig.fromEnv(Env.fromMap(const {'CACHE_STORE': 'memory'}))
          .defaultStore,
      'memory',
    );
  });

  group('the array store (Laravel), daravel-feedback 021', () {
    test('CACHE_STORE=array reads as memory', () {
      final config = CacheConfig.fromEnv(
        Env.fromMap(const {'CACHE_STORE': 'array'}),
      );
      expect(config.defaultStore, 'memory');
    });

    test('Cache.store(array) is the memory store', () async {
      final manager = CacheManager(
        config: const CacheConfig(defaultStore: CacheManager.arrayStore),
        prefix: 'p_',
      )..extend('memory', MemoryStore.new);
      final array = manager.store(CacheManager.arrayStore);
      expect(array, same(manager.store('memory')));
      expect(manager.store(), same(array));
      await array.put('k', 'v');
      expect(await manager.store('memory').get<String>('k'), 'v');
    });

    test('extend replaces a store that was built already', () {
      final manager = CacheManager(
        config: const CacheConfig(defaultStore: 'mine'),
        prefix: '',
      )..extend('mine', MemoryStore.new);
      expect(manager.store().store, isNot(isA<_Own>()));
      manager.extend('mine', _Own.new);
      expect(manager.store().store, isA<_Own>());
    });

    test('a store registered as array is kept', () {
      final own = MemoryStore();
      final manager = CacheManager(config: const CacheConfig(), prefix: 'p_')
        ..extend('memory', MemoryStore.new)
        ..extend(CacheManager.arrayStore, () => own);
      expect(
        manager.store(CacheManager.arrayStore),
        isNot(same(manager.store('memory'))),
      );
    });
  });
}

final class _Own implements CacheStore {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
