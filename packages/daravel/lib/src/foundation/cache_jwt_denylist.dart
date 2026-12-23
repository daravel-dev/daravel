part of 'application.dart';

/// Revoked JWT ids in a [CacheStore], so a logout holds on every worker
/// isolate (a coordinator store) or every machine (`database`, Redis).
///
/// The default denylist of `auth.jwt(...)`: the default cache store
/// (`CACHE_STORE`), or, for `process` and any store that each isolate keeps,
/// the coordinator's `jwtDenylist` store: a token revoked on one isolate
/// must be refused on all of them, and the ids must not share an LRU with
/// application keys that could evict them (#169). A store that fails makes
/// the guard fail, never admit: [contains] reads strictly
/// ([StrictReadCacheStore]) and answers a store it cannot read with a
/// [ServiceUnavailableHttpException]. An entry that is damaged
/// ([DamagedCacheEntryException]), a file or the value of a database row
/// ([DatabaseStore.hasAny]), is a revocation all the same, since only
/// [add] writes one. A `file` store writes a revocation to the disk before
/// [add] returns ([FileStore.putDurably]), so that a power failure seldom
/// takes it back.
///
/// The id of a token without `exp` is stored with `forever`. The database
/// store keeps an id to 2038-01-18 at most, near the end of its column.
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

  /// The key of [jti] in the `cache` table: its hash, which fits the column
  /// whatever the id is.
  String _hashKey(String jti) =>
      '${prefix}sha256:${sha256.convert(utf8.encode(jti))}';

  /// Revokes [jti] in [store], for good without [ttl]: under its hash, and
  /// under the id itself as well, where the servers of 1.31 and before look
  /// that run beside this one during a deployment. Those rows, and the
  /// question for them in [contains], can go once 1.31 is no longer upgraded
  /// from.
  Future<void> _addRow(DatabaseStore store, String jti, Duration? ttl) async {
    await store.putAtLeast(_hashKey(jti), true, ttl: ttl);
    final plain = '$prefix$jti';
    // One that the database refuses, or would cut, was never there.
    if (store.canHold(plain)) {
      await store.putAtLeast(plain, true, ttl: ttl);
    }
  }

  /// Revokes [jti]; a [ServiceUnavailableHttpException] when the store does
  /// not take it. The token may still be good then, so a logout must not
  /// answer as if it were done: the client tries again.
  @override
  Future<void> add(String jti, DateTime expiresAt) async {
    final store = this.store;
    final now = Clock.now().toUtc();
    // A token without `exp`.
    var forever = expiresAt.year >= 9999;
    var left = expiresAt.difference(now);
    if (store is DatabaseStore &&
        expiresAt.isAfter(_databaseEnd) &&
        now.isBefore(_databaseEnd)) {
      // Later than `forever`, which is ten years there.
      forever = false;
      left = _databaseEnd.difference(now);
    }
    if (!forever && left <= Duration.zero) {
      return;
    }
    final key = '$prefix$jti';
    await ServiceUnavailableHttpException.guard(
      () => switch (store) {
        DatabaseStore() => _addRow(store, jti, forever ? null : left),
        FileStore() => store.putDurably(key, true, ttl: forever ? null : left),
        ProcessStore() => store.putHoweverLate(
          key,
          true,
          ttl: forever ? null : left,
        ),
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
    // One wait: every request with a token asks.
    try {
      if (store is DatabaseStore) {
        return await store.hasAny([_hashKey(jti), key]);
      }
      final revoked = await switch (store) {
        StrictReadCacheStore() => store.getStrict(key),
        _ => store.get(key),
      };
      return revoked != null;
    } on ServiceUnavailableHttpException {
      rethrow;
    } on Exception catch (error, stack) {
      // A store around it (tags) may keep entries of its own there, which
      // say nothing about this token.
      if (error is DamagedCacheEntryException && store is FileStore) {
        return true;
      }
      Error.throwWithStackTrace(
        ServiceUnavailableHttpException('Service Unavailable', error),
        stack,
      );
    }
  }
}
