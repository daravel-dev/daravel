@Timeout(Duration(minutes: 2))
library;

import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

final class _Invoice extends Job {
  const _Invoice(this.number);

  final int number;

  /// What happens while one runs.
  static Future<void> Function()? meanwhile;

  @override
  String get jobName => 'invoice';

  @override
  String get uniqueId => '$number';

  @override
  int get tries => 3;

  @override
  Map<String, Object?> toJson() => {'number': number};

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

      setUp(() async {
        app = Application.configure(basePath: Directory.systemTemp.path)
            .withRedis()
            .withEnv({
              'APP_ENV': 'testing',
              'LOG_CHANNEL': 'null',
              'DB_DATABASE': ':memory:',
              'REDIS_URL': url!,
              'REDIS_PREFIX': 'test_${Random().nextInt(1 << 32)}_',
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

      test('one that comes while a long queue is cleared does not lose its '
          'lock to nobody', () async {
        await app.run(() async {
          for (var round = 0; round < 5; round++) {
            await Future.wait([
              for (var i = 0; i < 500; i++) Queue.push(const _Plain()),
            ]);
          }
          var next = 0;
          var clearing = true;
          final pushing = () async {
            while (clearing) {
              await Queue.push(_Invoice(next++));
            }
          }();
          await queue.clear('default');
          clearing = false;
          await pushing;

          // Each is in the queue still, or can be dispatched again.
          final waiting = <Object?>{};
          QueuedJob? job;
          while ((job = await queue.pop('default')) != null) {
            waiting.add(job!.payload.data['number']);
          }
          expect(next, greaterThan(0));
          for (var i = 0; i < next; i++) {
            expect(await goes(i), !waiting.contains(i), reason: 'invoice $i');
          }
        });
      });
    }, skip: skip);
  }
}
