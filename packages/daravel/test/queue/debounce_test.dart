import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final List<int> ran = [];

/// How [Sync] number N ends: the first of its list, then the next.
final Map<int, List<String>> ends = {};

final class Sync extends Job {
  const Sync(this.number);
  final int number;
  @override
  String get jobName => 'sync';
  @override
  int get tries => 3;
  @override
  List<Duration> get backoff => const [Duration(hours: 3)];
  @override
  Duration? get debounceFor => const Duration(seconds: 10);
  @override
  Duration? get debounceMaxWait => const Duration(minutes: 1);
  @override
  String get debounceId => 'stock';
  @override
  Map<String, Object?> toJson() => {'number': number};
  @override
  Future<void> handle(JobContext ctx) async {
    ran.add(number);
    final left = ends[number] ?? const [];
    if (left.firstOrNull == 'dispatch') {
      left.removeAt(0);
      await Queue.push(Sync(number + 1));
    }
    switch (left.isEmpty ? 'done' : left.removeAt(0)) {
      case 'throw':
        throw StateError('try again');
      case 'fail':
        ctx.fail();
      case 'release':
        ctx.release(const Duration(hours: 3));
    }
  }
}

/// Of the dispatches of one debounced job only the newest runs, also when
/// the others fall due after it has run: with a shorter delay of its own, or
/// at once since the burst passed `debounceMaxWait`.
void main() {
  for (final connection in ['memory', 'database']) {
    group(connection, () {
      late Application app;

      setUp(() async {
        ran.clear();
        ends.clear();
        Clock.fake(DateTime.utc(2026, 12, 22, 8));
        app = Application.configure(basePath: '.')
            .withEnv({
              'APP_ENV': 'testing',
              'LOG_CHANNEL': 'null',
              'QUEUE_CONNECTION': connection,
              'CACHE_STORE': 'memory',
              'QUEUE_UNIQUE_LOCK_STORE': 'memory',
              'DB_CONNECTION': 'sqlite',
              'DB_DATABASE': ':memory:',
            })
            .withJobs([
              JobDefinition('sync', (json) => Sync(json['number']! as int)),
            ])
            .create();
        await app.boot();
        await app.run(
          () async => const CreateJobsTable().up(await Schema.builder()),
        );
      });
      tearDown(() async {
        Clock.restore();
        await app.shutdown();
      });

      Future<void> push(int number, [Duration? delay]) =>
          app.run(() => Queue.push(Sync(number), delay: delay));
      Future<void> work([Duration after = Duration.zero]) {
        Clock.travel(after);
        return app.run(
          () =>
              QueueWorker(Queue.manager)
                  .run(const WorkerOptions(stopWhenEmpty: true)),
        );
      }

      Future<int> size() => app.run(() => Queue.connection().size('default'));

      test('the newest runs at once: the older ones do not follow', () async {
        await push(1);
        await push(2);
        await push(3, Duration.zero);
        await work();
        expect(ran, [3]);
        await work(const Duration(minutes: 1));
        expect(ran, [3]);
        expect(await size(), 0);
      });

      test('a burst past debounceMaxWait', () async {
        for (var number = 1; number < 8; number++) {
          await push(number);
          Clock.travel(const Duration(seconds: 9));
        }
        await push(8);
        await work();
        expect(ran, [8]);
        await work(const Duration(minutes: 1));
        expect(ran, [8]);
      });

      test('an older one with a delay of days', () async {
        await push(1, const Duration(days: 2));
        await push(2);
        await work(const Duration(minutes: 1));
        // A burst in between does not shorten what the first one needs.
        await push(3);
        await work(const Duration(hours: 5));
        expect(ran, [2, 3]);
        // Half an hour late: a backlog, or a paused queue.
        await work(const Duration(days: 1, hours: 19, minutes: 30));
        expect(ran, [2, 3]);
        expect(await size(), 0);
      });

      test('the newest failed for good', () async {
        ends[2] = ['fail'];
        await push(1);
        await push(2, Duration.zero);
        await work();
        await work(const Duration(minutes: 1));
        expect(ran, [2]);
      });

      for (final end in ['throw', 'release']) {
        test('the newest is tried again ($end): it stays the newest, and a '
            'later one takes over', () async {
          ends[2] = [end];
          await push(1, const Duration(hours: 2));
          await push(2);
          await work(const Duration(minutes: 1));
          await work(const Duration(hours: 2));
          expect(ran, [2]);
          await work(const Duration(hours: 2));
          expect(ran, [2, 2]);

          ran.clear();
          ends[3] = [end];
          await push(3);
          await work(const Duration(minutes: 1));
          await work(const Duration(hours: 2));
          await push(4);
          await work(const Duration(minutes: 1));
          await work(const Duration(minutes: 90));
          expect(ran, [3, 4]);
          expect(await size(), 0);
        });

        test('one replaced while it runs is not tried again ($end)', () async {
          ends[1] = ['dispatch', end];
          await push(1);
          await work(const Duration(minutes: 1));
          await work(const Duration(minutes: 1));
          await work(const Duration(hours: 4));
          expect(ran, [1, 2]);
          expect(await size(), 0);
        });
      }

      test('a dispatch after the newest is done is a burst of its own: it '
          'runs, and debounceMaxWait counts from it', () async {
        await push(1);
        await push(2, Duration.zero);
        await work();
        Clock.travel(const Duration(seconds: 55));
        await push(3);
        await work(const Duration(seconds: 6));
        // 61 s after the first dispatch, 6 s after the first of this burst.
        await push(4);
        await work(const Duration(seconds: 9));
        expect(ran, [2]);
        await work(const Duration(seconds: 2));
        expect(ran, [2, 4]);
      });

      test(
        'the store lost its keys: a job rather runs twice than never',
        () async {
          await push(1);
          await push(2);
          await app.run(() => Cache.flush());
          await work(const Duration(minutes: 1));
          expect(ran, [1, 2]);
        },
      );

      test('a worker of 1.28 to 1.30 beside this one forgets the key of a '
          'job that is done', () async {
        await push(1);
        await push(2, Duration.zero);
        await work();
        await app.run(
          () => Queue.manager.processor.debounceStore!()!.forget(
            JobProcessor.debounceKey(const Sync(2)),
          ),
        );
        await work(const Duration(minutes: 1));
        expect(ran, [2]);
      });

      test('what marks the newest ends by itself', () async {
        final key = app.run(
          () async => JobProcessor.debounceKey(const Sync(0)),
        );
        await push(1);
        await push(2, Duration.zero);
        await work();
        Clock.travel(const Duration(hours: 2));
        final store = app.run(
          () async => Queue.manager.processor.debounceStore!()!,
        );
        expect(await (await store).get<Object>(await key), isNull);
      });
    });
  }
}
