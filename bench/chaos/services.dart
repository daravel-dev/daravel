import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// What systemd does for a unit with `Restart=always` and `RestartSec=2`: the
/// program is the leader of a group of its own, and what is left of the group
/// is stopped before it starts again.
final class Service {
  Service(
    this.name,
    this.command, {
    required this.folder,
    required this.environment,
    required this.log,
    this.restartAfter = const Duration(seconds: 2),
  });

  final String name, folder, log;
  final List<String> command;
  final Map<String, String> environment;
  final Duration restartAfter;
  Process? _process;
  bool _wanted = false;
  Completer<void> _stopped = Completer();

  /// How often it was started.
  int starts = 0;

  int? get pid => _process?.pid;

  Future<void> start() async {
    _wanted = true;
    _stopped = Completer();
    unawaited(_keep());
    while (_process == null && _wanted) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  Future<void> _keep() async {
    while (_wanted) {
      starts++;
      // setsid leads the group, and is the program itself after its exec.
      final process = await Process.start(
        'bash',
        ['-c', r'exec setsid "$@" >>"$0" 2>&1', log, ...command],
        workingDirectory: folder,
        environment: environment,
      );
      _process = process;
      if (!_wanted) {
        // It was stopped while it started. Its group is not there yet.
        process.kill(ProcessSignal.sigkill);
      }
      final code = await process.exitCode;
      _process = null;
      File(log).writeAsStringSync(
        '[chaos] $name ended with $code at ${DateTime.now()}\n',
        mode: FileMode.append,
      );
      await signalGroup(process.pid, 'TERM');
      for (var i = 0; i < 300 && groupOf(process.pid).isNotEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      await signalGroup(process.pid, 'KILL');
      if (_wanted) {
        await Future<void>.delayed(restartAfter);
      }
    }
    _stopped.complete();
  }

  /// `systemctl stop`: [signal] to every process of it.
  Future<void> stop([String signal = 'TERM']) async {
    _wanted = false;
    if (pid case final pid?) {
      await signalGroup(pid, signal);
      if (signal == 'KILL') {
        // It leads its group only a moment after its start.
        Process.killPid(pid, ProcessSignal.sigkill);
      }
    }
    await _stopped.future;
  }

  List<int> get processes => pid == null ? const [] : groupOf(pid!);
}

Future<void> signalGroup(int group, String signal) =>
    Process.run('bash', ['-c', 'kill -$signal -- -$group']);

/// The living processes whose group [group] leads.
List<int> groupOf(int group) =>
    _processes((fields) => fields[2] == '$group' && fields[0] != 'Z');

List<int> childrenOf(int pid) =>
    _processes((fields) => fields[1] == '$pid' && fields[0] != 'Z');

/// By the fields of `/proc/<pid>/stat` after the name: state, parent, group.
List<int> _processes(bool Function(List<String> fields) test) {
  final found = <int>[];
  for (final entry in Directory('/proc').listSync(followLinks: false)) {
    final pid = int.tryParse(entry.path.substring(6));
    if (pid == null) {
      continue;
    }
    try {
      final stat = File('/proc/$pid/stat').readAsStringSync();
      if (test(stat.substring(stat.lastIndexOf(')') + 2).split(' '))) {
        found.add(pid);
      }
    } on FileSystemException {
      // It ended meanwhile.
    }
  }
  return found;
}

/// Memory in MB and open files of [pids].
({int memory, int files}) usageOf(List<int> pids) {
  var memory = 0, files = 0;
  for (final pid in pids) {
    try {
      final status = File('/proc/$pid/status').readAsStringSync();
      memory += int.parse(
        RegExp(r'VmRSS:\s+(\d+)').firstMatch(status)?.group(1) ?? '0',
      );
      files += Directory('/proc/$pid/fd').listSync(followLinks: false).length;
    } on FileSystemException {
      // It ended meanwhile.
    }
  }
  return (memory: memory ~/ 1024, files: files);
}

/// The first of [ports] on which somebody listens.
Future<int?> takenPort(List<int> ports) async {
  for (final port in ports) {
    try {
      (await Socket.connect(
        '127.0.0.1',
        port,
        timeout: const Duration(seconds: 1),
      )).destroy();
      return port;
    } on SocketException {
      // Nobody.
    }
  }
  return null;
}

bool _lives(int? pid) => pid != null && Directory('/proc/$pid').existsSync();

/// PostgreSQL and Valkey as processes of this run ([programs]: what
/// `servers.sh` prints).
final class Stores {
  Stores(List<String> programs, this.folder, {required this.keepsFile})
    : _postgres = programs[0],
      _redis = programs[1],
      _environment = {'LD_LIBRARY_PATH': programs[2]};

  static const int postgresPort = 54329, redisPort = 63799;
  static const List<int> ports = [postgresPort, redisPort];

  final String _postgres, _redis, folder;
  final Map<String, String> _environment;

  /// Whether Redis has its append-only file.
  final bool keepsFile;
  int? _database, _cache;

  Future<ProcessResult> _run(String program, List<String> arguments) =>
      Process.run(program, arguments, environment: _environment);

  Future<void> create() async {
    final made = await _run('$_postgres/initdb', [
      ...['-D', '$folder/pg', '-U', 'daravel', '-A', 'trust'],
      ...['--locale=C', '-E', 'UTF8', '--no-sync'],
    ]);
    if (made.exitCode != 0) {
      throw StateError('initdb: ${made.stderr}');
    }
    Directory('$folder/redis').createSync();
    await startPostgres();
    await sql('create database chaos', database: 'postgres');
    await startRedis();
  }

  Future<int> _start(String log, String program, List<String> arguments) async {
    final process = await Process.start('bash', [
      '-c',
      r'exec setsid "$@" >>"$0" 2>&1',
      '$folder/$log',
      program,
      ...arguments,
    ], environment: _environment);
    return process.pid;
  }

  Future<void> startPostgres() async {
    for (var i = 0; i < 300; i++) {
      if (!_lives(_database)) {
        _database = await _start('postgres.log', '$_postgres/postgres', [
          ...['-D', '$folder/pg', '-p', '$postgresPort', '-h', '127.0.0.1'],
          ...['-k', '', '-c', 'dynamic_shared_memory_type=mmap'],
          // Nobody cuts the power here.
          ...[
            '-c',
            'log_connections=on',
            '-c',
            'fsync=off',
            '-c',
            'log_line_prefix=%m [%p] ',
          ],
        ]);
      }
      if ((await _run('$_postgres/pg_isready', [
                ...['-h', '127.0.0.1', '-p', '$postgresPort'],
              ])).exitCode ==
              0 &&
          _lives(_database)) {
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    throw StateError('PostgreSQL does not start');
  }

  Future<void> killPostgres() async {
    Process.killPid(_database!, ProcessSignal.sigkill);
    await _gone(_database!);
  }

  Future<void> stopPostgres() async {
    // What `pg_ctl stop -m fast` sends.
    Process.killPid(_database!, ProcessSignal.sigint);
    await _gone(_database!);
  }

  Future<void> _gone(int pid) async {
    for (var i = 0; i < 600 && Directory('/proc/$pid').existsSync(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  List<int> get _postgresAll => [_database!, ...childrenOf(_database!)];

  void freezePostgres() => _signal(_postgresAll, ProcessSignal.sigstop);
  void thawPostgres() => _signal(_postgresAll, ProcessSignal.sigcont);
  void freezeRedis() => _signal([_cache!], ProcessSignal.sigstop);
  void thawRedis() => _signal([_cache!], ProcessSignal.sigcont);

  static void _signal(List<int> pids, ProcessSignal signal) {
    for (final pid in pids) {
      Process.killPid(pid, signal);
    }
  }

  Future<void> startRedis() async {
    _cache = await _start('redis.log', '$_redis/valkey-server', [
      ...['--port', '$redisPort', '--bind', '127.0.0.1'],
      ...['--dir', '$folder/redis', '--save', ''],
      ...['--appendonly', if (keepsFile) 'yes' else 'no'],
    ]);
    for (var i = 0; i < 300; i++) {
      if ((await redis(['ping'])).contains('PONG')) {
        if (!_lives(_cache)) {
          throw StateError('Another Redis answers on port $redisPort.');
        }
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    throw StateError('Redis does not start');
  }

  Future<void> killRedis() async {
    Process.killPid(_cache!, ProcessSignal.sigkill);
    await _gone(_cache!);
  }

  Future<String> redis(List<String> arguments) async =>
      '${(await _run('$_redis/valkey-cli', ['-p', '$redisPort', ...arguments])).stdout}';

  /// The rows of [query], their columns apart by a tab.
  Future<List<List<String>>> sql(
    String query, {
    String database = 'chaos',
  }) async {
    final result = await _run('$_postgres/psql', [
      ...['-h', '127.0.0.1', '-p', '$postgresPort', '-U', 'daravel'],
      ...['-AtX', '-F', '\t', '-v', 'ON_ERROR_STOP=1', '-c', query, database],
    ]);
    if (result.exitCode != 0) {
      throw StateError('psql: ${result.stderr}');
    }
    return [
      for (final line in const LineSplitter().convert('${result.stdout}'))
        line.split('\t'),
    ];
  }

  Future<void> stop() async {
    if (_lives(_database)) {
      await stopPostgres();
    }
    if (_lives(_cache)) {
      await killRedis();
    }
  }
}
