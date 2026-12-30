import 'dart:convert';
import 'dart:math';

import 'package:daravel/daravel.dart';

import 'crypto.dart';

/// The answer of a handshake: what the client keeps.
typedef TeobiefyHandshake = ({
  String sessionId,
  String serverPublicKey,
  int expiresIn,
});

/// Session keys of the v1 protocol (the Laravel API's `SessionKeyService`):
/// a handshake derives a pair per client with X25519 (`crypto_kx`) and
/// keeps it in the cache under a random 64-hex session id, for [ttl] after
/// its last use and [maxAge] at most. The id is not a credential: it only
/// names the key pair.
final class TeobiefySessions {
  /// Client sessions in [cache], and the nonces they used in [nonces].
  TeobiefySessions(
    this.cache, {
    this.ttl = const Duration(seconds: 1800),
    this.prefix = 'libsodium:session-key:',
    CacheRepository? nonces,
  }) : nonces = nonces ?? cache;

  /// The header that carries the session id.
  static const String header = 'X-Session-Id';

  static final RegExp _id = RegExp(r'^[a-f0-9]{64}$');
  static final Random _random = Random.secure();

  /// The cache holding the sessions.
  final CacheRepository cache;

  /// The cache that remembers which nonces were used: [cache] unless another
  /// one was given.
  final CacheRepository nonces;

  /// Sliding: each use keeps the session for this long again.
  final Duration ttl;

  /// How long a session lives however much it is used: its nonces are
  /// remembered for as long. The client then gets the `409` of a session that
  /// is not known, and shakes hands again.
  Duration get maxAge => ttl * 4;

  /// The key prefix.
  final String prefix;

  /// The server's half of a handshake with [clientPublicKey] (base64 of 32
  /// bytes). [ArgumentError] when the key is not one.
  Future<TeobiefyHandshake> establish(String clientPublicKey) async {
    final client = TeobiefyCrypto.strictBase64(clientPublicKey);
    if (client == null || client.length != 32) {
      throw ArgumentError('Client public key tidak valid.');
    }
    final server = await TeobiefyCrypto.newKeyPair();
    final keys = await TeobiefyCrypto.serverSessionKeys(server, client);
    final sessionId = [for (var i = 0; i < 32; i++) _random.nextInt(256)]
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    final now = Clock.now().millisecondsSinceEpoch;
    await ServiceUnavailableHttpException.guard(() async {
      if (cache.store.scope == StateScope.cluster) {
        // No other application writes into a store in memory.
        await _begin(sessionId, now);
      }
      // Base64, as the Laravel application stores them.
      await cache.put('$prefix$sessionId', {
        'rx': base64.encode(keys.rx),
        'tx': base64.encode(keys.tx),
        'at': now,
      }, ttl: ttl);
    });
    return (
      sessionId: sessionId,
      serverPublicKey: base64.encode((await server.extractPublicKey()).bytes),
      expiresIn: ttl.inSeconds,
    );
  }

  /// The keys of [sessionId], kept for [ttl] again but not past [maxAge], or
  /// null when it is not one of ours or has expired. An id that is not 64 hex
  /// digits never reaches the cache.
  ///
  /// A cache that cannot be read is a [ServiceUnavailableHttpException], as
  /// from [establish] and [useNonce]: on null the client throws its keys
  /// away and handshakes, which is right for an entry that is damaged: its
  /// keys are lost. One that takes no writes gives the keys all the same,
  /// not kept any longer.
  Future<SessionKeys?> find(String? sessionId) async {
    if (sessionId == null || !_id.hasMatch(sessionId)) {
      return null;
    }
    final stored = await ServiceUnavailableHttpException.guard(() async {
      try {
        return await cache.getStrict<Object>('$prefix$sessionId');
      } on DamagedCacheEntryException {
        return null;
      }
    });
    if (stored is! Map<Object?, Object?>) {
      return null;
    }
    final rx = TeobiefyCrypto.strictBase64(stored['rx']);
    final tx = TeobiefyCrypto.strictBase64(stored['tx']);
    if (rx == null || tx == null || rx.length != 32 || tx.length != 32) {
      return null;
    }
    final now = Clock.now().millisecondsSinceEpoch;
    final at = switch (stored['at']) {
      final int at => at,
      // Written by Laravel or by an earlier version.
      _ => await ServiceUnavailableHttpException.guard(
        () => _begin(sessionId, now),
      ),
    };
    final left = maxAge - Duration(milliseconds: now - at);
    if (left <= Duration.zero) {
      return null;
    }
    try {
      await cache.put('$prefix$sessionId', {
        ...stored,
        'at': at,
      }, ttl: left < ttl ? left : ttl);
    } on CacheUnreachableException {
      // The next request keeps them.
    }
    return (rx: rx, tx: tx);
  }

  /// When the session [id] began: [now], unless that is known already. It is
  /// kept beside the session, whose entry another application may write
  /// without its time, and for a day more than it may live, since that
  /// application may go on with it.
  Future<int> _begin(String id, int now) async {
    final key = '$prefix$id:since';
    if (await nonces.add(key, now, ttl: maxAge + const Duration(days: 1))) {
      return now;
    }
    return switch (await nonces.getStrict<Object>(key)) {
      final int since => since,
      _ => now,
    };
  }

  /// Records that [nonce] was used by [sessionId] (`legacy` for the legacy
  /// key) and tells whether it was the first time. A client seals every
  /// request with a fresh random nonce, so a repeat is a captured body sent
  /// again; it is remembered for [maxAge], after which the session itself is
  /// gone. The protocol carries no timestamp or sequence, so this is the
  /// replay check (the Laravel application has none).
  Future<bool> useNonce(String sessionId, List<int> nonce) =>
      ServiceUnavailableHttpException.guard(
        () => nonces.add(
          '$prefix$sessionId:nonce:${base64.encode(nonce)}',
          1,
          ttl: maxAge,
        ),
      );
}
