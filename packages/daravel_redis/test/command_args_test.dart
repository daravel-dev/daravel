import 'dart:async';
import 'dart:collection';

import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

import 'support/fake_redis.dart';

/// Turning the arguments of a command into text or bytes, which runs code of
/// the caller, is over before the first byte of the command is written.
void main() {
  late FakeRedis redis;
  late RedisClient client;

  setUp(() async {
    redis = await FakeRedis.listen();
    client = RedisClient(RedisConnectionConfig(port: redis.port));
  });
  tearDown(() async {
    await client.close();
    await redis.stop();
  });

  group('An argument whose text or bytes send another command', () {
    late RedisConnection connection;
    late Map<String, Future<Object?> Function(List<Object?> args)> ways;

    setUp(() async {
      await client.command(['SET', 'b', 'of b']);
      await client.command(['SET', 'c', 'of c']);
      connection = await client.dedicated();
      ways = {
        'command': client.command,
        'pipeline': (args) => client.pipeline([args]),
        'eval': (args) => client.eval(RedisScript('return 1'), args: args),
        'send on a connection of its own': connection.send,
      };
    });

    Future<String?> get(String way, String key) async =>
        await (way.startsWith('send')
                ? connection.send(['GET', key])
                : client.get(key))
            as String?;

    for (final way in [
      'command',
      'pipeline',
      'eval',
      'send on a connection of its own',
    ]) {
      test('and then throw leave that one its reply ($way)', () async {
        late Future<String?> b;
        final a = ways[way]!([
          'SET',
          'a',
          _Text(() {
            b = get(way, 'b');
            throw StateError('no text');
          }),
        ]);
        final failed = expectLater(a, throwsA(isA<StateError>()));
        final c = get(way, 'c');
        await failed;
        expect(await b.timeout(_bound), 'of b');
        expect(await c.timeout(_bound), 'of c');
      });

      test('and then go on leave both whole ($way)', () async {
        late Future<String?> b;
        final a = ways[way]!([
          'SET',
          'a',
          _Text(() {
            b = get(way, 'b');
            return 'text';
          }),
        ]);
        // EVAL of this script is nothing the server here knows.
        final done = way == 'eval' ? a.then((_) {}, onError: (_) {}) : a;
        expect(await b.timeout(_bound), 'of b');
        await done.timeout(_bound);
        expect(await get(way, 'c').timeout(_bound), 'of c');
        if (way != 'eval') {
          expect(redis['a'], 'text');
        }
      });

      test('are bytes, whose length sends it ($way)', () async {
        late Future<String?> b;
        var asked = false;
        final a = ways[way]!([
          'SET',
          'a',
          _Bytes([0x61, 0x62], () {
            if (!asked) {
              asked = true;
              b = get(way, 'b');
            }
          }),
        ]);
        final done = way == 'eval' ? a.then((_) {}, onError: (_) {}) : a;
        expect(await b.timeout(_bound), 'of b');
        await done.timeout(_bound);
        if (way != 'eval') {
          expect(redis['a'], 'ab');
        }
      });
    }

    test('a pipeline with one that has no text sends none of it', () async {
      redis.commands.clear();
      await expectLater(
        client.pipeline([
          ['SET', 'a', '1'],
          ['SET', 'd', _Text(() => throw StateError('no text'))],
          ['SET', 'e', '1'],
        ]),
        throwsA(isA<StateError>()),
      );
      expect(await client.get('c'), 'of c');
      expect(redis.commands, ['GET']);
    });
  });
}

const Duration _bound = Duration(seconds: 3);

final class _Text {
  _Text(this._text);
  final String Function() _text;
  @override
  String toString() => _text();
}

final class _Bytes extends ListBase<int> {
  _Bytes(this._bytes, this._asked);
  final List<int> _bytes;
  final void Function() _asked;
  @override
  int get length {
    _asked();
    return _bytes.length;
  }

  @override
  set length(int value) => throw UnsupportedError('fixed');
  @override
  int operator [](int index) => _bytes[index];
  @override
  void operator []=(int index, int value) => throw UnsupportedError('fixed');
}
