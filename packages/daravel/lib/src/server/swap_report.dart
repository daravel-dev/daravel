import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:meta/meta.dart' show internal;
import 'package:path/path.dart' as p;

import '../foundation/file_mutex.dart';
import '../logging/logger.dart';
import 'ready_timeout.dart';
import 'release_directory.dart';

/// What the launcher of a server that can swap tells about its swaps, for
/// `serve:swap` ([requestSwap]) to read: `storage/framework/server-<port>.json`.
/// Not exported.
///
/// The launcher holds the lock of `server-<port>.lock` beside it while it
/// runs, and writes its id there. The system gives a lock up when its holder
/// dies, so a file that was left behind is known for one, also when the next
/// launcher has the lock, and nobody signals the process that has its pid
/// now. The lock file stays: deleted, it could be locked twice.
final class SwapReport {
  SwapReport._(this._file, this._lock, this._logger, this._limit);

  /// The report of the launcher on [port] of the application at [basePath],
  /// whose swap takes [limit] at most. Null, with a warning in the log, where
  /// none can be kept: the server runs and swaps without it. Where another
  /// launcher holds it for longer than [wait], [onHeld] is called instead of
  /// the warning, if there is one. With [throws] the caller gets the error
  /// that the warning would tell.
  static Future<SwapReport?> open(
    String basePath, {
    required int port,
    required Duration limit,
    required Logger logger,
    Duration wait = const Duration(seconds: 2),
    void Function()? onHeld,
    bool throws = false,
  }) async {
    FileMutex? lock;
    try {
      final storage = Directory(p.join(basePath, 'storage'));
      if (!storage.existsSync()) {
        throw FileSystemException('There is no storage directory', basePath);
      }
      // Without links: `current` leads to another release later.
      final directory = p.join(storage.resolveSymbolicLinksSync(), 'framework');
      final name = p.join(directory, 'server-$port');
      final held = File('$name.lock');
      lock = await FileMutex.open(held, slot: _lockedByte);
      if (!await lock.lockAlone(wait)) {
        if (onHeld != null) {
          await lock.close();
          onHeld();
          return null;
        }
        throw FileSystemException('Another server holds it', held.path);
      }
      final report = SwapReport._(File('$name.json'), lock, logger, limit);
      _remove(report._file.path);
      held.writeAsStringSync(report._id);
      report._put();
      return report;
    } on FileSystemException catch (error) {
      await lock?.close();
      if (throws) {
        rethrow;
      }
      logger.warning(
        '`serve:swap` cannot learn how a swap of this server ends: '
        '${error.message} (${error.path}).',
      );
      return null;
    }
  }

  final File _file;
  final FileMutex _lock;
  final Logger _logger;
  final Duration _limit;

  /// The lock is on a byte far behind the id: Windows lets nobody read one
  /// that is locked.
  static const int _lockedByte = 1 << 20;

  /// This launcher among others that had the port, or its pid.
  final String _id =
      '$pid-${DateTime.now().microsecondsSinceEpoch}-'
      '${Random.secure().nextInt(1 << 32)}';

  String _state = 'starting';
  bool _hangupSwaps = true;
  List<int> _ports = const [];
  String _program = '';
  int _swaps = 0;
  ({bool swapped, List<int> down, List<int> left, String message})? _last;
  bool _closed = false;

  /// The server serves on [ports] and runs [program], a path without links; a
  /// `SIGHUP` swaps it if [hangupSwaps], and stops it otherwise.
  void serving({
    required bool hangupSwaps,
    List<int> ports = const [],
    String program = '',
  }) {
    _state = 'serving';
    _hangupSwaps = hangupSwaps;
    _ports = ports;
    _program = program;
    _write();
  }

  /// A swap begins. Told before it looks for the program to start, so the
  /// outcome that follows a file without it is that of a later program.
  void swapping() {
    _state = 'swapping';
    _write();
  }

  /// The server stops, and answers no `SIGHUP` any more. Nothing that ends
  /// meanwhile changes that.
  void stopping() {
    _state = 'stopping';
    _write();
  }

  /// The swap is over, and the server serves on [ports] and runs [program],
  /// but for the processes [down], which have exited since and do not listen
  /// again yet. The pids [left] still run, though they are to serve no more.
  void ended({
    required bool swapped,
    required String message,
    List<int> ports = const [],
    String program = '',
    List<int> down = const [],
    List<int> left = const [],
  }) {
    if (_state != 'stopping') {
      _state = 'serving';
    }
    _ports = ports;
    _program = program;
    _swaps++;
    _last = (swapped: swapped, down: down, left: left, message: message);
    _write();
  }

  /// The launcher ends.
  Future<void> close() async {
    if (_closed) {
      return;
    }
    _closed = true;
    try {
      _file.deleteSync();
    } on FileSystemException {
      // Without the lock it counts for nothing.
    }
    await _lock.close();
  }

  void _write() {
    if (_closed) {
      return;
    }
    try {
      _put();
    } on FileSystemException catch (error) {
      _logger.warning(
        '`serve:swap` does not learn that the server is $_state: $error',
      );
      try {
        // It says what was: a swap under way for ever, for one.
        _remove(_file.path);
      } on FileSystemException {
        // Nor can that be told.
      }
    }
  }

  /// Written whole beside it and renamed: a reader finds all or nothing. The
  /// file beside it is always a new one, never what a link there leads to.
  void _put() {
    final beside = '${_file.path}.tmp';
    _remove(beside);
    File(beside)
      ..createSync(exclusive: true)
      ..writeAsStringSync(
        jsonEncode({
          'pid': pid,
          'host': Platform.localHostname,
          'id': _id,
          'state': _state,
          'hangup_swaps': _hangupSwaps,
          'limit_ms': _limit.inMilliseconds,
          'ports': _ports,
          'program': _program,
          'swaps': _swaps,
          if (_last case (
            :final swapped,
            :final down,
            :final left,
            :final message,
          )) ...{
            'swapped': swapped,
            'down': down,
            'left': left,
            'message': message,
          },
        }),
      )
      ..renameSync(_file.path);
  }

  /// Deletes the file at [path], or the link itself, if there is one.
  static void _remove(String path) =>
      switch (FileSystemEntity.typeSync(path, followLinks: false)) {
        .notFound => null,
        .link => Link(path).deleteSync(),
        _ => File(path).deleteSync(),
      };
}

/// How `serve:swap` ends: its exit code, and the line it prints.
typedef SwapAnswer = ({int code, String message});

/// What [SwapReport] wrote, as far as [requestSwap] needs it.
final class _Reported {
  _Reported._(this.port, this._values);

  static _Reported? read(File file, int port) {
    try {
      if (jsonDecode(file.readAsStringSync())
          case final Map<String, Object?> values
          when values['pid'] is int && values['id'] is String) {
        return _Reported._(port, values);
      }
    } on FileSystemException {
      // Gone.
    } on FormatException {
      // Not one of ours.
    }
    return null;
  }

  final int port;
  final Map<String, Object?> _values;

  /// Whether the holder of [lock] wrote it, and not one before it.
  bool isOf(File lock) {
    try {
      return lock.readAsStringSync() == id;
    } on FileSystemException {
      return false; // Not to be read.
    }
  }

  int get pid => _values['pid']! as int;
  String get id => _values['id']! as String;
  Object? get host => _values['host'];
  Object? get state => _values['state'];
  bool get hangupSwaps => _values['hangup_swaps'] == true;
  bool get swapped => _values['swapped'] == true;
  Object? get program => _values['program'];
  String get message => '${_values['message']}';

  List<int> get ports => _numbers('ports');
  List<int> get down => _numbers('down');
  List<int> get left => _numbers('left');

  List<int> _numbers(String name) => switch (_values[name]) {
    final List<Object?> numbers => [...numbers.whereType<int>()],
    _ => const [],
  };

  int get swaps => switch (_values['swaps']) {
    final int swaps => swaps,
    _ => 0,
  };

  Duration get limit => switch (_values['limit_ms']) {
    final int limit => Duration(milliseconds: limit),
    _ => Duration.zero,
  };
}

/// Whether [asks] belongs to the release that the program [runs]: it is that
/// one, or one of the two is the `dartisan` beside the other. Two releases
/// may lie in one directory.
bool _isOfRelease(String asks, String runs) =>
    asks == runs ||
    (p.dirname(asks) == p.dirname(runs) &&
        [
          asks,
          runs,
        ].any((one) => p.basenameWithoutExtension(one) == 'dartisan'));

/// Whether a launcher holds [lock]. Beside others that ask: one that took it
/// for itself would look like a launcher to them.
Future<bool> _isHeld(File lock) async {
  if (!lock.existsSync()) {
    return false;
  }
  final mutex = await FileMutex.open(lock, slot: SwapReport._lockedByte);
  try {
    return !await mutex.lockShared(Duration.zero);
  } finally {
    await mutex.close();
  }
}

/// What the server with `APP_PORT` [port] of the application at [basePath]
/// tells of itself; null when none runs here, or it does not tell.
Future<_Reported?> _reportedHere(String basePath, int port) async {
  final name = p.join(basePath, 'storage', 'framework', 'server-$port');
  final lock = File('$name.lock');
  try {
    if (await _isHeld(lock)) {
      final reported = _Reported.read(File('$name.json'), port);
      if (reported != null &&
          reported.isOf(lock) &&
          reported.host == Platform.localHostname) {
        return reported;
      }
    }
  } on FileSystemException {
    // Not to be read by this user.
  }
  return null;
}

/// The ports on which the server with `APP_PORT` [port] of the application at
/// [basePath] serves now: others after every other swap. Empty when it does
/// not tell.
@internal
Future<List<int>> servingPorts(String basePath, int port) async =>
    (await _reportedHere(basePath, port))?.ports ?? const [];

/// A server of an application, as it tells of itself: its `APP_PORT`, the pid
/// of its launcher, whether that is stopping, and the ports it serves on, also
/// while a process of its is started again. None before it serves.
typedef RunningServer = ({int appPort, int pid, bool stops, List<int> ports});

/// The server with `APP_PORT` [port] and a launcher of the application at
/// [basePath], when it runs here.
Future<RunningServer?> runningServer(String basePath, int port) async =>
    switch (await _reportedHere(basePath, port)) {
      final server? => (
        appPort: port,
        pid: server.pid,
        stops: server.state == 'stopping',
        ports: server.ports,
      ),
      _ => null,
    };

/// All of them, where the directory of the reports can be listed.
/// One that was killed is none, though its report is still there.
Future<List<RunningServer>> runningServers(String basePath) async {
  final running = <RunningServer>[];
  final directory = Directory(p.join(basePath, 'storage', 'framework'));
  final List<FileSystemEntity> files;
  try {
    files = directory.listSync();
  } on FileSystemException {
    return running; // Not there, or not to be read by this user.
  }
  for (final file in files) {
    if (_portOf(file.path) case final port?) {
      if (await runningServer(basePath, port) case final server?) {
        running.add(server);
      }
    }
  }
  return running;
}

final RegExp _reportName = RegExp(r'^server-(\d+)\.json$');

/// The `APP_PORT` whose report the file at [path] is; null for another file.
int? _portOf(String path) =>
    switch (int.tryParse(_reportName.firstMatch(p.basename(path))?[1] ?? '')) {
      final port? when port > 0 && port < 1 << 16 => port,
      _ => null,
    };

/// Asks the server of the application at the first of [basePaths] that has
/// one (that on [port], when several run) to swap to the release its path
/// leads to now, and waits for the outcome:
///
/// - 0: the new release serves, and the one before has stopped;
/// - 1: the one before serves on: rolled back or refused, or started again
///   although another release asks, that of [program] (a path without links);
///   or a third one serves; the line says why;
/// - 2: no such server runs here, it stops or ended meanwhile, the new
///   release has exited since it took over, a process that is to serve no more
///   could not be ended, whichever release serves, another swap came after this
///   one and without [program] nothing tells which release asks, or [timeout]
///   is over (by default what the launcher gives a swap, and 10 seconds);
/// - 64: several run and [port] names none.
///
/// [signal] sends the launcher its `SIGHUP`, or returns why it cannot.
Future<SwapAnswer> requestSwap(
  List<String> basePaths, {
  int? port,
  Duration? timeout,
  String? program,
  String? Function(int pid) signal = _hangUp,
}) async {
  SwapAnswer refused(String why) => (code: 1, message: 'Swap refused: $why.');
  var directory = '';
  final running = <_Reported>[];
  try {
    for (final base in basePaths) {
      directory = p.join(base, 'storage', 'framework');
      if (!Directory(directory).existsSync()) {
        continue;
      }
      for (final file in Directory(directory).listSync().whereType<File>()) {
        final at = _portOf(file.path);
        if (at == null) {
          continue;
        }
        final lock = File(p.setExtension(file.path, '.lock'));
        if ((port ?? at) == at && await _isHeld(lock)) {
          final reported = _Reported.read(file, at);
          if (reported != null && reported.isOf(lock)) {
            running.add(reported);
          }
        }
      }
      if (running.isNotEmpty) {
        break;
      }
    }
  } on FileSystemException catch (error) {
    return (
      code: 2,
      message:
          'Cannot tell whether a server runs here: ${error.message} '
          '(${error.path}). Run this as the user of the server.',
    );
  }
  if (running.isEmpty) {
    return (
      code: 2,
      message:
          'No server that can swap runs here'
          '${port == null ? '' : ' on port $port'}: none told of itself in '
          'storage/framework of ${basePaths.join(' or ')}. It needs '
          'APP_PROCESSES above 1 or SERVER_SWAP=true, and one storage/ that '
          'every release links to.',
    );
  }
  if (running.length > 1) {
    final ports = [for (final one in running) one.port]..sort();
    return (
      code: 64,
      message:
          'Several servers run here, on the ports ${ports.join(', ')}: name '
          'one with --port.',
    );
  }
  final before = running.single;
  if (before.host != Platform.localHostname) {
    return (
      code: 2,
      message:
          'The server on port ${before.port} runs on ${before.host}, not '
          'here (${Platform.localHostname}): run this there.',
    );
  }
  if (before.pid <= 1) {
    // The first process, or whole groups of them: `kill` of -1 is everybody.
    return (
      code: 2,
      message:
          'The server on port ${before.port} names itself as pid '
          '${before.pid}, which is not signalled.',
    );
  }
  final SwapAnswer stopping = (
    code: 2,
    message:
        'The server on port ${before.port} is stopping: no release serves '
        'once it has. Start it again instead.',
  );
  if (before.state == 'stopping') {
    return stopping;
  }
  if (before.state == 'starting') {
    return refused('the server is still starting');
  }
  if (before.state == 'swapping') {
    return refused('a swap is already running');
  }
  if (!before.hangupSwaps) {
    return refused(
      'the server runs in a terminal, where SIGHUP stops it instead',
    );
  }
  if (signal(before.pid) case final why?) {
    return refused(why);
  }
  final file = File(p.join(directory, 'server-${before.port}.json'));
  final lock = File(p.setExtension(file.path, '.lock'));
  final limit = timeout ?? before.limit + const Duration(seconds: 10);
  final waited = Stopwatch()..start();
  int code(_Reported now, {required bool serves}) => now.left.isNotEmpty
      ? 2
      : !serves
      ? 1
      : now.down.isEmpty
      ? 0
      : 2;
  while (true) {
    // Asked first: a launcher writes the outcome before it gives the lock up.
    final held = await _isHeld(lock);
    final now = _Reported.read(file, before.port);
    if (now != null && now.id == before.id && now.state == 'stopping') {
      return stopping;
    }
    if (now != null && now.id == before.id && now.swaps > before.swaps) {
      if (now.swaps > before.swaps + 1) {
        // Another swap was over before this looked, and the file tells of the
        // last one only: what runs now tells the rest.
        final runs = now.program;
        if (program == null || runs is! String) {
          return (
            code: 2,
            message:
                'Another swap came after the one asked for, and nothing tells '
                'here how that one ended: the server runs $runs. ${now.message}',
          );
        }
        final serves = _isOfRelease(program, runs);
        return (
          code: code(now, serves: serves),
          message:
              'Another swap came after the one asked for: '
              '${serves ? 'the release that asks serves' : '$program does not serve'}'
              ', the server runs $runs. ${now.message}',
        );
      }
      if (now.program case final String runs
          when now.swapped &&
              program != null &&
              // Who asks from the release before asked for the next one.
              ![
                runs,
                before.program,
              ].any((one) => one is String && _isOfRelease(program, one))) {
        final why = runs == before.program
            ? 'Start the server anew by a path that a deploy moves, such as '
                  '/srv/app/current/bin/server.'
            : 'The path of the server leads to $runs by now.';
        return (
          code: code(now, serves: false),
          message:
              '${now.message} That is not the release that asks, $program. '
              '$why',
        );
      }
      return (code: code(now, serves: now.swapped), message: now.message);
    }
    if (!held || (now != null && now.id != before.id)) {
      return (
        code: 2,
        message:
            'The server ended before the swap was over: its log and the '
            'process manager tell more.',
      );
    }
    if (waited.elapsed >= limit) {
      return (
        code: 2,
        message:
            'The swap was not over within ${readyTimeoutText(limit)}: the '
            'log of the server tells how it goes on.',
      );
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}

String? _hangUp(int pid) {
  if (Platform.isWindows) {
    return 'a swap needs SIGHUP, which Windows does not have';
  }
  return Process.killPid(pid, ProcessSignal.sighup)
      ? null
      : 'the server (pid $pid) cannot be signalled, run this as its user';
}

/// The arguments of `bin/server` that ask for a swap instead of serving.
const String swapCommand = 'serve:swap';

/// Whether `bin/server serve:swap` was called, but `bin/server.dart` did not
/// hand its arguments to `Application.serveWith`: it would start a second
/// server. Only Linux tells, in [commandLine]; false elsewhere.
bool swapArgumentLost({String commandLine = '/proc/self/cmdline'}) {
  try {
    return File(commandLine)
        .readAsStringSync()
        .split('\x00')
        .skip(1)
        .contains(swapCommand);
  } on FileSystemException {
    return false;
  }
}

/// `bin/server serve:swap` with [options] for the application at [basePath]:
/// prints the line of [requestSwap] and returns its exit code, and 64 for an
/// option it does not know.
Future<int> runSwapCommand(String basePath, List<String> options) async {
  int? port, seconds;
  for (final option in options) {
    final [name, ...value] = option.split('=');
    final number = value.length == 1 ? int.tryParse(value.single) : null;
    if (number != null && number > 0 && name == '--port') {
      port = number;
    } else if (number != null && number > 0 && name == '--timeout') {
      seconds = number;
    } else {
      stderr.writeln(
        '$swapCommand takes --port=<number> and --timeout=<seconds>, but was '
        'given: $name',
      );
      return 64;
    }
  }
  final (:code, :message) = await requestSwap(
    // Started from another directory, the program still knows its release.
    [
      basePath,
      bundleDirectory(Platform.resolvedExecutable, context: p.context),
    ],
    port: port,
    timeout: seconds == null ? null : Duration(seconds: seconds),
    // From source every release runs the same `dart`.
    program: const bool.fromEnvironment('dart.vm.product')
        ? Platform.resolvedExecutable
        : null,
  );
  (code == 0 ? stdout : stderr).writeln(message);
  return code;
}
