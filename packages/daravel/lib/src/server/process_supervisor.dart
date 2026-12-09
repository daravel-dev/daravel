import 'dart:async';
import 'dart:io';

import 'package:meta/meta.dart';

import '../http/server_engine.dart';
import '../logging/logger.dart';

/// Runs the server as several operating-system processes on consecutive
/// ports, for a reverse proxy to balance (ADR-027): `APP_PROCESSES=N` or
/// `serve --processes=N`.
///
/// The isolates of one process share a heap, so an endpoint that allocates
/// a lot per request (a thousand wide rows decoded and encoded as JSON)
/// gains little from more isolates; separate processes scale. Dart has no
/// `SO_REUSEPORT`, so each process listens on its own port:
/// `APP_PORT`, `APP_PORT + 1`, ... Every child gets `APP_PROCESSES=1`,
/// `DARAVEL_PROCESS_INDEX` and `DARAVEL_PROCESS_COUNT` in its environment
/// and runs [arguments] on [executable] (the same binary, or `dart` with
/// the same script).
///
/// State in the `process` cache store, the coordinator's rate limits and
/// locks is per process: [Application.serveWith] refuses to start unless
/// those are on a shared store (`database`, Redis) or
/// `APP_PROCESSES_ALLOW_UNSHARED_STATE=true`.
///
/// A child that exits is restarted with a growing delay; more than
/// [maxCrashesPerMinute] crashes in a minute stop everything with exit
/// code 1. `SIGINT`/`SIGTERM` forward `SIGTERM` to every child (a kill on
/// Windows) and wait for [ServeOptions.shutdownTimeout].
final class ProcessSupervisor {
  /// Runs [processes] copies of [executable] on consecutive ports.
  /// [startProcess] replaces `Process.start` in tests.
  ProcessSupervisor({
    required this.executable,
    required this.arguments,
    required this.options,
    required this.processes,
    required this.logger,
    Map<String, String> environment = const <String, String>{},
    this.maxCrashesPerMinute = 5,
    this.handleSignals = true,
    @visibleForTesting
    Future<Process> Function(
      String executable,
      List<String> arguments, {
      Map<String, String>? environment,
    })?
    startProcess,
  }) : environment = Map.unmodifiable(environment),
       _startProcess = startProcess ?? Process.start;

  /// The program run.
  final String executable;

  /// Its arguments.
  final List<String> arguments;

  /// The serve options; the first process gets [ServeOptions.port].
  final ServeOptions options;

  /// How many processes run.
  final int processes;

  /// Logs starts, crashes and stops.
  final Logger logger;

  /// Variables added to each child's environment (on top of this
  /// process's), before the per-child port and index.
  final Map<String, String> environment;

  /// Crashes in a minute after which a process is not restarted.
  final int maxCrashesPerMinute;

  /// Whether `SIGINT` and `SIGTERM` stop the processes.
  final bool handleSignals;

  final Future<Process> Function(
    String executable,
    List<String> arguments, {
    Map<String, String>? environment,
  })
  _startProcess;

  final Map<int, Process> _children = <int, Process>{};
  final List<DateTime> _crashes = <DateTime>[];
  final List<StreamSubscription<ProcessSignal>> _signals = [];
  final Completer<void> _done = Completer<void>();
  bool _stopping = false;
  int _exitCode = 0;

  /// Spawns whose `Process.start` has not returned yet: [done] waits for
  /// them too, since [stop] cannot signal a child it does not know of.
  int _starting = 0;

  /// The port of child [index].
  int portOf(int index) => options.port + index;

  /// Every child's port, for the proxy configuration.
  List<int> get ports => [for (var i = 0; i < processes; i++) portOf(i)];

  /// Completes when every child has stopped.
  Future<void> get done => _done.future;

  /// The exit code once every process stopped.
  int get exitCode => _exitCode;

  /// Starts the children and waits until each answers on its port.
  ///
  /// When it fails (a child not ready within [ServeOptions.readyTimeout],
  /// a start that throws, a [stop] meanwhile), the children it started
  /// are not stopped: a caller of [start] stops them with [stop]; [run]
  /// does. After [stop] it starts nothing and throws a [StateError].
  Future<void> start() async {
    if (processes < 2) {
      throw ArgumentError.value(processes, 'processes', 'needs at least 2');
    }
    // Before the signal handlers, which only stop() cancels.
    if (_stopping) {
      throw StateError('The supervisor was stopped before it started.');
    }
    if (handleSignals) {
      _installSignalHandlers();
    }
    for (var i = 0; i < processes && !_stopping; i++) {
      await _spawn(i);
    }
    await Future.wait([for (var i = 0; i < processes; i++) _waitReady(i)]);
    logger.info(
      'Daravel: $processes processes listening on ${options.host}:'
      '${ports.first}-${ports.last}. Proxy upstream:\n${upstreamBlock()}',
    );
  }

  /// Starts, waits for the children and returns the exit code. When
  /// [start] fails, [run] stops the children (or waits for the stop under
  /// way) and rethrows the error of [start] once [done] completes.
  Future<int> run() async {
    try {
      await start();
    } on Object {
      await stop();
      rethrow;
    }
    await done;
    return exitCode;
  }

  /// An nginx `upstream` block (Caddy: `reverse_proxy` with the same
  /// addresses) that balances over the children.
  String upstreamBlock() {
    final buffer = StringBuffer('upstream daravel {\n');
    for (final port in ports) {
      buffer.writeln('    server ${options.host}:$port;');
    }
    buffer
      ..writeln('    keepalive 64;')
      ..write('}');
    return buffer.toString();
  }

  Future<void> _spawn(int index) async {
    _starting++;
    final Process process;
    try {
      process = await _startProcess(
        executable,
        arguments,
        environment: <String, String>{
          ...environment,
          'APP_HOST': options.host,
          'APP_PORT': '${portOf(index)}',
          'APP_PROCESSES': '1',
          'DARAVEL_PROCESS_INDEX': '$index',
          'DARAVEL_PROCESS_COUNT': '$processes',
          // The child exits when its stdin closes, which the operating system
          // does when this process dies, even when it is killed outright
          // (no signal reaches it on Windows): no orphan keeps the port.
          'DARAVEL_PROCESS_WATCH_PARENT': 'stdin',
        },
      );
    } on Object {
      _starting--;
      _finishIfStopped();
      rethrow;
    }
    _starting--;
    // Logs go where this process's go; stdin stays open as the lifeline.
    process.stdout.listen(stdout.add, onError: (Object _) {});
    process.stderr.listen(stderr.add, onError: (Object _) {});
    _children[index] = process;
    logger.info('Process $index (pid ${process.pid}) on port ${portOf(index)}');
    unawaited(process.exitCode.then((code) => _onExit(index, process, code)));
    if (_stopping) {
      // stop() ran during the start and signalled only the others; done
      // waits for this one's exit. After the shutdown timeout nothing
      // waits any more, so it is killed outright.
      process.kill(
        Platform.isWindows || _done.isCompleted
            ? ProcessSignal.sigkill
            : ProcessSignal.sigterm,
      );
    }
  }

  /// Completes [done] once stopping and no child runs or is starting.
  void _finishIfStopped() {
    if (_stopping &&
        _children.isEmpty &&
        _starting == 0 &&
        !_done.isCompleted) {
      _done.complete();
    }
  }

  Future<void> _waitReady(int index) async {
    final deadline = DateTime.now().add(options.readyTimeout);
    while (true) {
      if (_stopping) {
        throw StateError(
          'Process $index exited before it was ready'
          '${_exitCode == 0 ? '' : ' (crash loop)'}.',
        );
      }
      // A child missing here exited and is being respawned: keep waiting.
      try {
        final socket = await Socket.connect(
          options.host,
          portOf(index),
          timeout: const Duration(seconds: 1),
        );
        // Linux can connect a socket to itself when it dials a free port
        // of the ephemeral range (TCP simultaneous open): source port ==
        // target port, nobody listening. Not a ready child.
        final selfConnected = socket.port == socket.remotePort;
        socket.destroy();
        if (!selfConnected) {
          return;
        }
        throw const SocketException('connected to itself');
      } on SocketException {
        if (DateTime.now().isAfter(deadline)) {
          throw TimeoutException(
            'Process $index did not listen on port ${portOf(index)} within '
            '${options.readyTimeout.inSeconds}s.',
          );
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  }

  void _onExit(int index, Process process, int code) {
    if (_children[index] != process) {
      return;
    }
    _children.remove(index);
    if (_stopping) {
      _finishIfStopped();
      return;
    }
    final now = DateTime.now();
    _crashes
      ..removeWhere((t) => now.difference(t) > const Duration(minutes: 1))
      ..add(now);
    if (_crashes.length > maxCrashesPerMinute) {
      logger.error(
        'Process $index exited ($code); ${_crashes.length} exits in a '
        'minute, stopping.',
      );
      _exitCode = 1;
      unawaited(stop());
      return;
    }
    logger.error('Process $index exited ($code); restarting.');
    Timer(Duration(seconds: _crashes.length), () {
      if (!_stopping) {
        unawaited(_spawn(index));
      }
    });
  }

  /// Asks every child to stop and waits up to the shutdown timeout before
  /// killing the rest.
  Future<void> stop() async {
    if (_stopping) {
      return done;
    }
    _stopping = true;
    // Before the first await: a start that returns during it signals its
    // own child, which this loop must not signal again.
    for (final child in _children.values) {
      child.kill(
        Platform.isWindows ? ProcessSignal.sigkill : ProcessSignal.sigterm,
      );
    }
    _finishIfStopped();
    for (final subscription in _signals) {
      await subscription.cancel();
    }
    _signals.clear();
    await done.timeout(
      options.shutdownTimeout + const Duration(seconds: 2),
      onTimeout: () {
        for (final child in _children.values) {
          logger.warning('Process ${child.pid} did not stop in time; killing.');
          child.kill(ProcessSignal.sigkill);
        }
        if (!_done.isCompleted) {
          _done.complete();
        }
      },
    );
  }

  void _installSignalHandlers() {
    _signals.add(
      ProcessSignal.sigint.watch().listen((_) => _onSignal('SIGINT')),
    );
    if (!Platform.isWindows) {
      _signals.add(
        ProcessSignal.sigterm.watch().listen((_) => _onSignal('SIGTERM')),
      );
    }
  }

  void _onSignal(String name) {
    logger.info('Received $name, stopping ${_children.length} processes...');
    unawaited(stop());
  }
}

/// In a child of [ProcessSupervisor] (`DARAVEL_PROCESS_WATCH_PARENT=stdin`),
/// calls [onParentGone] once the parent's end of stdin closes: the parent
/// stopped, crashed or was killed. Does nothing in any other process.
///
/// Returns a function that stops watching. While it watches, stdin keeps
/// the process running: a child that stopped serving (after `SIGTERM`)
/// calls it, or it would run on until the supervisor kills it.
Future<void> Function() watchSupervisorParent(
  Map<String, String> environment,
  Future<void> Function() onParentGone,
) {
  if (environment['DARAVEL_PROCESS_WATCH_PARENT'] != 'stdin') {
    return () async {};
  }
  final subscription = stdin.listen(
    (_) {},
    onDone: () => unawaited(onParentGone()),
    onError: (Object _) => unawaited(onParentGone()),
    cancelOnError: true,
  );
  return subscription.cancel;
}

/// The arguments that start this same program again: for an AOT binary
/// none beyond [extra]; under `dart`, the VM flags and the script.
List<String> selfArguments([List<String> extra = const <String>[]]) {
  final script = Platform.script.toFilePath();
  final isScript =
      script != Platform.resolvedExecutable &&
      !script.endsWith('.snapshot') &&
      script.endsWith('.dart');
  return <String>[
    if (isScript) ...Platform.executableArguments,
    if (isScript) script,
    ...extra,
  ];
}
