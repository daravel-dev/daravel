import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final List<String> _log = [];
JobMiddleware? _middleware;
Future<void> Function(JobContext ctx)? _during;

final class _Guarded extends Job {
  const _Guarded([this.attempts = 1]);

  final int attempts;

  @override
  String get jobName => 'guarded';

  @override
  int get tries => attempts;

  @override
  Duration get timeout => const Duration(milliseconds: 300);

  @override
  bool get deleteWhenMissingModels => true;

  @override
  List<JobMiddleware> get middleware => [?_middleware];

  @override
  Map<String, Object?> toJson() => {'attempts': attempts};

  @override
  Future<void> handle(JobContext ctx) async {
    _log.add('ran');
    await _during?.call(ctx);
  }
}

final class _Middleware implements JobMiddleware {
  const _Middleware(this.body);

  final Future<void> Function(JobNext next) body;

  @override
  Future<void> handle(JobContext ctx, Job job, JobNext next) => body(next);
}

/// A lock store that answers an acquire only when it is told to.
final class _SlowLocks implements CacheStore {
  final MemoryStore inner = MemoryStore();
  final Completer<void> answers = Completer<void>();

  @override
  StateScope get scope => inner.scope;
  @override
  Future<bool> acquireLock(String name, String owner, Duration ttl) async {
    await answers.future;
    return inner.acquireLock(name, owner, ttl);
  }

  @override
  Future<bool> releaseLock(String name, String owner) =>
      inner.releaseLock(name, owner);

  @override
  Object? noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

/// The timeout of a job is that of the attempt, middleware included, as
/// Laravel's alarm is. It was armed with the handler: a middleware that waited
/// for ever kept the job reserved for ever, and its worker from stopping.
void main() {
  late Application app;
  late _SlowLocks slow;

  setUp(() async {
    _log.clear();
    _middleware = null;
    _during = null;
    slow = _SlowLocks();
    final dir = Directory.systemTemp.createTempSync('daravel_mw_timeout_');
    app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_CONNECTION': 'sqlite',
          'DB_DATABASE': '${dir.path}${Platform.pathSeparator}app.sqlite',
          'QUEUE_CONNECTION': 'database',
          'QUEUE_UNIQUE_LOCK_STORE': 'memory',
          'QUEUE_SIGNAL_STORE': 'memory',
        })
        .withLogLevel(LogLevel.critical)
        .withCacheStore('slow', (_) => slow)
        .withJobs([
          JobDefinition(
            'guarded',
            (json) => _Guarded(json['attempts']! as int),
          ),
        ])
        .create();
    await app.boot();
    await app.run(
      () async => const CreateJobsTable().up(await Schema.builder()),
    );
    addTearDown(() async {
      await app.shutdown();
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException {
        // Windows may still hold the file.
      }
    });
  });

  /// Runs a worker; its exit code, within five seconds.
  Future<int> work({bool stops = false}) {
    final worker = QueueWorker(Queue.manager);
    if (stops) {
      Timer(const Duration(milliseconds: 50), worker.stop);
    }
    return worker
        .run(WorkerOptions(stopWhenEmpty: !stops))
        .timeout(const Duration(seconds: 5));
  }

  Future<List<FailedJob>> failed() => Queue.manager.processor.failedJobs.all();

  test('a middleware that never goes on: the job fails, and a worker told to '
      'stop stops', () async {
    await app.run(() async {
      _middleware = _Middleware((_) => Completer<void>().future);
      await Queue.push(const _Guarded());
      await work(stops: true);
      expect(_log, isEmpty);
      expect((await failed()).single.exception, contains('has timed out'));
      expect(await Queue.size('default'), 0);
    });
  });

  test('with tries left the job is released, and the worker ends for a fresh '
      'one', () async {
    await app.run(() async {
      _middleware = _Middleware((_) => Completer<void>().future);
      await Queue.push(const _Guarded(2));
      expect(await work(), 1);
      expect(await failed(), isEmpty);
      expect((await DB.table('jobs').first())!['reserved_at'], isNull);
    });
  });

  test(
    'a middleware that goes on too late does not start the handler',
    () async {
      await app.run(() async {
        final late = Completer<void>();
        Object? answered;
        final done = Completer<void>();
        _middleware = _Middleware((next) async {
          await late.future;
          try {
            await next();
          } on Object catch (error) {
            answered = error;
          }
          done.complete();
        });
        await Queue.push(const _Guarded());
        await work();
        expect(await failed(), hasLength(1));
        late.complete();
        await done.future;
        expect(answered, isA<TimeoutExceededException>());
        expect(_log, isEmpty);
      });
    },
  );

  test('a middleware that never returns once the handler has', () async {
    await app.run(() async {
      _middleware = _Middleware((next) async {
        await next();
        await Completer<void>().future;
      });
      await Queue.push(const _Guarded());
      await work();
      expect(_log, ['ran']);
      expect((await failed()).single.exception, contains('has timed out'));
    });
  });

  test('the two share the time', () async {
    await app.run(() async {
      const most = Duration(milliseconds: 200);
      _middleware = _Middleware((next) async {
        // Busy and not waiting: on a machine that halts here the job's timer
        // would come first, and the handler would not begin.
        sleep(most);
        await next();
      });
      _during = (ctx) async {
        final left = ctx.cancellation.remaining!;
        _log.add('less ${left < most}');
        await Future<void>.delayed(most);
      };
      await Queue.push(const _Guarded());
      await work();
      expect(_log, ['ran', 'less true']);
      expect((await failed()).single.exception, contains('has timed out'));
    });
  });

  test('a middleware around a handler past its timeout hears of it, and can '
      'clean up', () async {
    await app.run(() async {
      _middleware = _Middleware((next) async {
        try {
          await next();
        } on TimeoutExceededException {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          _log.add('cleaned up');
          rethrow;
        }
      });
      _during = (_) => Completer<void>().future;
      await Queue.push(const _Guarded());
      await work();
      expect(_log, ['ran', 'cleaned up']);
      expect(await failed(), hasLength(1));
    });
  });

  test('WithoutOverlapping whose lock store answers too late gives the lock '
      'back', () async {
    await app.run(() async {
      _middleware = const WithoutOverlapping('k', store: 'slow');
      await Queue.push(const _Guarded());
      await work();
      expect(await failed(), hasLength(1));
      slow.answers.complete();
      await pumpEventQueue();
      expect(_log, isEmpty);
      final key = QueueLockKeys.overlap('_Guarded', 'k');
      expect(await Cache.store('slow').lock(key).acquire(), isTrue);
    });
  });

  /// Runs one job whose middleware does [then] with the timeout it hears of.
  Future<List<JobProcessed>> swallow(
    int tries,
    void Function(JobContext ctx) then,
  ) async {
    final processed = <JobProcessed>[];
    app.container.make<EventDispatcher>().listen<JobProcessed>(processed.add);
    late JobContext running;
    _middleware = _Middleware((next) async {
      try {
        await next();
      } on TimeoutException {
        then(running);
      }
    });
    _during = (ctx) {
      running = ctx;
      return Completer<void>().future;
    };
    await Queue.push(_Guarded(tries));
    expect(await work(), tries == 1 ? 0 : 1);
    return processed;
  }

  test('a middleware that catches the timeout of the job does not make it a '
      'job that is done', () async {
    await app.run(() async {
      expect(await swallow(1, (_) {}), isEmpty);
      expect((await failed()).single.exception, contains('has timed out'));
      expect(await Queue.size('default'), 0);
    });
  });

  test('with tries left it is tried again, by another worker', () async {
    await app.run(() async {
      expect(await swallow(2, (_) {}), isEmpty);
      expect(await failed(), isEmpty);
      expect((await DB.table('jobs').first())!['reserved_at'], isNull);
    });
  });

  test('also when it releases the job: the handler still runs here', () async {
    await app.run(() async {
      await swallow(2, (ctx) => ctx.release());
      expect((await DB.table('jobs').first())!['reserved_at'], isNull);
    });
  });

  test('what a middleware throws instead does not change it', () async {
    await app.run(() async {
      Never missing(JobContext _) => throw ModelNotFoundException('Order', [1]);
      expect(await swallow(2, missing), isEmpty);
      expect(await failed(), isEmpty);
      expect((await DB.table('jobs').first())!['reserved_at'], isNull);
      await DB.table('jobs').delete();

      expect(await swallow(1, missing), isEmpty);
      expect((await failed()).single.exception, contains('has timed out'));
      expect(await Queue.size('default'), 0);
    });
  });

  test('one that is dropped stays so when the middleware throws after '
      'that', () async {
    await app.run(() async {
      for (final error in [
        ModelNotFoundException('Order', [1]),
        StateError('cleaning up'),
        TimeoutException('again'),
      ]) {
        final processed = await swallow(1, (ctx) {
          ctx.delete();
          throw error;
        });
        expect(processed, isEmpty);
        expect(await failed(), isEmpty, reason: '$error');
        expect(await Queue.size('default'), 0);
      }
    });
  });

  test('a middleware may drop a job that ran out of time', () async {
    await app.run(() async {
      expect(await swallow(1, (ctx) => ctx.delete()), isEmpty);
      expect(await failed(), isEmpty);
      expect(await Queue.size('default'), 0);
    });
  });
}
