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
/// [ServiceUnavailableHttpException]. An entry that is damaged
/// ([DamagedCacheEntryException]) is a revocation all the same, since only
/// [add] writes one. A `file` store writes a revocation to the disk before
/// [add] returns ([FileStore.putDurably]), so that a power failure seldom
/// takes it back.
///
/// The id of a token without `exp` is stored with `forever`, which is ten
/// years in the database store, as in Laravel, and to 2038 at most.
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

  /// The cache store holding them.
  CacheStore get store => _resolved ??= _store();

  /// Revokes [jti]; a [ServiceUnavailableHttpException] when the store does
  /// not take it. The token may still be good then, so a logout must not
  /// answer as if it were done: the client tries again.
  @override
  Future<void> add(String jti, DateTime expiresAt) async {
    // A token without `exp`: a time to live that long overflows the
    // `expiration` column of the database store.
    final forever = expiresAt.year >= 9999;
    final left = expiresAt.difference(Clock.now().toUtc());
    if (!forever && left <= Duration.zero) {
      return;
    }
    final key = '$prefix$jti';
    final store = this.store;
    await ServiceUnavailableHttpException.guard(
      () => switch (store) {
        FileStore() => store.putDurably(key, true, ttl: forever ? null : left),
        _ when forever => store.forever(key, true),
        _ => store.put(key, true, ttl: left),
      },
    );
  }

  /// Whether [jti] is revoked; a [ServiceUnavailableHttpException] when the
  /// store cannot tell. Not "no" (a revoked token would be admitted), and
  /// not a 401: clients throw their token away on one, and every user would
  /// be logged out by a short outage.
  @override
  Future<bool> contains(String jti) async {
    final key = '$prefix$jti';
    final store = this.store;
    return ServiceUnavailableHttpException.guard(() async {
      try {
        final revoked = store is StrictReadCacheStore
            ? await store.getStrict(key)
            : await store.get(key);
        return revoked != null;
      } on DamagedCacheEntryException {
        // A store around it (tags) may keep entries of its own there, which
        // say nothing about this token.
        if (store is! FileStore) {
          rethrow;
        }
        return true;
      }
    });
  }
}
