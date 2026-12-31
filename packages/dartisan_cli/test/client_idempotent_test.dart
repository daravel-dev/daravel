import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// The client of `.idempotent()` routes: what is generated, and the
/// generated client running against a server that loses its answers.

/// What a connection does with the next request.
enum _Fate {
  /// The request reaches the server and its answer the client.
  pass,

  /// The server answers and the client never gets it.
  loseAnswer,

  /// As [loseAnswer], in the middle of the answer.
  cutAnswer,

  /// The request is read and never answered, until the client gives up.
  silence,
}

/// A TCP proxy before the application: a phone on a bad network. Each
/// connection carries one exchange.
final class _BadNetwork {
  _BadNetwork(this._server, this._target);

  static Future<_BadNetwork> start(int target) async {
    final network = _BadNetwork(
      await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
      target,
    );
    network._server.listen(network._carry);
    return network;
  }

  final ServerSocket _server;
  final int _target;

  /// The fates of the next connections; then all pass.
  final List<_Fate> fates = [];

  int get port => _server.port;

  /// The silent connections the client has not closed, and how many of them
  /// there were when each connection came.
  int _silent = 0;
  final List<int> stillOpen = [];

  Future<void> _carry(Socket client) async {
    stillOpen.add(_silent);
    final fate = fates.isEmpty ? _Fate.pass : fates.removeAt(0);
    if (fate == _Fate.silence) {
      _silent++;
      client.listen(
        (_) {},
        onError: (_) {},
        onDone: () {
          _silent--;
          client.destroy();
        },
      );
      return;
    }
    final server = await Socket.connect('127.0.0.1', _target);
    // A write to a side that has gone (a try that timed out, the program at its
    // end) fails there, and only there.
    client.done.ignore();
    server.done.ignore();
    unawaited(
      client
          .listen(server.add, onError: (_) {})
          .asFuture<void>()
          .catchError((_) {}),
    );
    final answer = BytesBuilder();
    final whole = Completer<void>();
    server.listen(
      (chunk) {
        if (fate == _Fate.pass) {
          client.add(chunk);
          return;
        }
        answer.add(chunk);
        // Headers and body: the handler has committed and answered.
        final text = latin1.decode(answer.toBytes());
        final head = text.indexOf('\r\n\r\n');
        final length = RegExp(
          r'content-length: (\d+)',
          caseSensitive: false,
        ).firstMatch(text);
        if (head > 0 &&
            length != null &&
            text.length >= head + 4 + int.parse(length[1]!) &&
            !whole.isCompleted) {
          whole.complete();
        }
      },
      onError: (_) {},
      onDone: () => fate == _Fate.pass ? client.destroy() : null,
    );
    if (fate != _Fate.pass) {
      await whole.future;
      if (fate == _Fate.cutAnswer) {
        final bytes = answer.toBytes();
        client.add(bytes.sublist(0, bytes.length - 3));
        await client.flush();
      }
      client.destroy();
      server.destroy();
    }
  }

  Future<void> stop() => _server.close();
}

void main() {
  /// How often each handler ran, by path.
  final runs = <String, int>{};

  /// The keys that came, by path.
  final keys = <String, List<String?>>{};

  /// What `/api/flaky` answers before its handler runs, one for each request.
  var refusals = <Response>[];

  /// What the handler of `/api/broken` does after its work.
  Object? Function() broken = () => null;

  int count(Request request) {
    keys
        .putIfAbsent(request.path, () => [])
        .add(request.header('idempotency-key'));
    return runs[request.path] = (runs[request.path] ?? 0) + 1;
  }

  late Application app;
  late GeneratedClient client;

  setUpAll(() async {
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'HTTP_CANCEL_ON_TIMEOUT': 'enforce',
        })
        .withLogLevel(LogLevel.emergency)
        .withRouting(
          api: (r) {
            Response order(Request request) =>
                Response.json({'order': count(request)}, status: 201);
            r.post('/orders', order).name('orders.store').rules({
              'item': 'required|string',
            }).idempotent();
            r
                .post('/photos', (request) async {
                  final file = await request.file('photo');
                  return Response.json({
                    'size': file!.size,
                    'run': count(request),
                  });
                })
                .name('photos.store')
                .rules({'photo': 'required|file'})
                .idempotent(required: true);
            // Its own input has the names the option would take.
            r.post('/clash', order).name('clash.store').rules({
              'idempotency_key': 'required|string',
              'retry': 'integer',
            }).idempotent();
            r.post('/plain', order).name('plain.store').rules({
              'item': 'required|string',
            });
            r
                .get('/list', (request) => {'run': count(request)})
                .name('list.index');
            r
                .post(
                  '/flaky',
                  (request) => Response.json({'order': runs[request.path]}),
                )
                .middleware([
                  FunctionalMiddleware((request, next) async {
                    count(request);
                    return refusals.isEmpty
                        ? await next(request)
                        : refusals.removeAt(0);
                  }),
                ])
                .name('flaky.store')
                .idempotent();
            r
                .post('/broken', (request) async {
                  await DB.transaction(
                    () => DB.table('orders').insertGetId({'id': null}),
                  );
                  return broken();
                })
                .timeout(const Duration(milliseconds: 500))
                .name('broken.store')
                .idempotent();
          },
        )
        .create();
    await app.boot();
    await app.run(
      () => DB.statement('create table orders (id integer primary key)'),
    );
    client = generateClient(
      routesUnder(app.router.routes, '/api'),
      packageName: 'app_client',
      baseUrl: 'http://127.0.0.1:8000',
      states: const {'cubit'},
    );
  });

  tearDownAll(() => app.shutdown());

  setUp(() async {
    await app.run(() => DB.table('orders').delete());
    runs.clear();
    keys.clear();
    refusals = [];
  });

  group('generated code', () {
    String method(String source, String start) {
      final at = source.indexOf(start);
      expect(at, isNonNegative, reason: start);
      return source.substring(at, source.indexOf('\n  }\n', at));
    }

    test('an idempotent route takes a key and a policy, and makes one key '
        'per call', () {
      final api = client.files['lib/src/api.dart']!;
      final orders = method(api, '  /// `POST /api/orders`');
      expect(
        orders,
        contains(
          'store({required String item, String? idempotencyKey, '
          'RetryPolicy? retry})',
        ),
      );
      expect(
        orders,
        contains(
          'idempotencyKey: idempotencyKey ?? newIdempotencyKey(), '
          'retry: retry',
        ),
      );
      final clash = method(api, '  /// `POST /api/clash`');
      expect(
        clash,
        contains(
          'required String idempotencyKey, int? retry, '
          'String? idempotencyKey2, RetryPolicy? retry2',
        ),
      );
      expect(clash, contains('idempotencyKey: idempotencyKey2 ??'));
      expect(
        client.files['lib/src/cubits.dart'],
        contains('String? idempotencyKey'),
      );
    });

    test('other routes are as they were', () {
      final api = client.files['lib/src/api.dart']!;
      expect(method(api, '  /// `POST /api/plain`'), '''
  /// `POST /api/plain` (`plain.store`).
  Future<Object?> store({required String item}) async {
    final input = PlainStoreInput(item: item);
    final json = await _client.send('POST', '/api/plain', body: input.toJson());
    return json;''');
      expect(method(api, '  /// `GET /api/list`'), '''
  /// `GET /api/list` (`list.index`).
  Future<Object?> index({Map<String, Object?>? query}) async {
    final json = await _client.send('GET', '/api/list', query: query);
    return json;''');
    });

    test('no new dependency', () {
      expect(
        client.files['pubspec.yaml'],
        // 1.5.0 is the first that can abort a request.
        endsWith('dependencies:\n  bloc: ^9.0.0\n  http: ^1.5.0\n'),
      );
    });

    test('a kept pubspec that allows an older http gets a note', () async {
      final dir = await Directory.systemTemp.createTemp('client_pubspec_');
      addTearDown(() => dir.delete(recursive: true));
      GeneratedClient again() => generateClient(
        routesUnder(app.router.routes, '/api'),
        packageName: 'app_client',
        baseUrl: 'http://127.0.0.1:8000',
      );
      final first = again();
      await writeClient(first, dir.path);
      expect(first.notes.where((note) => note.contains('http')), isEmpty);
      final pubspec = File(p.join(dir.path, 'pubspec.yaml'));
      await pubspec.writeAsString(
        (await pubspec.readAsString()).replaceFirst('^1.5.0', '^1.2.0'),
      );
      final second = again();
      await writeClient(second, dir.path);
      expect(second.notes, contains(startsWith('raise `http` to `^1.5.0`')));
    });
  });

  group('the generated client on a bad network', () {
    late ServerEngine engine;
    late _BadNetwork network;
    late Directory dir;

    setUpAll(() async {
      engine = ServerEngine(
        app,
        const ServeOptions(host: '127.0.0.1', port: 0, handleSignals: false),
        kernel: app.kernel,
        logger: Logger(minimumLevel: LogLevel.emergency),
      );
      await engine.start();
      network = await _BadNetwork.start(engine.port!);
      dir = await Directory.systemTemp.createTemp('client_idempotent_');
      final plain = GeneratedClient(
        {
          ...client.files,
          // Without the adapters the package needs `http` alone, which this
          // workspace has: no `pub get`.
          'lib/app_client.dart':
              "export 'src/api.dart';\nexport 'src/runtime.dart';\n",
        },
        operations: client.operations,
        models: client.models,
        inputs: client.inputs,
        notes: client.notes,
      );
      await writeClient(plain, dir.path);
      final program = File(p.join(dir.path, 'bin', 'call.dart'));
      await program.create(recursive: true);
      await program.writeAsString(_program);
      // Compiled once; each test starts it.
      final compiled = await Process.run(Platform.resolvedExecutable, [
        'compile',
        'kernel',
        '--packages=${Isolate.packageConfigSync!.toFilePath()}',
        program.path,
        '-o',
        p.join(dir.path, 'call.dill'),
      ]);
      expect(compiled.exitCode, 0, reason: '${compiled.stderr}');
    });

    tearDownAll(() async {
      await network.stop();
      await engine.stop();
      try {
        await dir.delete(recursive: true);
      } on FileSystemException {
        // Windows may still hold a file.
      }
    });

    /// Runs [call] of the program: `ok <json>` or `<exception type> ...`,
    /// and how long the call took.
    Future<(String, Duration)> run(String call) async {
      final result = await Process.run(Platform.resolvedExecutable, [
        p.join(dir.path, 'call.dill'),
        'http://127.0.0.1:${network.port}',
        call,
      ]);
      expect(result.stderr, isEmpty);
      final [answer, ms] = const LineSplitter().convert('${result.stdout}');
      return (answer, Duration(milliseconds: int.parse(ms)));
    }

    test('loses the answer after the commit, twice, and gets the order '
        'once', () async {
      network.fates.addAll([_Fate.loseAnswer, _Fate.cutAnswer]);
      final (answer, _) = await run('order');
      expect(answer, 'ok {"order":1}');
      expect(runs['/api/orders'], 1);
      expect(network.fates, isEmpty);
    });

    test('an upload too: the retry sends the same bytes', () async {
      network.fates.add(_Fate.loseAnswer);
      final (answer, _) = await run('photo');
      expect(answer, 'ok {"size":3,"run":1}');
      expect(runs['/api/photos'], 1);
    });

    test('another write is sent once', () async {
      network.fates.add(_Fate.loseAnswer);
      final (answer, _) = await run('plain');
      expect(answer, startsWith('lost'));
      expect(runs['/api/plain'], 1);
      expect(keys['/api/plain'], [null]);
    });

    test('a read is sent again only when the policy says so', () async {
      network.fates.add(_Fate.loseAnswer);
      expect((await run('list')).$1, startsWith('lost'));
      expect(runs['/api/list'], 1);
      network.fates.add(_Fate.loseAnswer);
      expect((await run('list-retried')).$1, 'ok {"run":3}');
      expect(keys['/api/list'], everyElement(isNull));
    });

    test('502, 503, 504 and a 409 with Retry-After are tried again with one '
        'key, after at least Retry-After', () async {
      refusals = [
        Response.json(const {}, status: 502),
        Response.json(const {}, status: 504),
        Response.json(const {}, status: 409).withHeader('retry-after', '1'),
      ];
      final (answer, took) = await run('flaky');
      expect(answer, 'ok {"order":4}');
      expect(took, greaterThanOrEqualTo(const Duration(seconds: 1)));
      final sent = keys['/api/flaky']!;
      expect(sent, hasLength(4));
      expect(sent.toSet(), hasLength(1));
      expect(sent.first, matches(r'^"[0-9a-f]{32}"$'));
      await run('flaky');
      expect(keys['/api/flaky']!.toSet(), hasLength(2));
    });

    test('other answers end it: 500, 422, a 409 of the handler, a '
        'Retry-After longer than the policy waits', () async {
      for (final (refusal, status) in [
        (Response.json(const {}, status: 500), 500),
        (Response.json(const {}, status: 422), 422),
        (Response.json(const {}, status: 409), 409),
        (
          Response.json(const {}, status: 503).withHeader('retry-after', '99'),
          503,
        ),
      ]) {
        runs.clear();
        refusals = [refusal];
        expect((await run('flaky')).$1, 'api $status');
        expect(runs['/api/flaky'], 1, reason: '$status');
      }
    });

    test('the tries are bounded, and the last answer is the error', () async {
      refusals = [
        for (var i = 0; i < 9; i++) Response.json(const {}, status: 503),
      ];
      expect((await run('flaky')).$1, 'api 503');
      expect(runs['/api/flaky'], 4);
    });

    for (final (what, status, fail) in <(String, int, Object? Function())>[
      ('a cache that is gone', 503, () => throw const _CacheGone()),
      (
        'a full pool',
        503,
        () =>
            throw PoolExhaustedException('sqlite', const Duration(seconds: 1)),
      ),
      (
        'an open breaker',
        503,
        () => throw const HttpException(
          503,
          'Down',
          headers: {'retry-after': '1'},
        ),
      ),
      ('a 502 it answers', 502, () => Response.json(const {}, status: 502)),
      (
        'a timeout that cancels it',
        503,
        () async {
          await Future<void>.delayed(const Duration(milliseconds: 900));
          return DB.table('orders').first();
        },
      ),
    ]) {
      test('a handler that committed and then met $what: one call, one '
          'order, and the error says that the key is spent', () async {
        broken = fail;
        expect((await run('broken')).$1, 'api $status replayed');
        expect(await app.run(() => DB.table('orders').count()), 1);
        // The next tap has a key of its own.
        broken = () => null;
        expect((await run('broken')).$1, 'ok null');
        expect(await app.run(() => DB.table('orders').count()), 2);
      });
    }

    test('a key of the caller lives longer than the call, and the retries '
        'can be off', () async {
      network.fates.add(_Fate.loseAnswer);
      expect((await run('own-key')).$1, startsWith('lost'));
      expect((await run('own-key')).$1, 'ok {"order":1}');
      expect(runs['/api/orders'], 1);
      expect(keys['/api/orders'], ['"queue-7"']);
    });

    test('a try that timed out is closed before the next one starts', () async {
      network
        ..stillOpen.clear()
        ..fates.addAll([_Fate.silence, _Fate.silence]);
      final (answer, _) = await run('photo-timeout');
      expect(answer, 'ok {"size":3,"run":1}');
      // On a busy machine a try that is answered may time out as well.
      expect(network.stillOpen, hasLength(greaterThanOrEqualTo(3)));
      expect(network.stillOpen, everyElement(0));
    });

    test('a try that hangs before its upload (a connection that does not '
        'open) is followed by the next, and never uploads', () async {
      final (answer, took) = await run('connecting');
      expect(answer, 'ok [{"order":1},"no upload"]');
      expect(took, lessThan(const Duration(seconds: 5)));
    });

    test('an HTTP client that cannot abort gets no second try while the '
        'first may still upload', () async {
      expect((await run('stubborn')).$1, 'timeout after 1');
    });

    test(
      'a form with files above maxBytes is streamed and sent once',
      () async {
        network.fates.add(_Fate.loseAnswer);
        expect((await run('photo-large')).$1, startsWith('lost'));
        expect(runs['/api/photos'], 1);
        expect(keys['/api/photos']!.single, isNotNull);
        runs.clear();
        network.fates.add(_Fate.loseAnswer);
        expect((await run('photo-at-bound')).$1, 'ok {"size":3,"run":1}');
      },
    );
  });
}

final class _CacheGone implements CacheUnreachableException {
  const _CacheGone();

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// One call of the generated client. Prints the outcome and the
/// milliseconds it took.
const String _program = r'''
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../lib/app_client.dart';

/// Its first request waits for a connection: the body is not read yet.
final class Connecting extends http.BaseClient {
  final http.Client inner = http.Client();
  final Completer<void> connected = Completer<void>();
  late final Future<String> first;
  int sends = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (sends++ > 0) {
      return inner.send(request);
    }
    final body = request.finalize();
    first = connected.future
        .then((_) => body.toBytes())
        .then((_) => 'upload', onError: (_) => 'no upload');
    return Completer<http.StreamedResponse>().future;
  }
}

/// Reads each request and never answers, nor knows how to abort.
final class Stubborn extends http.BaseClient {
  int sends = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    sends++;
    await request.finalize().toBytes();
    return Completer<http.StreamedResponse>().future;
  }
}

http.MultipartFile photo() =>
    http.MultipartFile('photo', Stream.value([1, 2, 3]), 3, filename: 'a.bin');

/// The size of the form [photo] makes.
int get formSize => (http.MultipartRequest('POST', Uri())
      ..files.add(photo()))
    .contentLength;

Future<void> main(List<String> args) async {
  const quick = RetryPolicy(retries: 3, delay: Duration(milliseconds: 20));
  const impatient = RetryPolicy(
    delay: Duration(milliseconds: 20),
    timeout: Duration(milliseconds: 500),
  );
  final api = AppClient(baseUrl: args[0], retry: quick);
  final connecting = Connecting();
  final stubborn = Stubborn();
  final watch = Stopwatch()..start();
  String outcome;
  try {
    final answer = await switch (args[1]) {
      'order' => api.orders.store(item: 'tea'),
      'photo' => api.photos.store(photo: photo()),
      // Longer than [impatient]: the third try has to be answered in time.
      'photo-timeout' => api.photos.store(
          photo: photo(),
          retry: const RetryPolicy(
            delay: Duration(milliseconds: 20),
            timeout: Duration(milliseconds: 1500),
          ),
        ),
      'photo-large' || 'photo-at-bound' => api.photos.store(
          photo: photo(),
          retry: RetryPolicy(
            delay: const Duration(milliseconds: 20),
            maxBytes: args[1] == 'photo-large' ? formSize - 1 : formSize,
          ),
        ),
      'plain' => api.plain.store(item: 'tea'),
      'list' => api.list.index(),
      'list-retried' => AppClient(
          baseUrl: args[0],
          retry: const RetryPolicy(
            delay: Duration(milliseconds: 20),
            reads: true,
          ),
        ).list.index(),
      'flaky' => api.flaky.store(),
      'broken' => api.broken.store(),
      'own-key' => api.orders.store(
          item: 'tea',
          idempotencyKey: 'queue-7',
          retry: RetryPolicy.none,
        ),
      'connecting' => AppClient(
          baseUrl: args[0],
          httpClient: connecting,
          retry: impatient,
        ).orders.store(item: 'late').then((answer) async {
          connecting.connected.complete();
          return [answer, await connecting.first];
        }),
      'stubborn' => AppClient(
          baseUrl: args[0],
          httpClient: stubborn,
          retry: impatient,
        ).orders.store(item: 'late'),
      _ => throw StateError(args[1]),
    };
    outcome = 'ok ${jsonEncode(answer)}';
  } on ApiException catch (e) {
    outcome = 'api ${e.status}${e.replayed ? ' replayed' : ''}';
  } on http.ClientException {
    outcome = 'lost';
  } on TimeoutException {
    outcome = 'timeout after ${stubborn.sends}';
  }
  print(outcome);
  print(watch.elapsedMilliseconds);
  exit(0);
}
''';
