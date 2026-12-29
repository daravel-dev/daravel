import 'dart:async';
import 'dart:convert';
import 'dart:developer';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;

import 'profile_report.dart' show statementText;

/// What the process that `dartisan profile` starts writes on a line of its
/// own once it listens, before its port.
const String profileReady = 'daravel-profile-ready:';

/// Gets the process ready for a route: `method`, `path` and `as`.
const String profilePrepare = 'ext.daravel.profile.prepare';

/// What was recorded since the last call; `trace` for where the queries that
/// follow come from.
const String profileTake = 'ext.daravel.profile.take';

/// Where the program of the profiled process is written, under the project's
/// root: `.dart_tool` is not in git.
const String profileEntryPath = '.dart_tool/dartisan/profile.dart';

/// That program.
const String profileEntry = '''
// Written by `dartisan profile`.
import 'package:dartisan_cli/src/profile_child.dart';

import '../../bootstrap/app.dart';

Future<void> main() => serveProfiled(createApp);
''';

/// The process that `dartisan profile` asks: the application as `serve` runs
/// it, on a free port of the loopback address, with a recorder around each
/// request. It ends with its standard input, so it never outlives the
/// command.
Future<void> serveProfiled(Application Function() createApp) async {
  _fineTimer();
  final app = createApp()
    ..overrideEnv(const {
      'APP_ISOLATES': '1',
      // A route has a limit, and the counters of a shared store are not
      // ours: these are of this process, and forgotten before each request.
      'CACHE_LIMITER': 'process',
    });
  try {
    await app.boot();
  } on Object catch (error) {
    stderr.writeln(error);
    await stderr.flush();
    exit(1);
  }
  final recorder = _Recorder(app);
  app.container.make<MiddlewareRegistry>().prepend(recorder);
  registerExtension(
    profilePrepare,
    (_, parameters) => _answer(() => recorder.prepare(parameters)),
  );
  registerExtension(
    profileTake,
    (_, parameters) =>
        _answer(() => recorder.take(trace: parameters['trace'] == 'true')),
  );
  stdin.listen((_) {}, onDone: () => _end(app));
  await app.serve(
    options: ServeOptions.fromEnv(
      app.env,
      host: '127.0.0.1',
      port: 0,
      isolates: 1,
      embedQueue: false,
      embedScheduler: false,
      embedWorkers: const [],
      embedQueueWorkers: const [],
    ),
    onStarted: (engine) => stdout.writeln('$profileReady${engine.port}'),
  );
}

Future<void> _end(Application app) async {
  try {
    await app.shutdown().timeout(const Duration(seconds: 5));
  } on Object {
    // It ends all the same.
  }
  exit(0);
}

Future<ServiceExtensionResponse> _answer(
  FutureOr<Map<String, Object?>> Function() body,
) async {
  try {
    return ServiceExtensionResponse.result(jsonEncode(await body()));
  } on Object catch (error) {
    return ServiceExtensionResponse.result(
      // Its words may hold a value of the query that failed.
      jsonEncode({'error': 'it failed with ${error.runtimeType}'}),
    );
  }
}

/// The first middleware of the application: it logs the user in, keeps the
/// queries of each request and rolls back what a request wrote.
final class _Recorder implements Middleware {
  _Recorder(this.app)
    : _database = app.container.bound<DatabaseManager>()
          ? app.container.make<DatabaseManager>()
          : null {
    _database?.listen(_record);
  }

  final Application app;
  final DatabaseManager? _database;
  final Object _recorded = Object();
  final Map<String, _Statement> _statements = {};
  Duration _waited = Duration.zero;
  bool _trace = false;
  bool _rollBack = false;
  ({String guard, Object id})? _login;

  Future<Map<String, Object?>> prepare(Map<String, String> parameters) async {
    final method = parameters['method']!;
    final match = app.router.lookup(method, parameters['path']!);
    final writes = !const {'GET', 'HEAD', 'OPTIONS'}.contains(method);
    String? unreachable;
    if (writes) {
      try {
        await _database?.connection();
        _rollBack = _database != null;
      } on Object {
        unreachable = 'the database cannot be reached';
      }
    }
    if (parameters['as'] case final id?) {
      final guards = [
        for (final layer in match?.value.resolvedMiddleware ?? <Middleware>[])
          if (layer is AuthenticateMiddleware) ...layer.guards,
      ];
      final auth = app.container.make<AuthManager>();
      final login = _login = (
        guard: guards.firstOrNull ?? auth.defaultGuard,
        id: int.tryParse(id) ?? id,
      );
      if (await app.run(() => _user(login)) == null) {
        return {'error': 'the guard [${login.guard}] knows no user $id'};
      }
    }
    return {
      'environment': app.config.section<AppConfig>().env,
      'route': match?.value.path,
      'rolls_back': _rollBack,
      if (writes && !_rollBack)
        'why': unreachable ?? 'the application has no database',
      'connection': _database?.config.defaultConnection,
    };
  }

  Future<Authenticatable?> _user(({String guard, Object id}) login) async => app
      .container
      .make<AuthManager>()
      .guard(login.guard)
      .provider
      ?.retrieveById(login.id);

  @override
  Future<Response> handle(Request request, Next next) async {
    await app.container.make<RateLimiter>().store.flush();
    if (_login case final login?) {
      // Read anew for each request, as a session or a token does: a model
      // kept from the last one would hold the relations it loaded.
      if (await _user(login) case final user?) {
        final auth = app.container.make<AuthManager>();
        auth.guard(login.guard).setUser(user);
        auth.useForRequest(login.guard);
      }
    }
    Future<Response> answer() => _timed(() => next(request));
    return _rollBack ? _database!.rollbackAfter(answer) : answer();
  }

  /// Runs [answer] and adds to [_waited] how long no code of it ran. Each of
  /// its steps comes through the zone, a step within a step too.
  Future<Response> _timed(Future<Response> Function() answer) async {
    final whole = Stopwatch()..start();
    final running = Stopwatch();
    T step<T>(T Function() run) {
      if (running.isRunning) {
        return run();
      }
      running.start();
      try {
        return run();
      } finally {
        running.stop();
      }
    }

    try {
      return await runZoned(
        answer,
        zoneValues: {_recorded: true},
        zoneSpecification: ZoneSpecification(
          run: <R>(self, parent, zone, f) => step(() => parent.run(zone, f)),
          runUnary: <R, T>(self, parent, zone, f, argument) =>
              step(() => parent.runUnary(zone, f, argument)),
          runBinary: <R, T1, T2>(self, parent, zone, f, first, second) =>
              step(() => parent.runBinary(zone, f, first, second)),
        ),
      );
    } finally {
      _waited += whole.elapsed - running.elapsed;
    }
  }

  void _record(QueryExecuted query) {
    if (Zone.current[_recorded] != true) {
      return;
    }
    final statement = _statements[query.sql] ??= _Statement(
      query.connectionName,
    );
    statement
      ..count += 1
      ..time += query.time
      ..poolWait += query.poolWait;
    if (_trace) {
      statement.origin ??= StackTrace.current;
    }
  }

  Map<String, Object?> take({required bool trace}) {
    final cpu = _cpuMicros();
    final statements = Map.of(_statements);
    _statements.clear();
    final waited = _waited;
    _waited = Duration.zero;
    _trace = trace;
    return {
      'cpu_us': cpu,
      'wait_us': waited.inMicroseconds,
      'queries': [
        for (final MapEntry(key: sql, value: statement) in statements.entries)
          {
            'sql': statementText(
              sql,
              mysql:
                  _database!.config.connections[statement.connection]?.driver ==
                  'mysql',
            ),
            'count': statement.count,
            'time_us': statement.time.inMicroseconds,
            'pool_wait_us': statement.poolWait.inMicroseconds,
            if (statement.origin case final origin?)
              'origin': _projectFrames(origin),
          },
      ],
    };
  }
}

final class _Statement {
  _Statement(this.connection);

  final String connection;
  int count = 0;
  Duration time = Duration.zero;
  Duration poolWait = Duration.zero;
  StackTrace? origin;
}

final RegExp _frame = RegExp(r'^#\d+\s+(.+) \((.+?):(\d+)(?::\d+)?\)$');

/// The frames of [trace] that are the project's: name, file and line.
List<Map<String, Object?>> _projectFrames(StackTrace trace) => [
  for (final line in const LineSplitter().convert('$trace'))
    if (_frame.firstMatch(line) case final match?)
      if (projectFile(_resolved(match[2]!), Directory.current.path)
          case final file?)
        {
          'name': match[1]!.replaceAll(RegExp(r'\.?<[^>]*>'), ''),
          'file': file,
          'line': int.parse(match[3]!),
        },
];

String _resolved(String uri) {
  try {
    return uri.startsWith('package:')
        ? '${Isolate.resolvePackageUriSync(Uri.parse(uri)) ?? uri}'
        : uri;
  } on Object {
    return uri;
  }
}

/// The path of [uri] below [root] with `/`, or null when it is not a file of
/// the project: outside, or in a directory such as `.dart_tool`.
String? projectFile(String uri, String root) {
  final parsed = Uri.tryParse(uri);
  if (parsed == null || !parsed.isScheme('file')) {
    return null;
  }
  final path = parsed.toFilePath();
  if (!p.isWithin(root, path)) {
    return null;
  }
  final parts = p.split(p.relative(path, from: root));
  return parts.any((part) => part.startsWith('.')) ? null : parts.join('/');
}

/// Asks Windows for timers of a millisecond, which only this process gets:
/// its default of 16 would leave the profiler one sample where it takes
/// sixteen elsewhere.
void _fineTimer() {
  if (Platform.isWindows) {
    DynamicLibrary.open('winmm.dll')
        .lookupFunction<Uint32 Function(Uint32), int Function(int)>(
          'timeBeginPeriod',
        )(1);
  }
}

/// The CPU time of this process, all its threads, in microseconds.
final int Function() _cpuMicros = Platform.isWindows
    ? _windowsCpu()
    // CLOCKS_PER_SEC is a million by POSIX.
    : DynamicLibrary.process().lookupFunction<Long Function(), int Function()>(
        'clock',
      );

int Function() _windowsCpu() {
  final kernel = DynamicLibrary.open('kernel32.dll');
  final process = kernel.lookupFunction<IntPtr Function(), int Function()>(
    'GetCurrentProcess',
  )();
  // Four FILETIMEs, for as long as the process runs: created, ended, kernel
  // and user, the last two in units of 100 ns.
  final times = kernel
      .lookupFunction<
        Pointer<Uint64> Function(Uint32, IntPtr),
        Pointer<Uint64> Function(int, int)
      >('LocalAlloc')(0x40, 32);
  final read = kernel
      .lookupFunction<
        Int32 Function(
          IntPtr,
          Pointer<Uint64>,
          Pointer<Uint64>,
          Pointer<Uint64>,
          Pointer<Uint64>,
        ),
        int Function(
          int,
          Pointer<Uint64>,
          Pointer<Uint64>,
          Pointer<Uint64>,
          Pointer<Uint64>,
        )
      >('GetProcessTimes');
  return () {
    read(process, times, times + 1, times + 2, times + 3);
    return (times[2] + times[3]) ~/ 10;
  };
}
