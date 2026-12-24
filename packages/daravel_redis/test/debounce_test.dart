import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

final class _Sync extends Job {
  const _Sync(this.number);

  final int number;

  @override
  String get jobName => 'sync';

  @override
  Duration get debounceFor => const Duration(seconds: 30);

  @override
  Map<String, Object?> toJson() => {'number': number};

  @override
  Future<void> handle(JobContext ctx) async => _ran.add(number);
}

final List<int> _ran = [];

/// Debounced dispatches whose owner and counter are in Redis: of all of them
/// the newest alone runs. With `DARAVEL_TEST_REDIS`.
void main() {
  final url = Platform.environment['DARAVEL_TEST_REDIS'];
  if (url == null || url.isEmpty) {
    test(
      'debounced jobs (skipped: DARAVEL_TEST_REDIS not set)',
      () {},
      skip: true,
    );
    return;
  }

  late Application app;

  setUp(() async {
    _ran.clear();
    Clock.fake(DateTime.utc(2026, 12, 23, 8));
    app = Application.configure(basePath: '.')
        .withEnv({
          'APP_ENV': 'testing',
          'LOG_CHANNEL': 'null',
          'DB_DATABASE': ':memory:',
          'REDIS_URL': url,
          'CACHE_STORE': 'redis',
          'CACHE_PREFIX': 'test_${Random().nextInt(1 << 32)}_',
          'QUEUE_CONNECTION': 'memory',
        })
        .withRedis()
        .withJobs([
          JobDefinition('sync', (json) => _Sync(json['number']! as int)),
        ])
        .create();
    await app.boot();
  });
  tearDown(() async {
    Clock.restore();
    await app.run(Cache.flush);
    await app.shutdown();
  });

  Future<void> push(int number) => app.run(() => Queue.push(_Sync(number)));

  Future<void> work() async {
    Clock.travel(const Duration(minutes: 1));
    await app.run(
      () =>
          QueueWorker(Queue.manager)
              .run(const WorkerOptions(stopWhenEmpty: true)),
    );
  }

  test('one after the other: the newest runs', () async {
    for (var number = 1; number <= 5; number++) {
      await push(number);
    }
    await work();
    expect(_ran, [5]);
  });

  test('at once: one of them runs', () async {
    await Future.wait([
      for (var number = 1; number <= 20; number++) push(number),
    ]);
    await work();
    expect(_ran, hasLength(1));
  });

  test('a counter that ended while the owner is still there goes on above '
      'it', () async {
    await push(1);
    await push(2);
    await app.run(() async {
      final key = JobProcessor.debounceKey(const _Sync(0));
      final counter =
          'laravel_debounced_job_order:${sha1.convert(utf8.encode(key))}';
      expect(
        await Queue.manager.processor.debounceStore!()!.forget(counter),
        isTrue,
      );
    });
    // A clock behind that of the machine that dispatched before.
    Clock.travel(const Duration(minutes: -5));
    await push(3);
    Clock.travel(const Duration(minutes: 5));
    await work();
    expect(_ran, [3]);
  });
}
