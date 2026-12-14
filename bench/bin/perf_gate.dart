/// The workload of the CPU-per-request gate (`tool/perf_gate.dart`).
///
/// Boots a Chirper-like application in process (SQLite in memory, 10
/// authors, 200 chirps with timestamps), sends every route [_warmUp]
/// requests and checks their responses, then sends each route its
/// measured requests through `Application.handle`, without a socket. Under
/// Callgrind with `--instr-atstart=no`, the shared library named by
/// `PERF_GATE_CLIENT_REQUESTS` (`bench/perf_gate/client_requests.c`)
/// switches the instrumentation on around each route's measured requests
/// and dumps their counts as `route-<index>`; only those requests are
/// counted, not the boot, the seeding or the warm-up.
///
/// Prints one line of JSON: each route's name, measured requests, response
/// length and native time per request. Without the library the program
/// runs natively, and that time is a quick look, not the gate's metric.
///
/// ```bash
/// dart run bin/perf_gate.dart --scale=0.1
/// ```
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:daravel/daravel.dart';

/// Requests per route before measuring: the code paths of a route run
/// before they are counted (first-use initialisation, caches that fill),
/// so a count is the steady state of a request.
const int _warmUp = 20;

Future<void> main(List<String> args) async {
  var scale = 1.0;
  for (final arg in args) {
    final value = arg.startsWith('--scale=')
        ? double.tryParse(arg.substring('--scale='.length))
        : null;
    if (value == null || value <= 0) {
      stderr.writeln('usage: perf_gate [--scale=1]');
      exit(64);
    }
    scale = value;
  }
  final counter = _Counter.fromEnvironment();
  final base = Directory.systemTemp.createTempSync('daravel-perf-gate-');
  final app = _createApp(base.path);
  try {
    await app.boot();
    await app.run(_seed);
    final results = <Map<String, Object?>>[];
    for (final (index, route) in _routes.indexed) {
      var bytes = 0;
      for (var i = 0; i < _warmUp; i++) {
        bytes = await route.check(app);
      }
      final requests = (route.requests * scale).ceil();
      final watch = Stopwatch();
      counter.start();
      watch.start();
      for (var i = 0; i < requests; i++) {
        await route.send(app);
      }
      watch.stop();
      counter.stop(index);
      results.add({
        'index': index,
        'route': route.name,
        'requests': requests,
        'response_bytes': bytes,
        'native_us_per_request': watch.elapsedMicroseconds / requests,
      });
    }
    stdout.writeln(jsonEncode({'routes': results}));
  } on _UnexpectedResponse catch (error) {
    stderr.writeln(error);
    exitCode = 1;
  } finally {
    await app.shutdown();
    base.deleteSync(recursive: true);
  }
}

/// One measured route: the request it sends and what its response must
/// be, so that a route that starts failing is not measured as a cheap one.
final class _Route {
  const _Route(
    this.name,
    this.method,
    this.path, {
    this.json,
    required this.expect,
    required this.requests,
  });

  final String name;
  final String method;
  final String path;
  final Object? json;

  /// Text the response body must hold (with status 200).
  final String expect;

  /// Measured requests at `--scale=1`. Each route's are about 170 to 200
  /// million instructions: work the framework does once a second of wall
  /// time (the maintenance-mode check, some 60 000 instructions), which
  /// runs once more or less depending on how fast the machine is, is then
  /// a few hundredths of a percent of a count (0.03% measured).
  final int requests;

  /// Sends the request and returns the response body, read as a server
  /// would write it.
  Future<List<int>> send(Application app) async {
    final response = await app.handle(
      Request.fake(
        method: method,
        path: path,
        json: json,
        headers: const {'accept': 'application/json'},
        // A fixed id: the default is made from the clock, and its varying
        // digits change what is allocated, and so when the garbage
        // collector runs.
        id: 'perf-gate',
      ),
    );
    final body = await response.bodyBytes();
    if (response.status != 200) {
      throw _UnexpectedResponse('$name: status ${response.status}');
    }
    return body;
  }

  /// Sends the request, checks the response and returns its length.
  Future<int> check(Application app) async {
    final bytes = await send(app);
    final body = utf8.decode(bytes, allowMalformed: true);
    if (!body.contains(expect)) {
      throw _UnexpectedResponse(
        '$name: no $expect in '
        '${body.length > 500 ? '${body.substring(0, 500)}...' : body}',
      );
    }
    return bytes.length;
  }
}

final class _UnexpectedResponse implements Exception {
  _UnexpectedResponse(this.message);

  final String message;

  @override
  String toString() => 'perf_gate: unexpected response: $message';
}

const List<_Route> _routes = [
  _Route(
    'GET /api/chirps?page=2 (50 chirps, eager author)',
    'GET',
    '/api/chirps?page=2',
    expect: '"id":150,"text":"Chirp 150"',
    requests: 30,
  ),
  _Route(
    'GET /api/chirps/7 (route model binding, author)',
    'GET',
    '/api/chirps/7',
    expect: '"username":"author7"',
    requests: 400,
  ),
  _Route(
    'GET /api/hello (plain JSON)',
    'GET',
    '/api/hello',
    expect: 'Hello, world!',
    requests: 2000,
  ),
  _Route(
    'POST /api/chirps/validate (validation, exists query)',
    'POST',
    '/api/chirps/validate',
    json: {'text': 'A new chirp', 'author_id': 3},
    expect: '"author_id":3',
    requests: 600,
  ),
];

/// The application: Chirper's two models and middleware, in production
/// mode, with fixed values for everything a request reads.
Application _createApp(String basePath) =>
    Application.configure(basePath: basePath)
        .withEnv(const {
          'APP_NAME': 'perf-gate',
          'APP_ENV': 'production',
          'APP_DEBUG': 'false',
          'APP_URL': 'http://localhost',
          // A fixed key: nothing is encrypted on these routes, but
          // production refuses to boot without one.
          'APP_KEY': 'base64:AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=',
          'DB_CONNECTION': 'sqlite',
          'DB_DATABASE': ':memory:',
          'DB_URL': '',
          'LOG_CHANNEL': 'null',
          'SESSION_DRIVER': 'array',
          'CACHE_STORE': 'array',
        })
        .withMigrations(const [_CreateChirperTables()])
        .withRouting(
          apiPrefix: '/api',
          api: (router) {
            router.bindModel('chirp', Chirp.definition);
            router.get('/hello', (_) => const {'message': 'Hello, world!'});
            router.get(
              '/chirps',
              (_) => Chirp.definition
                  .query()
                  .with_(const ['author'])
                  .orderByDesc('id')
                  .paginate(perPage: 50),
            );
            router.get('/chirps/{chirp}', (request) async {
              final chirp = request.binding<Chirp>('chirp');
              await chirp.load(const ['author']);
              return chirp;
            });
            router.post('/chirps/validate', (request) async {
              final data = await request.validate({
                'text': 'required|string|max:255',
                'author_id': 'required|integer|exists:authors,id',
              });
              return data.toMap();
            });
          },
        )
        .withMiddleware((middleware) {
          middleware.use(const <Middleware>[
            RequestIdMiddleware(),
            SecurityHeadersMiddleware(),
            BodyLimitsMiddleware(),
          ]);
        })
        .create();

/// 10 authors and 200 chirps, chirp N by author ((N - 1) % 10) + 1, as
/// Laravel's Chirper seeds them, with fixed timestamps.
Future<void> _seed() async {
  await App.make<Migrator>().run();
  await DB.transaction(() async {
    const timestamp = '2026-01-01 00:00:00';
    for (var id = 1; id <= 10; id++) {
      await DB.table('authors').insert({
        'id': id,
        'username': 'author$id',
        'created_at': timestamp,
        'updated_at': timestamp,
      });
    }
    for (var id = 1; id <= 200; id++) {
      await DB.table('chirps').insert({
        'id': id,
        'text': 'Chirp $id',
        'author_id': ((id - 1) % 10) + 1,
        'created_at': timestamp,
        'updated_at': timestamp,
      });
    }
  });
}

final class _CreateChirperTables extends Migration {
  const _CreateChirperTables();

  @override
  String get name => '2026_12_14_000000_create_perf_gate_tables';

  @override
  Future<void> up(SchemaBuilder schema) async {
    await schema.create('authors', (table) {
      table.id();
      table.string('username');
      table.timestamps();
    });
    await schema.create('chirps', (table) {
      table.id();
      table.string('text');
      table.foreignId('author_id').constrained();
      table.timestamps();
    });
  }

  @override
  Future<void> down(SchemaBuilder schema) async {
    await schema.dropIfExists('chirps');
    await schema.dropIfExists('authors');
  }
}

final class Author extends Model {
  static final ModelDefinition<Author> definition = ModelDefinition<Author>(
    table: 'authors',
    factory: Author.new,
    casts: {'created_at': Cast.dateTime, 'updated_at': Cast.dateTime},
  );

  @override
  ModelDefinition<Author> get modelDefinition => definition;
}

final class Chirp extends Model {
  static final ModelDefinition<Chirp> definition = ModelDefinition<Chirp>(
    table: 'chirps',
    factory: Chirp.new,
    casts: {'created_at': Cast.dateTime, 'updated_at': Cast.dateTime},
    relations: {'author': () => BelongsTo<Author>(() => Author.definition)},
  );

  @override
  ModelDefinition<Chirp> get modelDefinition => definition;
}

/// Callgrind's client requests, through the shared library of
/// `bench/perf_gate/client_requests.c`; nothing without it.
final class _Counter {
  _Counter._(this._start, this._stop);

  factory _Counter.fromEnvironment() {
    final path = Platform.environment['PERF_GATE_CLIENT_REQUESTS'];
    if (path == null || path.isEmpty) {
      return _Counter._(null, null);
    }
    final library = DynamicLibrary.open(path);
    return _Counter._(
      library.lookupFunction<Void Function(), void Function()>(
        'perf_gate_start',
      ),
      library.lookupFunction<Void Function(Int32), void Function(int)>(
        'perf_gate_stop',
      ),
    );
  }

  final void Function()? _start;
  final void Function(int)? _stop;

  void start() => _start?.call();

  void stop(int route) => _stop?.call(route);
}
