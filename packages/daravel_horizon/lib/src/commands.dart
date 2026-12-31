import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:meta/meta.dart';

import 'config.dart';
import 'maintenance.dart';
import 'events.dart';
import 'master.dart';
import 'routes.dart';
import 'setup.dart' show HorizonRoutes, horizonKillPolicy;
import 'signals.dart';
import 'store/database_store.dart';
import 'store/horizon_store.dart';
import 'store/process_store.dart';

/// The `horizon:*` commands, for `bootstrap/commands.dart`:
///
/// ```dart
/// final List<CommandFactory> commands = [...horizonCommands];
/// ```
const List<CommandFactory> horizonCommands = [
  HorizonCommand.new,
  HorizonStatusCommand.new,
  HorizonListCommand.new,
  HorizonSupervisorsCommand.new,
  HorizonPauseCommand.new,
  HorizonContinueCommand.new,
  HorizonPauseSupervisorCommand.new,
  HorizonContinueSupervisorCommand.new,
  HorizonTerminateCommand.new,
  HorizonClearCommand.new,
  HorizonForgetCommand.new,
  HorizonSnapshotCommand.new,
  HorizonPruneCommand.new,
];

/// `horizon:snapshot`: the running Horizon takes a metric snapshot (per job
/// and queue; the dashboard's Metrics tab). Schedule it every five
/// minutes, as Laravel Horizon's.
final class HorizonSnapshotCommand extends _SignalCommand {
  /// The `dartisan horizon:snapshot` command.
  HorizonSnapshotCommand(super.createApp);

  @override
  String get name => 'horizon:snapshot';

  @override
  String get description => 'Stores a snapshot of the queue metrics.';

  @override
  String get command => 'snapshot';

  @override
  String get done => 'Sent snapshot to Horizon.';
}

/// The options of the dashboard server: the request limits and timeouts
/// `serve` reads from the environment (`HTTP_MAX_*`, `HTTP_*_TIMEOUT`,
/// `SHUTDOWN_TIMEOUT`, ...) on [host] and [port], leaving the signals to the
/// command. Throws for a value `serve` refuses.
ServeOptions _dashboardOptions(Application app, String host, int port) =>
    ServeOptions.fromEnv(app.env, host: host, port: port, handleSignals: false);

String _name(Application app) =>
    app.config.section<HorizonConfig>().name ?? 'horizon';

CacheRepository? _signals(Application app) =>
    app.container.make<QueueManager>().signalStore;

/// `horizon`: runs the supervisors in this process until `SIGINT`,
/// `SIGTERM` or `horizon:terminate`, as Laravel's `php artisan horizon`.
/// For one process serving HTTP and queues, use `serve --embed-worker=horizon`
/// instead.
final class HorizonCommand extends DaravelCommand {
  /// The `dartisan horizon` command.
  HorizonCommand(super.createApp) {
    argParser.addOption(
      'dashboard',
      valueHelp: '[host]:port',
      help:
          'Also serve the dashboard (and only it) on this address, for a '
          'Horizon that runs apart from the HTTP server (`:8090`).',
    );
  }

  /// `host:port` or `:port` (the host then `127.0.0.1`); null when not an
  /// address.
  static (String, int)? parseAddress(String value) {
    final colon = value.lastIndexOf(':');
    final port = int.tryParse(value.substring(colon + 1));
    if (colon < 0 || port == null || port < 0 || port > 65535) {
      return null;
    }
    final host = value.substring(0, colon);
    return (host.isEmpty ? '127.0.0.1' : host, port);
  }

  /// A server answering only the dashboard's routes of [app], on [host]
  /// and [port], with the application's middleware and error pages and the
  /// request limits and timeouts `serve` reads from the environment. Under
  /// `APP_ENV=production` without `APP_KEY` it throws a [ConfigException]
  /// before binding ([Application.ensureAppKey]), as `serve` does.
  static Future<ServerEngine> serveDashboard(
    Application app, {
    required String host,
    required int port,
  }) async {
    app.ensureAppKey();
    final routes = app.container.make<HorizonRoutes>();
    final router = Router();
    HorizonDashboard.routes(
      router,
      path: routes.path,
      middleware: routes.middleware,
    );
    router.compile(app.kernel.middleware);
    final engine = ServerEngine(
      app,
      _dashboardOptions(app, host, port),
      kernel: HttpKernel(
        router: router,
        middleware: app.kernel.middleware,
        exceptions: app.kernel.exceptions,
        logger: app.logger,
        cancelOnTimeout: app.kernel.cancelOnTimeout,
      ),
      logger: app.logger,
    );
    await engine.start();
    return engine;
  }

  @override
  String get name => 'horizon';

  @override
  String get description =>
      'Runs the Horizon supervisors and their worker isolates.';

  @override
  Future<int> run() => withApp((app) async {
    // ignore: invalid_use_of_internal_member (as the server does)
    app.giveBackMemory();
    final config = app.config.section<HorizonConfig>();
    if (!config.enabled) {
      stderr.writeln('Horizon is disabled (HORIZON_ENABLED=false).');
      return 1;
    }
    final dashboard = argResults!['dashboard'] as String?;
    final address = dashboard == null ? null : parseAddress(dashboard);
    if (dashboard != null && address == null) {
      usageException('--dashboard takes [host]:port, such as :8090.');
    }
    if (address case (final host, final port)) {
      // Before the supervisors start: the dashboard is an HTTP server, and
      // a limit `serve` would refuse stops it here too.
      app.ensureAppKey();
      _dashboardOptions(app, host, port);
    }
    final queues = app.container.make<QueueManager>();
    final channel = app.container.make<CoordinatorChannel>();
    final done = Completer<void>();
    final policy = await horizonKillPolicy(app);
    final sqlite = policy.restartAfterKill == 'sqlite_lock';
    var code = 0;
    // The workers reach this process's coordinator through a port, and an
    // open port keeps the isolate alive: the command closes the one it
    // opened, or the process would stay after `Horizon stopped.`.
    final coordinator = channel is LocalCoordinatorChannel
        ? channel.coordinator
        : null;
    final opensPort = coordinator != null && !coordinator.isListening;
    if (config.store == 'process' && address == null) {
      stderr.writeln('Warning: ${HorizonConfig.storeProcessWarning}');
    }
    if (sqlite) {
      final busy = HorizonConfig.sqliteBusyTimeout(app.config);
      stderr.writeln(
        [
          'Warning: ${HorizonConfig.sqliteWarning}',
          if (busy != null)
            HorizonConfig.sqliteLeaseNote(config.heartbeat, busy),
        ].join(' '),
      );
    }
    try {
      final master = HorizonMaster(
        createApp,
        config,
        driver: queues.connection,
        defaultConnection: queues.config.defaultConnection,
        logger: app.logger,
        coordinator: coordinator?.listen(),
        store: channel,
        horizonStore: horizonStoreOf(app.container),
        failedJobs: queues.processor.failedJobs,
        signals: queues.signalStore,
        isDownForMaintenance: queues.isDownForMaintenance,
        name: _name(app),
        onEvent: horizonEvents(app),
        failsAfterTimeout: queues.processor.failsAfterTimeout,
        onTerminate: () {
          if (!done.isCompleted) {
            done.complete();
          }
        },
        restartAfterKill: policy.restartAfterKill,
        terminateSession: policy.terminate,
        workerIdleTransactionTimeout: policy.idleTransactionTimeout,
        idleLease: HorizonConfig.idleLease(
          config.heartbeat,
          sqliteBusyTimeout: HorizonConfig.sqliteBusyTimeout(app.config),
        ),
        onRestartNeeded: () {
          // EX_TEMPFAIL: restart this process, which frees the locks.
          code = 75;
          if (!done.isCompleted) {
            done.complete();
          }
        },
      )..shutdownTimeout = config.shutdownTimeout;
      await master.start();
      stdout.writeln(
        'Horizon started: ${[for (final p in config.plans) p.name.value].join(', ')}.',
      );
      ServerEngine? server;
      if (address case (final host, final port)) {
        try {
          server = await serveDashboard(app, host: host, port: port);
        } on Object {
          // A port in use: nobody else would stop the workers.
          await master.stop(timeout: config.shutdownTimeout);
          rethrow;
        }
        stdout.writeln(
          'Dashboard: http://$host:${server.port}'
          '${app.container.make<HorizonRoutes>().path}',
        );
      }
      final signals = [
        ProcessSignal.sigint.watch(),
        if (!Platform.isWindows) ProcessSignal.sigterm.watch(),
      ];
      final subscriptions = [
        for (final signal in signals)
          signal.listen((_) {
            if (!done.isCompleted) {
              done.complete();
            }
          }),
      ];
      await done.future;
      for (final s in subscriptions) {
        await s.cancel();
      }
      // The dashboard drains while the master stops, and does not hold
      // it: a request of the dashboard still in flight when the master
      // has stopped is closed.
      final draining = server?.stop();
      try {
        await master.stop(
          timeout: code == 75 ? config.killGrace : config.shutdownTimeout,
        );
      } finally {
        await server?.stop(force: true);
        await draining;
      }
      stdout.writeln(
        code == 75
            ? 'Horizon stopped after a kill that left database locks; exiting 75 '
                  'for a restart.'
            : 'Horizon stopped.',
      );
      return code;
    } finally {
      if (opensPort) {
        coordinator.close();
      }
    }
  });
}

/// `horizon:status`: running, paused or inactive.
final class HorizonStatusCommand extends DaravelCommand {
  /// The `dartisan horizon:status` command.
  HorizonStatusCommand(super.createApp);

  @override
  String get name => 'horizon:status';

  @override
  String get description => 'Shows whether Horizon is running.';

  @override
  Future<int> run() => withApp((app) async {
    final state = await HorizonSignals.status(_signals(app), _name(app));
    final value = state['state'];
    stdout.writeln('Horizon is $value.');
    if (value == 'running') {
      final line = switch (await isAppDown(app)) {
        true =>
          'The application is down: only supervisors with force take jobs.',
        null =>
          'Whether the application is down is not known: its maintenance '
              'store does not answer.',
        false => null,
      };
      if (line != null) {
        stdout.writeln(line);
      }
    }
    final timedOut = (state['timedOut'] as List<Object?>?)?.length ?? 0;
    if (timedOut > 0) {
      stdout.writeln(
        '$timedOut job attempt(s) killed past their timeout recently: see '
        'horizon:list.',
      );
    }
    if (HorizonConfig.onSqliteFile(app.config)) {
      stdout.writeln('Warning: ${HorizonConfig.sqliteWarning}');
    }
    return value == 'inactive' ? 1 : 0;
  });
}

/// `horizon:list`: the worker isolates and what they poll.
final class HorizonListCommand extends DaravelCommand {
  /// The `dartisan horizon:list` command.
  HorizonListCommand(super.createApp);

  @override
  String get name => 'horizon:list';

  @override
  String get description => 'Lists the Horizon worker isolates.';

  @override
  Future<int> run() => withApp((app) async {
    final state = await HorizonSignals.status(_signals(app), _name(app));
    horizonWorkerLines(state).forEach(stdout.writeln);
    return 0;
  });
}

/// What `horizon:list` prints for [state] ([HorizonMaster.status]): each
/// worker, a busy one that has not reported for a while marked as running
/// a job that blocks its isolate (not lost), then the jobs whose worker
/// the master killed past their timeout.
List<String> horizonWorkerLines(Map<String, Object?> state) {
  final supervisors = (state['supervisors'] as Map<String, Object?>?) ?? {};
  if (state['state'] == 'inactive' || supervisors.isEmpty) {
    return const ['No Horizon workers are running.'];
  }
  final lines = <String>[];
  for (final MapEntry(key: plan, value: workers) in supervisors.entries) {
    for (final w in (workers! as List<Object?>).cast<Map<String, Object?>>()) {
      final silent = (w['silentMs'] as num?)?.toInt();
      lines.add(
        '${w['name']}  $plan  [${w['queues']}]  '
        '${w['processed']} processed${w['busy'] == true ? ', busy' : ''}'
        '${silent == null ? '' : ' (not reporting for ${silent ~/ 1000}s: a job blocking its isolate)'}'
        '${w['stopping'] == true ? ', stopping' : ''}',
      );
    }
  }
  final timedOut = (state['timedOut'] as List<Object?>?) ?? const [];
  if (timedOut.isNotEmpty) {
    lines.add('Killed past their timeout (latest last):');
    for (final t in timedOut.cast<Map<String, Object?>>()) {
      lines.add(
        '  ${t['name']} ${t['job']} attempt ${t['attempt']}, limit '
        '${t['limitSeconds']}s, on ${t['worker']}'
        '${t['fate'] == null ? '' : ': ${t['fate']}'}',
      );
    }
  }
  return lines;
}

/// `horizon:supervisors`: each supervisor and its worker count.
final class HorizonSupervisorsCommand extends DaravelCommand {
  /// The `dartisan horizon:supervisors` command.
  HorizonSupervisorsCommand(super.createApp);

  @override
  String get name => 'horizon:supervisors';

  @override
  String get description => 'Lists the Horizon supervisors.';

  @override
  Future<int> run() => withApp((app) async {
    final config = app.config.section<HorizonConfig>();
    final state = await HorizonSignals.status(_signals(app), _name(app));
    if (HorizonConfig.onSqliteFile(app.config)) {
      stdout.writeln('Warning: ${HorizonConfig.sqliteWarning}');
    }
    final running = (state['supervisors'] as Map<String, Object?>?) ?? {};
    // Those of a Horizon that is gone are paused no more.
    final paused = switch (state) {
      {'state': 'running', 'paused': final List<Object?> names} => names,
      _ => const <Object?>[],
    };
    for (final plan in config.plans) {
      final workers = (running[plan.name.value] as List<Object?>?) ?? const [];
      stdout.writeln(
        '${plan.name.value}  [${[for (final q in plan.queues) q.value].join(', ')}]  '
        '${workers.length} of ${plan.minProcesses}..${plan.maxProcesses} '
        'workers  ${plan.balance.name}  '
        '(${paused.contains(plan.name.value) ? 'paused' : state['state']})',
      );
    }
    return 0;
  });
}

abstract base class _SignalCommand extends DaravelCommand {
  _SignalCommand(super.createApp);

  String get command;

  String get done;

  /// When the command began, before it was sent.
  DateTime _begun = DateTime.now();

  @override
  Future<int> run() => withApp((app) async {
    _begun = DateTime.now();
    final store = _signals(app);
    if (!await HorizonSignals.send(store, _name(app), command)) {
      stderr.writeln('No signal store (QUEUE_SIGNAL_STORE) to reach Horizon.');
      return 1;
    }
    stdout.writeln(done);
    return after(app, store);
  });

  Future<int> after(Application app, CacheRepository? store) async => 0;
}

/// `horizon:pause`: every worker stops taking jobs.
final class HorizonPauseCommand extends _SignalCommand {
  /// The `dartisan horizon:pause` command.
  HorizonPauseCommand(super.createApp);

  @override
  String get name => 'horizon:pause';

  @override
  String get description => 'Pauses the Horizon workers.';

  @override
  String get command => 'pause';

  @override
  String get done => 'Sent pause to Horizon.';
}

/// `horizon:continue`: workers take jobs again.
final class HorizonContinueCommand extends _SignalCommand {
  /// The `dartisan horizon:continue` command.
  HorizonContinueCommand(super.createApp);

  @override
  String get name => 'horizon:continue';

  @override
  String get description => 'Lets paused Horizon workers take jobs again.';

  @override
  String get command => 'continue';

  @override
  String get done => 'Sent continue to Horizon.';
}

/// `horizon:terminate [--wait]`: the workers finish their jobs and Horizon
/// stops; with `--wait`, until it is inactive.
final class HorizonTerminateCommand extends _SignalCommand {
  /// The `dartisan horizon:terminate` command.
  HorizonTerminateCommand(super.createApp) {
    argParser.addFlag(
      'wait',
      negatable: false,
      help: 'Waits until every worker has finished.',
    );
  }

  /// How long `--wait` waits; replaceable for tests.
  @visibleForTesting
  static Duration waitLimit = const Duration(minutes: 10);

  @override
  String get name => 'horizon:terminate';

  @override
  String get description => 'Stops Horizon once its workers finish.';

  @override
  String get command => 'terminate';

  @override
  String get done => 'Sent terminate to Horizon.';

  @override
  Future<int> after(Application app, CacheRepository? store) async {
    if (!(argResults!['wait'] as bool)) {
      return 0;
    }
    final deadline = DateTime.now().add(waitLimit);
    var alive = false;
    var silent = false;
    while (DateTime.now().isBefore(deadline)) {
      final state = await HorizonSignals.status(store, _name(app));
      final expired = state['expired'] == true;
      // Sending it may have taken a while: the status may have run out since.
      final at = (state['at'] as num?)?.toInt() ?? 0;
      if (expired &&
          !alive &&
          _begun.difference(DateTime.fromMillisecondsSinceEpoch(at)) > _age) {
        stdout.writeln(
          'Horizon is inactive: it had not written its status for '
          '${_age.inSeconds} seconds before this command.',
        );
        return 0;
      }
      // A Horizon that stops says so: a status that is gone since it was seen, or
      // cannot be read, is no proof that it did.
      final unread = alive && at == 0;
      alive = true;
      if (!expired &&
          !unread &&
          state['state'] == 'inactive' &&
          HorizonSignals.workersIn(state) == 0) {
        stdout.writeln('Horizon is inactive.');
        return 0;
      }
      if (expired && !silent) {
        // No proof that it ended: its store may not answer it.
        stderr.writeln(
          'Horizon has not written its status for ${_age.inSeconds} seconds: '
          'it was killed, or cannot reach its store. Waiting for it still.',
        );
      }
      if (unread && !silent) {
        stderr.writeln(
          'The status of Horizon is gone or cannot be read. Waiting for it '
          'still.',
        );
      }
      silent = expired || unread;
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    final limit = '${waitLimit.inMinutes} minutes';
    stderr.writeln(
      silent
          ? 'Horizon did not say within $limit that it stopped: whether its '
                'workers have ended is not known.'
          : 'Horizon did not stop within $limit.',
    );
    return 1;
  }

  /// How old a status is that has run out ([HorizonSignals.status]).
  static Duration get _age => HorizonSignals.statusEvery * 3;
}

/// `horizon:clear [--queue=default] [--connection=]`: deletes every job of
/// a queue (Laravel's `horizon:clear`).
final class HorizonClearCommand extends DaravelCommand {
  /// The `dartisan horizon:clear` command.
  HorizonClearCommand(super.createApp) {
    argParser
      ..addOption('queue', defaultsTo: 'default', help: 'The queue to clear.')
      ..addOption('connection', help: 'The queue connection.')
      ..addFlag('force', negatable: false, help: 'Clear in production.');
  }

  @override
  String get name => 'horizon:clear';

  @override
  String get description => 'Deletes every job of a queue.';

  @override
  Future<int> run() => withApp((app) async {
    if (app.config.section<AppConfig>().isProduction &&
        !(argResults!['force'] as bool)) {
      stderr.writeln('In production, pass --force to clear a queue.');
      return 1;
    }
    final queue = argResults!['queue']! as String;
    final driver = app.container.make<QueueManager>().connection(
      argResults!['connection'] as String?,
    );
    final count = await driver.clear(queue);
    stdout.writeln('Cleared $count jobs from [$queue] on [${driver.name}].');
    return 0;
  });
}

/// `horizon:forget {id} | --all`: deletes failed jobs (Laravel's
/// `horizon:forget`).
final class HorizonForgetCommand extends DaravelCommand {
  /// The `dartisan horizon:forget` command.
  HorizonForgetCommand(super.createApp) {
    argParser.addFlag('all', negatable: false, help: 'Every failed job.');
  }

  @override
  String get name => 'horizon:forget';

  @override
  String get description => 'Deletes a failed job, or all of them.';

  @override
  Future<int> run() => withApp((app) async {
    final failed = app.container.make<QueueManager>().processor.failedJobs;
    if (argResults!['all'] as bool) {
      stdout.writeln('Deleted ${await failed.flush()} failed jobs.');
      return 0;
    }
    final rest = argResults!.rest;
    if (rest.isEmpty) {
      usageException('Pass the id (or uuid) of a failed job, or --all.');
    }
    final forgotten = await failed.forget(rest.first);
    stdout.writeln(
      forgotten
          ? 'Failed job ${rest.first} deleted.'
          : 'No failed job ${rest.first}.',
    );
    return forgotten ? 0 : 1;
  });
}

/// The recent jobs of [status] in the store of [app], newest first.
Future<List<RecordedJob>> recentJobs(Application app, String status) =>
    horizonStoreOf(app.container).recent(status);

/// [text] as a list of JSON objects.
List<Map<String, Object?>> jsonDecodeList(String text) => [
  for (final item in (const JsonDecoder().convert(text) as List<Object?>))
    item! as Map<String, Object?>,
];

/// The supervisor named by the first argument, checked against the plans.
String _supervisorArgument(DaravelCommand command, Application app) {
  final rest = command.argResults!.rest;
  if (rest.isEmpty) {
    command.usageException('Pass the name of a supervisor.');
  }
  final plans = [
    for (final p in app.config.section<HorizonConfig>().plans) p.name.value,
  ];
  if (!plans.contains(rest.first)) {
    command.usageException(
      'No supervisor [${rest.first}] (supervisors: ${plans.join(', ')}).',
    );
  }
  return rest.first;
}

/// `horizon:pause-supervisor {name}`: the workers of one supervisor stop
/// taking jobs.
final class HorizonPauseSupervisorCommand extends DaravelCommand {
  /// The `dartisan horizon:pause-supervisor` command.
  HorizonPauseSupervisorCommand(super.createApp);

  @override
  String get name => 'horizon:pause-supervisor';

  @override
  String get description => 'Pauses the workers of one Horizon supervisor.';

  @override
  Future<int> run() => withApp((app) async {
    final plan = _supervisorArgument(this, app);
    if (!await HorizonSignals.send(
      _signals(app),
      _name(app),
      'pause-supervisor:$plan',
    )) {
      stderr.writeln('No signal store (QUEUE_SIGNAL_STORE) to reach Horizon.');
      return 1;
    }
    stdout.writeln('Sent pause to supervisor [$plan].');
    return 0;
  });
}

/// `horizon:continue-supervisor {name}`: one paused supervisor takes jobs
/// again.
final class HorizonContinueSupervisorCommand extends DaravelCommand {
  /// The `dartisan horizon:continue-supervisor` command.
  HorizonContinueSupervisorCommand(super.createApp);

  @override
  String get name => 'horizon:continue-supervisor';

  @override
  String get description => 'Lets a paused Horizon supervisor take jobs again.';

  @override
  Future<int> run() => withApp((app) async {
    final plan = _supervisorArgument(this, app);
    if (!await HorizonSignals.send(
      _signals(app),
      _name(app),
      'continue-supervisor:$plan',
    )) {
      stderr.writeln('No signal store (QUEUE_SIGNAL_STORE) to reach Horizon.');
      return 1;
    }
    stdout.writeln('Sent continue to supervisor [$plan].');
    return 0;
  });
}

/// `horizon:prune`: deletes the `database` store's rows past their
/// retention (`HorizonConfig.trim`). Each write trims some already; schedule
/// this daily to keep the tables small after a quiet spell. The `process`
/// store trims itself and has nothing to prune.
final class HorizonPruneCommand extends DaravelCommand {
  /// The `dartisan horizon:prune` command.
  HorizonPruneCommand(super.createApp);

  @override
  String get name => 'horizon:prune';

  @override
  String get description =>
      "Deletes the Horizon store's records past their retention.";

  @override
  Future<int> run() => withApp((app) async {
    final store = horizonStoreOf(app.container);
    if (store is! DatabaseHorizonStore) {
      stdout.writeln(
        'The ${app.config.section<HorizonConfig>().store} store trims '
        'itself: nothing to prune.',
      );
      return 0;
    }
    final deleted = await store.prune();
    stdout.writeln('Pruned $deleted Horizon record(s).');
    return 0;
  });
}
