import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `Context` in code that runs as long as the worker or the scheduler does:
/// what a job, a task or a listener adds does not outlive it there.
void main() {
  late Application app;
  final seen = <String>[];

  Future<void> boot() async {
    app = Application.configure(basePath: '.')
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'QUEUE_CONNECTION': 'memory',
        })
        .withJobs([
          JobDefinition(
            'noted',
            (json) => _Noted(json['n']! as int, json['ms']! as int),
          ),
        ])
        .create();
    await app.boot();
    app.container.make<EventDispatcher>()
      ..listen<JobProcessing>((JobProcessing event) {
        Context.add('processing-${event.jobId}', true);
        Context.addHidden('secret-${event.jobId}', true);
      })
      ..listen<JobProcessed>((JobProcessed event) {
        Context.push('done', [event.jobId]);
        seen.add(
          '${Context.has('processing-${event.jobId}')} '
          '${Context.get<List<Object?>>('done')!.length} '
          '${Context.get<String>('worker')}',
        );
      });
  }

  setUp(seen.clear);
  tearDown(() async {
    for (final key in Context.all().keys.toList()) {
      Context.forget(key);
    }
    for (final key in Context.allHidden().keys.toList()) {
      Context.forgetHidden(key);
    }
    await app.shutdown();
  });

  Future<void> work() =>
      QueueWorker(app.container.make<QueueManager>())
          .run(const WorkerOptions(stopWhenEmpty: true));

  Future<void> threeJobs() async {
    Context.add('worker', 'mails');
    for (var n = 0; n < 3; n++) {
      await app.container.make<QueueManager>().dispatch(_Noted(n));
    }
    await work();
    // What was there when the worker began, and nothing of the jobs or of
    // the listeners of their events.
    expect(Context.all(), {'worker': 'mails'});
    expect(Context.allHidden(), isEmpty);
    // A listener still finds what those before it added for the same job.
    expect(seen, List.filled(3, 'true 1 mails'));
  }

  test(
    'a worker keeps nothing of a job, in the scope of its command',
    () async {
      await boot();
      await app.run(threeJobs);
    },
  );

  test('nor outside any scope', () async {
    await boot();
    await threeJobs();
  });

  test('and an idle worker takes nothing away from another one', () async {
    await boot();
    Context.add('worker', 'mails');
    final manager = app.container.make<QueueManager>();
    await manager.dispatch(const _Noted(1, 100));
    const poll = Duration(milliseconds: 5);
    final busy = QueueWorker(manager), idle = QueueWorker(manager);
    addTearDown(() {
      busy.stop();
      idle.stop();
    });
    final both = [
      busy.run(const WorkerOptions(queues: ['default'], sleep: poll)),
      idle.run(const WorkerOptions(queues: ['other'], sleep: poll)),
    ];
    while (seen.isEmpty) {
      await Future<void>.delayed(poll);
    }
    busy.stop();
    await both.first;
    // The listener of `JobProcessing` was in the same context.
    expect(seen, ['true 1 mails']);

    // Nor what other code adds while it waits for a job.
    Context.add('region', 'bali');
    await Future<void>.delayed(poll * 10);
    expect(Context.all(), {'worker': 'mails', 'region': 'bali'});
    idle.stop();
    await both.last;
  });

  test('nor the scheduler of the conditions of its tasks', () async {
    await boot();
    Context.add('scheduler', 'one');
    var now = DateTime.utc(2026, 12, 29, 8);
    var asked = 0;
    late Scheduler scheduler;
    final kept = <Object?>[];
    final schedule = Schedule()
      ..call(() => Context.add('task-$asked', true)).everyMinute().when(() {
        kept.add(Context.all().keys.toList());
        Context.add('asked-${++asked}', true);
        if (asked == 3) {
          scheduler.stop();
        }
        now = now.add(const Duration(minutes: 1));
        return true;
      });
    scheduler = Scheduler(
      schedule,
      environment: 'testing',
      container: app.container,
      clock: () => now,
    );
    await scheduler.work(tick: const Duration(milliseconds: 5));
    expect(kept, List.filled(3, ['scheduler']));
  });
}

final class _Noted extends Job {
  const _Noted(this.n, [this.ms = 0]);

  final int n;
  final int ms;

  @override
  String get jobName => 'noted';

  @override
  Map<String, Object?> toJson() => {'n': n, 'ms': ms};

  @override
  Future<void> handle(JobContext ctx) async {
    Context.add('job-$n', true);
    await Future<void>.delayed(Duration(milliseconds: ms));
  }
}
