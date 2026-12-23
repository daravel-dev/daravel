@Tags(['integration'])
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

int get _seconds => DateTime.now().millisecondsSinceEpoch ~/ 1000;

/// A way to the Redis server that runs a function once, when the server has
/// answered a `SET ... NX` and before the next command goes to it.
final class _Proxy {
  _Proxy._(this._server);
  final ServerSocket _server;
  bool ran = false;
  int get port => _server.port;

  static Future<_Proxy> start(Uri to, Future<void> Function() between) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final proxy = _Proxy._(server);
    server.listen((client) async {
      final redis = await Socket.connect(to.host, to.port);
      redis.listen(client.add, onDone: client.destroy);
      var set = false;
      await for (final bytes in client) {
        if (set && !proxy.ran) {
          proxy.ran = true;
          await between();
        }
        redis.add(bytes);
        final text = latin1.decode(bytes);
        set = text.contains('\r\nSET\r\n') && text.contains('\r\nNX\r\n');
      }
      redis.destroy();
    });
    return proxy;
  }

  Future<void> close() => _server.close();
}

/// Tagged entries in Laravel 12's layout, on one server
/// (`DARAVEL_TEST_REDIS`) and a cluster (`DARAVEL_TEST_REDIS_CLUSTER`).
void main() {
  for (final (name, variable) in [
    ('server', 'DARAVEL_TEST_REDIS'),
    ('cluster', 'DARAVEL_TEST_REDIS_CLUSTER'),
  ]) {
    final url = Platform.environment[variable];
    if (url == null || url.isEmpty) {
      test('tags on a $name (skipped: $variable not set)', () {}, skip: true);
      continue;
    }
    group('tags on a $name', () {
      late String prefix;
      late RedisClient client;
      late CacheRepository cache;

      setUp(() {
        prefix = 'test_${Random().nextInt(1 << 32)}_';
        client = RedisClient(RedisConnectionConfig.fromUrl(url));
        cache = CacheRepository(
          RedisStore(client, prefix: prefix, flushPrefix: 'c_'),
          prefix: 'c_',
        );
      });
      tearDown(() async {
        Clock.restore();
        final keys = await client.scan(match: '$prefix*').toList();
        if (keys.isNotEmpty) {
          await client.del(keys);
        }
        await client.close();
      });

      String namespace(List<String> tags) => sha1
          .convert(utf8.encode(tags.map((t) => 'tag:$t:entries').join('|')))
          .toString();

      test('replace writes only what is there, a null too', () async {
        final tagged = cache.tags(['people']);
        final list = '${prefix}c_tag:people:entries';
        expect(await tagged.replace('John', 'x'), isFalse);
        expect(await client.command(['ZCARD', list]), 0);
        await tagged.put('John', null, ttl: const Duration(minutes: 1));
        expect(await tagged.replace('John', 'x'), isTrue);
        // Kept for good now, so on the list for good too.
        final entry = '${namespace(['people'])}:John';
        expect(await client.command(['ZSCORE', list, entry]), '-1');
        expect(await tagged.get<String>('John'), 'x');
        await tagged.flush();
        expect(await tagged.replace('John', 'y'), isFalse);
        expect(await tagged.get<String>('John'), isNull);
      });

      test("keys and tag lists are Laravel's", () async {
        Clock.freeze();
        final now = Clock.now().toUtc().millisecondsSinceEpoch ~/ 1000;
        final tagged = cache.tags(['people', 'artists']);
        await tagged.put('John', 'x', ttl: const Duration(minutes: 1));
        await tagged.forever('Anne', 'y');
        final ns = namespace(['people', 'artists']);
        expect(await client.get('${prefix}c_$ns:John'), '"x"');
        for (final tag in ['people', 'artists']) {
          final list = await client.command([
            'ZRANGE',
            '${prefix}c_tag:$tag:entries',
            0,
            -1,
            'WITHSCORES',
          ]);
          expect(list, ['$ns:Anne', '-1', '$ns:John', '${now + 60}']);
        }
        expect(await tagged.get<String>('John'), 'x');
        expect(
          await cache.tags(['artists', 'people']).get<String>('John'),
          isNull,
        );
      });

      test('a flush deletes what the tag lists hold', () async {
        await cache.put('plain', 1);
        await cache.tags(['people', 'artists']).put('John', 1);
        await cache.tags(['artists']).put('Anne', 2);
        await cache.tags(['people']).increment('visits');
        await cache.tags(['people']).flush();
        expect(
          await cache.tags(['people', 'artists']).get<int>('John'),
          isNull,
        );
        expect(await cache.tags(['people']).get<int>('visits'), isNull);
        expect(await cache.tags(['artists']).get<int>('Anne'), 2);
        expect(await cache.get<int>('plain'), 1);
        expect(
          await client.command(['EXISTS', '${prefix}c_tag:people:entries']),
          0,
        );
      });

      test('add lists the key it writes, and no other', () async {
        Clock.freeze();
        final now = Clock.now().toUtc().millisecondsSinceEpoch ~/ 1000;
        final tagged = cache.tags(['people']);
        final list = '${prefix}c_tag:people:entries';
        Future<Object?> score(String key) => client.command([
          'ZSCORE',
          list,
          '${namespace(['people'])}:$key',
        ]);
        expect(await tagged.add('John', 'x'), isTrue);
        expect(await score('John'), '-1');
        const minute = Duration(minutes: 1);
        expect(await tagged.add('Anne', 'x', ttl: minute), isTrue);
        expect(await score('Anne'), '${now + 60}');
        // Neither is written, so neither expires sooner, or never.
        const second = Duration(seconds: 1);
        expect(await tagged.add('John', 'y', ttl: second), isFalse);
        expect(await score('John'), '-1');
        expect(await tagged.add('Anne', 'y'), isFalse);
        expect(await score('Anne'), '${now + 60}');
        // Listed since a value that has expired: the new one counts.
        await tagged.forget('Anne');
        expect(await tagged.add('Anne', 'z'), isTrue);
        expect(await score('Anne'), '-1');
        await tagged.flush();
        expect(await tagged.get<String>('John'), isNull);
        expect(await tagged.get<String>('Anne'), isNull);
      });

      test('an add with a ttl does not shorten what is written beside it, so '
          'a flush finds that', () async {
        final tagged = cache.tags(['people']);
        final list = '${prefix}c_tag:people:entries';
        for (final (key, ttl, score) in <(String, Duration?, Matcher)>[
          ('kept', null, equals('-1')),
          (
            'longer',
            const Duration(hours: 1),
            predicate((s) => int.parse('$s') > _seconds + 1800),
          ),
        ]) {
          final proxy = await _Proxy.start(
            Uri.parse(url),
            () => tagged.put(key, 'theirs', ttl: ttl),
          );
          final late_ = RedisClient(
            RedisConnectionConfig.fromUrl('redis://127.0.0.1:${proxy.port}'),
          );
          final adding = CacheRepository(
            RedisStore(late_, prefix: prefix, flushPrefix: 'c_'),
            prefix: 'c_',
          ).tags(['people']);
          expect(
            await adding.add(key, 'ours', ttl: const Duration(minutes: 1)),
            isTrue,
          );
          expect(proxy.ran, isTrue);
          await late_.close();
          await proxy.close();
          expect(await tagged.get<String>(key), 'theirs');
          final entry = '${namespace(['people'])}:$key';
          expect(await client.command(['ZSCORE', list, entry]), score);
        }
        Clock.freeze();
        Clock.travel(const Duration(minutes: 2));
        await (tagged.store as TaggedCacheStore).flushStale();
        await tagged.flush();
        expect(await tagged.get<String>('kept'), isNull);
        expect(await tagged.get<String>('longer'), isNull);
      }, skip: name == 'cluster' ? 'the proxy is of one server' : null);

      test('the lists of a Laravel 10 prefix are pruned too', () async {
        final old = RedisStore(
          client,
          prefix: prefix,
          flushPrefix: 'c_',
          laravelCompat: 10,
        );
        await CacheRepository(old, prefix: 'c_').tags(['news']).forever('a', 1);
        expect(
          await client.command(['ZCARD', '${prefix}c_:tag:news:entries']),
          1,
        );
        expect(await old.flushStaleTags(), 1);
      });

      test('stale entries leave the lists', () async {
        Clock.freeze();
        final tagged = cache.tags(['news']);
        await tagged.put('old', 1, ttl: const Duration(seconds: 10));
        await tagged.forever('kept', 2);
        Clock.travel(const Duration(seconds: 11));
        await (tagged.store as TaggedCacheStore).flushStale();
        final list = '${prefix}c_tag:news:entries';
        expect(await client.command(['ZRANGE', list, 0, -1]), [
          '${namespace(['news'])}:kept',
        ]);
        await tagged.put('older', 1, ttl: const Duration(seconds: 1));
        Clock.travel(const Duration(seconds: 2));
        expect(
          await (cache.store as RedisStore).flushStaleTags(),
          greaterThanOrEqualTo(1),
        );
        expect(await client.command(['ZCARD', list]), 1);
      });
    });
  }
}
