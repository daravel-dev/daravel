import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

import '../foundation/safe_directories.dart';
import '../http/server_engine.dart';
import '../logging/logger.dart';
import '../logging/std_file.dart';
import 'crash_window.dart';
import 'memory_watch.dart';
import 'ready_timeout.dart';
import 'release_directory.dart';
import 'supervisor.dart' show Supervisor;
import 'swap_report.dart';

/// Runs the server as several operating-system processes on consecutive
/// ports, for a reverse proxy to balance (ADR-027): `APP_PROCESSES=N` or
/// `serve --processes=N`. With `SERVER_SWAP=true` it runs a single one, for
/// [swap].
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
/// A child that exits is restarted with a growing delay (1 second, then 2,
/// 4, 8, at most 32, as crashes add up within a minute); crash
/// [maxCrashesPerMinute] of a minute, over all children, stops everything
/// with exit code 1, as in [Supervisor], unless another child serves then:
/// it serves on, and the restart is tried again. As many starts in a row
/// that did not come to listen do the same, whatever time they took. `SIGINT`/`SIGTERM` forward
/// `SIGTERM` to every child (a kill on Windows) and wait for
/// [ServeOptions.shutdownTimeout].
///
/// Near the memory limit ([MemoryThresholds.restartPercent]) the child that
/// holds the most memory is drained and started again, one at a time: the
/// limit is that of all of them together, so no child watches it itself.
///
/// [swap] (`SIGHUP`) replaces the children with a new generation started
/// from the executable now at the launcher's path ([nextExecutable]), on
/// the other bank of ports (`APP_PORT + N`, ...): the old generation
/// serves until every new child answers [readinessPath] with 200, then
/// drains as on a stop; a new generation that does not get ready within
/// [ServeOptions.readyTimeout] drains instead, and the old one serves on.
/// A server started in the directory of its release runs the children of
/// another one at the same place of that release ([releaseDirectory]).
/// Generations alternate between the two banks, which [upstreamBlock]
/// both lists: the proxy sends requests to the bank that answers.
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
    this.readinessPath,
    this.nextExecutable,
    this.onSwap,
    @visibleForTesting
    Stream<ProcessSignal> Function(ProcessSignal signal)? watchSignal,
    @visibleForTesting bool Function()? hasTerminal,
    @visibleForTesting Duration Function()? elapsed,
    @visibleForTesting
    Future<Process> Function(
      String executable,
      List<String> arguments, {
      String? workingDirectory,
      Map<String, String>? environment,
    })?
    startProcess,
  }) : environment = Map.unmodifiable(environment),
       _executable = executable,
       _startedIn = _currentDirectory(),
       _startedFrom = withoutLinks(executable),
       _watchSignal = watchSignal ?? ((signal) => signal.watch()),
       _hasTerminal = hasTerminal ?? _stdinIsTerminal,
       _crashes = CrashWindow(maxCrashesPerMinute, elapsed: elapsed),
       _startProcess = startProcess ?? Process.start;

  final Stream<ProcessSignal> Function(ProcessSignal signal) _watchSignal;
  final bool Function() _hasTerminal;

  /// `stdin.hasTerminal` is true for every character device, also for
  /// `/dev/null`: the stdin that systemd and `docker run` without `-i` give
  /// a server. Only a terminal has an echo mode to read.
  static bool _stdinIsTerminal() {
    if (!stdin.hasTerminal) {
      return false;
    }
    try {
      stdin.echoMode;
      return true;
    } on StdinException {
      return false;
    }
  }

  /// The executable a [swap] should start: [launchedAs]
  /// (`Platform.executable`) made absolute when it is a path, through its
  /// symlinks, so that a symlink moved to a new release starts that
  /// release. Found on the `PATH`, there is no path to follow: [resolved]
  /// again, with a warning on [logger].
  static String launcherPath({
    required String launchedAs,
    required String resolved,
    required Logger logger,
  }) {
    if (launchedAs.contains(Platform.pathSeparator) ||
        (Platform.isWindows && launchedAs.contains('/'))) {
      return p.isAbsolute(launchedAs)
          ? launchedAs
          : launchPath(
              launchedAs,
              here: Directory.current.path,
              // Windows keeps the way through a link itself.
              shell: Platform.isWindows ? null : Platform.environment['PWD'],
            );
    }
    logger.warning(
      'The server was started from the PATH ($launchedAs): a swap (SIGHUP) '
      'starts $resolved again. Start it by its path (/srv/app/current/'
      'bin/server) to swap to the release a symlink points to.',
    );
    return resolved;
  }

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

  /// Crash-loop threshold, as [Supervisor.maxCrashesPerMinute]: when this
  /// many processes have exited unexpectedly within a minute (the fifth
  /// exit by default), the supervisor stops with exit code 1. Not while
  /// another child answers requests: that one is left to serve, and the
  /// one that crashed is started again after 32 seconds.
  ///
  /// So many starts in a row that ended before the process listened count
  /// as much, however long they took: a boot that hangs takes all of
  /// [ServeOptions.readyTimeout], and too few of them fit in a minute.
  ///
  /// The processes a [swap] replaces are not counted, and the count starts
  /// again with the new generation. Any other exit counts, also one with
  /// code 0 (a process that stopped itself with `Application.restart`):
  /// this process cannot tell why its child ended.
  final int maxCrashesPerMinute;

  /// Whether `SIGINT` and `SIGTERM` stop the processes, and `SIGHUP`
  /// starts a [swap] (not on Windows). With a terminal on stdin, `SIGHUP`
  /// is the terminal's hangup (an ssh session closed, the children got it
  /// too) and stops the processes instead.
  final bool handleSignals;

  /// The path a new generation must answer with 200 before it takes over
  /// (`/up/ready`); null waits for its port to accept connections only.
  final String? readinessPath;

  /// The executable of a new generation: by default [executable] again;
  /// `serveWith` resolves the launcher's path anew, so a symlink moved to
  /// a new release starts that release.
  final String Function()? nextExecutable;

  /// Called with the outcome of each [swap].
  final void Function(SwapOutcome outcome)? onSwap;

  /// Where `serve:swap` reads how a [swap] ended; null when nobody can ask.
  @internal
  SwapReport? report;

  /// The server that has the [report] of this one ([runningServer]).
  @internal
  Future<RunningServer?> Function()? holder;

  /// The servers of this application that run here ([runningServers]).
  @internal
  Future<List<RunningServer>> Function()? servers;

  /// Opens [report] where another server had it at first; null while one has it.
  @internal
  Future<SwapReport?> Function()? takeReport;

  /// The next try of [_takeLater], which [stop] ends.
  Timer? _asking;

  /// Whether `SIGHUP` starts a [swap]: with a terminal it stops the server.
  bool _hangupSwaps = true;

  /// The executable of the current generation, which a child that exits
  /// is restarted from.
  String _executable;

  /// The path that led to [_executable] at the last swap, when that was the
  /// one before too.
  String? _sameAgain;

  final Future<Process> Function(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
    Map<String, String>? environment,
  })
  _startProcess;

  /// The directory the server was started in, which the deploys after it may
  /// delete, and [executable] without its links; null when the directory was
  /// gone already.
  final String? _startedIn;
  final String _startedFrom;

  static String? _currentDirectory() {
    try {
      return Directory.current.path;
    } on FileSystemException {
      return null;
    }
  }

  /// The directory a child started from [executable] runs in: that of its
  /// release ([releaseDirectory]). Without it here, a child ran where this
  /// process was started: after a swap in the release before, whose
  /// `public/` it served, and nowhere once a deploy had deleted that one.
  String? _directoryOf(String executable) {
    final startedIn = _startedIn;
    if (startedIn == null || !p.isAbsolute(executable)) {
      return startedIn;
    }
    final directory = releaseDirectory(
      startedIn: startedIn,
      startedFrom: _startedFrom,
      program: executable,
    );
    if (Directory(directory).existsSync()) {
      return directory;
    }
    final bundle = bundleDirectory(executable, context: p.context);
    if (!Directory(bundle).existsSync()) {
      // The program is gone too: the start fails and says so.
      return directory;
    }
    logger.error(
      'The working directory $directory is gone: starting $executable in '
      '$bundle, where .env, public/ and storage/ are read now.',
    );
    return bundle;
  }

  /// The directory of the release the log files of this process are in.
  late String? _logsIn = _startedIn;

  /// Writes the log files of this process in the release of [executable] when
  /// they were in that of the release before: a deploy may delete that one,
  /// and the next day's file would make its directory again.
  void _moveLogs(String executable) {
    final startedIn = _startedIn, from = _logsIn;
    if (startedIn == null || from == null || !p.isAbsolute(executable)) {
      return;
    }
    final to = releaseDirectory(
      startedIn: startedIn,
      startedFrom: _startedFrom,
      program: executable,
    );
    if (to == from || !Directory(to).existsSync()) {
      return;
    }
    _logsIn = to;
    // Not the default context: it asks for the current directory.
    final paths = p.Context(style: p.style, current: from);
    for (final file in logger.handlers.whereType<DailyFileHandler>()) {
      if (paths.isWithin(from, file.directory)) {
        file.moveTo(
          paths.join(to, paths.relative(file.directory, from: from)),
          release: to,
        );
      }
    }
  }

  final Map<int, Process> _children = <int, Process>{};

  /// The children of the generation a [swap] is starting.
  final Map<int, Process> _incoming = <int, Process>{};

  /// The children of the generation a [swap] replaced or gave up, until
  /// they exit.
  final Set<Process> _outgoing = <Process>{};

  /// Completed with the reason when a child of the incoming generation
  /// exits before the swap is over.
  Completer<String>? _incomingFailed;

  static final Random _random = Random.secure();

  /// A child of a generation answers its readiness with this generation's
  /// token (`DARAVEL_PROCESS_TOKEN`), so that another server on its port
  /// is not taken for it.
  static String _newToken() =>
      [for (var i = 0; i < 16; i++) _random.nextInt(256).toRadixString(16)]
          .map((byte) => byte.padLeft(2, '0'))
          .join();

  /// The token of the current generation, which a restarted child gets.
  String _token = _newToken();

  int _generation = 0;
  bool _swapping = false;
  final CrashWindow _crashes;
  final List<StreamSubscription<ProcessSignal>> _signals = [];

  /// Swaps at a `SIGHUP`, until every child has stopped: one that comes
  /// during the stop is refused, and does not end this process.
  StreamSubscription<ProcessSignal>? _hangup;

  /// The restarts that wait for their delay.
  final Set<Timer> _restarts = <Timer>{};
  final Completer<void> _done = Completer<void>();
  bool _stopping = false;
  bool _started = false;
  int _exitCode = 0;

  /// Whether a signal stopped it before every process was ready: [start]
  /// throws then, though nothing failed.
  @internal
  bool get stoppedWhileStarting => _stoppedWhileStarting;
  bool _stoppedWhileStarting = false;

  /// The child being replaced for its memory, whose exit is no crash.
  Process? _recycled;

  /// The children that were asked to stop.
  final Expando<bool> _asked = Expando<bool>();

  /// The indexes whose child exited and does not listen again yet, with how
  /// many starts in a row did not listen in time.
  final Map<int, int> _down = <int, int>{};

  /// How many starts ended before the child listened since one that listened
  /// last did, or exited.
  int _inVain = 0;

  /// The children started in place of one that exited: another server can have
  /// taken the port meanwhile.
  final Expando<bool> _startedAgain = Expando<bool>();

  /// How long each child has run.
  final Expando<Stopwatch> _uptime = Expando<Stopwatch>();

  late final MemoryWatch _memory = MemoryWatch(
    thresholds: options.memory,
    logger: logger,
    restart: _recycle,
    cannotRestart: () => _swapping
        ? 'a swap is running'
        : p.isAbsolute(_executable) && !File(_executable).existsSync()
        ? 'its program $_executable is gone'
        : _down.isNotEmpty
        ? 'process ${_down.keys.first} exited and does not listen again yet'
        : _heaviest() == null
        ? 'every process was started less than '
              '${MemoryProbe.current.minUptime.inMinutes} minutes ago, so the '
              'limit looks too small for them'
        : null,
    collect: () => _children.values.forEach(_askToCollect),
    children: () => [
      for (final child in _children.values.followedBy(_outgoing)) child.pid,
    ],
  );

  /// The ports of the spawns whose `Process.start` has not returned yet:
  /// [done] waits for them too, since [stop] cannot signal a child it does not
  /// know of.
  final List<int> _starting = <int>[];

  /// The ports of children that started too late for their generation, until
  /// they have been stopped: one may come to listen meanwhile.
  final List<int> _late = <int>[];

  /// Stops [process], which started on [port] too late for its generation.
  Future<void> _retireLate(int port, Process process) async {
    _late.add(port);
    await _retire([process]);
    _late.remove(port);
  }

  /// The generation serving: 0 at the start, one more for each [swap].
  int get generation => _generation;

  /// The port of child [index] in [bank] (0 or 1; that of the current
  /// generation when null).
  int portOf(int index, {int? bank}) =>
      options.port + (bank ?? _generation % 2) * processes + index;

  /// The ports of the current generation's children.
  List<int> get ports => [for (var i = 0; i < processes; i++) portOf(i)];

  /// [ports] in a line of the log.
  String get _range =>
      processes == 1 ? '${ports.first}' : '${ports.first}-${ports.last}';

  /// The ports of both banks, for the proxy configuration.
  List<int> get allPorts => [
    for (var bank = 0; bank < 2; bank++)
      for (var i = 0; i < processes; i++) portOf(i, bank: bank),
  ];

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
    if (processes < 1) {
      throw ArgumentError.value(processes, 'processes', 'needs at least 1');
    }
    // Before the signal handlers, which only stop() cancels.
    if (_stopping) {
      throw StateError('The supervisor was stopped before it started.');
    }
    if (handleSignals) {
      _installSignalHandlers();
    }
    await _waitForPorts();
    for (var i = 0; i < processes && !_stopping; i++) {
      await _spawn(i);
    }
    await Future.wait([for (var i = 0; i < processes; i++) _waitReady(i)]);
    _started = true;
    logger.info(
      'Daravel: $processes ${processes == 1 ? 'process' : 'processes'} '
      'listening on ${options.host}:$_range. '
      'Proxy upstream:\n${upstreamBlock()}',
    );
    _memory.start();
    _tellServing();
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

  /// Waits until nobody listens on the ports of the first generation: what
  /// accepts there before a child runs is another program, which [_waitReady]
  /// would take for the child. One that is stopping may still let go of them;
  /// a [StateError] when it does not within [_portsAllowance].
  ///
  /// The server that has the [report] of this one is asked itself, whatever
  /// its ports are: they are others since a swap, or with another number of
  /// processes, and nobody listens there while a process is started again.
  /// This one was started a second time by mistake when that one does not stop:
  /// a [StateError] at once. When it stops, its ports are waited for too.
  Future<void> _waitForPorts() async {
    final allowed = _atMost(_portsAllowance, options.readyTimeout);
    final watch = Stopwatch()..start();
    var told = false;
    while (!_stopping) {
      // Read once for each look.
      final before = report == null ? _refuseBeside(await _holder()) : null;
      final asked = {...ports, ...?before?.ports}.toList();
      final accepts = await Future.wait([
        for (final port in asked)
          _accepts(port, within: const Duration(milliseconds: 500)),
      ]);
      final taken = [
        for (final (i, port) in asked.indexed)
          if (accepts[i]) port,
      ];
      if (taken.isEmpty) {
        if (takeReport case final take? when report == null) {
          SwapReport? opened;
          try {
            opened = await take();
          } on FileSystemException {
            // It serves without it, and asks again.
          }
          if (_stopping) {
            return await opened?.close();
          }
          report = opened;
          if (opened == null) {
            _refuseBeside(await _holder());
            _takeLater(take);
          }
        }
        return;
      }
      final isLate = watch.elapsed >= allowed;
      if (isLate || !told) {
        // Read for the words only: one with another APP_PORT may let go of it
        // as well, at the end of its swap.
        final owner = (await servers?.call() ?? const <RunningServer>[])
            .where(
              (server) => server.pid != pid && server.ports.any(taken.contains),
            )
            .firstOrNull;
        final port = owner?.ports.firstWhere(taken.contains) ?? taken.first;
        final why =
            '${owner == null ? 'another program' : 'the server of this '
                      'application with pid ${owner.pid} and '
                      'APP_PORT=${owner.appPort}'} listens on port $port';
        if (isLate) {
          throw StateError('The server could not be started: $why.');
        }
        told = true;
        logger.warning(
          'The server is not started yet: $why. Waiting up to '
          '${readyTimeoutText(allowed)} for it to end.',
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  /// Takes the [report] once nobody has it any more. The server before this one
  /// has let go of its ports, but may be at its last requests for as long as
  /// its shutdown takes, and this one serves meanwhile. Another start may come
  /// first then, and has it until it fails for the ports of this one.
  ///
  /// What cannot be read, or has a holder that tells nothing of itself, is
  /// [warned] of once and asked for every minute from then on: a disk that was
  /// away comes back.
  void _takeLater(
    Future<SwapReport?> Function() take, {
    Duration after = const Duration(seconds: 1),
    bool told = true,
    bool warned = false,
  }) {
    if (_stopping || report != null) {
      return;
    }
    _asking = Timer(after, () async {
      var tells = false;
      Object? why;
      try {
        if (await take() case final taken?) {
          if (_stopping) {
            return await taken.close();
          }
          report = taken;
          if (_started) {
            _tellServing();
            if (_swapping) {
              taken.swapping();
            }
          }
          return;
        }
        // None at one look may have been the end of one, before the next.
        tells = await _holder() != null;
        if (!told && !tells) {
          why = 'a server that tells nothing of itself has it';
        }
      } on Object catch (error) {
        why = error;
      }
      if (why != null && !warned) {
        // It serves without it.
        logger.warning(
          '`serve:swap` cannot ask this server for a swap, for it has no '
          'report: $why. It is asked for again every minute',
        );
      }
      _takeLater(
        take,
        after: Duration(seconds: why == null ? 1 : 60),
        told: tells,
        warned: warned || why != null,
      );
    });
  }

  void _tellServing() => report?.serving(
    hangupSwaps: _hangupSwaps,
    ports: ports,
    program: _executable,
  );

  /// [holder], but for one that has the pid of this process: that is one in
  /// another container, whose ports are not those of this one.
  Future<RunningServer?> _holder() async {
    final one = await holder?.call();
    return one?.pid == pid ? null : one;
  }

  /// [one], which has the [report] of this server, when there is none or it is
  /// stopping; a [StateError] when it goes on.
  RunningServer? _refuseBeside(RunningServer? one) {
    if (one == null || one.stops) {
      return one;
    }
    throw StateError(
      'The server could not be started: the server of this application with '
      'pid ${one.pid} '
      '${one.ports.isEmpty ? 'is starting' : 'serves on ${_inWords(one.ports)}'}'
      '. Stop that one first, or give it a new release with `serve:swap`.',
    );
  }

  static String _inWords(List<int> ports) => ports.length == 1
      ? 'port ${ports.single}'
      : 'ports ${ports.first}-${ports.last}';

  /// How long a server that ends may take to let go of its ports.
  static const Duration _portsAllowance = Duration(seconds: 10);

  /// An nginx `upstream` block (Caddy: `reverse_proxy` with the same
  /// addresses) that balances over the children of both banks: one bank
  /// serves, the other is where a [swap] starts the next generation.
  /// nginx tries the next server when one refuses the connection
  /// (`proxy_next_upstream error`, its default); a proxy with active
  /// health checks should check [readinessPath].
  String upstreamBlock() {
    final buffer = StringBuffer('upstream daravel {\n');
    for (final port in allPorts) {
      // max_fails=0: a refused connect to the idle bank does not mark it
      // down for fail_timeout, which would hold a new generation back.
      buffer.writeln('    server ${options.host}:$port max_fails=0;');
    }
    buffer
      ..writeln('    keepalive 64;')
      ..write('}');
    return buffer.toString();
  }

  Future<Process> _spawn(int index) async {
    final generation = _generation;
    final process = await _launch(index, generation, _executable, _token);
    if (generation != _generation) {
      // A swap took over while it started: drained with the generation
      // it belongs to.
      unawaited(process.exitCode.then((code) => _onExit(index, process, code)));
      unawaited(_retireLate(portOf(index, bank: generation % 2), process));
      return process;
    }
    _children[index] = process;
    unawaited(process.exitCode.then((code) => _onExit(index, process, code)));
    if (_stopping) {
      // stop() ran during the start and signalled only the others; done
      // waits for this one's exit. After the shutdown timeout nothing
      // waits any more, so it is killed outright.
      _drain(process);
    }
    return process;
  }

  /// Starts child [index] of [generation] from [executable], on that
  /// generation's bank.
  Future<Process> _launch(
    int index,
    int generation,
    String executable,
    String token, {
    bool takesOver = false,
  }) async {
    final port = portOf(index, bank: generation % 2);
    _starting.add(port);
    final Process process;
    try {
      process = await _startProcess(
        executable,
        arguments,
        workingDirectory: _directoryOf(executable),
        environment: <String, String>{
          ...environment,
          'APP_HOST': options.host,
          'APP_PORT': '$port',
          'APP_PROCESSES': '1',
          'DARAVEL_PROCESS_INDEX': '$index',
          'DARAVEL_PROCESS_COUNT': '$processes',
          'DARAVEL_PROCESS_GENERATION': '$generation',
          'DARAVEL_PROCESS_TOKEN': token,
          // The child exits when its stdin closes, which the operating system
          // does when this process dies, even when it is killed outright
          // (no signal reaches it on Windows): no orphan keeps the port.
          'DARAVEL_PROCESS_WATCH_PARENT': 'stdin',
          // Its embedded workers wait until stdin says that it has.
          if (takesOver) 'DARAVEL_PROCESS_TAKES_OVER': 'stdin',
        },
      );
    } on Object {
      _starting.remove(port);
      _finishIfStopped();
      rethrow;
    }
    _starting.remove(port);
    _uptime[process] = Stopwatch()..start();
    // Logs go where this process's go; stdin stays open as the lifeline.
    // When nobody reads those any more the lines are lost, not the server.
    stdout.done.ignore();
    stderr.done.ignore();
    // Another stdout in this zone is given as it is.
    final (out, err) = overridesIo ? (null, null) : (StdFile.out, StdFile.err);
    process.stdout.listen(_adder(stdout, out), onError: (Object _) {});
    process.stderr.listen(_adder(stderr, err), onError: (Object _) {});
    logger.info(
      'Process $index (pid ${process.pid}) on port $port'
      '${generation == 0 ? '' : ', generation $generation'}',
    );
    return process;
  }

  /// Writes to [std], which is [file] if it is one.
  static void Function(List<int>) _adder(Stdout std, StdFile? file) =>
      file == null
      ? std.add
      : (bytes) {
          try {
            file.write(
              bytes,
              tell: file == StdFile.out ? LogLineQueue.addToStderr : null,
            );
          } on FileSystemException {
            // Lost; the next ones are written once they can be.
          }
        };

  /// Completes [done] once stopping and no child runs or is starting.
  void _finishIfStopped() {
    if (_stopping &&
        _children.isEmpty &&
        _incoming.isEmpty &&
        _outgoing.isEmpty &&
        _starting.isEmpty &&
        !_done.isCompleted) {
      _done.complete();
    }
  }

  /// Waits until child [index] listens; a [StateError] when the supervisor
  /// stops.
  Future<void> _waitReady(int index) async {
    final watch = Stopwatch()..start();
    Duration left() => options.readyTimeout - watch.elapsed;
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
          portOf(index, bank: 0),
          timeout: _atMost(const Duration(seconds: 1), left()),
        );
        if (!_isItself(socket)) {
          return;
        }
        throw const SocketException('connected to itself');
      } on Object catch (error) {
        // A child that leaves as it is asked resets the connection, for
        // which `dart:io` has a bare OSError: not ready either.
        if (error is! SocketException && error is! OSError) {
          rethrow;
        }
        if (left() <= Duration.zero) {
          throw TimeoutException(
            'Process $index did not listen on port '
            '${portOf(index, bank: 0)} within '
            '${readyTimeoutText(options.readyTimeout)}. Set '
            'SERVER_READY_TIMEOUT to a longer time when its boot needs it.',
          );
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  }

  void _onExit(int index, Process process, int code) {
    // A child says so only when it was asked to, by the `.env` of its
    // release. One that crashed or that a signal ended (the system out of
    // memory, a second signal) says nothing. One that a swap is starting
    // counts too: the proxy may have sent it requests.
    if (_stopping &&
        (code == ServeOptions.forcedStopExitCode ||
            options.reportForcedStop &&
                code != 0 &&
                code != MemoryThresholds.exitCode &&
                !_endedHere(code))) {
      _forced();
    }
    if (_outgoing.remove(process)) {
      // The generation a swap replaced: draining, not restarted.
      _finishIfStopped();
      return;
    }
    if (_incoming[index] == process) {
      _incoming.remove(index);
      final failed = _incomingFailed;
      if (failed != null && !failed.isCompleted) {
        failed.complete(
          'process $index of generation ${_generation + 1} exited ($code) '
          'before it was ready',
        );
      }
      _finishIfStopped();
      return;
    }
    if (_children[index] != process) {
      return;
    }
    _children.remove(index);
    if (_stopping) {
      if (code > 0 &&
          code != MemoryThresholds.exitCode &&
          code != ServeOptions.forcedStopExitCode) {
        // Not one that a signal ended (below 0): see above.
        _exitCode = 1;
      }
      _finishIfStopped();
      return;
    }
    if (_down.containsKey(index)) {
      _startedInVain(index);
    } else {
      _down[index] = 0;
      _inVain = 0;
    }
    if (identical(_recycled, process)) {
      unawaited(_respawn(index, _generation));
      return;
    }
    _crashed(index, 'exited ($code)');
  }

  /// Whether [code] is that of a child [_drain] ended at once: on Windows,
  /// where `TerminateProcess` is given -1 (a crash is below 0 there too), and
  /// elsewhere before it heard signals, which it does before it listens.
  static bool _endedHere(int code) =>
      code == (Platform.isWindows ? -1 : -ProcessSignal.sigterm.signalNumber);

  /// The stop cut requests or jobs of a child off. The crash of one that is
  /// not replaced says more.
  void _forced() {
    if (_exitCode == 0) {
      _exitCode = ServeOptions.forcedStopExitCode;
    }
  }

  void _startedInVain(int index) {
    _down[index] = (_down[index] ?? 0) + 1;
    _inVain++;
  }

  /// Asks [child] to stop, once: a child listens for the signal no more when
  /// it drains, so a second one would end it at once, with its requests in
  /// flight. Windows has no signal to ask with: it is killed there.
  void _drain(Process child) {
    if (_asked[child] ?? false) {
      return;
    }
    _asked[child] = true;
    child.kill(
      // Once [done] has completed nothing waits for it any more.
      Platform.isWindows || _done.isCompleted
          ? ProcessSignal.sigkill
          : ProcessSignal.sigterm,
    );
  }

  /// Asks [child] to stop and waits until it has exited; it is killed when
  /// it has not after the shutdown timeout.
  Future<void> _end(Process child) async {
    _drain(child);
    await child.exitCode.timeout(
      options.shutdownTimeout + const Duration(seconds: 2),
      onTimeout: () {
        logger.warning('Process ${child.pid} did not stop in time; killing.');
        child.kill(ProcessSignal.sigkill);
        return child.exitCode.timeout(_killAllowance, onTimeout: () => -1);
      },
    );
  }

  /// How long the end of a killed process is waited for. The system ends it
  /// at once, but for one that waits in the kernel (for a disk that does not
  /// answer).
  static const Duration _killAllowance = Duration(seconds: 2);

  /// The index of the child that holds the most memory, of those that have
  /// run long enough to be replaced; null when none has.
  int? _heaviest() {
    final probe = MemoryProbe.current;
    int? heaviest;
    var most = -1;
    for (final MapEntry(key: index, value: child) in _children.entries) {
      final held = probe.heldBy(child.pid);
      if (held > most &&
          (_uptime[child]?.elapsed ?? .zero) >= probe.minUptime) {
        heaviest = index;
        most = held;
      }
    }
    return heaviest;
  }

  /// Drains the heaviest child, starts it again on its port and waits until
  /// it listens: the others serve meanwhile, and the next one is replaced
  /// only then. Old before new, since both at once is what the limit has no
  /// room for. When the new one does not listen in time, the memory is read
  /// again ([_endUnlessListening] sees to the process), but no other child is
  /// taken away while [_down] names one.
  Future<void> _recycle() async {
    final index = _heaviest();
    final process = _children[index];
    if (index == null || process == null || _stopping) {
      return;
    }
    final generation = _generation;
    final bank = generation % 2;
    for (var other = 0; other < processes; other++) {
      if (other != index && !await _accepts(portOf(other, bank: bank))) {
        logger.warning(
          'Process $index is not replaced now: process $other does not listen.',
        );
        return;
      }
    }
    if (_stopping || _swapping || !identical(_children[index], process)) {
      return;
    }
    logger.warning('Replacing process $index (pid ${process.pid}).');
    _recycled = process;
    await _end(process);
    // [_endUnlessListening] tells: a connection made here could come first, and
    // the next reading would find the process still in [_down].
    final watch = Stopwatch()..start();
    while (_down.containsKey(index) &&
        !_stopping &&
        _generation == generation &&
        watch.elapsed < options.readyTimeout) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  static void _askToCollect(Process child) => _tell(child, 'collect');

  /// [watchSupervisorParent] of [child] reads [word].
  static void _tell(Process child, String word) {
    try {
      child.stdin.done.ignore();
      child.stdin.writeln(word);
    } on Object {
      // Gone: its exit is handled where it is reported.
    }
  }

  /// Writes [word] to [child]: why it does not hear, or null once it is
  /// written.
  Future<Object?> _write(Process child, String word) async {
    try {
      child.stdin.done.ignore();
      child.stdin.writeln(word);
      await child.stdin.flush().timeout(const Duration(seconds: 2));
      return null;
    } on Object catch (error) {
      return error;
    }
  }

  /// Fails when child [index] of the generation that a swap starts could not
  /// be told that it takes over. It would serve then, but its embedded workers
  /// would wait for ever, with those of the generation before gone. Asked of
  /// all of them before any is told: the workers of one that was told have
  /// begun, and no rollback undoes what they do.
  Future<void> _askToHear(int index, Process child) async {
    // A release that does not know the word collects its garbage.
    if (await _write(child, _doYouHear) case final error?) {
      throw StateError(
        'process $index of generation ${_generation + 1} could not be told '
        'that it takes over ($error)',
      );
    }
  }

  /// Tells [child], which serves as [index] now, that it has taken over. One
  /// that hears no more is replaced, as after a crash: its workers would never
  /// start.
  Future<void> _tellTakenOver(int index, Process child) async {
    if (await _write(child, _takenOver) case final error?) {
      logger.error(
        'Process $index (pid ${child.pid}) could not be told that it has taken '
        'over ($error); stopping it.',
      );
      // From here on, and not only once it has exited: it may drain for longer
      // than the swap takes.
      _down[index] = 0;
      unawaited(_end(child));
    }
  }

  /// Counts a crash of child [index], which [what] tells, and starts it
  /// again after a delay, or gives up. A restart that fails is one too.
  void _crashed(int index, String what) {
    final backoff = _crashes.add(unready: _down[index] ?? 0);
    if (backoff == null) {
      final loop = '${_crashes.length} exits within a minute';
      unawaited(_crashLoop(index, what, loop));
      return;
    }
    if (_inVain >= maxCrashesPerMinute) {
      final loop = '$_inVain starts in a row did not come to listen';
      unawaited(_crashLoop(index, what, loop));
      return;
    }
    logger.error('Process $index $what; restarting in ${backoff.inSeconds}s.');
    _restartAfter(backoff, index);
  }

  /// The crash of child [index] that reached [maxCrashesPerMinute], as [loop]
  /// tells: stops with exit code 1, for the process manager to start
  /// everything again, unless another child serves. What stops this one from
  /// starting (its release is deleted, its `.env` is refused) would stop
  /// them all after that, so the one that serves is left alone.
  Future<void> _crashLoop(int index, String what, String loop) async {
    final generation = _generation;
    final told = 'Process $index $what. Crash loop: $loop';
    final serving = _started ? await _serving(except: index) : null;
    if (_stopping || _generation != generation) {
      return;
    }
    // A swap may be what helps: it is over within its ready timeout, and the
    // next crash asks again.
    if (serving == null && !_swapping) {
      logger.error('$told; stopping with exit code 1.');
      _exitCode = 1;
      unawaited(stop());
      return;
    }
    logger.error(
      '$told; '
      '${serving == null ? 'a swap is under way' : 'process $serving serves on'}'
      ', trying again in ${_crashLoopDelay.inSeconds}s.',
    );
    _restartAfter(_crashLoopDelay, index);
  }

  /// The longest of [CrashWindow]'s delays.
  static const Duration _crashLoopDelay = Duration(seconds: 32);

  /// The index of a child that answers requests and stays: not [except],
  /// nor one that was asked to stop. Null when there is none.
  Future<int?> _serving({required int except}) async {
    final bank = _generation % 2;
    for (final MapEntry(key: index, value: child)
        in _children.entries.toList()) {
      if (index != except &&
          !(_asked[child] ?? false) &&
          await _answers(
            portOf(index, bank: bank),
            withToken: _startedAgain[child] ?? false,
          ) &&
          identical(_children[index], child)) {
        return index;
      }
    }
    return null;
  }

  void _restartAfter(Duration delay, int index) {
    final generation = _generation;
    late final Timer timer;
    timer = Timer(delay, () {
      _restarts.remove(timer);
      unawaited(_respawn(index, generation));
    });
    _restarts.add(timer);
  }

  /// Starts child [index] again, unless a swap in the meantime put a child of
  /// a new generation there. One that cannot be started (the executable is
  /// gone, its port is taken) has crashed once more.
  Future<void> _respawn(int index, int generation) async {
    if (_stopping || _generation != generation) {
      return;
    }
    // The child before it has exited, so what accepts here is not a child.
    // One started now could not bind the port, and [_endUnlessListening]
    // would take the other program for it.
    final port = portOf(index, bank: generation % 2);
    final taken = await _accepts(port);
    if (_stopping || _generation != generation) {
      return;
    }
    if (taken) {
      _startedInVain(index);
      _crashed(
        index,
        'could not be started: another program listens on port $port',
      );
      return;
    }
    final Process process;
    try {
      process = await _spawn(index);
      _startedAgain[process] = true;
    } on Object catch (error) {
      if (!_stopping && _generation == generation) {
        _startedInVain(index);
        _crashed(index, 'could not be started ($error)');
      }
      return;
    }
    await _endUnlessListening(index, process, generation % 2);
  }

  /// Stops child [index] of [bank], started again as [process], when it does
  /// not listen within [ServeOptions.readyTimeout]: a boot that hangs would
  /// leave its port closed for good. Its exit counts as a crash.
  Future<void> _endUnlessListening(int index, Process process, int bank) async {
    final port = portOf(index, bank: bank);
    final watch = Stopwatch()..start();
    // Until it exits, is stopped, or a swap replaces it.
    bool current() => !_stopping && identical(_children[index], process);
    while (current()) {
      final listens = await _accepts(
        port,
        within: const Duration(milliseconds: 500),
      );
      if (!current()) {
        return;
      }
      if (listens) {
        _down.remove(index);
        _inVain = 0;
        return;
      }
      if (watch.elapsed < options.readyTimeout) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        continue;
      }
      logger.error(
        'Process $index (pid ${process.pid}) was started again and did not '
        'listen on port $port within '
        '${readyTimeoutText(options.readyTimeout)} (SERVER_READY_TIMEOUT); '
        'stopping it.',
      );
      return _end(process);
    }
  }

  /// Asks every child to stop and waits up to the shutdown timeout before
  /// killing the rest.
  Future<void> stop() async {
    if (_stopping) {
      return done;
    }
    _stopping = true;
    // Before a signal is heard no more: `serve:swap` sends none from here.
    report?.stopping();
    _memory.stop();
    // A timer left would keep the program running after [done].
    _asking?.cancel();
    for (final timer in _restarts) {
      timer.cancel();
    }
    _restarts.clear();
    // Before the first await: a start that returns during it signals its
    // own child, which this loop must not signal again. The generation that a
    // swap has replaced may not have been asked yet: the new one is told
    // first.
    [..._children.values, ..._outgoing].forEach(_drain);
    // The swap stops the generation it is starting.
    final failed = _incomingFailed;
    if (failed != null && !failed.isCompleted) {
      failed.complete('the server is stopping');
    }
    _finishIfStopped();
    for (final subscription in _signals) {
      await subscription.cancel();
    }
    _signals.clear();
    await done.timeout(
      options.shutdownTimeout + const Duration(seconds: 2),
      onTimeout: () {
        for (final child in [
          ..._children.values,
          ..._outgoing,
          ..._incoming.values,
        ]) {
          logger.warning('Process ${child.pid} did not stop in time; killing.');
          child.kill(ProcessSignal.sigkill);
          if (options.reportForcedStop) {
            _forced();
          }
        }
        if (!_done.isCompleted) {
          _done.complete();
        }
      },
    );
    await _hangup?.cancel();
  }

  void _installSignalHandlers() {
    _signals.add(
      _watchSignal(ProcessSignal.sigint).listen((_) => _onSignal('SIGINT')),
    );
    if (!Platform.isWindows) {
      bool terminal;
      try {
        terminal = _hasTerminal();
      } on Object {
        // stdin that cannot tell (closed, or not a file): no terminal.
        terminal = false;
      }
      _hangupSwaps = !terminal;
      _signals.add(
        _watchSignal(ProcessSignal.sigterm).listen((_) => _onSignal('SIGTERM')),
      );
      final hangup = _watchSignal(ProcessSignal.sighup);
      if (terminal) {
        // It hung up: a foreground run ends, as before.
        _signals.add(hangup.listen((_) => _onSignal('SIGHUP')));
      } else {
        _hangup = hangup.listen((_) {
          logger.info('Received SIGHUP, swapping to a new generation...');
          swap().ignore();
        });
      }
    }
  }

  /// Starts a new generation of the children from [nextExecutable] on
  /// the other bank of ports, waits until each answers [readinessPath]
  /// with 200 (within [ServeOptions.readyTimeout]), then stops the old
  /// generation as [stop] would, within [ServeOptions.shutdownTimeout].
  /// When a new child exits or is not ready in time, the new generation is
  /// stopped in the same way and the old one serves on ([SwapRolledBack]).
  /// A swap asked for while one runs, before [start] is over or during a stop
  /// is refused, not queued.
  ///
  /// A refused swap is logged as a warning and not given to [onSwap]:
  /// nothing was tried.
  Future<SwapOutcome> swap() async {
    final refused = _stopping
        ? 'the server is stopping'
        // [start] waits for the first generation, on its ports.
        : !_started
        ? 'the server is still starting'
        : _swapping
        ? 'a swap is already running'
        : null;
    if (refused != null) {
      logger.warning('Swap refused: $refused.');
      return SwapRolledBack(refused);
    }
    SwapOutcome outcome;
    _swapping = true;
    report?.swapping();
    try {
      outcome = await _swap();
    } on Object catch (error) {
      outcome = SwapRolledBack('$error');
    } finally {
      _swapping = false;
    }
    // Whatever the outcome: another swap may end before a deploy looks.
    final down = [..._down.keys];
    final left = [for (final child in _outgoing) child.pid];
    void tell(String message, {required bool swapped}) => report?.ended(
      swapped: swapped,
      message: [
        message,
        if (down.isNotEmpty)
          'But process ${down.join(', ')} has exited since, or is about to, '
              'and does not listen again yet: the log of the server tells why.',
        if (left.isNotEmpty)
          'But pid ${left.join(', ')} still runs, though it was to end: it may '
              'answer requests.',
      ].join(' '),
      ports: ports,
      program: _executable,
      down: down,
      left: left,
    );
    switch (outcome) {
      case Swapped(:final generation, :final elapsed):
        final again = _sameAgain;
        final message =
            'Swapped to generation $generation in '
            '${(elapsed.inMilliseconds / 1000).toStringAsFixed(1)}s, on '
            '${processes == 1 ? 'port' : 'ports'} $_range. It runs '
            '$_executable${again == null ? '' : ' again: $again leads there'}.';
        logger.info(message);
        tell(message, swapped: true);
      case SwapRolledBack(:final reason):
        final message = 'Swap rolled back: $reason.';
        logger.error(message);
        tell(message, swapped: false);
    }
    onSwap?.call(outcome);
    return outcome;
  }

  Future<SwapOutcome> _swap() async {
    final watch = Stopwatch()..start();
    final generation = _generation + 1;
    final bank = generation % 2;
    final String next, executable;
    try {
      next = nextExecutable?.call() ?? _executable;
      // The release the path leads to now: this generation's restarts
      // stay on it when a symlink moves on.
      executable =
          await FileSystemEntity.type(next) == FileSystemEntityType.notFound
          ? next
          : await File(next).resolveSymbolicLinks();
    } on Object catch (error) {
      return SwapRolledBack('no executable to start: $error');
    }
    // A port of the bank taken (another application on APP_PORT + N):
    // the new children could not bind it, and what answers there is not
    // them. Nor is what an earlier generation asked for and may come to
    // listen there yet.
    for (var i = 0; i < processes; i++) {
      final at = portOf(i, bank: bank);
      if (_starting.contains(at) || _late.contains(at)) {
        return SwapRolledBack(
          'a start on port $at of bank $bank is still pending',
        );
      }
      if (await _accepts(at)) {
        return SwapRolledBack('port $at of bank $bank is in use');
      }
    }
    // A stop during the checks above had no incoming generation to cancel.
    if (_stopping) {
      return const SwapRolledBack('the server is stopping');
    }
    final token = _newToken();
    final failed = _incomingFailed = Completer<String>();
    final since = Stopwatch()..start();
    try {
      for (var i = 0; i < processes; i++) {
        final process = await _launched(
          _launch(i, generation, executable, token, takesOver: true),
          portOf(i, bank: bank),
          i,
          failed,
          since,
        );
        _incoming[i] = process;
        unawaited(process.exitCode.then((code) => _onExit(i, process, code)));
        if (_stopping) {
          throw StateError('the server is stopping');
        }
        if (failed.isCompleted) {
          break;
        }
      }
      final ready = Future.wait([
        for (var i = 0; i < processes; i++)
          _waitAnswering(portOf(i, bank: bank), i, token, failed, since),
      ]);
      // A new child that exits, or a stop, completes [failed]: the waits
      // end at their next try, and one for an answer is not waited for,
      // since the children that are ready are to drain now.
      await Future.any([ready, failed.future]);
      if (failed.isCompleted) {
        throw StateError(await failed.future);
      }
      await Future.wait([
        for (final MapEntry(key: index, value: child) in _incoming.entries)
          _askToHear(index, child),
      ]);
      if (failed.isCompleted) {
        throw StateError(await failed.future);
      }
    } on Object catch (error) {
      _incomingFailed = null;
      if (!failed.isCompleted) {
        failed.complete('$error');
      }
      final reason = switch (error) {
        StateError(:final message) => message,
        TimeoutException(:final message) => message ?? '$error',
        _ => '$error',
      };
      logger.warning('Stopping generation $generation: $reason.');
      final rejected = [..._incoming.values];
      _incoming.clear();
      // The proxy may have sent requests to those that were ready: they
      // finish them, as on a stop. The next swap needs their ports.
      await _retire(rejected);
      return SwapRolledBack(reason);
    }
    _incomingFailed = null;
    // The flip: crashes and restarts follow the new generation from here.
    final old = [..._children.values];
    _children
      ..clear()
      ..addAll(_incoming);
    _incoming.clear();
    _generation = generation;
    _sameAgain = executable == _executable ? next : null;
    _executable = executable;
    _token = token;
    _crashes.clear();
    _down.clear();
    _inVain = 0;
    _moveLogs(executable);
    _outgoing.addAll(old);
    // Before the old ones are asked to stop: a tick that these leave out is
    // the first of the new ones.
    await Future.wait([
      for (final MapEntry(key: index, value: child) in _children.entries)
        _tellTakenOver(index, child),
    ]);
    await _retire([...old.where(_outgoing.contains)]);
    return Swapped(generation, watch.elapsed);
  }

  /// The child [index] on [port] that [launching] starts for a swap; an error
  /// once [failed], or when it has not started within the ready timeout
  /// [since] the first one was asked for. One that starts after that is
  /// stopped.
  Future<Process> _launched(
    Future<Process> launching,
    int port,
    int index,
    Completer<String> failed,
    Stopwatch since,
  ) async {
    final left = options.readyTimeout - since.elapsed;
    final process = await Future.any<Process?>([
      launching,
      failed.future.then((_) => null),
    ]).timeout(_atMost(options.readyTimeout, left), onTimeout: () => null);
    if (process != null) {
      return process;
    }
    launching.then((late) {
      unawaited(late.exitCode.then((code) => _onExit(index, late, code)));
      return _retireLate(port, late);
    }).ignore();
    throw failed.isCompleted
        ? StateError(await failed.future)
        : TimeoutException(
            'process $index could not be started within '
            '${readyTimeoutText(options.readyTimeout)} (SERVER_READY_TIMEOUT)',
          );
  }

  /// Stops [children], which no longer count as this server's, and waits
  /// for them to exit: up to the shutdown timeout, then they are killed. One
  /// that has not ended [_killAllowance] after that stays in [_outgoing].
  Future<void> _retire(List<Process> children) async {
    _outgoing.addAll(children);
    children.forEach(_drain);
    _finishIfStopped();
    final ended = Future.wait([for (final child in children) child.exitCode]);
    await ended.timeout(
      options.shutdownTimeout + const Duration(seconds: 2),
      onTimeout: () {
        for (final child in children) {
          if (_outgoing.contains(child)) {
            logger.warning(
              'Process ${child.pid} did not stop in time; killing.',
            );
            child.kill(ProcessSignal.sigkill);
          }
        }
        return ended.timeout(
          _killAllowance,
          onTimeout: () {
            for (final child in children) {
              if (_outgoing.contains(child)) {
                logger.error(
                  'Process ${child.pid} still runs, though it was killed.',
                );
              }
            }
            return const <int>[];
          },
        );
      },
    );
  }

  /// Whether the child on [port] answers a request, with any status: its
  /// store may be down. For a child that was [_startedAgain], [withToken]: only
  /// the generation's token, as in [_waitAnswering], tells it from another
  /// server on its port. One that never gave its port up needs none, which a
  /// middleware that answers first, or a readiness route of the application's
  /// own, may leave out. A connect alone says nothing of a child whose event
  /// loop hangs, for which the system accepts. Without a [readinessPath], that
  /// it accepts must do.
  Future<bool> _answers(int port, {required bool withToken}) async {
    final path = readinessPath;
    if (path == null) {
      return _accepts(port);
    }
    final client = _probe();
    try {
      final request = await client
          .get(options.host, port, path)
          .timeout(const Duration(seconds: 2));
      final token = _token;
      // Its own answer counts, not that of the place it leads to.
      request.followRedirects = false;
      request.headers.set(_tokenHeader, token);
      // The headers tell: the body, which may never end, is not read.
      final response = await request.close().timeout(
        const Duration(seconds: 5),
      );
      return !withToken || response.headers.value(_tokenHeader) == token;
    } on Object {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  /// Whether [socket], which it closes, is connected to itself: Linux does
  /// that to one that dials a free port of the ephemeral range (TCP
  /// simultaneous open). Its source port is the target port, and nobody
  /// listens there. Throws an [OSError] when the other side has reset it.
  static bool _isItself(Socket socket) {
    try {
      return socket.port == socket.remotePort;
    } finally {
      socket.destroy();
    }
  }

  /// Whether something accepts a connection on [port].
  Future<bool> _accepts(
    int port, {
    Duration within = const Duration(seconds: 1),
  }) async {
    try {
      final socket = await Socket.connect(options.host, port, timeout: within);
      return !_isItself(socket);
    } on Object {
      return false;
    }
  }

  /// Waits until [port] answers [readinessPath] with 200 and the
  /// generation's [token] (or accepts a connection, without a path),
  /// within [ServeOptions.readyTimeout] [since] the first child was asked
  /// for. The timeout names what it last answered. It gives up once the
  /// generation has [failed].
  Future<void> _waitAnswering(
    int port,
    int index,
    String token,
    Completer<String> failed,
    Stopwatch since,
  ) async {
    Duration left() => options.readyTimeout - since.elapsed;
    final path = readinessPath;
    String? last;
    final client = _probe();
    try {
      while (!failed.isCompleted) {
        try {
          if (path == null) {
            final socket = await Socket.connect(
              options.host,
              port,
              timeout: _atMost(const Duration(seconds: 1), left()),
            );
            if (!_isItself(socket)) {
              return;
            }
          } else {
            final request = await client
                .get(options.host, port, path)
                .timeout(_atMost(const Duration(seconds: 2), left()));
            // A page behind a redirect is there when nothing is ready.
            request.followRedirects = false;
            request.headers.set(_tokenHeader, token);
            final response = await request.close().timeout(
              _atMost(const Duration(seconds: 5), left()),
            );
            // The body too: an answer that never ends is not one.
            await response.drain<void>().timeout(
              _atMost(const Duration(seconds: 5), left()),
            );
            final status = response.statusCode;
            if (response.headers.value(_tokenHeader) != token) {
              last =
                  'answered $status without its token: another server on '
                  'the port, a custom $path route that does not echo '
                  '$_tokenHeader, or a release built with an older daravel';
            } else if (status == HttpStatus.ok) {
              return;
            } else {
              last = 'answered $status';
            }
          }
        } on TimeoutException {
          // An attempt that the end of the time cut short says less than the
          // one before it. Its timer can fire a moment early.
          if (last == null || left() > const Duration(milliseconds: 100)) {
            last = 'no answer in time';
          }
        } on Object catch (error) {
          // Not listening yet.
          last = '$error';
        }
        if (left() <= Duration.zero) {
          throw TimeoutException(
            'process $index on port $port was not ready'
            '${path == null ? '' : ' ($path)'} within '
            '${readyTimeoutText(options.readyTimeout)} '
            '(SERVER_READY_TIMEOUT)'
            '${last == null ? '' : '; last: $last'}',
          );
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    } finally {
      client.close(force: true);
    }
  }

  /// The client that asks a child for its readiness: the child itself, never
  /// through an `HTTP_PROXY` of the environment, which would answer for it and
  /// get its token.
  static HttpClient _probe() => HttpClient()
    ..connectionTimeout = const Duration(seconds: 1)
    ..idleTimeout = Duration.zero
    ..findProxy = (_) => 'DIRECT';

  /// [wait], or the time [left] when that is shorter.
  static Duration _atMost(Duration wait, Duration left) =>
      left < wait ? (left.isNegative ? Duration.zero : left) : wait;

  /// The header a child's readiness answers with its generation's token,
  /// when asked with it.
  static const String _tokenHeader = 'x-daravel-process-token';

  /// Whether a signal stopped the server: its process is to end.
  @internal
  bool get stoppedBySignal => _stoppedBySignal;
  bool _stoppedBySignal = false;

  void _onSignal(String name) {
    _stoppedBySignal = true;
    logger.info('Received $name, stopping ${_children.length} processes...');
    _stoppedWhileStarting = !_started && !_stopping;
    unawaited(stop());
  }
}

/// What a [ProcessSupervisor.swap] did.
sealed class SwapOutcome {
  const SwapOutcome();
}

/// The new generation took over.
final class Swapped extends SwapOutcome {
  /// [generation] serving, after [elapsed] from the start of the swap.
  const Swapped(this.generation, this.elapsed);

  /// The generation now serving.
  final int generation;

  /// How long the swap took, the old generation's drain included.
  final Duration elapsed;
}

/// The new generation did not take over: the old one serves on.
final class SwapRolledBack extends SwapOutcome {
  /// Rolled back for [reason].
  const SwapRolledBack(this.reason);

  /// Why: a new child exited or was not ready in time, a swap was already
  /// running, the server is stopping.
  final String reason;
}

/// What a [ProcessSupervisor] writes to a child that has taken over.
const String _takenOver = 'taken over';

/// What it writes before, to learn whether the child can be written to.
const String _doYouHear = 'do you hear';

/// In a child of [ProcessSupervisor] (`DARAVEL_PROCESS_WATCH_PARENT=stdin`),
/// calls [onParentGone] once the parent's end of stdin closes: the parent
/// stopped, crashed or was killed. The parent writes when a child that a swap
/// started serves in place of the one before, for [onTakenOver], and to ask
/// for a garbage collection: the memory of all its children nears their
/// limit. Does nothing in any other process.
///
/// Returns a function that stops watching. While it watches, stdin keeps
/// the process running: a child that stopped serving (after `SIGTERM`)
/// calls it, or it would run on until the supervisor kills it.
Future<void> Function() watchSupervisorParent(
  Map<String, String> environment,
  Future<void> Function() onParentGone, {
  void Function()? onTakenOver,
}) {
  if (environment['DARAVEL_PROCESS_WATCH_PARENT'] != 'stdin') {
    return () async {};
  }
  final subscription = stdin.listen(
    (written) {
      final words = String.fromCharCodes(written);
      if (words.contains(_takenOver)) {
        onTakenOver?.call();
      } else if (words.trim() != _doYouHear) {
        MemoryProbe.current.collect();
      }
    },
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
