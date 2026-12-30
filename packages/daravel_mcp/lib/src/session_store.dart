import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:daravel/daravel.dart';

import 'server.dart';

/// Where the sessions of one server live between Streamable HTTP requests:
/// a cache store, so that every isolate (`process`, the default) or every
/// server (`database`, `redis`) sees them.
///
/// Keys hold a SHA-256 of the session id, never the id itself: reading
/// the store does not hand out sessions. Besides the session, a session
/// keeps the messages its `GET` stream sends (numbered, the last
/// [replay] kept for `Last-Event-ID`), the owner of that stream, and the
/// cancellations of requests running in another isolate.
///
/// A store that fails is a [ServiceUnavailableHttpException] for what a
/// request asks of it: "no such session" (404) has the client give up a
/// session that is still there.
final class McpSessionStore {
  /// The sessions of [server] in [cache], idle for at most [ttl]. They are
  /// read past the near copy a store keeps in each isolate
  /// ([CacheRepository.withoutNearCache], the `process` store with
  /// `CACHE_PROCESS_L1_TTL`): a session ended in another isolate is gone at
  /// once.
  McpSessionStore(
    this.server, {
    required CacheRepository cache,
    required this.ttl,
    this.replay = 100,
  }) : cache = cache.withoutNearCache();

  /// The server whose sessions these are.
  final McpServerDefinition server;

  /// The cache they are kept in, without its near copy.
  final CacheRepository cache;

  /// How long an idle session lives.
  final Duration ttl;

  /// Stream messages kept for a reconnecting client.
  final int replay;

  static final Random _random = Random.secure();

  /// A new session id: 256 random bits, base64url (43 visible ASCII
  /// characters, as the specification requires).
  static String newId() {
    final bytes = List<int>.generate(32, (_) => _random.nextInt(256));
    return base64Url.encode(bytes).replaceAll('=', '');
  }

  /// Whether [id] could be a session id this store issued: refused before
  /// any lookup otherwise.
  static bool plausibleId(String id) =>
      id.length == 43 && RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(id);

  String _key(String id, String suffix) =>
      'mcp.${server.name}.${sha256.convert(utf8.encode(id))}.$suffix';

  /// What [find] read, by the session it gave, or [save] has written of it.
  static final Expando<Map<String, Object?>> _found = Expando();

  /// Saves [session] for [ttl], and the count of its messages and its stream
  /// with it. Of one that [find] gave only what has been
  /// changed since is written, over what other requests have saved
  /// meanwhile; one that has ended meanwhile stays so.
  Future<void> save(McpSession session) async {
    final id = session.id;
    if (id == null) {
      return;
    }
    final key = _key(id, 'session');
    final json = session.toJson();
    final found = _found[session];
    await ServiceUnavailableHttpException.guard(
      () => found == null
          ? cache.put(key, jsonEncode(json), ttl: ttl)
          : cache.lock('$key.save').block(const Duration(seconds: 5), () async {
              final now = _decode(await _read(key));
              if (now == null) {
                return;
              }
              for (final MapEntry(key: name, :value) in json.entries) {
                if (value != found[name]) {
                  now[name] = value;
                }
              }
              await cache.replace(key, jsonEncode(now), ttl: ttl);
              _found[session] = json;
            }, interval: const Duration(milliseconds: 20)),
    );
    session.markSaved();
    await _renew(id, const ['seq', 'stream']);
  }

  /// Another [ttl] for these entries of session [id], or none where the store
  /// takes no writes: the next request renews them.
  Future<void> _renew(String id, List<String> entries) async {
    try {
      await Future.wait([
        for (final entry in entries) cache.touch(_key(id, entry), ttl),
      ]);
    } on CacheUnreachableException {
      // See above.
    }
  }

  /// The JSON of a session in the store, or null when [raw] is none.
  static Map<String, Object?>? _decode(Object? raw) {
    if (raw is! String) {
      return null;
    }
    try {
      final json = jsonDecode(raw);
      return json is Map<String, Object?> && json['protocolVersion'] is String
          ? json
          : null;
    } on FormatException {
      return null;
    }
  }

  /// A damaged entry is lost, so it is a missing one: a client starts a new
  /// session on 404, and on 503 would ask for this one again and again.
  Future<Object?> _read(String key) =>
      ServiceUnavailableHttpException.guard(() async {
        try {
          return await cache.getStrict<Object>(key);
        } on DamagedCacheEntryException {
          return null;
        }
      });

  /// The session [id], renewed for another [ttl] with the count of its
  /// messages and its stream; null when it does not exist or expired. A
  /// store that is read but takes no writes gives it all the same, not
  /// renewed.
  Future<McpSession?> find(String id) async {
    if (!plausibleId(id)) {
      return null;
    }
    final key = _key(id, 'session');
    final json = _decode(await _read(key));
    if (json == null) {
      return null;
    }
    await _renew(id, const ['session', 'seq', 'stream']);
    final session = McpSession.fromJson(id, json);
    _found[session] = json;
    return session;
  }

  /// Ends the session [id]; false when there was none.
  Future<bool> delete(String id) async {
    if (!plausibleId(id)) {
      return false;
    }
    return ServiceUnavailableHttpException.guard(
      () => CancellationToken.unbroken(() async {
        final existed = await cache.forget(_key(id, 'session'));
        await cache.forget(_key(id, 'seq'));
        await cache.forget(_key(id, 'stream'));
        return existed;
      }),
    );
  }

  /// The messages kept for a stream that has not read them, unless [replay]
  /// is more: a session without one must not fill the cache.
  static const int _unread = 1000;

  int get _kept => max(replay, _unread);

  /// Queues [message] for the `GET` stream of session [id] and returns its
  /// event number. The last 1000 are kept, or [replay] when that is more.
  Future<int> push(String id, Map<String, Object?> message) async {
    final seqKey = _key(id, 'seq');
    // A number without its message holds back every message after it.
    return CancellationToken.unbroken(() async {
      final seq = await cache.increment(seqKey);
      await cache.touch(seqKey, ttl);
      await cache.put(_key(id, 'ev.$seq'), jsonEncode(message), ttl: ttl);
      final old = seq - _kept;
      if (old > 0) {
        try {
          await cache.forget(_key(id, 'ev.$old'));
        } on CacheUnreachableException {
          // The message is queued; the old one ends by itself.
        }
      }
      return seq;
    });
  }

  /// The number of the last message queued for session [id] (0 for none).
  Future<int> lastEvent(String id) async {
    final value = await _read(_key(id, 'seq'));
    return switch (value) {
      final int n => n,
      final String text => int.tryParse(text) ?? 0,
      _ => 0,
    };
  }

  /// The messages after event [after] that are still kept, oldest first, as
  /// (number, JSON text). A missing message stops the list (`gap` is its
  /// number): it may be numbered but not stored yet by another isolate, and
  /// comes next time. With [skipGaps] missing messages (expired, evicted)
  /// are skipped instead.
  Future<({List<(int, String)> events, int? gap})> eventsAfter(
    String id,
    int after, {
    bool skipGaps = false,
  }) async {
    final last = await lastEvent(id);
    final events = <(int, String)>[];
    for (var n = max(after, last - _kept) + 1; n <= last; n++) {
      final text = await _read(_key(id, 'ev.$n'));
      if (text is! String) {
        if (skipGaps) {
          continue;
        }
        return (events: events, gap: n);
      }
      events.add((n, text));
    }
    return (events: events, gap: null);
  }

  /// Makes [owner] the session's `GET` stream; an older one sees it and
  /// ends, so a message is never sent on two streams.
  Future<void> claimStream(String id, String owner) =>
      ServiceUnavailableHttpException.guard(
        () => cache.put(_key(id, 'stream'), owner, ttl: ttl),
      );

  /// The stream that owns session [id], or null.
  Future<String?> streamOwner(String id) async {
    final owner = await _read(_key(id, 'stream'));
    return owner is String ? owner : null;
  }

  /// Records that the client cancelled request [requestId], for the isolate
  /// running it. A session has 256 places for them: a client that cancels
  /// what never was must not fill the cache. Of two in one place at once the
  /// later stays, and the other call runs to its end.
  Future<void> flagCancel(String id, Object? requestId, Object? reason) {
    final (key, name) = _cancelPlace(id, requestId);
    final text = reason is String ? reason : 'Cancelled by the client.';
    return cache.put(
      key,
      jsonEncode([name, text.length > 1000 ? text.substring(0, 1000) : text]),
      ttl: const Duration(minutes: 10),
    );
  }

  /// The reason request [requestId] was cancelled from another isolate,
  /// or null. It is given once: it was for that request, not for a later
  /// one of the same id.
  Future<String?> cancelFlag(String id, Object? requestId) async {
    final (key, name) = _cancelPlace(id, requestId);
    final kept = await _read(key);
    if (kept is! String) {
      return null;
    }
    final String reason;
    try {
      if (jsonDecode(kept) case [final String of, final String text]
          when of == name) {
        reason = text;
      } else {
        return null; // Of another request.
      }
    } on FormatException {
      return null; // Of a server of an earlier release.
    }
    try {
      // Another that looked at the same time may have taken it.
      return await cache.forget(key) ? reason : null;
    } on CacheUnreachableException {
      return reason; // The entry ends by itself.
    }
  }

  /// Where the cancellation of [requestId] is kept, and the name it has
  /// there: a hash, for a client may make the id as long as it likes. Not
  /// `cancel.<number>`: a server before 1.36.2 that shares the store takes
  /// that for the request of this number.
  (String, String) _cancelPlace(String id, Object? requestId) {
    final hash = sha256.convert(utf8.encode(jsonEncode(requestId)));
    return (_key(id, 'cancelled.${hash.bytes.first}'), '$hash');
  }
}
