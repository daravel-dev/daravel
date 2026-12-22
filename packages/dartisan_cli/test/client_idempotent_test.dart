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

  Future<void> _carry(Socket client) async {
    final fate = fates.isEmpty ? _Fate.pass : fates.removeAt(0);
    final server = await Socket.connect('127.0.0.1', _target);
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

  /// The answers `/api/flaky` gives before it succeeds.
  var refusals = <Response>[];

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
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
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
                .post('/flaky', (request) {
                  final run = count(request);
                  return refusals.isEmpty
                      ? Response.json({'order': run})
                      : refusals.removeAt(0);
                })
                .name('flaky.store')
                .idempotent();
          },
        )
        .create();
    await app.boot();
    client = generateClient(
      routesUnder(app.router.routes, '/api'),
      packageName: 'app_client',
      baseUrl: 'http://127.0.0.1:8000',
      states: const {'cubit'},
    );
  });

  tearDownAll(() => app.shutdown());

  setUp(() {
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
        endsWith('dependencies:\n  bloc: ^9.0.0\n  http: ^1.2.0\n'),
      );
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

    test('a key of the caller lives longer than the call, and the retries '
        'can be off', () async {
      network.fates.add(_Fate.loseAnswer);
      expect((await run('own-key')).$1, startsWith('lost'));
      expect((await run('own-key')).$1, 'ok {"order":1}');
      expect(runs['/api/orders'], 1);
      expect(keys['/api/orders'], ['"queue-7"']);
    });

    test('an answer that does not come in time is asked for again', () async {
      final (answer, took) = await run('timeout');
      expect(answer, 'ok {"order":1}');
      expect(took, lessThan(const Duration(seconds: 5)));
    });
  });
}

/// One call of the generated client. Prints the outcome and the
/// milliseconds it took.
const String _program = r'''
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../lib/app_client.dart';

/// The first request never gets an answer.
final class Stuck extends http.BaseClient {
  final http.Client inner = http.Client();
  bool first = true;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (first) {
      first = false;
      return Completer<http.StreamedResponse>().future;
    }
    return inner.send(request);
  }
}

Future<void> main(List<String> args) async {
  const quick = RetryPolicy(retries: 3, delay: Duration(milliseconds: 20));
  final api = AppClient(baseUrl: args[0], retry: quick);
  final watch = Stopwatch()..start();
  String outcome;
  try {
    final answer = await switch (args[1]) {
      'order' => api.orders.store(item: 'tea'),
      'photo' => api.photos.store(
          photo: http.MultipartFile('photo', Stream.value([1, 2, 3]), 3,
              filename: 'a.bin'),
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
      'own-key' => api.orders.store(
          item: 'tea',
          idempotencyKey: 'queue-7',
          retry: RetryPolicy.none,
        ),
      'timeout' => AppClient(
          baseUrl: args[0],
          httpClient: Stuck(),
          retry: const RetryPolicy(
            delay: Duration(milliseconds: 20),
            timeout: Duration(milliseconds: 500),
          ),
        ).orders.store(item: 'late'),
      _ => throw StateError(args[1]),
    };
    outcome = 'ok ${jsonEncode(answer)}';
  } on ApiException catch (e) {
    outcome = 'api ${e.status}';
  } on http.ClientException {
    outcome = 'lost';
  }
  print(outcome);
  print(watch.elapsedMilliseconds);
  exit(0);
}
''';
