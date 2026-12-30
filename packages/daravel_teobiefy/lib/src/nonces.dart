import 'dart:io';

import 'package:daravel/daravel.dart';

/// The coordinator service that remembers nonces when the cache is in memory.
const String _service = 'teobiefyNonces';

/// How many it holds; the oldest go first.
const int _most = 100000;

/// The nonces that were used, which tell a body that is sent again from a new
/// one. In memory they have a store of their own on the coordinator, as the
/// revoked JWT ids have: in the cache, what the application keeps there would
/// push them out.
extension TeobiefyNonces on ApplicationBuilder {
  /// Registers that store. A second registration takes the place of the first.
  ApplicationBuilder withTeobiefyNonces() => withCoordinatorService(() {
    var warned = false;
    return ProcessCacheService(
      MemoryStore(
        maxEntries: _most,
        onLiveEviction: (_) {
          if (!warned) {
            warned = true;
            _warn(
              'Teobiefy: more than $_most nonces were used within the time '
              'they are remembered for, so the oldest was dropped and its '
              'body would be accepted again. Use a database or Redis cache '
              'store (CACHE_STORE).',
            );
          }
        },
      ),
      _service,
    );
  });

  static void _warn(String message) {
    try {
      Log.warning(message);
    } on Object {
      // The coordinator may run where no application is.
      stderr.writeln(message);
    }
  }
}

/// Where the application of [container] remembers nonces: its default cache
/// store when every worker reads that, else the store of their own.
CacheRepository teobiefyNonces(Container container) {
  final cache = container.make<CacheManager>();
  final store = cache.store();
  if (store.store is! ProcessStore && store.store.scope != StateScope.isolate) {
    return store;
  }
  final channel = container.make<CoordinatorChannel>();
  final registered = switch (channel) {
    // A coordinator of the application's own may lack the service.
    LocalCoordinatorChannel(:final coordinator) =>
      coordinator.service(_service) != null,
    _ => true,
  };
  return registered
      ? CacheRepository(ProcessStore(channel, service: _service))
      : cache.store('process');
}
