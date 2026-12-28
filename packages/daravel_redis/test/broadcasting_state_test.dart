@Tags(['integration'])
library;

import 'dart:io';
import 'dart:math';

import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

/// `RedisChannelState` per worker isolate (#153): a re-subscribe is not a
/// new member, and a respawned worker forgets what its previous life left.
/// On one server (`DARAVEL_TEST_REDIS`) and a cluster
/// (`DARAVEL_TEST_REDIS_CLUSTER`).
void main() {
  for (final (name, variable) in [
    ('server', 'DARAVEL_TEST_REDIS'),
    ('cluster', 'DARAVEL_TEST_REDIS_CLUSTER'),
  ]) {
    final url = Platform.environment[variable];
    if (url == null || url.isEmpty) {
      test(
        'Redis channel state on a $name (skipped: $variable not set)',
        () {},
        skip: true,
      );
      continue;
    }
    group('on a $name', () => _suite(url));
  }
}

void _suite(String url) {
  late String prefix;
  late RedisClient client;

  setUp(() {
    prefix = 'bstate_${Random().nextInt(1 << 32)}_';
    client = RedisClient(RedisConnectionConfig.fromUrl(url));
  });

  tearDown(() async {
    final keys = await client.scan(match: '$prefix*').toList();
    if (keys.isNotEmpty) {
      await client.del(keys);
    }
    await client.close();
  });

  RedisChannelState state(String worker) => RedisChannelState(
    client,
    server: 'host:1',
    worker: worker,
    prefix: prefix,
  );

  Future<Map<Object?, Object?>> join(
    RedisChannelState state,
    String socket,
  ) async =>
      (await state.call('join', {
            'channel': 'presence-room',
            'socket': socket,
            'user_id': '7',
            'user_info': {'name': 'Teo'},
          }))!
          as Map;

  Future<Map<Object?, Object?>> info(RedisChannelState state) async =>
      (await state.call('channel', {'channel': 'presence-room'}))! as Map;

  test('subscribing again is not a new member', () async {
    final worker = state('daravel-worker-1');
    await worker.beat();
    expect((await join(worker, '1.1'))['added'], isTrue);
    expect((await join(worker, '1.1'))['added'], isFalse);
    expect((await info(worker))['subscription_count'], 1);
    expect(
      (await worker.call('leave', {
        'channel': 'presence-room',
        'socket': '1.1',
      }))!,
      {'removed': '7'},
    );
  });

  test('counts the connections of one application, each once', () async {
    final here = state('daravel-worker-1');
    final there = state('daravel-worker-2');
    final dead = state('daravel-worker-3');
    for (final worker in [here, there, dead]) {
      await worker.beat();
    }
    Future<void> on(RedisChannelState state, String channel, String socket) =>
        state.call('join', {'channel': channel, 'socket': socket});
    Future<Object?> count([String? app]) =>
        here.call('connections', {'app': ?app});

    expect(await count(''), 0);
    await on(here, 'news', '1.1');
    await on(here, 'private-orders', '1.1');
    await join(here, '1.2');
    await on(there, 'news', '2.1');
    await on(there, '2:news', '2.2');
    await on(there, '2:presence-room', '2.2');
    await on(here, '2:news', '1.3');
    await on(here, '22:news', '1.4');
    await on(dead, 'news', '3.1');
    await on(dead, '2:news', '3.2');
    final beats = await client
        .scan(match: '$prefix*server:*worker-3*')
        .toList();
    expect(await client.del(beats), 1);

    expect(await count(''), 3);
    expect(await count('2'), 2);
    expect(await count('22'), 1);
    expect(await count('3'), 0);
    expect(await count(), 6);
    await here.call('leave', {'channel': 'news', 'socket': '1.1'});
    expect(await count(''), 3);
    await here.call('leave', {'channel': 'private-orders', 'socket': '1.1'});
    expect(await count(''), 2);
  });

  test('a respawned worker forgets its previous life', () async {
    final crashed = state('daravel-worker-1');
    await crashed.beat();
    await join(crashed, '1.1');
    final sibling = state('daravel-worker-2');
    await sibling.beat();
    await join(sibling, '2.2');
    expect((await info(sibling))['subscription_count'], 2);

    // Same name, new isolate: its first beat drops the old connections.
    final respawned = state('daravel-worker-1');
    await respawned.beat();
    expect((await info(respawned))['subscription_count'], 1);
    expect(respawned.instance, 'host:1/daravel-worker-1');
  });

  /// The heartbeat of [worker] expires.
  Future<void> silence(String worker) async {
    final keys = await client
        .scan(match: '${prefix}daravel:broadcast:server:host:1/$worker*')
        .toList();
    expect(keys, hasLength(1));
    await client.del(keys);
  }

  for (final (what, look)
      in <(String, Future<void> Function(RedisChannelState))>[
        (
          'the channels are listed',
          (state) async => expect(await state.call('channels', {}), isEmpty),
        ),
        (
          'the last one that lives leaves',
          (state) async {
            await join(state, '2.2');
            await state.call('leave', {
              'channel': 'presence-room',
              'socket': '2.2',
            });
          },
        ),
      ]) {
    test('the members of a worker that died are found when it comes back, '
        'after $what', () async {
      final crashed = state('daravel-worker-1');
      await crashed.beat();
      await join(crashed, '1.1');
      await silence('daravel-worker-1');
      // It started a moment ago, and takes nobody for dead yet.
      final other = state('daravel-worker-2');
      await other.beat();
      await look(other);

      await state('daravel-worker-1').beat();
      expect((await info(other))['subscription_count'], 0);
      expect(await other.call('channels', {}), isEmpty);
      expect(await client.scan(match: '$prefix*members*').toList(), isEmpty);
    });
  }

  test('a sweep that lasts until the next heartbeats drops the members of '
      'the dead on every channel', () async {
    final crashed = state('daravel-worker-1');
    await crashed.beat();
    for (var i = 0; i < 50; i++) {
      await crashed.call('join', {
        'channel': 'presence-$i',
        'socket': '1.$i',
        'user_id': '7',
        'user_info': null,
      });
    }
    await silence('daravel-worker-1');
    final other = state('daravel-worker-2');
    for (var i = 0; i < 5; i++) {
      await other.beat();
    }
    var sweeping = true;
    final sweep = other.beat().whenComplete(() => sweeping = false);
    while (sweeping) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
      await other.beat();
    }
    await sweep;
    expect(await client.scan(match: '$prefix*members*').toList(), isEmpty);
  });

  test('a presence channel holds at most max_members users (#152)', () async {
    final worker = state('daravel-worker-1');
    await worker.beat();
    Future<Map<Object?, Object?>> joined(
      String socket,
      String user, {
      int max = 2,
    }) async =>
        (await worker.call('join', {
              'channel': 'presence-room',
              'socket': socket,
              'user_id': user,
              'user_info': {'name': 'u$user'},
              'max_members': max,
            }))!
            as Map;
    expect((await joined('s1', '1'))['added'], isTrue);
    expect((await joined('s2', '2'))['added'], isTrue);
    final refused = await joined('s3', '3');
    expect(refused['full'], isTrue);
    expect((await info(worker))['user_count'], 2);
    expect((await joined('s4', '1'))['full'], isNot(isTrue));
    expect((await joined('s5', '5', max: 0))['added'], isTrue);
    await worker.call('leave', {'channel': 'presence-room', 'socket': 's5'});
    await worker.call('leave', {'channel': 'presence-room', 'socket': 's2'});
    expect((await joined('s3', '3'))['added'], isTrue);
    // A member is never refused, wherever its entry is in the hash.
    for (final socket in ['s6', 's7']) {
      expect((await joined(socket, '1'))['full'], isNot(isTrue));
      expect((await joined(socket, '3'))['full'], isNot(isTrue));
    }
    // The members of a worker that stopped beating do not count.
    final stopped = state('daravel-worker-9');
    await stopped.beat();
    await stopped.call('join', {
      'channel': 'presence-other',
      'socket': 'x1',
      'user_id': '99',
      'user_info': null,
    });
    await silence('daravel-worker-9');
    final alone =
        (await worker.call('join', {
              'channel': 'presence-other',
              'socket': 'x2',
              'user_id': '100',
              'user_info': null,
              'max_members': 1,
            }))!
            as Map;
    expect(alone['full'], isNot(isTrue));
  });

  test(
    'joins at once from two workers never pass max_members (#152)',
    () async {
      final other = RedisClient(RedisConnectionConfig.fromUrl(url));
      addTearDown(other.close);
      final first = state('daravel-worker-1');
      final second = RedisChannelState(
        other,
        server: 'host:1',
        worker: 'daravel-worker-2',
        prefix: prefix,
      );
      await first.beat();
      await second.beat();
      final results = await Future.wait([
        for (var i = 0; i < 16; i++)
          (i.isEven ? first : second).call('join', {
            'channel': 'presence-room',
            'socket': 's$i',
            'user_id': '$i',
            'user_info': {'name': 'u$i'},
            'max_members': 5,
          }),
      ]);
      expect(results.where((r) => (r! as Map)['full'] == true), hasLength(11));
      expect((await first.call('channels', {'prefix': 'presence-'}))! as Map, {
        'presence-room': 5,
      }, reason: 'a capped join lists its channel');
      expect((await info(first))['user_count'], 5);
      expect((await info(first))['subscription_count'], 5);
    },
  );
}
