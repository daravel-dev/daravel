part of 'application.dart';

/// Revoked JWT ids in a [CacheStore], so a logout holds on every worker
/// isolate (a coordinator store) or every machine (`database`, Redis).
///
/// The default denylist of `auth.jwt(...)`: the default cache store
/// (`CACHE_STORE`), or, when that one is in memory (`memory`, `process`),
/// the coordinator's `jwtDenylist` store: a token revoked on one isolate
/// must be refused on all of them, and the ids must not share an LRU with
/// application keys that could evict them (#169). A store that fails makes
/// the guard fail, never admit: [contains] reads strictly
/// ([StrictReadCacheStore]) and answers a store it cannot read with a
/// [ServiceUnavailableHttpException].
///
/// It lives in the composition root because it joins the auth and cache
/// modules, which may not import each other.
final class CacheJwtDenylist implements JwtDenylist {
  /// [store] is resolved on first use (the cache is built after auth at
  /// boot).
  CacheJwtDenylist(this._store, {this.prefix = 'jwt_denylist:'});

  final CacheStore Function() _store;

  /// The key prefix of revoked token ids.
  final String prefix;
  CacheStore? _resolved;

  /// As late as the 32 bits of the cache table's `expiration` can say
  /// (2038-01-19, less a day).
  static final DateTime _databaseEnd = DateTime.utc(2038, 1, 18);

  /// The cache store holding them.
  CacheStore get store => _resolved ??= _store();

  @override
  Future<void> add(String jti, DateTime expiresAt) async {
    final now = Clock.now().toUtc();
    var left = expiresAt.difference(now);
    if (store is DatabaseStore &&
        expiresAt.isAfter(_databaseEnd) &&
        now.isBefore(_databaseEnd)) {
      left = _databaseEnd.difference(now);
    }
    if (left > Duration.zero) {
      final store = this.store;
      if (store is FileStore) {
        // On the disk before the logout is answered.
        return store.putRevocation('$prefix$jti', left);
      }
      await store.put('$prefix$jti', true, ttl: left);
    }
  }

  /// Whether [jti] is revoked; a [ServiceUnavailableHttpException] when the
  /// store cannot tell. Not "no" (a revoked token would be admitted), and
  /// not a 401: clients throw their token away on one, and every user would
  /// be logged out by a short outage.
  ///
  /// An entry of the `file` store that is damaged is a revocation, since
  /// only [add] writes one.
  @override
  Future<bool> contains(String jti) async {
    final key = '$prefix$jti';
    final store = this.store;
    try {
      if (store is FileStore) {
        return await store.isRevoked(key);
      }
      final revoked = store is StrictReadCacheStore
          ? await store.getStrict(key)
          : await store.get(key);
      return revoked != null;
    } on Exception catch (error, stack) {
      Error.throwWithStackTrace(
        ServiceUnavailableHttpException('Service Unavailable', error),
        stack,
      );
    }
  }
}
