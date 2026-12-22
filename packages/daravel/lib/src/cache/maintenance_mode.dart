import 'dart:convert';

import '../foundation/maintenance_mode.dart';
import '../foundation/php_serialize.dart';
import 'cache.dart';

/// Maintenance mode in a cache store that several machines share
/// (`APP_MAINTENANCE_DRIVER=cache`, the store in `APP_MAINTENANCE_STORE`):
/// Laravel's `CacheBasedMaintenanceMode`.
///
/// The payload is stored without expiry under [key], Laravel's
/// `illuminate:foundation:down` by default, after the store's prefix
/// (`CACHE_PREFIX`), where Laravel's stores put their own prefix: a Laravel
/// application whose `cache.prefix` is the same, on a store both can read
/// (Redis with `REDIS_SERIALIZER=php`), sees one maintenance state.
///
/// The store is read strictly ([CacheRepository.getIntact]): one that
/// cannot be read is an error, on which the middleware keeps the state it
/// has. Read as a missing payload it would say "up", and an outage would
/// open a site that is down. The payload Laravel wrote to a shared `cache`
/// table (its `serialize()` text) is read too, under this key only. One
/// that is there and cannot be read means down, without options, as one
/// that is no map does: only `down` writes one.
final class CacheBasedMaintenanceMode implements MaintenanceModeDriver {
  /// Maintenance mode under [key] in [store].
  CacheBasedMaintenanceMode(this.store, {this.key = laravelKey});

  /// The key Laravel's `MaintenanceModeManager` uses.
  static const String laravelKey = 'illuminate:foundation:down';

  /// The store the payload is kept in.
  final CacheRepository store;

  /// The key of the payload, before the store's prefix.
  final String key;

  @override
  Future<bool> active() async => await _payload() != null;

  Future<Object?> _payload() async {
    try {
      return await store.getIntact(key, foreign: _laravel);
    } on DamagedCacheEntryException {
      return '';
    }
  }

  /// The payload in the text of a row of Laravel's `DatabaseStore`, which is
  /// base64 when the `serialize()` text holds a NUL; null when it is none.
  static Map<String, Object?>? _laravel(String text) {
    try {
      final value = phpUnserialize(
        text.contains(RegExp('[:;]')) ? text : utf8.decode(base64.decode(text)),
      );
      return value is Map<String, Object?> ? value : null;
    } on FormatException {
      return null;
    }
  }

  @override
  Future<Map<String, Object?>?> read() async => switch (await _payload()) {
    null => null,
    final Map<Object?, Object?> map => <String, Object?>{
      for (final MapEntry(:key, :value) in map.entries) '$key': value,
    },
    final String text => _decode(text),
    _ => <String, Object?>{},
  };

  /// Laravel's down file, stored as text.
  static Map<String, Object?> _decode(String text) {
    try {
      final decoded = jsonDecode(text);
      return decoded is Map<String, Object?> ? decoded : <String, Object?>{};
    } on FormatException {
      return <String, Object?>{};
    }
  }

  @override
  Future<void> activate(Map<String, Object?> payload) =>
      store.forever(key, payload);

  @override
  Future<bool> deactivate() async {
    if (!await active()) {
      return false;
    }
    await store.forget(key);
    return true;
  }
}
