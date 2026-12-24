import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

import 'support/fake_redis.dart';

/// All callers of a client share one connection, so what changes that
/// connection for the commands after it is not sent on it: refused with the
/// method that does it, or run on a connection of its own in a pipeline.
void main() {
  const changesNext = {
    'MULTI', 'EXEC', 'DISCARD', 'WATCH', 'UNWATCH', 'SELECT', //
  };
  Matcher refuses(String command, String method) => throwsA(
    isA<UnsupportedError>().having(
      (error) => error.message,
      'message',
      allOf(startsWith('$command '), contains(method)),
    ),
  );

  for (final mode in [RedisMode.standalone, RedisMode.cluster]) {
    group('A ${mode.name} client sends nothing and names the method for', () {
      late FakeRedis redis;
      late RedisClient client;

      setUp(() async {
        redis = await FakeRedis.listen();
        redis.answer = (args, _) => args.first == 'CLUSTER'
            ? '*1\r\n*3\r\n:0\r\n:16383\r\n*2\r\n\$9\r\n127.0.0.1\r\n'
                  ':${redis.port}'
            : null;
        client = RedisClient(
          RedisConnectionConfig(
            port: redis.port,
            mode: mode,
            nodes: [(host: '127.0.0.1', port: redis.port)],
          ),
        );
        await client.command(['SET', 'k', 'v']);
        redis.commands.clear();
      });
      tearDown(() async {
        await client.close();
        await redis.stop();
      });

      for (final (args, method) in <(List<Object?>, String)>[
        (['MULTI'], 'dedicated('),
        (['multi'], 'dedicated('),
        ([utf8.encode('MULTI')], 'dedicated('),
        (['EXEC'], 'dedicated('),
        (['DISCARD'], 'dedicated('),
        (['WATCH', 'k'], 'dedicated('),
        (['UNWATCH'], 'dedicated('),
        (['SELECT', 1], mode == RedisMode.cluster ? 'database 0' : 'REDIS_DB'),
        (['SUBSCRIBE', 'c'], 'subscribe('),
        (['PSUBSCRIBE', 'c*'], 'pattern: true'),
        (['SSUBSCRIBE', 'c'], 'sharded: true'),
        (['UNSUBSCRIBE'], 'cancel()'),
        (['PUNSUBSCRIBE'], 'cancel()'),
        (['SUNSUBSCRIBE'], 'cancel()'),
        (['MONITOR'], 'redis-cli'),
        (['SYNC'], 'redis-cli'),
        (['PSYNC', '?', '-1'], 'redis-cli'),
        (['CLIENT', 'REPLY', 'OFF'], 'dedicated('),
        (['client', 'reply', 'skip'], 'dedicated('),
        (['HELLO', 3], 'dedicated('),
        (['AUTH', 'secret'], 'REDIS_PASSWORD'),
        (['RESET'], 'dedicated('),
        (['QUIT'], 'close()'),
      ]) {
        test(args.join(' '), () async {
          final name = switch (args.first) {
            final String name => name.toUpperCase(),
            _ => 'MULTI',
          };
          await expectLater(client.command(args), refuses(name, method));
          if (mode == RedisMode.cluster || !changesNext.contains(name)) {
            await expectLater(
              client.pipeline([
                ['SET', 'k', 'other'],
                args,
              ]),
              refuses(name, method),
            );
          }
          expect(await client.get('k'), 'v');
          expect(redis.commands, ['GET']);
        });
      }
    });
  }

  final url = Platform.environment['DARAVEL_TEST_REDIS'];
  group(
    'Against Redis',
    () {
      late RedisClient client;
      late String key;
      late String other;

      setUp(() async {
        client = RedisClient(RedisConnectionConfig.fromUrl(url!));
        key = 'test_${Random().nextInt(1 << 32)}_key';
        other = '${key}_other';
        await client.set(key, 'secret');
      });
      tearDown(() async {
        await client.del([key, other]);
        await client.close();
      });

      test('a transaction takes no command of another caller in', () async {
        final a = expectLater(client.command(['MULTI']), refuses('MULTI', ''));
        final select = expectLater(
          client.command(['SELECT', 1]),
          refuses('SELECT', ''),
        );
        final b = client.get(key);
        final exec = expectLater(client.command(['EXEC']), refuses('EXEC', ''));
        expect(await b, 'secret');
        await Future.wait([a, select, exec]);
        // And nobody is in another database afterwards.
        expect(await client.get(key), 'secret');
      });

      test('SUBSCRIBE takes no reply of another caller', () async {
        final a = expectLater(
          client.command(['SUBSCRIBE', 'a', 'b']),
          refuses('SUBSCRIBE', 'subscribe('),
        );
        final b = client.command(['PING']);
        final c = client.get(key);
        expect(await b, 'PONG');
        expect(await c, 'secret');
        await a;
      });

      test('CLIENT REPLY OFF silences nobody else', () async {
        final a = expectLater(
          client.command(['CLIENT', 'REPLY', 'OFF']),
          refuses('CLIENT REPLY', 'dedicated('),
        );
        expect(await client.get(key), 'secret');
        await a;
      });

      test(
        'HELLO without a version, and CLIENT for the rest, are sent',
        () async {
          expect(await client.command(['HELLO']), contains('server'));
          expect(await client.command(['CLIENT', 'ID']), isA<int>());
        },
      );

      test('a transaction in one pipeline runs, beside the others', () async {
        await client.command(['PING']);
        final transaction = client.pipeline([
          ['MULTI'],
          ['INCRBY', other, 5],
          ['GET', key],
          ['EXEC'],
        ]);
        expect(await client.get(key), 'secret');
        expect(await transaction, [
          'OK',
          'QUEUED',
          'QUEUED',
          [5, 'secret'],
        ]);
        expect(client.stats['dedicated'], 1);
        // Its connection is as it was, and serves the next one.
        expect(
          await client.pipeline([
            ['WATCH', other],
            ['MULTI'],
            ['INCR', other],
            ['EXEC'],
          ]),
          [
            'OK',
            'OK',
            'QUEUED',
            [6],
          ],
        );
        expect(client.stats['dedicated'], 1);
      });

      for (final (name, left) in [
        ('WATCH', (String key) => ['WATCH', key]),
        ('MULTI', (String key) => ['MULTI']),
        ('SELECT', (String key) => ['SELECT', '1']),
      ]) {
        test('a pipeline that ends after $name leaves nothing of it to the '
            'next one', () async {
          await client.pipeline([
            left(key),
            ['PING'],
          ]);
          final next = await client.pipeline([
            ['GET', key],
            ['MULTI'],
            ['SET', other, '1'],
            ['EXEC'],
          ]);
          expect(next.first, 'secret');
          expect(next.last, ['OK']);
          // An open transaction ends with its connection.
          expect(client.stats['connects'], name == 'MULTI' ? 3 : 2);
        });
      }

      test(
        'a pipeline that selects a database has it, and nobody else',
        () async {
          final selected = client.pipeline([
            ['SELECT', '1'],
            ['GET', key],
          ]);
          expect(await client.get(key), 'secret');
          expect(await selected, ['OK', null]);
          expect(await client.get(key), 'secret');
        },
      );

      test('a connection of its own takes them all', () async {
        final own = await client.dedicated();
        await own.send(['WATCH', key]);
        await own.send(['MULTI']);
        expect(await own.send(['SET', other, '1']), 'QUEUED');
        await client.set(key, 'changed');
        expect(await own.send(['EXEC']), isNull);
        await own.close();
      });
    },
    tags: ['integration'],
    skip: url == null || url.isEmpty,
  );
}
