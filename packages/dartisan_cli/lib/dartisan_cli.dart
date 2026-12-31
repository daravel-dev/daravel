/// `dartisan` command runner and built-in commands (BLUEPRINT_V2 §8).
///
/// Tier 0 ships the project-bound runner: an application's `bin/dartisan.dart`
/// passes its `createApp` factory to [DartisanRunner].
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:args/args.dart';
import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart';

import 'src/database_commands.dart';
import 'src/dev_server.dart';
import 'src/generator.dart';
import 'src/project_commands.dart';
import 'src/upgrade_command.dart';
import 'src/cache_commands.dart';
import 'src/check_command.dart';
import 'src/command_run.dart';
import 'src/console/brand.dart';
import 'src/console/console.dart';
import 'src/console/nudges.dart';
import 'src/console/prompts.dart';
import 'src/console/runner_console.dart';
import 'src/security_audit_command.dart';
import 'src/shutdown_scope.dart';
import 'src/adopt_command.dart';
import 'src/api_breaking_command.dart';
import 'src/env_commands.dart';
import 'src/tinker_command.dart';
import 'src/make_commands.dart';
import 'src/migrate_locked.dart';
import 'src/queue_commands.dart';
import 'src/client_flutter.dart';
import 'src/db_install.dart';
import 'src/db_transfer.dart';
import 'src/replication_commands.dart';
import 'src/route_diff.dart';
import 'src/route_explain.dart';
import 'src/schema_diff.dart';
import 'src/stress.dart';
import 'src/e2e.dart';
import 'src/mcp_server.dart';
import 'src/profile_command.dart';
import 'src/pub_commands.dart';
import 'src/redis_install.dart';
import 'src/request_sync.dart';
import 'src/runner_environment.dart';

export 'src/database_commands.dart';
export 'src/dev_server.dart';
export 'src/model_sync.dart';
export 'src/model_sync_entry.dart' hide writeModelSyncEntry;
export 'src/request_sync.dart';
export 'src/new_project.dart';
export 'src/openapi.dart';
export 'src/package_registry.dart';
export 'src/profile_command.dart' show ProfileCommand;
export 'src/pub_commands.dart' hide checkoutNeeds;
export 'src/project_commands.dart'
    hide endBuild, sharedReadsCheck, unixSocketCheck;
export 'src/stubs.dart';
export 'src/generator.dart';
export 'src/global_runner.dart';
export 'src/lint_fix_command.dart';
export 'src/cache_commands.dart';
export 'src/check_command.dart';
export 'src/coordinator_report.dart';
export 'src/security_audit.dart';
export 'src/security_audit_command.dart';
export 'src/env_commands.dart';
export 'src/adopt_command.dart';
export 'src/api_breaking_command.dart' show ApiBreakingCommand;
export 'src/tinker_command.dart';
export 'src/make_commands.dart';
export 'src/queue_commands.dart';
export 'src/canonical.dart';
export 'src/client_flutter.dart';
export 'src/client_watcher.dart';
export 'src/db_install.dart';
export 'src/db_transfer.dart' hide isOneDatabase;
export 'src/replication_commands.dart';
export 'src/route_diff.dart';
export 'src/route_explain.dart' show RouteExplainCommand;
export 'src/schema_diff.dart' hide bareSqliteType;
export 'src/stress.dart' hide requestHeaders;
export 'src/e2e.dart';
export 'src/mcp_server.dart' hide writeAgentGuidelines;
export 'src/guide_pages.g.dart' show guidePages;
export 'src/redis_install.dart';
export 'src/shutdown_scope.dart';
export 'src/upgrade_command.dart' hide pubHost;
export 'src/console/brand.dart' show sponsorUrl;
export 'src/console/console.dart';
export 'src/console/nudges.dart';
export 'src/console/prompts.dart';
export 'src/console/runner_console.dart' show DartisanConsole;
export 'src/console/sponsor.dart';

/// Creates an unbooted [Application] (a project's `createApp()`).
typedef AppFactory = Application Function();

/// Builds a custom command for a project (`bootstrap/commands.dart`):
/// `SendReportsCommand.new`.
typedef CommandFactory = Command<int> Function(AppFactory createApp);

/// Command runner wired to a project's application factory.
final class DartisanRunner extends CommandRunner<int> with DartisanConsole {
  /// A runner of the built-in commands and the project's own, for the
  /// application [createApp] builds. [console] replaces the one detected
  /// from the terminal and the `--no-color` and `--ansi` flags (tests).
  /// [environment] replaces the process's own (`Platform.environment`) where
  /// the runner reads [mcpRunCommandVariable] and `DARAVEL_DEBUG` and
  /// `mcp:serve` reads [mcpBuildLockVariable] (tests).
  DartisanRunner(
    AppFactory createApp, {
    List<CommandFactory> commands = const <CommandFactory>[],
    Console? console,
    Nudges Function(Console console)? nudges,
    this._environment,
  }) : _createApp = createApp,
       _commandFactories = List.unmodifiable(commands),
       _console = console,
       _nudges = nudges,
       super('dartisan', 'Daravel command-line interface.') {
    if (_environment case final given?) {
      giveRunnerEnvironment(this, given);
    }
    argParser.addFlag(
      'version',
      abbr: 'V',
      negatable: false,
      help: 'Display this application version.',
    );
    addCommand(AboutCommand(createApp));
    addCommand(ServeCommand(createApp));
    addCommand(ServeSwapCommand(createApp));
    addCommand(ProfileCommand(createApp));
    addCommand(RouteListCommand(createApp));
    addCommand(RouteExplainCommand(createApp));
    addCommand(RouteDiffCommand(createApp));
    addCommand(MigrateCommand(createApp));
    addCommand(MigrateStatusCommand(createApp));
    addCommand(MigrateRollbackCommand(createApp));
    addCommand(MigrateResetCommand(createApp));
    addCommand(MigrateFreshCommand(createApp));
    addCommand(DbSeedCommand(createApp));
    addCommand(DbShowCommand(createApp));
    addCommand(DbTableCommand(createApp));
    addCommand(DbBackupCommand(createApp));
    addCommand(DbReplicateCommand(createApp));
    addCommand(DbRestoreCommand(createApp));
    addCommand(DbReplicasCommand(createApp));
    addCommand(ModelShowCommand(createApp));
    addCommand(DbTransferCommand(createApp));
    addCommand(SchemaDiffCommand(createApp));
    addCommand(ClientFlutterCommand(createApp));
    addCommand(CacheClearCommand(createApp));
    addCommand(CachePruneExpiredCommand(createApp));
    addCommand(CoordinatorStatsCommand(createApp));
    addCommand(SecurityAuditCommand(createApp));
    addCommand(StorageLinkCommand(createApp));
    addCommand(StaticHashCommand(createApp));
    addCommand(QueueWorkCommand(createApp));
    addCommand(QueueFailedCommand(createApp));
    addCommand(QueueRetryCommand(createApp));
    addCommand(QueueForgetCommand(createApp));
    addCommand(QueueFlushCommand(createApp));
    addCommand(QueuePruneBatchesCommand(createApp));
    addCommand(QueuePruneFailedCommand(createApp));
    addCommand(QueueClearCommand(createApp));
    addCommand(QueueRestartCommand(createApp));
    addCommand(QueuePauseCommand(createApp));
    addCommand(QueueContinueCommand(createApp));
    addCommand(ScheduleRunCommand(createApp, this));
    addCommand(ScheduleWorkCommand(createApp, this));
    addCommand(ScheduleClearCacheCommand(createApp));
    addCommand(ScheduleInterruptCommand(createApp));
    addCommand(ScheduleListCommand(createApp));
    addCommand(MakeJobCommand());
    addCommand(MakeModelCommand());
    addCommand(MakeMigrationCommand());
    addCommand(MakeSeederCommand());
    addCommand(MakeFactoryCommand());
    addCommand(MakeControllerCommand());
    addCommand(MakeRequestCommand());
    addCommand(MakeMiddlewareCommand());
    extraMakeCommands().forEach(addCommand);
    addCommand(KeyGenerateCommand());
    addCommand(DbInstallCommand());
    addCommand(RedisInstallCommand());
    addCommand(PubListCommand());
    addCommand(PubSearchCommand());
    addCommand(PubAddCommand());
    addCommand(EnvEncryptCommand());
    addCommand(EnvDecryptCommand());
    addCommand(EnvObfuscateCommand());
    addCommand(AdoptCommand());
    addCommand(DownCommand(createApp: createApp));
    addCommand(UpCommand(createApp: createApp));
    addCommand(TinkerCommand());
    addCommand(DoctorCommand(createApp));
    addCommand(BuildCommand());
    addCommand(TestCommand());
    addCommand(TestStressCommand());
    addCommand(TestE2eCommand());
    addCommand(E2eInstallCommand());
    addCommand(MakeE2eCommand());
    addCommand(OpenApiGenerateCommand(createApp));
    addCommand(ApiBreakingCommand(createApp));
    addCommand(ModelSyncCommand(createApp));
    addCommand(RequestSyncCommand());
    addCommand(NamesSyncCommand(createApp));
    addCommand(LintCommand());
    addCommand(CheckCommand(createApp: createApp));
    addCommand(UpgradeCommand());
    addCommand(SelfUpdateCommand());
    addCommand(McpServeCommand(createApp));
    addCommand(McpInstallCommand());
    final project = <String>{};
    for (final factory in commands) {
      final command = factory(createApp);
      addCommand(command);
      project.add(command.name);
    }
    setUpConsole(console: console, project: project, nudges: nudges);
    _built = true;
  }

  /// Whether the constructor registered its commands; the ones added after
  /// it ([addCommand]) cannot be built again for [runNamed].
  bool _built = false;
  final Set<String> _addedLater = <String>{};

  /// The last [runNamed] call of each command added after construction,
  /// by its name (a call by an alias included).
  final Map<String, Future<void>> _sharedRuns = <String, Future<void>>{};

  @override
  void addCommand(Command<int> command) {
    super.addCommand(command);
    if (_built) {
      _addedLater
        ..add(command.name)
        ..addAll(command.aliases);
    }
  }

  @override
  Future<int?> runCommand(ArgResults topLevelResults) async {
    if (topLevelResults['version'] == true) {
      stdout.writeln('Daravel Framework $daravelVersion');
      return 0;
    }
    if (runnerEnvironment(this)[mcpRunCommandVariable] == '1') {
      final refusal = await _mcpRefusal(topLevelResults);
      if (refusal != null) {
        stderr.writeln(refusal);
        return 1;
      }
    }
    return super.runCommand(topLevelResults);
  }

  final AppFactory _createApp;
  final Map<String, String>? _environment;
  final List<CommandFactory> _commandFactories;
  final Console? _console;
  final Nudges Function(Console console)? _nudges;

  /// Started by `run_command`: why this command is refused under the
  /// configuration this process boots, or null. Only a command the server
  /// would refuse in production boots the application for it.
  Future<String?> _mcpRefusal(ArgResults topLevelResults) async {
    final named = topLevelResults.command;
    final command = named == null ? null : commands[named.name];
    if (named == null || command == null) {
      return null;
    }
    final refusal = mcpProductionRefusal(command.name, named);
    if (refusal == null) {
      return null;
    }
    // A configuration that does not boot refuses too (execute reports it).
    final app = _createApp();
    await app.boot();
    try {
      return app.config.section<AppConfig>().isProduction ? refusal : null;
    } finally {
      await app.shutdown();
    }
  }

  /// Runs [command] with [args] and returns its exit code (used by the
  /// scheduler for `schedule.command(...)`). A [command] with a blank in it
  /// is a command line, as Laravel's `$schedule->command('queue:prune-batches
  /// --hours=48')`: it is split into the name and its arguments as a shell
  /// splits it (`'` and `"` quote, a backslash escapes; nothing is
  /// expanded, and shell operators such as `>`, `;`, `|` and `#` are
  /// arguments like any other), and [args] follow those arguments. A quote
  /// left open, or a backslash at the end, throws an [ArgumentError], which
  /// fails that task.
  ///
  /// Each call runs on a runner of its own, with commands of their own
  /// (the built-in ones and those of the factories this runner was built
  /// with): `package:args` keeps the parsed arguments on the command, so
  /// two scheduled runs of one command at once (sub-minute tasks, or a slow
  /// run and the next minute's) would otherwise read each other's. A
  /// command added to this runner after it was built ([addCommand]) has no
  /// factory to build it again: it runs on this runner, one call after the
  /// other (a call waits for the one before it to end). Give it as a
  /// factory (`commands:`) for its scheduled runs to overlap.
  ///
  /// The runs share the process's standard output and error, and what the
  /// application factory's closures keep: two at once interleave their
  /// output (a heading of one between the lines of the other).
  ///
  /// The command runs in this process: one that traps the stop signals
  /// (`DaravelCommand.withApp`) returns 1 when its drain is cut, instead of
  /// ending the process.
  Future<int> runNamed(String command, List<String> args) => runZoned(() async {
    final argv = command.contains(_blank)
        ? <String>[..._splitCommandLine(command), ...args]
        : <String>[command, ...args];
    if (argv.isNotEmpty && _addedLater.contains(argv.first)) {
      // By the command, not the word: its name and its aliases share turns.
      return _runShared(commands[argv.first]?.name ?? argv.first, argv);
    }
    final runner = DartisanRunner(
      _createApp,
      commands: _commandFactories,
      console: _console,
      nudges: _nudges,
      environment: _environment,
    );
    return await runner.run(argv) ?? 1;
  }, zoneValues: {_inProcess: true});

  /// Runs [argv] on this runner once the last call of [name] ended.
  Future<int> _runShared(String name, List<String> argv) {
    final previous = _sharedRuns[name] ?? Future<void>.value();
    final result = previous.then((_) async => await run(argv) ?? 1);
    final ended = result.then<void>((_) {}, onError: (Object _) {});
    _sharedRuns[name] = ended;
    unawaited(
      ended.whenComplete(() {
        if (identical(_sharedRuns[name], ended)) {
          _sharedRuns.remove(name);
        }
      }),
    );
    return result;
  }

  static final RegExp _blank = RegExp(r'[ \t\n]');

  /// Runs [args] and returns a process exit code (never throws for usage
  /// errors). A framework error (configuration, a migration the registry
  /// does not know, a refused command, a timeout such as a `serve
  /// --processes` child that did not listen in time) is one line on stderr
  /// and exit 1 instead of a stack trace and the VM's 255;
  /// `DARAVEL_DEBUG=true` (or `--verbose`) keeps the trace.
  ///
  /// It is what `bin/dartisan.dart` calls: when the command leaves work
  /// behind that would keep the process alive (a job given up past its
  /// timeout whose handler still runs), the process ends here with the exit
  /// code, its output written and its application shut down. Called from
  /// another command, or where an application runs already (a request, a
  /// test's application), it returns.
  Future<int> execute(List<String> args) =>
      CommandRun.execute(() => _execute(args));

  Future<int> _execute(List<String> args) async {
    try {
      return await run(args) ?? 0;
    } on UsageException catch (error) {
      stderr.writeln(error);
      return 64;
    } catch (error, stackTrace) {
      // A framework error, a StateError, an ArgumentError or a timeout
      // (`serve --processes`: a child that did not listen in time).
      final report = commandFailureReport(
        error,
        stackTrace,
        args,
        environment: runnerEnvironment(this),
      );
      if (report == null) {
        rethrow;
      }
      stderr.writeln(report);
      return 1;
    }
  }
}

/// Refuses a destructive command under `APP_ENV=production` unless
/// `--force` was given, as artisan does for `migrate:rollback`,
/// `migrate:reset` and `db:seed`.
bool refuseInProduction(Application app, ArgResults results, String command) {
  if (app.config.section<AppConfig>().isProduction &&
      !(results['force'] as bool)) {
    stderr.writeln(
      '$command is destructive; pass --force to run it in production.',
    );
    return true;
  }
  return false;
}

/// The `--force` flag of a destructive command.
void addForceFlag(ArgParser parser) => parser.addFlag(
  'force',
  negatable: false,
  help: 'Required when APP_ENV=production.',
);

/// Zone key: true while [DartisanRunner.runNamed] runs a command in this
/// process, which a cut drain must not end.
final Object _inProcess = Object();

/// The scope of each application a `withApp` run booted.
final Expando<ShutdownScope> _shutdownScopes = Expando('shutdownScope');

/// The [ShutdownScope] of a console command (`DaravelCommand.withApp`).
extension ApplicationShutdownScope on Application {
  /// The work the command running this application lets finish before the
  /// application closes its connections. Throws a [StateError] for an
  /// application that `DaravelCommand.withApp` did not boot.
  ShutdownScope get shutdownScope =>
      _shutdownScopes[this] ??
      (throw StateError(
        'shutdownScope belongs to an application booted by '
        'DaravelCommand.withApp.',
      ));
}

/// Base class for commands that need the project application.
abstract class DaravelCommand extends Command<int> with ConsolePrompts {
  /// A command that boots the application [createApp] builds.
  DaravelCommand(this.createApp);

  /// Builds the project's application.
  final AppFactory createApp;

  /// Boots the application, runs [body] inside a `command` scope and shuts
  /// the application down afterwards.
  ///
  /// Between the two, the work tracked in `app.shutdownScope`
  /// ([ShutdownScope]) ends: the scope stops when [body] returns, and the
  /// application closes its connections once that work has ended, or at
  /// `SHUTDOWN_TIMEOUT` (30s by default). Work still running then is
  /// abandoned, logged as a warning (with the error of [body] when it
  /// threw), and the command returns 1. `SHUTDOWN_TIMEOUT` is read only
  /// when there is tracked work or [trapStopSignals] is on.
  ///
  /// With [trapStopSignals], `SIGINT` and, outside Windows, `SIGTERM` stop
  /// the scope instead of ending the process: [body] sees
  /// [ShutdownScope.stopping] and [ShutdownScope.stopped], and from the
  /// signal on it and the tracked work have `SHUTDOWN_TIMEOUT` to end. A
  /// second signal abandons them at once. Work abandoned may hold the
  /// process, so a command that traps the signals ends it (`exit(1)`) once
  /// the application is shut down; run in process by
  /// [DartisanRunner.runNamed] (the scheduler), or in an isolate a program
  /// started, it returns 1 instead.
  ///
  /// An application [createApp] returns already booted is used as it is
  /// and left running: its owner shuts it down, and the process is not
  /// ended. So a test runs a command in the test's application (`dartisan`
  /// of `package:daravel_test`), with its database transaction, fakes and
  /// clock.
  Future<int> withApp(
    FutureOr<int> Function(Application app) body, {
    bool trapStopSignals = false,
  }) async {
    final app = createApp();
    // A test's application, booted by its owner, who shuts it down.
    final owned = !app.booted;
    final scope = _shutdownScopes[app] = ShutdownScope(
      onError: (error, stackTrace) => app.logger.error(
        '$name: work of the shutdown scope failed.',
        error: error,
        stackTrace: stackTrace,
      ),
    );
    Future<void> Function()? unwatch;
    var abandoned = false;
    int code;
    try {
      if (owned) {
        await app.boot();
      }
      Duration shutdownTimeout() =>
          app.env.duration('SHUTDOWN_TIMEOUT', const Duration(seconds: 30));
      // Read only for a command that traps the signals (before it runs, so
      // a wrong value refuses it) or that tracked work: one that does
      // neither runs as before.
      final trapped = trapStopSignals ? shutdownTimeout() : null;
      if (trapStopSignals) {
        // The first signal stops, the second abandons: counted here, since
        // the scope may have stopped already (the command returned, or
        // called stop()), and its drain is no reason to abandon.
        var signals = 0;
        unwatch = watchStopSignals(
          () => ++signals == 1 ? scope.stop() : scope.abandon(),
        );
      }
      final running = app.run<int>(() => body(app));
      (Object, StackTrace)? failure;
      // Its error is its caller's, not the scope's.
      final ended = running.then<void>(
        (_) {},
        onError: (Object error, StackTrace stackTrace) {
          failure = (error, stackTrace);
        },
      );
      if (trapStopSignals) {
        // The body counts as work once a signal stopped the scope.
        scope.track(ended);
        await Future.any([ended, scope.stopped]);
      } else {
        await ended;
      }
      final timeout = trapped ?? (scope.pending > 0 ? shutdownTimeout() : null);
      if (timeout == null) {
        scope.stop();
        code = await running;
      } else if (await scope.drain(timeout: timeout)) {
        code = await running;
      } else {
        abandoned = true;
        code = 1;
        app.logger.warning(
          '$name: ${scope.pending} piece(s) of work still running after '
          'SHUTDOWN_TIMEOUT (${timeout.inMilliseconds}ms) were abandoned; '
          'exit code 1.',
        );
        if (failure case (final error, final stackTrace)?) {
          app.logger.error(
            '$name failed.',
            error: error,
            stackTrace: stackTrace,
          );
        }
      }
    } finally {
      try {
        await unwatch?.call();
      } finally {
        if (owned) {
          try {
            await app.shutdown();
          } finally {
            final jobs = app.container.resolved<QueueManager>()?.processor;
            if (jobs != null && jobs.abandonedHandlers > 0) {
              CommandRun.leaveBehind();
            }
          }
        }
      }
    }
    if (abandoned &&
        trapStopSignals &&
        owned &&
        Zone.current[_inProcess] != true) {
      // What was abandoned may hold a timer or a socket that keeps the
      // process alive, after the application has closed under it. Not
      // under runNamed: the process is the scheduler's (or a test's).
      try {
        await stdout.flush();
      } on Object {
        // A closed pipe: the process ends all the same.
      }
      CommandRun.endProcess(code);
    }
    return code;
  }

  /// As [withApp], for a command that only reads the application's
  /// registrations: the application boots for inspection
  /// (`Application.bootForInspection`: no database connection, no metrics
  /// publisher). A boot that fails (a provider that needs the database)
  /// prints its reason and returns 1, not a raw stack.
  ///
  /// [hint] follows the reason of a failed boot (`run dartisan names:sync
  /// --boot`).
  ///
  /// An application [createApp] returns already booted is used as it is
  /// and left running, as in [withApp].
  Future<int> withAppForInspection(
    FutureOr<int> Function(Application app) body, {
    String? hint,
  }) async {
    final app = createApp();
    if (app.booted) {
      return app.run<int>(() => body(app));
    }
    try {
      try {
        await app.bootForInspection();
      } on Object catch (error) {
        stderr.writeln(
          '$name: the application could not boot for inspection: $error',
        );
        if (hint != null) {
          stderr.writeln('$name: $hint');
        }
        return 1;
      }
      return await app.run<int>(() => body(app));
    } finally {
      await app.shutdown();
    }
  }
}

/// `dartisan serve` — starts the HTTP server.
final class ServeCommand extends DaravelCommand {
  /// The `dartisan serve` command.
  ServeCommand(super.createApp) {
    argParser
      ..addOption(
        'host',
        help: 'Host to bind (default: APP_HOST or 127.0.0.1).',
      )
      ..addOption('port', help: 'Port to bind (default: APP_PORT or 8000).')
      ..addOption(
        'isolates',
        help:
            'HTTP worker isolates (default: APP_ISOLATES, or auto: one per '
            'usable processor, as the start line says).',
      )
      ..addOption(
        'processes',
        help:
            'Run this many server processes on consecutive ports, for a '
            'reverse proxy to balance (default: APP_PROCESSES or 1).',
      )
      ..addOption(
        'max-in-flight',
        help:
            'Requests one worker handles at once before answering 503 '
            '(default: HTTP_MAX_IN_FLIGHT, 0 for no limit).',
      )
      ..addOption(
        'max-concurrency',
        help:
            'Requests whose handler one worker runs at once; the others '
            'wait their turn: a number, 0 for no limit, or auto to let '
            'the worker set it (auto:MIN-MAX with bounds of your own). '
            'Default: HTTP_MAX_CONCURRENCY, or auto.',
      )
      ..addOption(
        'max-queue-delay',
        help:
            'Queue delay, like 500ms, above which a worker answers 503: '
            'event-loop lag, or a standing wait for a pooled database '
            'connection (default: HTTP_MAX_QUEUE_DELAY, else 500ms in '
            'production; 0 or off for no limit).',
      )
      ..addFlag(
        'watch',
        negatable: false,
        help: 'Hot reload on file changes (development, single isolate).',
      )
      ..addFlag(
        'embed-queue',
        negatable: false,
        help:
            'Also run a queue worker in its own isolate (SERVER_EMBED_QUEUE).',
      )
      ..addFlag(
        'embed-scheduler',
        negatable: false,
        help: 'Also run the scheduler in its own isolate (SERVER_EMBED_SCHEDULER).',
      )
      ..addMultiOption(
        'embed-worker',
        help:
            'Also run this embedded worker (registered with '
            'withEmbeddedWorker, such as horizon) in its own isolate; '
            'repeatable (SERVER_EMBED_WORKERS).',
        valueHelp: 'name',
      );
  }

  /// The arguments of `serve` for a child of `--processes`: [arguments]
  /// without `--processes`, `--host` and `--port`. The supervisor gives
  /// every child `APP_PROCESSES=1`, the shared host in `APP_HOST` and a
  /// port of its own in `APP_PORT`; a `--port` would put every child on
  /// the same port.
  static List<String> childArguments(List<String> arguments) {
    const supervised = {'--processes', '--host', '--port'};
    final result = <String>[];
    for (var i = 0; i < arguments.length; i++) {
      final argument = arguments[i];
      if (supervised.contains(argument)) {
        i++;
        continue;
      }
      if (supervised.any((option) => argument.startsWith('$option='))) {
        continue;
      }
      result.add(argument);
    }
    return result;
  }

  @override
  String get name => 'serve';

  @override
  String get description => 'Serve the application over HTTP.';

  @override
  Future<int> run() async {
    final results = argResults!;
    final host = results['host'] as String?;
    final portValue = results['port'] as String?;
    final port = portValue == null ? null : int.tryParse(portValue);
    if (portValue != null && port == null) {
      usageException('--port must be an integer, got "$portValue".');
    }
    final isolatesValue = results['isolates'] as String?;
    final isolates = isolatesValue == null ? null : int.tryParse(isolatesValue);
    if (isolatesValue != null && (isolates == null || isolates < 1)) {
      usageException('--isolates must be a positive integer.');
    }
    final processesValue = results['processes'] as String?;
    final processes = processesValue == null
        ? null
        : int.tryParse(processesValue);
    if (processesValue != null && (processes == null || processes < 1)) {
      usageException('--processes must be a positive integer.');
    }
    final maxInFlightValue = results['max-in-flight'] as String?;
    final maxInFlight = maxInFlightValue == null
        ? null
        : int.tryParse(maxInFlightValue);
    if (maxInFlightValue != null && (maxInFlight == null || maxInFlight < 0)) {
      usageException('--max-in-flight must be a positive integer, or 0.');
    }
    final maxConcurrencyValue = results['max-concurrency'] as String?;
    final maxConcurrency = maxConcurrencyValue == null
        ? null
        : int.tryParse(maxConcurrencyValue);
    HandlerConcurrency? concurrency;
    if (maxConcurrencyValue != null && maxConcurrency == null) {
      try {
        concurrency = HandlerConcurrency.parse(maxConcurrencyValue);
      } on ArgumentError {
        usageException(
          '--max-concurrency must be a positive integer, or 0, or auto '
          '(auto:MIN-MAX).',
        );
      }
    } else if (maxConcurrency != null && maxConcurrency < 0) {
      usageException(
        '--max-concurrency must be a positive integer, or 0, or auto '
        '(auto:MIN-MAX).',
      );
    }
    final maxQueueDelayValue = results['max-queue-delay'] as String?;
    Duration? maxQueueDelay;
    if (maxQueueDelayValue != null) {
      try {
        // `0` and `off` give Duration.zero: no limit, even in production
        // and when the .env sets one.
        maxQueueDelay =
            ServeOptions.parseMaxQueueDelay(maxQueueDelayValue) ??
            Duration.zero;
      } on EnvException {
        usageException(
          '--max-queue-delay must be a duration like 200ms or 1s, or 0 or '
          'off.',
        );
      }
    }
    if (results['watch'] as bool) {
      final server = DevServer(
        root: ProjectPaths.locate().root,
        dart: dartExecutable(),
        // The child reads these from its environment, which wins over
        // .env, so `0` still means no limit.
        environment: <String, String>{
          'APP_HOST': ?host,
          if (port != null) 'APP_PORT': '$port',
          if (maxInFlight != null) 'HTTP_MAX_IN_FLIGHT': '$maxInFlight',
          'HTTP_MAX_QUEUE_DELAY': ?maxQueueDelayValue,
          if (maxConcurrency != null) 'HTTP_MAX_CONCURRENCY': '$maxConcurrency',
          if (concurrency != null) 'HTTP_MAX_CONCURRENCY': '$concurrency',
        },
      );
      await server.start();
      final stopWatching = watchStopSignals(() => unawaited(server.stop()));
      await server.done;
      // A signal handler left in place would keep this process running.
      await stopWatching();
      return 0;
    }
    final dartisan = runner;
    return Application.serveWith(
      createApp,
      host: host,
      port: port,
      isolates: isolates,
      embedQueue: (results['embed-queue'] as bool) ? true : null,
      embedScheduler: (results['embed-scheduler'] as bool) ? true : null,
      embedWorkers: switch (results['embed-worker'] as List<String>) {
        final List<String> names when names.isNotEmpty => names,
        _ => null,
      },
      // 0 on the command line means "no limit" even when the .env sets one.
      maxInFlight: maxInFlight,
      maxQueueDelay: maxQueueDelay,
      maxConcurrency: maxConcurrency,
      concurrency: concurrency,
      commandRunner: dartisan is DartisanRunner ? dartisan.runNamed : null,
      processes: processes,
      // Each child runs `serve` again with the same options, minus those
      // the supervisor sets for it (see childArguments).
      childArguments: ['serve', ...childArguments(results.arguments)],
    );
  }
}

/// `dartisan serve:swap` — swaps the server that runs to a new release, as
/// `bin/server serve:swap` does where there is no `dartisan`.
final class ServeSwapCommand extends DaravelCommand {
  /// The `dartisan serve:swap` command.
  ServeSwapCommand(super.createApp) {
    argParser
      ..addOption(
        'port',
        help: 'The APP_PORT of the server, where several run.',
      )
      ..addOption(
        'timeout',
        help:
            'Seconds to wait for the outcome (default: SERVER_READY_TIMEOUT '
            'and SHUTDOWN_TIMEOUT of the server, and 12 more).',
      );
  }

  @override
  String get name => 'serve:swap';

  @override
  String get description =>
      'Swap the running server to a new release and wait for the outcome.';

  @override
  Future<int> run() => Application.serveWith(
    createApp,
    arguments: [
      name,
      for (final option in ['port', 'timeout'])
        if (argResults![option] case final String value) '--$option=$value',
    ],
  );
}

/// `dartisan route:list` — prints the compiled route table.
final class RouteListCommand extends DaravelCommand {
  /// The `dartisan route:list` command.
  RouteListCommand(super.createApp) {
    argParser
      ..addOption('path', help: 'Only routes whose URI contains this.')
      ..addOption('method', help: 'Only routes answering this method.')
      ..addOption('name', help: 'Only routes whose name contains this.')
      ..addFlag('json', negatable: false, help: 'Output JSON.')
      ..addFlag(
        'channels',
        negatable: false,
        help: 'The broadcast channels instead (withBroadcasting(channels:)).',
      );
  }

  @override
  String get name => 'route:list';

  @override
  String get description => 'List all registered routes.';

  @override
  Future<int> run() => withApp((app) {
    final r = argResults!;
    if (r['channels'] as bool) {
      final channels = app.broadcastChannels.describe();
      if (r['json'] as bool) {
        stdout.writeln(
          const JsonEncoder.withIndent('  ')
              .convert([for (final c in channels) c.toJson()]),
        );
      } else if (channels.isEmpty) {
        stdout.writeln('No broadcast channels.');
      } else {
        stdout.write(
          renderTable(<List<String>>[
            <String>['Channel', 'Type', 'Parameters', 'Events'],
            for (final c in channels)
              <String>[
                c.channel,
                c.type ?? 'private or presence',
                c.parameters.join(', '),
                [for (final e in c.events) e.name].join(', '),
              ],
          ]),
        );
      }
      return 0;
    }
    final path = r['path'] as String?;
    final method = (r['method'] as String?)?.toUpperCase();
    final name = r['name'] as String?;
    final routes = app.router.routes
        .where((route) => path == null || route.path.contains(path))
        .where((route) => method == null || route.methods.contains(method))
        .where(
          (route) => name == null || (route.routeName ?? '').contains(name),
        )
        .toList();
    if (r['json'] as bool) {
      stdout.writeln(
        jsonEncode([
          for (final route in routes)
            {
              'methods': route.methods,
              'uri': route.path,
              'name': route.routeName,
              'middleware': [
                for (final m in route.activeMiddlewareEntries)
                  m is String ? m : m.runtimeType.toString(),
              ],
            },
        ]),
      );
      return 0;
    }
    final rows = <List<String>>[
      <String>['Method', 'URI', 'Name', 'Middleware'],
      for (final route in routes)
        <String>[
          route.methods.join('|'),
          route.path,
          route.routeName ?? '',
          route.activeMiddlewareEntries
              .map(
                (entry) =>
                    entry is String ? entry : entry.runtimeType.toString(),
              )
              .join(', '),
        ],
    ];
    stdout.write(renderTable(rows));
    stdout.writeln('\n${routes.length} route(s).');
    return 0;
  });
}

/// `dartisan migrate` — runs pending migrations.
final class MigrateCommand extends DaravelCommand {
  /// The `dartisan migrate` command.
  MigrateCommand(super.createApp) {
    argParser.addFlag(
      'seed',
      negatable: false,
      help: 'Run the root seeder afterwards.',
    );
    addForceFlag(argParser);
  }

  @override
  String get name => 'migrate';

  @override
  String get description => 'Run the pending database migrations.';

  @override
  Future<int> run() => withApp((app) async {
    // Migrating is what deployments do; seeding production is what db:seed
    // refuses without --force, and --seed must not be the way around it.
    if (argResults!['seed'] as bool &&
        refuseInProduction(app, argResults!, 'migrate --seed')) {
      return 1;
    }
    // The first migrate of a project ends with a closing line (ADR-036).
    final first = !await (await Schema.builder()).hasTable('migrations');
    final migrator = App.make<Migrator>();
    final migrated = await migrateLocked(migrator, migrator.run);
    if (migrated.isEmpty) {
      stdout.writeln('Nothing to migrate.');
    } else {
      for (final name in migrated) {
        stdout.writeln('Migrated: $name');
      }
    }
    if (argResults!['seed'] as bool) {
      for (final seeder in await App.make<SeederRegistry>().run()) {
        stdout.writeln('Seeded: $seeder');
      }
    }
    if (runner case final DartisanConsole cli when first) {
      cli.celebrate();
    }
    return 0;
  });
}

/// `dartisan migrate:status` — shows ran/pending migrations.
final class MigrateStatusCommand extends DaravelCommand {
  /// The `dartisan migrate:status` command.
  MigrateStatusCommand(super.createApp);

  @override
  String get name => 'migrate:status';

  @override
  String get description => 'Show the status of each migration.';

  @override
  Future<int> run() => withApp((app) async {
    final statuses = await App.make<Migrator>().status();
    stdout.write(
      renderTable(<List<String>>[
        <String>['Migration', 'Batch', 'Status'],
        for (final status in statuses)
          <String>[
            status.name,
            status.batch?.toString() ?? '',
            status.ran ? 'Ran' : 'Pending',
          ],
      ]),
    );
    return 0;
  });
}

/// `dartisan migrate:rollback` — rolls back the last batch, or the last
/// `--step` migrations.
final class MigrateRollbackCommand extends DaravelCommand {
  /// The `dartisan migrate:rollback` command.
  MigrateRollbackCommand(super.createApp) {
    argParser.addOption(
      'step',
      help: 'Number of migrations to roll back, in place of the last batch.',
    );
    addForceFlag(argParser);
  }

  @override
  String get name => 'migrate:rollback';

  @override
  String get description => 'Rollback the last database migration batch.';

  @override
  Future<int> run() => withApp((app) async {
    final stepValue = argResults!['step'] as String?;
    final steps = stepValue == null ? null : int.tryParse(stepValue);
    if (stepValue != null && (steps == null || steps < 1)) {
      usageException('--step must be a positive integer, got "$stepValue".');
    }
    if (refuseInProduction(app, argResults!, name)) {
      return 1;
    }
    final migrator = App.make<Migrator>();
    final rolledBack = await migrateLocked(
      migrator,
      () => migrator.rollback(migrations: steps),
    );
    if (rolledBack.isEmpty) {
      stdout.writeln('Nothing to rollback.');
    } else {
      for (final name in rolledBack) {
        stdout.writeln('Rolled back: $name');
      }
    }
    return 0;
  });
}

/// `dartisan migrate:reset` — rolls back every migration.
final class MigrateResetCommand extends DaravelCommand {
  /// The `dartisan migrate:reset` command.
  MigrateResetCommand(super.createApp) {
    addForceFlag(argParser);
  }

  @override
  String get name => 'migrate:reset';

  @override
  String get description => 'Rollback all database migrations.';

  @override
  Future<int> run() => withApp((app) async {
    if (refuseInProduction(app, argResults!, name)) {
      return 1;
    }
    final migrator = App.make<Migrator>();
    final rolledBack = await migrateLocked(migrator, migrator.reset);
    if (rolledBack.isEmpty) {
      stdout.writeln('Nothing to rollback.');
    } else {
      for (final name in rolledBack) {
        stdout.writeln('Rolled back: $name');
      }
    }
    return 0;
  });
}

/// Renders rows as an aligned ASCII table (first row = header).
String renderTable(List<List<String>> rows) {
  if (rows.isEmpty) {
    return '';
  }
  final columnCount = rows.first.length;
  final widths = List<int>.filled(columnCount, 0);
  for (final row in rows) {
    for (var i = 0; i < columnCount; i++) {
      final cell = i < row.length ? row[i] : '';
      if (cell.length > widths[i]) {
        widths[i] = cell.length;
      }
    }
  }
  final buffer = StringBuffer();
  final separator = '+${widths.map((w) => '-' * (w + 2)).join('+')}+';
  buffer.writeln(separator);
  for (var r = 0; r < rows.length; r++) {
    final row = rows[r];
    final cells = <String>[
      for (var i = 0; i < columnCount; i++)
        ' ${(i < row.length ? row[i] : '').padRight(widths[i])} ',
    ];
    buffer.writeln('|${cells.join('|')}|');
    if (r == 0) {
      buffer.writeln(separator);
    }
  }
  buffer.writeln(separator);
  return buffer.toString();
}

/// `dartisan about` — summarizes the application environment.
final class AboutCommand extends DaravelCommand {
  /// The `dartisan about` command.
  AboutCommand(super.createApp) {
    argParser.addFlag('json', negatable: false, help: 'The same, as JSON.');
  }

  @override
  String get name => 'about';

  @override
  String get description => 'Display basic information about your application.';

  @override
  Future<int> run() => withApp((app) async {
    final appConfig = app.config.section<AppConfig>();
    final db = app.config.section<DatabaseConfig>();
    final connection = db.connections[db.defaultConnection];
    final application = <List<String>>[
      <String>['Application', appConfig.name],
      <String>['Environment', appConfig.env],
      <String>['Debug mode', appConfig.debug ? 'ENABLED' : 'OFF'],
      <String>['URL', appConfig.url],
      <String>['Timezone', appConfig.timezone],
      <String>['Locale', appConfig.locale],
      <String>['Dart', Platform.version.split(' ').first],
      <String>['Daravel', daravelVersion],
      <String>[
        'Database',
        '${db.defaultConnection} (${connection?.driver ?? '?'})',
      ],
      <String>['Routes', '${app.router.routes.length}'],
      <String>['Migrations', '${App.make<Migrator>().migrations.length}'],
      <String>['Base path', app.basePath],
    ];
    final daravel = aboutDaravel(
      app.env.maybeString('APP_ENV') ?? appConfig.env,
    );
    const community = aboutCommunity;
    if (argResults!['json'] == true) {
      Map<String, String> section(List<List<String>> rows) => {
        for (final row in rows) row[0]: row[1],
      };
      stdout.writeln(
        const JsonEncoder.withIndent('  ').convert({
          'application': section(application),
          'daravel': section(daravel),
          'community': section(community),
        }),
      );
      return 0;
    }
    stdout
      ..write(
        renderTable(<List<String>>[
          <String>['Key', 'Value'],
          ...application,
        ]),
      )
      ..write(
        renderTable(<List<String>>[
          <String>['Daravel', ''],
          ...daravel,
        ]),
      )
      ..write(
        renderTable(<List<String>>[
          <String>['Community', ''],
          ...community,
        ]),
      );
    return 0;
  });
}

/// The **Daravel** section of `dartisan about`: what a bug report needs.
List<List<String>> aboutDaravel(String environment) => [
  ['Version', daravelVersion],
  ['Dart SDK', Platform.version.split(' ').first],
  ['OS', '${Platform.operatingSystem} ${Platform.operatingSystemVersion}'],
  ['Architecture', Abi.current().toString()],
  [
    'Mode',
    const bool.fromEnvironment('dart.vm.product') ? 'AOT (compiled)' : 'JIT',
  ],
  ['APP_ENV', environment],
];

/// The **Community** section of `dartisan about`.
const List<List<String>> aboutCommunity = [
  ['Docs', 'https://daravel.dev'],
  ['Issues', 'https://github.com/daravel-dev/daravel/issues'],
  ['Sponsor', 'https://$sponsorUrl'],
];

/// The scheduled command line [line] split into words as a POSIX shell
/// splits it, without its expansions: blanks separate words; `'...'` keeps
/// everything inside as it is; `"..."` too, apart from a backslash before
/// `"`, `\`, `$` or `` ` ``, which escapes it; a backslash outside quotes
/// escapes the next character. Quoted parts next to other text join it
/// (`--subject='Hi there'` is one word). A quote left open, or a backslash
/// at the end, throws an [ArgumentError].
List<String> _splitCommandLine(String line) {
  final words = <String>[];
  final word = StringBuffer();
  var inWord = false;
  String? quote;
  for (var i = 0; i < line.length; i++) {
    final char = line[i];
    if (quote == "'") {
      if (char == "'") {
        quote = null;
      } else {
        word.write(char);
      }
    } else if (quote == '"') {
      if (char == '"') {
        quote = null;
      } else if (char == r'\' &&
          i + 1 < line.length &&
          const {'"', r'\', r'$', '`'}.contains(line[i + 1])) {
        word.write(line[++i]);
      } else {
        word.write(char);
      }
    } else if (char == ' ' || char == '\t' || char == '\n') {
      if (inWord) {
        words.add('$word');
        word.clear();
        inWord = false;
      }
    } else {
      inWord = true;
      if (char == "'" || char == '"') {
        quote = char;
      } else if (char == r'\') {
        if (i + 1 == line.length) {
          throw ArgumentError(
            'The scheduled command [$line] ends with a backslash.',
          );
        }
        word.write(line[++i]);
      } else {
        word.write(char);
      }
    }
  }
  if (quote != null) {
    throw ArgumentError(
      'The scheduled command [$line] has a $quote quote left open.',
    );
  }
  if (inWord) {
    words.add('$word');
  }
  return words;
}
