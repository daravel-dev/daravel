import 'dart:async';
import 'dart:convert';
import 'dart:developer';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;

import 'profile_report.dart' show lengthOf, statementText;

/// What the process that `dartisan profile` starts writes on a line of its
/// own as soon as it runs, before its process id: `dart run` is not always
/// that process, but may have started it.
const String profileProcess = 'daravel-profile-process:';

/// And once it listens, before its port.
const String profileReady = 'daravel-profile-ready:';

/// And instead of that where a route that writes is not to be asked, before
/// the `APP_ENV`.
const String profileRefused = 'daravel-profile-refused:';

/// The argument with which it says [profileRefused] outside
/// `APP_ENV=local` and `testing`.
const String profileOnlyLocal = '--only-local';

/// The header with the secret of this run and the number of the request. No
/// other request is answered, and the application does not see it.
const String profileHeader = 'x-daravel-profile';

/// The same header of an answer that ends the measurement: the user of
/// `--as` is gone, its body is a stream, or the route ended the transaction
/// that was to be rolled back.
const String profileUserGone = 'user-gone';
const String profileStreamed = 'streamed';
const String profileSaved = 'saved';

/// Gets the process ready for a route: `method`, `path`, `as` and `secret`.
const String profilePrepare = 'ext.daravel.profile.prepare';

/// What was recorded since the last call, or with `discard` nothing: it is
/// forgotten. Where the queries come from is in the first answer.
const String profileTake = 'ext.daravel.profile.take';

/// Where the program of the profiled process is written, under the project's
/// root: `.dart_tool` is not in git.
const String profileEntryPath = '.dart_tool/dartisan/profile.dart';

/// That program.
const String profileEntry = '''
// Written by `dartisan profile`.
import 'package:dartisan_cli/src/profile_child.dart';

import '../../bootstrap/app.dart';

Future<void> main(List<String> arguments) =>
    serveProfiled(createApp, arguments);
''';

/// The process that `dartisan profile` asks: the application as `serve` runs
/// it, on a free port of the loopback address, with a recorder around each
/// request. It ends with its standard input, so it never outlives the
/// command.
Future<void> serveProfiled(
  Application Function() createApp,
  List<String> arguments,
) async {
  stdout.writeln('$profileProcess$pid');
  _fineTimer();
  final app = createApp()
    ..overrideEnv(const {
      'APP_ISOLATES': '1',
      // A route has a limit, and the counters of a shared store are not
      // ours: these are of this process, and forgotten before each request.
      'CACHE_LIMITER': 'process',
    });
  // First of all, so that it ends too where the boot does not.
  stdin.listen((_) {}, onDone: () => _end(app));
  final onlyLocal = arguments.contains(profileOnlyLocal);
  // Before a provider can ask the database anything.
  app.container.extend<DatabaseManager>((database, container) {
    if (onlyLocal) {
      _checkLocal(container.make<ConfigRepository>());
    }
    return database;
  });
  try {
    await app.boot();
    if (onlyLocal) {
      _checkLocal(app.config);
    }
  } on _NotLocal catch (refused) {
    stdout.writeln('$profileRefused${refused.environment}');
    await stdout.flush();
    exit(1);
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
        _answer(() => recorder.take(discard: parameters['discard'] == 'true')),
  );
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

void _checkLocal(ConfigRepository config) {
  final environment = config.section<AppConfig>().env;
  if (!const {'local', 'testing'}.contains(environment)) {
    throw _NotLocal(environment);
  }
}

final class _NotLocal implements Exception {
  _NotLocal(this.environment);

  final String environment;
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

/// The first middleware of the application: it lets only the command in, logs
/// the user in, keeps the queries of each request and rolls back what a
/// request wrote.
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
  final List<_Answered> _answered = [];
  bool _trace = true;
  bool _rollBack = false;
  String? _secret;
  String? _path;
  ({String guard, Object id})? _login;

  Future<Map<String, Object?>> prepare(Map<String, String> parameters) async {
    final method = parameters['method']!;
    final path = parameters['path']!;
    final match = app.router.lookup(method, path);
    final writes = !const {'GET', 'HEAD', 'OPTIONS'}.contains(method);
    final connection = _database?.config.defaultConnection;
    if (writes && _hasDatabase) {
      try {
        await _database!.connection();
      } on Object {
        // Without the transaction all that is written would stay.
        return {'error': 'the database [$connection] cannot be reached'};
      }
      _rollBack = true;
    }
    if (parameters['as'] case final id?) {
      final guards = [
        for (final layer in match?.value.resolvedMiddleware ?? <Middleware>[])
          if (layer is AuthenticateMiddleware) ...layer.guards,
      ];
      final auth = app.container.make<AuthManager>();
      final login = _login = (
        guard: guards.firstOrNull ?? auth.defaultGuard,
        id: id,
      );
      if (await app.run(() => _user(login)) == null) {
        return {'error': 'the guard [${login.guard}] knows no user $id'};
      }
    }
    _path = path;
    _secret = parameters['secret'];
    return {'rolls_back': _rollBack, 'connection': connection};
  }

  /// Whether the application has a database: a connection is set somewhere,
  /// in the environment or in code, or the file is there of the one that is
  /// the default when none is.
  bool get _hasDatabase {
    final config = _database?.config;
    if (config == null) {
      return false;
    }
    final unset = DatabaseConfig.fromEnv(
      Env.fromMap(const {}),
      basePath: app.basePath,
    );
    return const ['DB_CONNECTION', 'DB_DATABASE', 'DB_URL'].any(app.env.has) ||
        '${config.toMap()}' != '${unset.toMap()}' ||
        File(unset.connections[unset.defaultConnection]!.database).existsSync();
  }

  Future<Authenticatable?> _user(({String guard, Object id}) login) async => app
      .container
      .make<AuthManager>()
      .guard(login.guard)
      .provider
      ?.retrieveById(login.id);

  @override
  Future<Response> handle(Request request, Next next) async {
    // Any program of this machine can ask here, and would be the user.
    final given = request.headers.first(profileHeader)?.split(' ');
    request.headers.remove(profileHeader);
    final secret = _secret;
    if (secret == null ||
        given == null ||
        given.length != 2 ||
        !constantTimeEquals(given.first, secret) ||
        request.path != _path) {
      return Response.json({
        'message': 'Only `dartisan profile` is answered here.',
      }, status: 403);
    }
    _close();
    final whole = Stopwatch()..start();
    final answered = _Answered(int.parse(given.last));
    await app.container.make<RateLimiter>().store.flush();
    if (_login case final login?) {
      // Read anew for each request, as a session or a token does: a model
      // kept from the last one would hold the relations it loaded.
      final user = await _user(login);
      if (user == null) {
        // The route would answer a guest.
        return Response.json(
          const <String, Object?>{},
          status: 401,
        ).withHeader(profileHeader, profileUserGone);
      }
      final auth = app.container.make<AuthManager>();
      auth.guard(login.guard).setUser(user);
      auth.useForRequest(login.guard);
    }
    var hasAnswered = false;
    Future<Response> answer() async {
      final response = await _timed(answered, () => next(request));
      hasAnswered = true;
      return response;
    }

    try {
      final response = await (_rollBack
          ? _database!.rollbackAfter(answer)
          : answer());
      // Its body is made after this, where nothing of it is seen.
      return response.body is StreamBody
          ? response.withHeader(profileHeader, profileStreamed)
          : response;
    } on StateError {
      if (!hasAnswered) {
        rethrow;
      }
      // Of `rollbackAfter`, and not the route's.
      return Response.json(
        const <String, Object?>{},
        status: 500,
      ).withHeader(profileHeader, profileSaved);
    } finally {
      answered.apart = whole.elapsed - answered.took;
    }
  }

  /// Runs [answer] and says in [answered] how long no code of it ran. Each of
  /// its steps comes through the zone, a step within a step too.
  Future<Response> _timed(
    _Answered answered,
    Future<Response> Function() answer,
  ) async {
    _answered.add(answered);
    answered
      ..from = Timeline.now
      ..cpu = -_cpuMicros();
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
        zoneValues: {_recorded: answered},
        zoneSpecification: ZoneSpecification(
          run: <R>(self, parent, zone, f) => step(() => parent.run(zone, f)),
          runUnary: <R, T>(self, parent, zone, f, argument) =>
              step(() => parent.runUnary(zone, f, argument)),
          runBinary: <R, T1, T2>(self, parent, zone, f, first, second) =>
              step(() => parent.runBinary(zone, f, first, second)),
        ),
      );
    } finally {
      answered
        ..took = whole.elapsed
        ..waited = whole.elapsed - running.elapsed;
      // A stack for each query of the others would count as CPU of theirs.
      _trace = false;
      if (_rollBack) {
        _close(); // The rollback that follows is not the route's.
      }
    }
  }

  /// The last answer ends where the next begins, or its reader asks: the
  /// server has it to write after its middleware. One that is rolled back
  /// ends before that.
  void _close() {
    if (_answered.lastOrNull case final last? when last.to == null) {
      last
        ..cpu += _cpuMicros()
        ..to = Timeline.now;
    }
  }

  void _record(QueryExecuted query) {
    if (Zone.current[_recorded] case final _Answered answered) {
      final statement =
          answered.statements[(query.connectionName, query.sql)] ??=
              _Statement();
      statement
        ..count += 1
        ..time += query.time
        ..poolWait += query.poolWait;
      final now = Timeline.now;
      answered.asked.add((
        connection: query.connectionName,
        from: now - (query.time + query.poolWait).inMicroseconds,
        to: now,
      ));
      if (_trace) {
        final stack = '${StackTrace.current}';
        statement.places[stack] = (statement.places[stack] ?? 0) + 1;
      }
    }
  }

  /// What was recorded since the last call, or nothing with [discard].
  Future<Map<String, Object?>> take({required bool discard}) async {
    _close();
    final answered = List.of(_answered);
    _answered.clear();
    if (discard) {
      return const {};
    }
    final dialects = <String, SqlDialect>{};
    final texts = <(String, String), int>{};
    final statements = <Map<String, Object?>>[];
    final numbers = <String, int>{};
    for (final answer in answered) {
      for (final MapEntry(key: query, value: statement)
          in answer.statements.entries) {
        if (texts.containsKey(query)) {
          continue;
        }
        final (name, sql) = query;
        final text = statementText(
          sql,
          dialect: dialects[name] ??= (await _database!.connection(name))
              .dialect,
        );
        // Statements that differ in a value written into them only are one.
        texts[query] = numbers[text] ??= () {
          statements.add({'sql': text, 'places': <Object?>[]});
          return statements.length - 1;
        }();
        (statements[texts[query]!]['places']! as List<Object?>).addAll([
          for (final MapEntry(key: stack, value: count)
              in statement.places.entries)
            {'count': count, 'frames': _projectFrames(stack)},
        ]);
      }
    }
    return {
      'statements': statements,
      'answers': [
        for (final answer in answered)
          {
            'number': answer.number,
            'from': answer.from,
            'to': answer.to,
            'apart_us': answer.apart.inMicroseconds,
            'wait_us': answer.waited.inMicroseconds,
            'database_us': lengthOf([
              for (final (:connection, :from, :to) in answer.asked)
                // It runs in this process, and nothing waits for it.
                if (dialects[connection] != .sqlite) (from: from, to: to),
            ]),
            'cpu_us': answer.cpu,
            'queries': [
              for (final MapEntry(key: query, value: statement)
                  in answer.statements.entries)
                [
                  texts[query],
                  statement.count,
                  statement.time.inMicroseconds,
                  statement.poolWait.inMicroseconds,
                ],
            ],
          },
      ],
    };
  }
}

/// What was seen of one request.
final class _Answered {
  _Answered(this.number);

  /// The number that the command gave it.
  final int number;

  /// From where to where it is this one that the process works on, on the
  /// clock of the samples.
  int from = 0;
  int? to;

  /// The CPU of the process meanwhile, in microseconds.
  int cpu = 0;

  /// How long the route took, and how much of it no code of it ran.
  Duration took = Duration.zero;
  Duration waited = Duration.zero;

  /// What the recorder itself took: the user, the transaction.
  Duration apart = Duration.zero;

  /// By connection and text.
  final Map<(String, String), _Statement> statements = {};

  /// From when to when a query ran, or waited for a connection.
  final List<({String connection, int from, int to})> asked = [];
}

final class _Statement {
  int count = 0;
  Duration time = Duration.zero;
  Duration poolWait = Duration.zero;

  /// The stacks that asked it, with how often.
  final Map<String, int> places = {};
}

final RegExp _frame = RegExp(r'^#\d+\s+(.+) \((.+?):(\d+)(?::\d+)?\)$');

/// The frames of [trace] that are the project's: name, file and line.
List<Map<String, Object?>> _projectFrames(String trace) => [
  for (final line in const LineSplitter().convert(trace))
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
  final readCycles = kernel
      .lookupFunction<
        Int32 Function(IntPtr, Pointer<Uint64>),
        int Function(int, Pointer<Uint64>)
      >('QueryProcessCycleTime');
  int cycles() {
    readCycles(process, times);
    return times[0];
  }

  // The times go by the ticks of the clock, 16 ms each: too coarse for one
  // answer. The cycles are exact, and starting took enough of both to know
  // how many a microsecond has.
  read(process, times, times + 1, times + 2, times + 3);
  final micros = (times[2] + times[3]) / 10;
  final each = cycles() / (micros < 1 ? 1 : micros);
  return () => cycles() ~/ each;
}
