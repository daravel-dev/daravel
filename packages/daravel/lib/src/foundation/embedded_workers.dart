part of 'application.dart';

/// What an embedded isolate runs next to the HTTP server.
enum EmbeddedRole {
  /// `queue:work` on `SERVER_EMBED_QUEUES` (default: the default queue),
  /// or one isolate per worker of [EmbeddedWorkers.queueWorkers]
  /// (`SERVER_EMBED_QUEUE_WORKERS`).
  queue,

  /// `schedule:work`.
  scheduler,
}

/// Queue worker and scheduler isolates started by [Application.serveWith]
/// (`serve --embed-queue --embed-scheduler`), so one process can serve HTTP,
/// process jobs and run the schedule without supervisord or cron.
///
/// Each role runs its own application in its own isolate, so a slow job
/// never blocks the HTTP event loop. An isolate that ends on its own (a
/// queue worker restarting after `queue:restart` or a timed-out job) is
/// started again at once. One that crashes is started again after
/// [crashDelay]: a second per crash in the last minute, and a minute
/// between attempts, each logged as an error, once there were more than
/// [maxCrashesPerMinute]; it is never given up while the server runs.
/// Uncaught asynchronous errors inside an isolate are logged, not fatal.
/// [stop] asks each isolate to finish its current job or tick and waits up
/// to the shutdown timeout before killing it.
///
/// The queue role is one worker on `SERVER_EMBED_QUEUES`, or with
/// [queueWorkers] (`SERVER_EMBED_QUEUE_WORKERS=webhooks,messages;media*2`)
/// one isolate per worker of each group, named `queue:1`, `queue:2` and so
/// on: each is started again, backed off and stopped on its own, as the
/// one worker is, and all stop within the same timeout (#493).
///
/// [Application.serveWith] manages it; custom entrypoints can use it too.
final class EmbeddedWorkers {
  /// Runs the [roles] (queue worker, scheduler) and the [custom] isolates
  /// (`withEmbeddedWorker`) of applications from [factory] beside the HTTP
  /// server.
  EmbeddedWorkers(
    this.factory, {
    required List<EmbeddedRole> roles,
    List<String> custom = const <String>[],
    List<EmbeddedQueueWorkers> queueWorkers = const <EmbeddedQueueWorkers>[],
    required this.logger,
    this.commandRunner,
    this.coordinator,
    this.terminateSession,
    this.crashDelay = defaultCrashDelay,
    this.environment = const <String, String>{},
  }) : roles = List.unmodifiable(roles),
       custom = List.unmodifiable(custom),
       queueWorkers = List.unmodifiable(queueWorkers) {
    // Each isolate is known by its name: a second one would be neither
    // stopped nor waited for.
    final names = <String>{};
    for (final role in roles) {
      if (!names.add(role.name)) {
        throw ArgumentError.value(role, 'roles', 'is listed twice');
      }
    }
    for (final name in custom) {
      if (!names.add(name)) {
        throw ArgumentError.value(name, 'custom', 'is listed twice');
      }
    }
  }

  /// Put in the environment of every embedded application before it boots,
  /// over its own values: the numbers `APP_ISOLATES=auto` and
  /// `DB_POOL_SIZE=auto` stand for in the server ([Application.serverSizing]).
  final Map<String, String> environment;

  /// Builds each role's application.
  final ApplicationFactory factory;

  /// The roles run.
  final List<EmbeddedRole> roles;

  /// The queue workers of the queue role, one isolate per worker of each
  /// group (`SERVER_EMBED_QUEUE_WORKERS`); empty for one worker on
  /// `SERVER_EMBED_QUEUES`.
  final List<EmbeddedQueueWorkers> queueWorkers;

  // The queues of each queue worker of [queueWorkers], by isolate name.
  final Map<String, List<String>> _queuesOf = {};

  /// The embedded workers registered with
  /// [ApplicationBuilder.withEmbeddedWorker] that run, by name.
  final List<String> custom;

  /// Logs starts, crashes and stops.
  final Logger logger;

  /// Runs the scheduled commands.
  ScheduleCommandRunner? commandRunner;

  /// The server's coordinator (`Coordinator.listen()`), so the embedded
  /// isolates share its `process` cache store, rate limits and locks with
  /// the HTTP workers: a token a job revokes is refused by the server, a
  /// limit a scheduled task raises holds for the next request. Without it
  /// each isolate has a coordinator of its own.
  final SendPort? coordinator;

  /// Ends a server session of a database connection, as
  /// [Supervisor.terminateSession]: those that an isolate leaves open when it
  /// is killed by [stop], when it dies, or when it ends without having closed
  /// them. Without it they are left, with a warning. Known are those of the
  /// application's own [DatabaseManager], as of the last report (one a
  /// second, and none while the application is released).
  ///
  /// [stop] waits for the endings, also past its timeout: up to 5 seconds a
  /// session, one after another on a connection, and up to 20 in all for one
  /// that does not answer, which leaves the others of its connection.
  final Future<bool> Function(
    String connection,
    String id,
    bool Function() proceed,
  )?
  terminateSession;

  /// What ends them, for the supervisor of the same server to share.
  @internal
  late final SessionEndings endings = SessionEndings(logger, terminateSession);

  /// Ends what [embedded] last reported open, once.
  void _endSessions(String name, _EmbeddedIsolate? embedded, String why) {
    final open = embedded?.open;
    embedded?.open = null;
    if (open != null) {
      endings.endLater(
        'the embedded $name isolate',
        why,
        sessions: open.sessions,
        sqliteFiles: open.sqliteFiles,
      );
    }
  }

  /// The wait before starting a role again after its isolate crashed, given
  /// how many times it crashed in the last minute ([defaultCrashDelay]).
  final Duration Function(int crashes) crashDelay;

  final Map<String, _EmbeddedIsolate> _running = {};
  final Map<String, List<DateTime>> _crashes = {};
  // Isolates being spawned (settled futures, made in the spawning zone, so
  // a stop from another zone hears of them too), and respawns waiting for
  // their delay: stop() waits for the first, within its timeout, and
  // cancels the second.
  final Map<String, Future<void>> _spawning = {};

  /// For tests: awaited once an isolate is spawned, before it is known or
  /// runs, so a test can end a spawn after [stop] gave up waiting.
  @internal
  Future<void> Function(String name)? spawned;
  final Set<Timer> _respawns = {};
  bool _stopping = false;
  // Once stop() has taken its list, an isolate whose spawn ends is killed
  // at once: nothing would stop or wait for it.
  bool _late = false;
  // stop()'s clock and timeout: an isolate whose spawn ends past it is
  // killed, also before the timeout's timer has run.
  Stopwatch? _stopClock;
  Duration _stopBudget = Duration.zero;
  bool get _pastDeadline => switch (_stopClock) {
    final clock? => clock.elapsed >= _stopBudget,
    null => false,
  };

  /// Crashes in a minute beyond which a role is started only once a minute.
  static const int maxCrashesPerMinute = 5;

  /// A second per crash in the last minute; a minute past
  /// [maxCrashesPerMinute].
  static Duration defaultCrashDelay(int crashes) =>
      crashes > maxCrashesPerMinute
      ? const Duration(minutes: 1)
      : Duration(seconds: crashes);

  /// Starts every role in its own isolate, and each queue worker of
  /// [queueWorkers] in one of its own.
  Future<void> start() async {
    for (final role in roles) {
      if (role == EmbeddedRole.queue && queueWorkers.isNotEmpty) {
        var number = 0;
        for (final group in queueWorkers) {
          for (var i = 0; i < group.processes; i++) {
            final name = '${role.name}:${++number}';
            _queuesOf[name] = group.queues;
            await _spawn(name, role);
          }
        }
        continue;
      }
      await _spawn(role.name, role);
    }
    for (final name in custom) {
      await _spawn(name, null);
    }
  }

  /// As [start], but every isolate waits, its application booted, until
  /// [release]: a server that takes over from another one runs no job and no
  /// tick before it has. Completes once all of them wait, so that none is
  /// slow to begin then, or [within] that time at the latest; one that ended
  /// is not waited for.
  @internal
  Future<void> startHeld({required Duration within}) async {
    _held = true;
    await start();
    await Future.wait([for (final embedded in _running.values) embedded.booted])
        .timeout(within, onTimeout: () => const <void>[]);
  }

  /// Lets the isolates of [startHeld] begin, those started later too.
  @internal
  void release() {
    _held = false;
    _letIn(true);
  }

  bool _held = false;

  /// Where the isolates that wait hear whether to begin.
  final Map<String, SendPort> _gates = {};

  // Read and cleared at once: nothing is sent twice.
  void _letIn(bool begin) {
    for (final gate in _gates.values) {
      gate.send(begin);
    }
    _gates.clear();
  }

  /// Sends [message] to the custom embedded worker [name]: its
  /// [EmbeddedControl.messages] receives it (sendable values only, as
  /// through any [SendPort]). Nothing happens when it is not running.
  Future<void> send(String name, Object? message) async {
    final embedded = custom.contains(name) ? _running[name] : null;
    if (embedded != null) {
      (await embedded.inbox.orEnd)?.send(_EmbeddedMessage(message));
    }
  }

  Future<void> _spawn(String name, EmbeddedRole? role) {
    if (_stopping) {
      return Future.value();
    }
    final spawning = _spawnIsolate(name, role);
    final settled = spawning.then<void>((_) {}, onError: (Object _) {});
    _spawning[name] = settled;
    unawaited(
      settled.whenComplete(() {
        if (identical(_spawning[name], settled)) {
          _spawning.remove(name);
        }
      }),
    );
    return spawning;
  }

  Future<void> _spawnIsolate(String name, EmbeddedRole? role) async {
    // One port for the isolate's messages and its exit: they arrive in the
    // order they were sent, so the outcome is known when the exit is.
    final control = ReceivePort();
    final Isolate isolate;
    try {
      isolate = await Isolate.spawn(
        _embeddedMain,
        _EmbeddedStart(
          factory,
          name,
          role,
          control.sendPort,
          commandRunner,
          coordinator,
          environment,
          _queuesOf[name],
          held: _held,
        ),
        onExit: control.sendPort,
        debugName: 'daravel-$name',
        // Runs once it is known, or never: one whose spawn ends after a
        // stop gave up waiting is killed before it runs any code.
        paused: true,
      );
    } on Object catch (error) {
      control.close();
      if (error is! ArgumentError || commandRunner == null) {
        rethrow;
      }
      // The CLI's command runner could not be sent to the isolate.
      logger.warning(
        'Scheduled commands are unavailable in the embedded scheduler: '
        '$error',
      );
      commandRunner = null;
      if (_stopping) {
        return;
      }
      return _spawnIsolate(name, role);
    }
    try {
      await spawned?.call(name);
    } on Object {
      // The paused isolate would keep the process alive.
      isolate.kill(priority: Isolate.immediate);
      control.close();
      rethrow;
    }
    if (_late || _pastDeadline) {
      isolate.kill(priority: Isolate.immediate);
      control.close();
      logger.debug(
        'Embedded $name isolate spawned after the stop; killed before it ran.',
      );
      return;
    }
    final resume = isolate.pauseCapability!;
    final inbox = Completer<SendPort>();
    // Until the isolate says otherwise (it ended on its own), an exit is a
    // crash: an isolate killed by an error sends nothing.
    var outcome = _EmbeddedOutcome.crashed;
    final done = Completer<void>();
    final booted = Completer<void>();
    control.listen((message) {
      if (message is SendPort) {
        if (!inbox.isCompleted) {
          inbox.complete(message);
        }
      } else if (message is _EmbeddedGate) {
        booted.complete();
        _gates[name] = message.port;
        if (_stopping || !_held) {
          _letIn(!_stopping);
        }
      } else if (message is _EmbeddedSessions) {
        _running[name]?.open = message;
      } else if (message is int) {
        _wasForced = _wasForced || (_stopping && message > 0);
      } else if (message is String) {
        outcome = _EmbeddedOutcome.values.byName(message);
      } else if (message == null) {
        control.close();
        final ended = _running.remove(name);
        _endSessions(
          name,
          ended,
          ended?.killed ?? false
              ? 'killed at the stop'
              : outcome == _EmbeddedOutcome.crashed
              ? 'crashed'
              : 'ended',
        );
        _gates.remove(name);
        done.complete();
        if (!booted.isCompleted) {
          booted.complete();
        }
        if (!_stopping) {
          _exited(name, role, outcome);
        }
      }
    });
    _running[name] = _EmbeddedIsolate(
      isolate,
      EmbeddedInbox(inbox.future, done.future),
      done.future,
      booted.future,
    );
    isolate.resume(resume);
    final queues = _queuesOf[name];
    logger.info(
      queues == null
          ? 'Embedded $name isolate started.'
          : 'Embedded $name isolate started (queues: ${queues.join(',')}).',
    );
  }

  void _exited(String name, EmbeddedRole? role, _EmbeddedOutcome outcome) {
    if (outcome == _EmbeddedOutcome.stopped) {
      // A restart the worker asked for (queue:restart, a timed-out job):
      // not a crash, and not counted against the role.
      logger.info('Embedded $name isolate ended; starting it again.');
      _respawn(name, role);
      return;
    }
    final now = DateTime.now();
    final recent = (_crashes[name] ??= [])
      ..removeWhere((t) => now.difference(t) > const Duration(minutes: 1))
      ..add(now);
    final delay = crashDelay(recent.length);
    final command = switch (role) {
      EmbeddedRole.queue => switch (_queuesOf[name]) {
        final queues? => 'queue:work --queue=${queues.join(',')}',
        null => 'queue:work',
      },
      EmbeddedRole.scheduler => 'schedule:work',
      null => 'serve --embed-worker=$name',
    };
    logger.error(
      recent.length > maxCrashesPerMinute
          ? 'Embedded $name isolate crashed ${recent.length} times in '
                'a minute; starting it again in ${delay.inSeconds}s. Run '
                '`dartisan $command` to see the error.'
          : 'Embedded $name isolate crashed; starting it again in '
                '${delay.inSeconds}s.',
    );
    late final Timer respawn;
    respawn = Timer(delay, () {
      _respawns.remove(respawn);
      _respawn(name, role);
    });
    _respawns.add(respawn);
  }

  /// Starts [name] again; a spawn that fails is logged and counts as a
  /// crash, so it is tried again after the crash delay.
  void _respawn(String name, EmbeddedRole? role) {
    unawaited(
      _spawn(name, role).then<void>(
        (_) {},
        onError: (Object error, StackTrace stackTrace) {
          logger.error(
            'Embedded $name isolate could not be started again',
            error: error,
            stackTrace: stackTrace,
          );
          if (!_stopping) {
            _exited(name, role, _EmbeddedOutcome.crashed);
          }
        },
      ),
    );
  }

  /// Asks every isolate to stop after its current job or tick (the
  /// scheduler waits up to three quarters of the time left for its running
  /// tasks), and kills the ones still running [timeout] after the call: one
  /// budget, also for an isolate still being spawned.
  ///
  /// A second call waits for the first one's stop, with its timeout; a
  /// failure reaches the first caller only.
  Future<void> stop({Duration timeout = const Duration(seconds: 30)}) {
    if (_stopped case final stopping?) {
      return stopping;
    }
    final first = _stop(timeout);
    // Never completes with an error: a caller in another error zone would
    // not hear of it and wait forever.
    _stopped = first.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return first;
  }

  Future<void>? _stopped;

  /// How long the end of a killed isolate is waited for: only one that stands
  /// in a native call takes longer.
  static const Duration _killAllowance = Duration(seconds: 2);

  /// Whether the stop cut work off because its time was over: an isolate was
  /// killed, or the scheduler gave its tasks up.
  @internal
  bool get wasForced => _wasForced;
  bool _wasForced = false;

  Future<void> _stop(Duration timeout) async {
    _stopping = true;
    _letIn(false);
    for (final respawn in _respawns) {
      respawn.cancel();
    }
    _respawns.clear();
    final clock = _stopClock = Stopwatch()..start();
    _stopBudget = timeout;
    Duration left() {
      final rest = timeout - clock.elapsed;
      return rest.isNegative ? Duration.zero : rest;
    }

    Future<void> stopOne(_EmbeddedIsolate embedded) async {
      final inbox = await embedded.inbox.orEnd;
      // Three quarters of the time left, for the scheduler to wait on the
      // tasks under way and release their locks before it is killed.
      inbox?.send(left().inMilliseconds * 3 ~/ 4);
      await embedded.done;
    }

    // The running ones are asked at once; one still being spawned as soon
    // as it runs, within the same timeout.
    // A spawn that has just ended can still be listed as spawning: it is
    // asked once, as a running one.
    final running = Map.of(_running);
    final spawning = Map.of(_spawning);
    await Future.wait<void>([
      for (final embedded in running.values) stopOne(embedded),
      for (final MapEntry(key: name, value: spawn) in spawning.entries)
        if (!running.containsKey(name))
          spawn.then<void>((_) async {
            if (_running[name] case final embedded?) {
              await stopOne(embedded);
            }
          }),
    ]).timeout(
      left(),
      onTimeout: () async {
        _late = true;
        _wasForced = _wasForced || _running.isNotEmpty;
        final killed = Map.of(_running);
        for (final MapEntry(key: name, value: embedded) in killed.entries) {
          logger.warning(
            'Embedded $name isolate did not stop in time; killing it.',
          );
          embedded
            ..killed = true
            ..isolate.kill(priority: Isolate.immediate);
        }
        // An application that goes on after stop() (a test, a host embedding
        // the server) would otherwise keep their sessions (#207). Their exits
        // end them: a last report may still be on its way.
        await Future.wait([for (final one in killed.values) one.done])
            .timeout(_killAllowance, onTimeout: () => const <void>[]);
        for (final MapEntry(key: name, value: embedded) in killed.entries) {
          _endSessions(name, embedded, 'killed at the stop');
        }
        return const <void>[];
      },
    );
    _late = true;
    await endings.finish();
  }
}

/// How an embedded isolate ended, as it reports it before exiting.
enum _EmbeddedOutcome {
  /// On its own: stopped, or a restart the worker asked for.
  stopped,

  /// With an error.
  crashed,
}

final class _EmbeddedIsolate {
  _EmbeddedIsolate(this.isolate, this.inbox, this.done, this.booted);

  /// What it last said that it has open.
  _EmbeddedSessions? open;

  /// Whether the stop killed it.
  bool killed = false;

  final Isolate isolate;
  final EmbeddedInbox inbox;
  final Future<void> done;

  /// That it waits to begin ([EmbeddedWorkers.startHeld]), or ended.
  final Future<void> booted;
}

/// Where an embedded isolate takes messages.
@internal
final class EmbeddedInbox {
  /// The inbox of one that sends its [port] and is [done] when it ended.
  EmbeddedInbox(Future<SendPort> port, Future<void> done)
    : orEnd = Future.any<SendPort?>([port, done.then((_) => null)]);

  /// The port, or null for an isolate that ended before it sent it: it needs
  /// no message. One for all that ask: what waits for the end stays until
  /// then.
  final Future<SendPort?> orEnd;
}

/// What a custom embedded worker ([ApplicationBuilder.withEmbeddedWorker])
/// runs, in its own isolate, with its own booted application. The number
/// it returns is logged when not 0; either way the isolate ended on its
/// own and is started again unless the server is stopping. An error it
/// throws is a crash, started again after a backoff.
typedef EmbeddedWorkerEntry = Future<int> Function(
  Application app,
  EmbeddedControl control,
);

/// What a custom embedded worker gets from the server.
final class EmbeddedControl {
  EmbeddedControl._(this.messages, this.coordinator, this._stopping);

  /// Messages from the server: `'stop'` when it shuts down (then
  /// [stopping] completes too), and what [EmbeddedWorkers.send] sends.
  /// What came before the first listener is kept for it, in order, the
  /// last 256 at most (past them the oldest is dropped, and a warning
  /// logged once); once listened to, a broadcast stream: a later listener
  /// gets none of them, and what comes while nothing listens is dropped.
  final Stream<Object?> messages;

  /// The server's coordinator, shared with the HTTP workers (null when the
  /// isolate has a coordinator of its own); the application's
  /// `CoordinatorChannel` already talks to it.
  final SendPort? coordinator;

  final Completer<Duration> _stopping;

  /// Completes, with how long the worker has left to finish, when the
  /// server asks it to stop: return from the entry by then.
  Future<Duration> get stopping => _stopping.future;
}

/// How many messages sent before a custom embedded worker listens are kept
/// for it ([EmbeddedControl.messages]): the last ones.
const int _earlyMessageLimit = 256;

/// A message [EmbeddedWorkers.send] wraps, apart from the stop request.
final class _EmbeddedMessage {
  const _EmbeddedMessage(this.payload);

  final Object? payload;
}

/// What an isolate has open ([SessionReporter]), when that changes.
final class _EmbeddedSessions {
  const _EmbeddedSessions(this.sessions, this.sqliteFiles);

  final Map<String, List<String>> sessions;
  final List<String> sqliteFiles;
}

/// What an isolate that waits to begin sends: where to tell it.
final class _EmbeddedGate {
  const _EmbeddedGate(this.port);

  final SendPort port;
}

final class _EmbeddedStart {
  const _EmbeddedStart(
    this.factory,
    this.name,
    this.role,
    this.control,
    this.commands,
    this.coordinator,
    this.environment,
    this.queues, {
    required this.held,
  });

  final ApplicationFactory factory;
  final String name;
  final EmbeddedRole? role;
  final SendPort control;
  final ScheduleCommandRunner? commands;
  final SendPort? coordinator;
  final Map<String, String> environment;
  // A worker of SERVER_EMBED_QUEUE_WORKERS: its queues.
  final List<String>? queues;
  // Whether it begins only when it is told to.
  final bool held;

  /// Whether to begin: at once, or as the server says once it knows.
  Future<bool> letIn() async {
    if (!held) {
      return true;
    }
    final gate = ReceivePort();
    control.send(_EmbeddedGate(gate.sendPort));
    return await gate.first == true;
  }
}

Future<void> _embeddedMain(_EmbeddedStart start) async {
  SafeDirectories.install();
  final letGo = keepTimer();
  final inbox = ReceivePort();
  start.control.send(inbox.sendPort);
  var outcome = _EmbeddedOutcome.stopped;
  Application? app;
  SessionReporter? reporting;
  Scheduler? running;
  try {
    app = start.factory();
    if (start.environment.isNotEmpty) {
      app.overrideEnv(start.environment);
    }
    if (start.coordinator case final port?) {
      app.coordinator = RemoteCoordinatorChannel(port, worker: start.name);
    }
    final booted = app;
    reporting = SessionReporter(
      booted.container,
      (sessions, sqliteFiles) =>
          start.control.send(_EmbeddedSessions(sessions, sqliteFiles)),
    )..start();
    await booted.boot();
    // A fire-and-forget error (a listener, a background task, a lock
    // release) is logged; it used to end the isolate in the middle of a
    // job and count as a crash.
    await booted.container.runScoped<void>(
      'job',
      (_) async {
        if (!await start.letIn()) {
          return;
        }
        switch (start.role) {
          case null:
            final entry = booted._builder._embeddedWorkers[start.name];
            if (entry == null) {
              throw ConfigException(
                'Embedded worker [${start.name}] is not registered '
                '(withEmbeddedWorker).',
              );
            }
            // What comes before the entry first listens is kept for it: a
            // worker that starts something first (Horizon's master) lost a
            // `pause` sent meanwhile. Only the last few: one that never
            // listens must not keep every message it is sent. Later, as on
            // any broadcast stream, what comes while nothing listens is
            // dropped.
            final early = <Object?>[];
            var listened = false;
            var overflowed = false;
            late final StreamController<Object?> messages;
            messages = StreamController<Object?>.broadcast(
              onListen: () {
                if (listened) {
                  return;
                }
                listened = true;
                early.forEach(messages.add);
                early.clear();
              },
            );
            void deliver(Object? message) {
              if (listened) {
                messages.add(message);
                return;
              }
              if (early.length == _earlyMessageLimit) {
                early.removeAt(0);
                if (!overflowed) {
                  overflowed = true;
                  booted.logger.warning(
                    'Embedded ${start.name} does not listen to its '
                    'messages: only the last $_earlyMessageLimit sent '
                    'before it does are kept.',
                  );
                }
              }
              early.add(message);
            }
            final stopping = Completer<Duration>();
            inbox.listen((message) {
              if (message is int) {
                if (!stopping.isCompleted) {
                  stopping.complete(Duration(milliseconds: message));
                }
                deliver('stop');
              } else if (message is _EmbeddedMessage) {
                deliver(message.payload);
              }
            });
            final code = await entry(
              booted,
              EmbeddedControl._(messages.stream, start.coordinator, stopping),
            );
            await messages.close();
            if (code != 0) {
              booted.logger.warning('Embedded ${start.name} ended with $code.');
            }
          case EmbeddedRole.queue:
            final worker = QueueWorker(
              booted.container.make<QueueManager>(),
              logger: booted.logger,
            );
            inbox.listen((_) => worker.stop());
            final queues =
                start.queues ??
                [
                  for (final queue
                      in (booted.env.maybeString('SERVER_EMBED_QUEUES') ??
                              booted.config.section<QueueConfig>().defaultQueue)
                          .split(','))
                    if (queue.trim().isNotEmpty) queue.trim(),
                ];
            await worker.run(WorkerOptions(queues: queues));
          case EmbeddedRole.scheduler:
            final scheduler = running =
                booted.scheduler(commandRunner: start.commands)
                  ..afterRestart =
                      'the embedded scheduler is started again by the '
                      'server, which serves on';
            inbox.listen(
              (message) => scheduler.stop(
                drain: message is int
                    ? Duration(milliseconds: message)
                    : Scheduler.defaultDrain,
              ),
            );
            await scheduler.work();
            start.control.send(scheduler.abandonedTasks);
        }
      },
      onUncaughtError: (error, stackTrace) => booted.logger.error(
        'Uncaught asynchronous error in the embedded ${start.name} '
        'isolate',
        error: error,
        stackTrace: stackTrace,
      ),
    );
  } catch (error, stackTrace) {
    outcome = _EmbeddedOutcome.crashed;
    try {
      app!.logger.error(
        'Embedded ${start.name} failed',
        error: error,
        stackTrace: stackTrace,
      );
    } catch (_) {
      stderr.writeln('Embedded ${start.name} failed: $error');
    }
  } finally {
    // A shutdown that never returns must not hold the isolate: it ends once
    // nothing is left in it, and is started again.
    letGo();
    inbox.close();
    // Its timer would hold the isolate too.
    reporting?.cancel();
    try {
      final shutdown = app?.shutdown();
      // A job waits for the end of this isolate, and of the handler in it.
      await (running?.restarting ?? false
          ? shutdown?.timeout(Scheduler.cleanupTimeout)
          : shutdown);
    } catch (_) {
      // Already reported, or nothing to release.
    }
    // What is open now stays open: the exit closes nothing.
    reporting?.report();
  }
  Isolate.exit(start.control, outcome.name);
}
