import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';

import 'queue_trace.dart';

/// Where a process of a story finds the queue and `failed_jobs`.
typedef Place = ({
  String who,
  String redis,
  String direct,
  String log,
  String prefix,
  RedisQueueEngine engine,
  Duration retryAfter,
  String dir,
});

/// How the handler of a worker ends; [wait] when it is told to.
enum Ending { done, throws, givesUp, wait }

final class _Traced extends Job {
  const _Traced();

  /// What the handler does in this isolate, and when it is told how to end.
  static Ending ending = Ending.done;
  static Completer<Ending> told = Completer();

  @override
  String get jobName => 'traced';

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) async {
    switch (ending == Ending.wait ? await told.future : ending) {
      case Ending.throws:
        throw StateError('again');
      case Ending.givesUp:
        ctx.fail(StateError('for good'));
      case Ending.done || Ending.wait:
    }
  }
}

/// The job of a story.
const Job tracedJob = _Traced();

/// An application on the queue of [place], and what ends it.
Future<(Application, Future<void> Function())> bootTraced(Place place) async {
  final direct = RedisClient(RedisConnectionConfig.fromUrl(place.direct));
  Future<void> append(List<Object?> step) => direct.command([
    'RPUSH',
    place.log,
    jsonEncode({'who': place.who, 'step': step}),
  ]);
  final app = Application.configure(basePath: place.dir)
      .withRedis()
      .withEnv({
        'APP_ENV': 'testing',
        'DB_CONNECTION': 'sqlite',
        'DB_DATABASE': '${place.dir}${Platform.pathSeparator}app.sqlite',
        'QUEUE_CONNECTION': 'jobs',
        'QUEUE_UNIQUE_LOCK_STORE': 'memory',
        'REDIS_URL': place.redis,
        // A command that is held is not a server that is gone.
        'REDIS_COMMAND_TIMEOUT': '60',
      })
      .withLogLevel(LogLevel.critical)
      .withDatabaseDriver(
        'sqlite',
        (name, connection) =>
            TracingSqlite(SqliteDriver.fromConfig(name, connection), append),
      )
      .withQueueDriver(
        'jobs',
        (c) => RedisQueue(
          c.make<RedisManager>().connection(),
          prefix: place.prefix,
          retryAfter: place.retryAfter,
          engine: place.engine,
        ),
      )
      .withJobs([JobDefinition('traced', (_) => const _Traced())])
      .create();
  await app.boot();
  app.container.make<EventDispatcher>()
    ..listen<JobProcessed>((_) => append(['announce', 'ok']))
    ..listen<JobFailed>((_) => append(['announce', 'failed']));
  return (
    app,
    () async {
      await app.shutdown();
      await direct.close();
    },
  );
}

typedef _Order = ({int tries, Duration backoff, Ending ending});

/// `queue:work` in an isolate of its own, as Horizon runs it, one job at a
/// time.
final class TracedWorker {
  TracedWorker._(this.proxy, this._isolate, this._messages, this._exit);

  /// Starts the worker that [proxy] is of.
  static Future<TracedWorker> start(TracingProxy proxy, Place place) async {
    final messages = ReceivePort();
    final exit = ReceivePort();
    final isolate = await Isolate.spawn(
      _work,
      (place, messages.sendPort),
      onExit: exit.sendPort,
      onError: messages.sendPort,
    );
    final worker = TracedWorker._(proxy, isolate, messages, exit);
    messages.listen(worker._hear);
    worker._orders = await worker._ready.future;
    return worker;
  }

  /// The worker's way to Redis.
  final TracingProxy proxy;
  final Isolate _isolate;
  final ReceivePort _messages;
  final ReceivePort _exit;
  late final SendPort _orders;
  final Completer<SendPort> _ready = Completer();
  Completer<(int, String)> _reserved = Completer();
  Completer<void> _extended = Completer();
  Completer<void> _ended = Completer();
  bool _gone = false;

  void _hear(Object? message) {
    switch (message) {
      case final SendPort orders:
        _ready.complete(orders);
      case (final int attempts, final String reservation):
        _reserved.complete((attempts, reservation));
      case 'extended':
        if (!_extended.isCompleted) {
          _extended.complete();
        }
      case 'ended':
        _ended.complete();
      case [final Object error, final Object? stack]:
        throw StateError('Worker ${proxy.who}: $error\n$stack');
    }
  }

  /// Asks for a job until there is one, and works on it.
  void work(
    Ending ending, {
    required int tries,
    Duration backoff = Duration.zero,
  }) {
    _reserved = Completer();
    _extended = Completer();
    _ended = Completer();
    _orders.send((tries: tries, backoff: backoff, ending: ending));
  }

  /// It has a job: the attempt and the reservation.
  Future<(int, String)> get reserved => _reserved.future;

  /// It has asked for more time and got it.
  Future<void> get extended => _extended.future;

  /// It is through with the job.
  Future<void> get ended => _ended.future;

  /// How a handler that waits ends.
  void end(Ending ending) => _orders.send(ending);

  /// The isolate is killed, as Horizon does it; [append] writes that down.
  Future<void> crash(Future<void> Function(List<Object?> step) append) async {
    await proxy.stop();
    await _kill();
    await append(['crash']);
  }

  Future<void> _kill() async {
    if (!_gone) {
      _gone = true;
      _isolate.kill(priority: Isolate.immediate);
      await _exit.first;
      _messages.close();
    }
  }

  /// Ends the worker, whatever it does.
  Future<void> stop() async {
    await _kill();
    await proxy.close();
  }
}

Future<void> _work((Place, SendPort) given) async {
  final (place, tell) = given;
  final (app, _) = await bootTraced(place);
  final orders = ReceivePort();
  tell.send(orders.sendPort);
  await for (final order in orders) {
    if (order is Ending) {
      _Traced.told.complete(order);
      continue;
    }
    final (:tries, :backoff, :ending) = order as _Order;
    _Traced.ending = ending;
    _Traced.told = Completer();
    unawaited(
      app.run(() async {
        final options = WorkerOptions(
          tries: tries,
          backoff: [backoff],
          onReserved: (job) => tell.send((job.attempts, job.reservation!)),
          onReservationExtended: (_, _) => tell.send('extended'),
        );
        while (!await QueueWorker(Queue.manager)
            .runNextJob(Queue.connection(), options)) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        tell.send('ended');
      }),
    );
  }
}
