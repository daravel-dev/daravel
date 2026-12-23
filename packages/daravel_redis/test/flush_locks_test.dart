import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// `flush` keeps the locks and `flushLocks` releases them, whether the locks
/// have a database of their own or share the cache's: on `TestRedis`, and on
/// a server (`DARAVEL_TEST_REDIS`) and a cluster
/// (`DARAVEL_TEST_REDIS_CLUSTER`) when they are named.
void main() {
  const ttl = Duration(seconds: 30);

  /// Owners that read like a value of the cache too.
  const owners = [
    'abcdefghij012345',
    '0x1f',
    '12ab',
    'user:7',
    'owner:7',
    '42',
    '-1.5e3',
    '"quoted"',
    '{"id":1}',
    '[1]',
    'true',
    'null',
    'N;',
    's:1:"a";',
    'i:5;',
    'C:3:"Box":4:{i:5;}',
    '.5',
    '+5',
    ' 5',
    '-.5e3 ',
    '',
  ];

  RedisClient connect(RedisConnectionConfig config) {
    final client = RedisClient(config);
    addTearDown(client.close);
    return client;
  }

  String fresh() => 'flush_locks_${Random().nextInt(1 << 32)}_';

  Future<void> fill(RedisStore store) async {
    await store.putMany({
      'c:int': 1,
      'c:double': 1.5,
      'c:large': 1e30,
      'c:text': 'text',
      'c:map': {'a': 1},
      'c:list': [1],
      'c:true': true,
      'c:null': null,
      'c:long': 'x' * 5000,
      for (var i = 0; i < 900; i++) 'c:many:$i': i,
    });
  }

  void sharesOneDatabase(Future<RedisConnectionConfig> Function() server) {
    test('flush removes the values and keeps the locks', () async {
      final config = await server();
      final prefix = fresh();
      for (final serializer in RedisSerializer.values) {
        // Two connections to one database, as `cache` and `default` are in
        // a cluster.
        final store = RedisStore(
          connect(config),
          lockClient: connect(config),
          prefix: prefix,
          flushPrefix: 'c:',
          serializer: serializer,
        );
        await fill(store);
        await store.hitWindow('c:window', 5, ttl);
        for (final (i, owner) in owners.indexed) {
          expect(await store.acquireLock('c:lock$i', owner, ttl), isTrue);
        }
        await store.flush();
        for (final key in ['int', 'double', 'large', 'text', 'map', 'list']) {
          expect(await store.get('c:$key'), isNull, reason: key);
        }
        for (final key in ['c:true', 'c:null', 'c:long', 'c:many:899']) {
          expect(await store.client.get('$prefix$key'), isNull, reason: key);
        }
        expect(await store.currentWindow('c:window'), isNull);
        for (final (i, owner) in owners.indexed) {
          expect(await store.lockOwner('c:lock$i'), owner, reason: owner);
          expect(
            await store.acquireLock('c:lock$i', 'second', ttl),
            isFalse,
            reason: owner,
          );
          expect(await store.refreshLock('c:lock$i', owner, ttl), isTrue);
          expect(await store.releaseLock('c:lock$i', 'second'), isFalse);
          expect(await store.releaseLock('c:lock$i', owner), isTrue);
        }
      }
    });

    test('flushLocks releases the locks and keeps the values', () async {
      final store = RedisStore(
        connect(await server()),
        prefix: fresh(),
        flushPrefix: 'c:',
      );
      await store.put('c:value', 'kept');
      await store.put('c:count', 3);
      for (final (i, owner) in owners.indexed) {
        await store.acquireLock('c:lock$i', owner, ttl);
      }
      await store.acquireLock('other:lock', 'a', ttl);
      await CacheRepository(store).flushLocks();
      for (final (i, owner) in owners.indexed) {
        expect(await store.lockOwner('c:lock$i'), isNull, reason: owner);
      }
      expect(await store.lockOwner('other:lock'), 'a');
      expect(await store.get('c:value'), 'kept');
      expect(await store.get('c:count'), 3);
      await store.flush();
      await store.releaseLock('other:lock', 'a');
    });

    test('a lock stored under its plain owner is still its own', () async {
      final store = RedisStore(connect(await server()), prefix: fresh());
      await store.client.set('${store.prefix}lock', '42', ttl: ttl);
      expect(await store.lockOwner('lock'), '42');
      expect(await store.refreshLock('lock', '7', ttl), isFalse);
      expect(await store.refreshLock('lock', '42', ttl), isTrue);
      expect(await store.releaseLock('lock', '7'), isFalse);
      expect(await store.releaseLock('lock', '42'), isTrue);
      // Each of these is an owner of its own.
      expect(await store.acquireLock('lock', '42', ttl), isTrue);
      expect(await store.releaseLock('lock', 'owner:42'), isFalse);
      expect(await store.releaseLock('lock', '42'), isTrue);
      expect(await store.acquireLock('lock', 'owner:42', ttl), isTrue);
      expect(await store.releaseLock('lock', '42'), isFalse);
      expect(await store.releaseLock('lock', 'owner:42'), isTrue);
    });
  }

  group('one database, TestRedis', () {
    sharesOneDatabase(() async {
      final redis = await TestRedis.start();
      return RedisConnectionConfig.fromUrl(redis.url);
    });
  });

  for (final (name, variable) in [
    ('a server', 'DARAVEL_TEST_REDIS'),
    ('a cluster', 'DARAVEL_TEST_REDIS_CLUSTER'),
  ]) {
    final url = Platform.environment[variable] ?? '';
    group(
      'one database, $name',
      () => sharesOneDatabase(() async => RedisConnectionConfig.fromUrl(url)),
      skip: url.isEmpty ? '$variable not set' : false,
      tags: 'integration',
    );
  }

  final url = Platform.environment['DARAVEL_TEST_REDIS'] ?? '';
  test(
    'locks in a database of their own',
    () async {
      final config = RedisConnectionConfig.fromUrl(url);
      final store = RedisStore(
        connect(config),
        lockClient: connect(
          config.copyWith(database: config.database == 0 ? 1 : 0),
        ),
        prefix: fresh(),
        flushPrefix: 'c:',
      );
      await store.put('c:value', 'v');
      for (final (i, owner) in owners.indexed) {
        await store.acquireLock('c:lock$i', owner, ttl);
        // As Laravel writes it: both see one lock.
        expect(await store.lockClient.get('${store.prefix}c:lock$i'), owner);
      }
      // SESSION_DRIVER=redis keeps sessions there, under the same prefix.
      const session = 's:6:"a:0:{}";';
      await store.lockClient.set('${store.prefix}c:session', session, ttl: ttl);
      await store.flush();
      expect(await store.get('c:value'), isNull);
      expect(await store.lockOwner('c:lock0'), owners.first);
      await store.put('c:value', 'v');
      final tiered = TieredStore(
        RedisStore(store.client, prefix: '${store.prefix}tiered:'),
        shared: store,
      );
      await CacheRepository(tiered).flushLocks();
      for (final (i, owner) in owners.indexed) {
        if (!owner.contains(';')) {
          expect(await store.lockOwner('c:lock$i'), isNull, reason: owner);
        }
      }
      expect(await store.get('c:value'), 'v');
      expect(await store.lockClient.get('${store.prefix}c:session'), session);
      await store.flush();
    },
    skip: url.isEmpty ? 'DARAVEL_TEST_REDIS not set' : false,
    tags: 'integration',
  );
}
