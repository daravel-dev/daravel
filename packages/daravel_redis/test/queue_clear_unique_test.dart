@Timeout(Duration(minutes: 2))
library;

import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

import 'support/redis_relay.dart';

final class _Invoice extends Job {
  const _Invoice(this.number, {this.text = ''});

  final int number;
  final String text;

  /// What happens while one runs.
  static Future<void> Function()? meanwhile;

  @override
  String get jobName => 'invoice';

  @override
  String get uniqueId => '$number';

  @override
  int get tries => 3;

  @override
  Map<String, Object?> toJson() => {'number': number, 'text': text};

  @override
  Future<void> handle(JobContext ctx) async => meanwhile?.call();
}

final class _Plain extends Job {
  const _Plain();

  @override
  String get jobName => 'plain';

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) async {}
}

/// `queue:clear` gives back the unique lock of each job that it takes away
/// while it waits, as on the database queue: nobody could dispatch that id
/// again until `uniqueFor` ended, a year later by default.
void main() {
  final url = Platform.environment['DARAVEL_TEST_REDIS'];
  final skip = url == null || url.isEmpty ? 'needs DARAVEL_TEST_REDIS' : false;

  for (final engine in RedisQueueEngine.values) {
    group(engine.name, () {
      late Application app;
      late RedisQueue queue;
      late String prefix;

      /// One application of several on the same queue.
      Future<Application> boot(String url) async {
        final app = Application.configure(basePath: Directory.systemTemp.path)
            .withRedis()
            .withEnv({
              'APP_ENV': 'testing',
              'LOG_CHANNEL': 'null',
              'DB_DATABASE': ':memory:',
              'REDIS_URL': url,
              'REDIS_PREFIX': prefix,
              'QUEUE_REDIS_ENGINE': engine.name,
              'QUEUE_CONNECTION': 'redis',
              'CACHE_STORE': 'redis',
            })
            .withJobs([
              JobDefinition(
                'invoice',
                (json) => _Invoice(json['number']! as int),
              ),
              JobDefinition('plain', (_) => const _Plain()),
            ])
            .create();
        await app.boot();
        addTearDown(app.shutdown);
        return app;
      }

      /// Clears the queue from another application, over [url].
      Future<int> clearOver(String url) async {
        final other = await boot(url);
        return other.run(() => Queue.manager.connection().clear('default'));
      }

      /// The url of a user who may do what clearing takes, on the keys of this
      /// test alone, but not [command].
      Future<String> urlWithout(String command) async {
        final client = RedisClient(RedisConnectionConfig.fromUrl(url!));
        addTearDown(client.close);
        final random = Random.secure();
        final user = '${prefix}no_$command';
        final password = [
          for (var i = 0; i < 4; i++) random.nextInt(1 << 32).toRadixString(36),
        ].join();
        await client.command([
          ...['ACL', 'SETUSER', user, 'reset', 'on', '>$password'],
          '~$prefix*',
          for (final may in const [
            ...['select', 'ping', 'eval', 'evalsha', 'llen', 'xlen', 'zcard'],
            ...['zrange', 'zrangebyscore', 'lrange', 'xrange', 'xpending'],
            ...['ltrim', 'zremrangebyrank', 'xdel', 'hget', 'get', 'del'],
          ])
            if (may != command) '+$may',
        ]);
        addTearDown(() => client.command(['ACL', 'DELUSER', user]));
        return '${Uri.parse(url).replace(userInfo: '$user:$password')}';
      }

      setUp(() async {
        prefix = 'test_${Random().nextInt(1 << 32)}_';
        app = await boot(url!);
        queue = app.container.make<QueueManager>().connection() as RedisQueue;
        expect(queue.engine, engine);
        addTearDown(() => queue.clear('default'));
      });

      /// Whether a dispatch of [number] is queued, not skipped.
      Future<bool> goes(int number) async {
        final before = await Queue.size('default');
        await Queue.push(_Invoice(number));
        return await Queue.size('default') > before;
      }

      test('jobs that waited, ready or delayed, can be dispatched '
          'again', () async {
        await app.run(() async {
          await Queue.push(const _Invoice(1));
          await Queue.push(const _Plain());
          await Queue.push(
            const _Invoice(2),
            delay: const Duration(minutes: 5),
          );
          expect(await goes(1), isFalse, reason: 'it waits');

          expect(await queue.clear('default'), 3);
          expect(await goes(1), isTrue);
          expect(await goes(2), isTrue);
        });
      });

      test('one that a worker has keeps its lock until it is done', () async {
        await app.run(() async {
          await Queue.push(const _Invoice(1));
          expect(await queue.pop('default'), isNotNull);
          expect(await queue.clear('default'), 1);
          expect(await goes(1), isFalse, reason: 'it may be running');
        });
      });

      test('and a worker that is done with one gives it back', () async {
        await app.run(() async {
          _Invoice.meanwhile = () => queue.clear('default');
          addTearDown(() => _Invoice.meanwhile = null);
          await Queue.push(const _Invoice(1));
          await QueueWorker(Queue.manager)
              .run(const WorkerOptions(stopWhenEmpty: true));
          _Invoice.meanwhile = null;
          expect(await goes(1), isTrue);
        });
      });

      test('one that comes between two rounds and goes with the next can be '
          'dispatched again', () async {
        final relay = await RedisRelay.to(Uri.parse(url!));
        addTearDown(relay.close);
        await app.run(() async {
          for (var i = 0; i < 3; i++) {
            await Future.wait([
              for (var i = 0; i < 500; i++) Queue.push(const _Plain()),
            ]);
          }
          var waited = 0;
          relay.afterScript = () async {
            await app.run(() => Queue.push(const _Invoice(1)));
            waited = await queue.size('default');
          };
          expect(await clearOver('${relay.url}'), 1501);
          expect(waited, 501, reason: 'it came after the first round');
          expect(await queue.size('default'), 0);
          expect(await goes(1), isTrue);
        });
      });

      test('no answer has more than a megabyte of payloads and the one that '
          'made it so', () async {
        final relay = await RedisRelay.to(Uri.parse(url!));
        addTearDown(relay.close);
        await app.run(() async {
          const size = 600 * 1024;
          for (var i = 0; i < 6; i++) {
            await Queue.push(
              _Invoice(i, text: 'x' * size),
              delay: i.isEven ? null : const Duration(minutes: 5),
            );
          }
          expect(await clearOver('${relay.url}'), 6);
          expect(relay.longest, greaterThan(size));
          expect(relay.longest, lessThan((1 << 20) + size + 4096));
          expect(await queue.size('default'), 0);
          for (var i = 0; i < 6; i++) {
            expect(await goes(i), isTrue, reason: 'invoice $i');
          }
        });
      });

      test('a job whose key is of another type does not keep the others '
          'from it', () async {
        final client = RedisClient(RedisConnectionConfig.fromUrl(url!));
        addTearDown(client.close);
        await app.run(() async {
          await Queue.push(const _Invoice(1));
          final id = await queue.push(
            JobPayload.forJob(const _Plain()),
            queue: 'default',
          );
          await Queue.push(const _Invoice(3));
          final keys = await client.scan(match: '$prefix*$id').toList();
          await client.command(['SET', keys.single, 'x']);

          expect(await queue.clear('default'), 3);
          expect(await goes(1), isTrue);
          expect(await goes(3), isTrue);
          expect(await client.command(['EXISTS', keys.single]), 0);
        });
      });

      test('a job whose payload no release of ours wrote does not keep the '
          'others from it', () async {
        final client = RedisClient(RedisConnectionConfig.fromUrl(url!));
        addTearDown(client.close);
        await app.run(() async {
          await Queue.push(const _Invoice(1));
          for (final odd in [
            '["uniqueOwner"]',
            '{"uuid": 7, "uniqueOwner": ["x"]}',
            'no JSON, "uniqueOwner"',
          ]) {
            final id = await queue.push(
              JobPayload.forJob(const _Plain()),
              queue: 'default',
            );
            final keys = await client.scan(match: '$prefix*$id').toList();
            await client.command(['HSET', keys.single, 'payload', odd]);
          }
          await Queue.push(const _Invoice(3));

          expect(await queue.clear('default'), 5);
          expect(await goes(1), isTrue);
          expect(await goes(3), isTrue);
        });
      });

      test('one of which nobody can say whether a worker has it keeps its '
          'lock', () async {
        await app.run(() async {
          await Queue.push(const _Invoice(1));
          expect(await queue.pop('default'), isNotNull);
          expect(await clearOver(await urlWithout('xpending')), 1);
          expect(await goes(1), isFalse, reason: 'it may be running');
        });
      }, skip: engine == RedisQueueEngine.list ? 'streams only' : null);

      for (final command in [
        if (engine == RedisQueueEngine.list) 'ltrim' else 'xdel',
        'zremrangebyrank',
        'hget',
        'del',
      ]) {
        test('a user who may not run $command clears nothing', () async {
          await app.run(() async {
            await Queue.push(const _Invoice(1));
            await Queue.push(
              const _Invoice(2),
              delay: const Duration(minutes: 5),
            );
            final without = await urlWithout(command);
            await expectLater(
              clearOver(without),
              throwsA(isA<RedisCommandException>()),
            );
            expect(await queue.size('default'), 2);
            expect(await goes(1), isFalse);
            expect((await queue.pop('default'))?.payload.data['number'], 1);
            expect(await queue.clear('default'), 2);
            expect(await goes(2), isTrue, reason: 'its payload was there');
          });
        });
      }
    }, skip: skip);
  }
}
