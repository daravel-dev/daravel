@Tags(['integration'])
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

/// A way to the Redis server that runs a function before it passes on the
/// command that has [before] in it, the first one [after] so many.
final class _Proxy {
  _Proxy._(this._server);
  final ServerSocket _server;
  bool ran = false;
  int get port => _server.port;
  static final RegExp _nextCommand = RegExp(r'(?=\*\d+\r\n\$)');

  static Future<_Proxy> start(
    Uri to, {
    required String before,
    required Future<void> Function() run,
    int after = 0,
  }) async {
    final proxy = _Proxy._(
      await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
    );
    proxy._server.listen((client) async {
      final redis = await Socket.connect(to.host, to.port);
      redis.listen(client.add, onDone: client.destroy);
      await for (final bytes in client) {
        // Each command by itself: some come together.
        for (final command in latin1.decode(bytes).split(_nextCommand)) {
          if (!proxy.ran &&
              command.contains('\r\n$before\r\n') &&
              after-- == 0) {
            proxy.ran = true;
            await run();
          }
          redis.add(latin1.encode(command));
          await redis.flush();
        }
      }
      redis.destroy();
    });
    return proxy;
  }

  Future<void> close() => _server.close();
}

/// Whatever is written with a tag beside a flush of it is gone with that
/// flush or found by the next.
void main() {
  final url = Platform.environment['DARAVEL_TEST_REDIS'];
  if (url == null || url.isEmpty) {
    test('tag races (skipped: DARAVEL_TEST_REDIS not set)', () {}, skip: true);
    return;
  }
  late String prefix;
  late RedisClient direct;
  setUp(() {
    prefix = 'test_${Random().nextInt(1 << 32)}_';
    direct = RedisClient(RedisConnectionConfig.fromUrl(url));
  });
  tearDown(() async {
    final keys = await direct.scan(match: '$prefix*').toList();
    if (keys.isNotEmpty) {
      await direct.del(keys);
    }
    await direct.close();
  });

  TaggedCacheStore on(RedisClient client) =>
      RedisStore(client, prefix: prefix).tags(['products']);

  /// The tagged store of a client whose first [command] waits for [run].
  Future<TaggedCacheStore> held(
    String command,
    Future<void> Function() run, {
    int after = 0,
  }) async {
    final to = Uri.parse(url);
    final proxy = await _Proxy.start(
      to,
      before: command,
      run: run,
      after: after,
    );
    addTearDown(proxy.close);
    addTearDown(() => expect(proxy.ran, isTrue, reason: 'no $command came'));
    final client = RedisClient(
      RedisConnectionConfig.fromUrl(
        to.replace(host: '127.0.0.1', port: proxy.port).toString(),
      ),
    );
    addTearDown(client.close);
    return on(client);
  }

  const minute = Duration(minutes: 1);
  final writes = <String, Future<void> Function(TaggedCacheStore store)>{
    'forever': (store) => store.forever('k', 5),
    'put': (store) => store.put('k', 5, ttl: minute),
    'add': (store) => store.add('k', 5, ttl: minute),
    'increment': (store) => store.increment('k', 5),
    'decrement': (store) => store.decrement('k', 5),
  };

  for (final MapEntry(key: name, value: write) in writes.entries) {
    test('$name while a flush is between the value and the list', () async {
      final other = on(direct);
      await other.forever('k', 1);
      final flushing = await held('ZREM', () => write(other));
      await flushing.flush();
      await other.flush();
      expect(await other.get('k'), isNull);
    });

    test('a flush while $name is between the list and the value', () async {
      final other = on(direct);
      await other.forever('k', 1);
      final command = switch (name) {
        'increment' => 'INCRBY',
        'decrement' => 'DECRBY',
        _ => 'SET',
      };
      final writing = await held(command, other.flush);
      await write(writing);
      expect(await other.get('k'), isNotNull);
      await other.flush();
      expect(await other.get('k'), isNull);
    });
  }

  test('a value without an end that is replaced by one with an end leaves '
      'the list with it', () async {
    final store = on(direct) as RedisTaggedCacheStore;
    await store.forever('k', 1);
    expect(await store.replace('k', 2, ttl: minute), isTrue);
    expect(await store.replace('none', 2, ttl: minute), isFalse);
    final listed =
        (await direct.command([
              'ZRANGE',
              '${prefix}tag:products:entries',
              0,
              -1,
              'WITHSCORES',
            ]))!
            as List;
    expect(listed, hasLength(2));
    expect(int.parse('${listed.last}'), greaterThan(0));
  });

  test('a put does not shorten the entry of a newer forever', () async {
    final other = on(direct);
    final writing = await held(
      '${prefix}tag:products:entries',
      () => other.forever('k', 2),
      after: 1,
    );
    await writing.put('k', 1, ttl: minute);
    expect(await other.get('k'), 2);
    final [_, score] =
        (await direct.command([
              'ZRANGE',
              '${prefix}tag:products:entries',
              0,
              -1,
              'WITHSCORES',
            ]))!
            as List;
    expect(score, '-1');
  });

  for (final name in ['increment', 'decrement']) {
    test('$name of a counter that has expired lists it for ever, as it '
        'lives', () async {
      final tagged = on(direct);
      await tagged.put('visits', 10, ttl: const Duration(milliseconds: 1000));
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      expect(await writeOf(name, tagged), name == 'increment' ? 1 : -1);
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      await tagged.flushStale();
      await tagged.flush();
      expect(await tagged.get('visits'), isNull);
    });

    test('$name of a counter that lives keeps its time', () async {
      final tagged = on(direct);
      await tagged.put('visits', 10, ttl: minute);
      await writeOf(name, tagged);
      final list = '${prefix}tag:products:entries';
      final [_, score] =
          (await direct.command(['ZRANGE', list, 0, -1, 'WITHSCORES']))!
              as List;
      expect(double.parse('$score'), greaterThan(0));
    });
  }
}

Future<int> writeOf(String name, TaggedCacheStore store) =>
    name == 'increment' ? store.increment('visits') : store.decrement('visits');
