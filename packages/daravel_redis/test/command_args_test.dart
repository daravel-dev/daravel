import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

import 'support/fake_redis.dart';

/// What a command sends is what its arguments were when it was asked for,
/// and turning them into text or bytes, which runs code of the caller, is
/// over before the first byte of the command is written.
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

  group('Arguments changed after the call are sent as they were', () {
    final bytes = Uint8List.fromList([0x41]);
    final list = <int>[0x41];
    late List<Object?> args;
    void change() {
      args
        ..[1] = 'other'
        ..[2] = 'B'
        ..add('XX');
      bytes[0] = 0x42;
      list[0] = 0x42;
    }

    setUp(() {
      bytes[0] = 0x41;
      list[0] = 0x41;
    });

    for (final (name, value) in [
      ('text', 'A'),
      ('typed bytes', bytes),
      ('a list of bytes', list),
    ]) {
      test('while the connection opens ($name)', () async {
        args = ['SET', 'k', value];
        final sent = client.command(args);
        change();
        expect(await sent, 'OK');
        expect(redis['k'], 'A');
        expect(redis['other'], isNull);
      });

      test('while the connection of a pipeline opens ($name)', () async {
        args = ['SET', 'k', value];
        final commands = [args];
        final sent = client.pipeline(commands);
        change();
        commands.clear();
        expect(await sent, ['OK']);
        expect(redis['k'], 'A');
      });

      test('by set() ($name)', () async {
        final sent = client.set('k', value);
        bytes[0] = 0x42;
        list[0] = 0x42;
        expect(await sent, isTrue);
        expect(redis['k'], 'A');
      });

      test('to the master after a replica refused them ($name)', () async {
        await client.command(['PING']);
        final before = redis.connections;
        redis.answer = (_, connection) =>
            connection <= before ? "-READONLY You can't write." : null;
        args = ['SET', 'k', value];
        final sent = client.command(args);
        await Future<void>.delayed(Duration.zero);
        change();
        expect(await sent, 'OK');
        expect(redis['k'], 'A');
      });

      test(
        'while the connection of a blocking command opens ($name)',
        () async {
          final heard = <List<String>>[];
          redis.answer = (args, _) {
            heard.add(args);
            return ':0';
          };
          args = ['BLPOP', 'k', value, '1'];
          final sent = client.command(args);
          change();
          expect(await sent, 0);
          expect(heard.single, ['BLPOP', 'k', 'A', '1']);
        },
      );

      test('by a script the server does not know ($name)', () async {
        final heard = <List<String>>[];
        redis.answer = (args, _) {
          heard.add(args);
          return args.first == 'EVAL' ? ':1' : null;
        };
        final keys = ['key'];
        final values = <Object?>[value];
        final sent = client.eval(
          RedisScript('return 1'),
          keys: keys,
          args: values,
        );
        keys[0] = 'other';
        values[0] = 'B';
        bytes[0] = 0x42;
        list[0] = 0x42;
        expect(await sent, 1);
        expect(heard.last, ['EVAL', 'return 1', '1', 'key', 'A']);
      });

      test('to a node of a cluster ($name)', () async {
        redis.answer = (args, _) => args.first == 'CLUSTER'
            ? '*1\r\n*3\r\n:0\r\n:16383\r\n*2\r\n\$9\r\n127.0.0.1\r\n'
                  ':${redis.port}'
            : null;
        final cluster = RedisClient(
          RedisConnectionConfig(
            port: redis.port,
            mode: RedisMode.cluster,
            nodes: [(host: '127.0.0.1', port: redis.port)],
          ),
        );
        addTearDown(cluster.close);
        args = ['SET', 'k', value];
        final sent = cluster.command(args);
        change();
        expect(await sent, 'OK');
        expect(redis['k'], 'A');
      });
    }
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
