import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';

/// A server shaped like a new Daravel project: the health check, ping,
/// token registration and `me`, a login limited to 5 attempts, and two
/// routes for `--path`: one that fails and one that works.
Future<HttpServer> fakeApp({Uri? redirect, bool probesRedirect = false}) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  var logins = 0;
  server.listen((request) async {
    final response = request.response;
    final body = await utf8.decodeStream(request);
    void json(int status, Object data) {
      response
        ..statusCode = status
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(data));
    }

    switch ((request.method, request.uri.path)) {
      // Probes sent elsewhere: the health check, and a registration
      // answered with 303, which a client follows as a GET.
      case ('GET', '/up') when probesRedirect:
        response
          ..statusCode = HttpStatus.found
          ..headers.set('location', '$redirect');
      case ('POST', '/api/auth/register') when probesRedirect:
        response
          ..statusCode = HttpStatus.seeOther
          ..headers.set('location', '$redirect');
      case ('GET', '/up'):
        response.write('ok');
      case ('GET', '/api/ping'):
        json(200, {'message': 'pong'});
      case ('POST', '/api/auth/register'):
        expect(
          jsonDecode(body),
          containsPair('email', endsWith('@example.test')),
        );
        json(201, {'token': '1|secret-token-value', 'token_type': 'Bearer'});
      case ('GET', '/api/auth/me'):
        final auth = request.headers.value('authorization');
        json(auth == 'Bearer 1|secret-token-value' ? 200 : 401, {
          'data': <String, Object?>{},
        });
      case ('POST', '/api/auth/login'):
        json(++logins > 5 ? 429 : 422, {'message': 'no'});
      case ('POST', '/api/posts'):
        final auth = request.headers.value('authorization');
        final type = request.headers.contentType?.mimeType;
        final post = body.isEmpty ? null : jsonDecode(body);
        if (auth != 'Bearer post-token') {
          json(401, {'message': 'Unauthenticated.'});
        } else if (type != 'application/json' ||
            post is! Map ||
            post['title'] is! String ||
            request.headers.value('x-trace') != 'stress') {
          json(422, {'message': 'Invalid.'});
        } else {
          json(201, {'data': post});
        }
      case ('GET', '/api/posts'):
        final auth = request.headers.value('authorization');
        json(auth == 'Bearer post-token' ? 200 : 401, {'data': <Object?>[]});
      case ('GET', '/api/moved') when redirect != null:
        response
          ..statusCode = HttpStatus.found
          ..headers.set('location', '$redirect');
      case ('GET', '/api/internal/orders'):
        json(200, {'data': <Object?>[]});
      case ('GET', '/api/internal/boom'):
        json(500, {'message': 'Server Error'});
      default:
        json(404, {'message': 'Not found'});
    }
    await response.close();
  });
  return server;
}

StressRound round(List<int> latenciesMs, Map<int, int> statuses, int ms) =>
    StressRound(
      elapsed: Duration(milliseconds: ms),
      latenciesUs: [for (final l in latenciesMs) l * 1000],
      statuses: statuses,
    );

/// Collects what a command writes to stdout or stderr.
final class _Capture implements Stdout {
  final buffer = StringBuffer();

  @override
  void write(Object? object) => buffer.write(object);

  @override
  void writeln([Object? object = '']) => buffer.writeln(object);

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// The message of the [UsageException] [body] throws.
Future<String> usageMessage(Future<Object?> Function() body) async {
  try {
    await body();
  } on UsageException catch (error) {
    return error.message;
  }
  fail('no UsageException');
}

/// The message of the [FormatException] [parseStressScenarios] throws.
String fileError(String text) {
  try {
    parseStressScenarios(text);
  } on FormatException catch (error) {
    return error.message;
  }
  fail('no FormatException for $text');
}

void main() {
  test('statistics: throughput spread, quantiles, errors', () {
    const scenario = StressScenario(name: 'ping', description: '', path: '/');
    final result = StressResult(scenario, [
      round([for (var i = 1; i <= 100; i++) i], {200: 100}, 1000),
      round([for (var i = 1; i <= 100; i++) i], {200: 98, 500: 1, 0: 1}, 500),
    ]);
    expect(result.requests, 200);
    expect(result.rpsMean, 150);
    expect(result.rpsStdev, closeTo(70.71, .01));
    expect(result.quantileMs(.5), 50);
    expect(result.quantileMs(.95), 95);
    expect(result.quantileMs(1), 100);
    expect(result.serverErrors, 1);
    expect(result.connectionErrors, 1);
    expect(result.errors, 2);
    expect(result.toJson(public: true)['statuses'], {
      '2xx': 198,
      '5xx': 1,
      'no_response': 1,
    });
    expect(stressFailures([result], maxP95: 90, minRps: 200), [
      'ping: 1 server errors (5xx)',
      'ping: 1 requests without a response',
      'ping: p95 95.00 ms > 90.0 ms',
      'ping: 150 req/s < 200.0',
    ]);

    // The limited login answers 422 then 429 by design, slowly.
    const limited = StressScenario(
      name: 'rate_limit',
      description: '',
      path: '/',
      expected: {422, 429},
    );
    final login = StressResult(limited, [
      round([500, 600], {422: 1, 429: 1}, 1000),
    ]);
    expect(stressFailures([login], maxP95: 10, minRps: 1000), isEmpty);
    final wrong = StressResult(limited, [
      round([5, 6], {200: 2}, 1000),
    ]);
    expect(stressFailures([wrong]), [
      'rate_limit: 2 unexpected statuses (expected 422/429)',
    ]);
  });

  group('scenario file', () {
    test('every field, and the defaults', () {
      final scenarios = parseStressScenarios(
        jsonEncode({
          'scenarios': [
            {
              'name': 'create_post',
              'description': 'A post written.',
              'method': 'post',
              'path': '/api/posts',
              'headers': {'X-Trace': 'stress', 'Accept': 'text/plain'},
              'body': {'title': 'Hello'},
              'expect': [201, 422],
            },
            {'name': 'raw', 'path': '/api/raw', 'body': 'a=1', 'expect': 204},
            {'name': 'list.posts-2', 'path': '/api/posts'},
          ],
        }),
      );
      expect(scenarios, hasLength(3));
      final create = scenarios[0];
      expect(create.name, 'create_post');
      expect(create.description, 'A post written.');
      expect(create.method, 'POST');
      expect(create.path, '/api/posts');
      expect(create.headers, {
        'content-type': 'application/json',
        'accept': 'text/plain',
        'x-trace': 'stress',
      });
      expect(create.body, '{"title":"Hello"}');
      expect(create.expected, {201, 422});
      expect(create.public, isFalse);
      expect(
        StressResult(create, [
          round([1], {201: 1}, 1),
        ]).toJson(public: true)['description'],
        'POST of a route from --scenario-file',
      );
      expect(scenarios[1].body, 'a=1');
      expect(scenarios[1].expected, {204});
      final list = scenarios[2];
      expect(list.method, 'GET');
      expect(list.body, isNull);
      expect(list.expected, {200});
      expect(list.description, 'GET /api/posts');
    });

    test('errors name the scenario and the field, never a header value', () {
      String scenario(Map<String, Object?> fields) => jsonEncode({
        'scenarios': [
          {'name': 'one', 'path': '/'},
          {'name': 'two', 'path': '/a', ...fields},
        ],
      });
      expect(fileError('{"scenarios": [}'), contains('not valid JSON'));
      expect(fileError('[]'), contains('a JSON object with "scenarios"'));
      expect(fileError('{"scenarios": []}'), contains('no scenario'));
      expect(fileError('{"scenarios": [], "x": 1}'), contains('"x"'));
      expect(fileError('{"scenarios": [1]}'), contains('scenario 1'));
      expect(
        fileError(scenario({'weight': 2})),
        allOf(contains('scenario 2 (two)'), contains('"weight"')),
      );
      expect(
        fileError(
          jsonEncode({
            'scenarios': [
              {'path': '/'},
            ],
          }),
        ),
        contains('"name"'),
      );
      expect(
        fileError(
          jsonEncode({
            'scenarios': [
              {'name': 'x'},
            ],
          }),
        ),
        contains('"path"'),
      );
      expect(fileError(scenario({'name': 'one'})), contains('(one): twice'));
      expect(fileError(scenario({'name': 'a b'})), contains('name'));
      for (final taken in ['ping', 'auth_me', 'rate_limit', 'custom_3']) {
        expect(
          fileError(scenario({'name': taken})),
          contains('built in'),
          reason: taken,
        );
      }
      expect(fileError(scenario({'path': 'api'})), contains('start with /'));
      expect(
        fileError(scenario({'path': '//elsewhere.test/'})),
        contains('start with /'),
      );
      expect(
        fileError(scenario({'method': 'FETCH'})),
        allOf(contains('FETCH'), contains('GET, HEAD, POST')),
      );
      expect(fileError(scenario({'expect': 600})), contains('100 to 599'));
      expect(
        fileError(
          scenario({
            'expect': [99],
          }),
        ),
        contains('100 to 599'),
      );
      expect(fileError(scenario({'expect': []})), contains('expect'));
      expect(fileError(scenario({'expect': '200'})), contains('expect'));
      expect(
        fileError(
          scenario({
            'headers': ['a'],
          }),
        ),
        contains('headers'),
      );
      expect(
        fileError(
          scenario({
            'headers': {'Bad Name': 'v'},
          }),
        ),
        contains('header name'),
      );
      for (final value in ['Bearer a\r\nX-Evil: 1', '', 7]) {
        final message = fileError(
          scenario({
            'headers': {'Authorization': value},
          }),
        );
        expect(message, contains('Authorization'), reason: '$value');
        expect(message, isNot(contains('Bearer')), reason: '$value');
      }
      final named = fileError(
        scenario({
          'headers': {'Authorization Bearer post-token': 7},
        }),
      );
      expect(named, contains('header name'));
      expect(named, isNot(contains('post-token')));

      // Off the origin, or characters a URL does not hold as written.
      for (final path in ['/\\evil.test/x', '/a b', '/a\tb', '/a\u007fb']) {
        expect(
          fileError(scenario({'path': path})),
          contains('"path"'),
          reason: path,
        );
      }
      // Values in printable ASCII only: HttpHeaders throws on the rest.
      expect(
        fileError(
          scenario({
            'headers': {'X-Name': 'caf\u00e9'},
          }),
        ),
        allOf(contains('X-Name'), contains('printable ASCII')),
      );
      for (final framing in ['Content-Length', 'transfer-encoding']) {
        expect(
          fileError(
            scenario({
              'headers': {framing: '3'},
            }),
          ),
          contains('the client sets'),
          reason: framing,
        );
      }
      expect(
        fileError(scenario({'method': 'HEAD', 'body': 'x'})),
        contains('HEAD'),
      );
      // What did not pass validation is named by its position only.
      final key = fileError(scenario({'Bearer secret-xyz': 1}));
      expect(key, allOf(contains('scenario 2 (two)'), contains('key 3')));
      expect(key, isNot(contains('secret-xyz')));
      final long = 'n' * 65;
      final longName = fileError(scenario({'name': long}));
      expect(longName, allOf(contains('scenario 2'), contains('64')));
      expect(longName, isNot(contains(long)));
      final badName = fileError(scenario({'name': 'a b secret-xyz'}));
      expect(badName, isNot(contains('secret-xyz')));
      final topKey = fileError('{"scenarios": [], "Bearer secret-xyz": 1}');
      expect(topKey, isNot(contains('secret-xyz')));
      final header = fileError(
        scenario({
          'headers': {'x' * 65: 'v'},
        }),
      );
      expect(header, allOf(contains('header 1'), isNot(contains('x' * 65))));
      expect(
        fileError(scenario({'method': 'a b secret-xyz'})),
        allOf(contains('unknown method'), isNot(contains('secret-xyz'))),
      );
    });

    test('the file\'s headers override --header, which overrides the JSON '
        'defaults', () {
      final scenarios = parseStressScenarios(
        jsonEncode({
          'scenarios': [
            {
              'name': 'own',
              'path': '/',
              'headers': {'Accept': 'text/csv'},
            },
            {'name': 'cli', 'path': '/'},
          ],
        }),
        headers: {'accept': 'text/plain', 'content-type': 'text/plain'},
      );
      expect(scenarios[0].headers, {
        'accept': 'text/csv',
        'content-type': 'text/plain',
      });
      expect(scenarios[1].headers, {
        'accept': 'text/plain',
        'content-type': 'text/plain',
      });
    });

    test('sensitive header values are redacted', () {
      const scenario = StressScenario(
        name: 's',
        description: '',
        path: '/',
        headers: {
          'authorization': 'Bearer post-token',
          'Proxy-Authorization': 'Basic abc',
          'cookie': 'session=abc',
          'x-api-key': 'key',
          'X-XSRF-TOKEN': 'xsrf',
          'X-Auth': 'abc',
          'Signature': 'sig',
          'user': 'pass',
          'accept': 'application/json',
          'Content-Type': 'application/json',
          'user-agent': 'stress',
          'accept-language': 'id',
          'accept-encoding': 'gzip',
        },
      );
      expect(scenario.redactedHeaders, {
        'authorization': '[redacted]',
        'Proxy-Authorization': '[redacted]',
        'cookie': '[redacted]',
        'x-api-key': '[redacted]',
        'X-XSRF-TOKEN': '[redacted]',
        'X-Auth': '[redacted]',
        'Signature': '[redacted]',
        'user': '[redacted]',
        'accept': 'application/json',
        'Content-Type': 'application/json',
        'user-agent': 'stress',
        'accept-language': 'id',
        'accept-encoding': 'gzip',
      });
      final result = StressResult(scenario, [
        round([1], {200: 1}, 1),
      ]);
      expect(result.toJson()['headers'], scenario.redactedHeaders);
      expect(result.toJson()['expected'], [200]);
      expect(result.toJson(public: true), isNot(contains('headers')));
      expect(result.toJson(public: true), isNot(contains('expected')));
    });
  });

  group('against a server', () {
    late HttpServer server;
    late Uri base;
    // Another origin on 127.0.0.1, which no request should reach.
    late HttpServer other;
    late int reached;
    setUp(() async {
      reached = 0;
      other = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      other.listen((request) async {
        reached++;
        await request.drain<void>();
        // A token of its own, which no scenario should carry.
        request.response
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({'token': 'other-token'}));
        await request.response.close();
      });
      server = await fakeApp(
        redirect: Uri.parse('http://127.0.0.1:${other.port}/landing'),
      );
      base = Uri.parse('http://127.0.0.1:${server.port}');
    });
    tearDown(() async {
      await server.close(force: true);
      await other.close(force: true);
    });

    test('a redirect is not followed: it is the status measured', () async {
      const scenario = StressScenario(
        name: 'moved',
        description: '',
        path: '/api/moved',
        headers: {'authorization': 'Bearer post-token'},
      );
      final result = await runStressRound(
        base,
        scenario,
        requests: 6,
        concurrency: 2,
      );
      expect(result.statuses, {302: 6});
      expect(reached, 0);
    });

    test(
      'a header HttpHeaders refuses fails its requests, never hangs',
      () async {
        const scenario = StressScenario(
          name: 'bad',
          description: '',
          path: '/api/ping',
          headers: {'x-name': 'caf\u00e9'},
        );
        final result = await runStressRound(
          base,
          scenario,
          requests: 6,
          concurrency: 2,
        );
        expect(result.statuses, {0: 6});
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    group('custom scenarios', () {
      late Directory dir;
      setUp(() => dir = Directory.systemTemp.createTempSync('stress_'));
      tearDown(() => deleteTempDirectory(dir));

      List<String> settings() => [
        'test:stress',
        '--url=$base',
        '--rounds=1',
        '--requests=12',
        '--concurrency=3',
        '--isolates=1',
        '--warmup=2',
        '--cooldown=0',
      ];
      Future<int?> stress(List<String> args) =>
          DartisanRunner(() => throw StateError('not booted'))
              .run([...settings(), ...args]);
      // The exit code of a run, and what it wrote to stdout and stderr.
      Future<(int, String)> captured(List<String> args) async {
        // ignore: close_sinks (stdout of the zone, never opened)
        final out = _Capture();
        final code = await IOOverrides.runZoned(
          () =>
              DartisanRunner(() => throw StateError('not booted'))
                  .execute([...settings(), ...args]),
          stdout: () => out,
          stderr: () => out,
        );
        return (code, out.buffer.toString());
      }

      test('options are checked before any request', () async {
        Future<String> refused(List<String> args) =>
            usageMessage(() => stress(['--path=/api/posts', ...args]));
        var message = await refused([
          '--header=Authorization Bearer post-token',
        ]);
        expect(message, contains('"Name: value"'));
        expect(message, isNot(contains('post-token')));
        message = await refused(['--header=Authorization:   ']);
        expect(message, allOf(contains('Authorization'), contains('no value')));
        message = await refused(['--header=Bad Name: post-token']);
        expect(message, contains('header name'));
        expect(message, isNot(contains('post-token')));
        expect(
          await refused(['--header=Accept: a', '--header=accept: b']),
          contains('twice'),
        );
        expect(
          await refused(['--method=FETCH']),
          allOf(contains('FETCH'), contains('GET, HEAD, POST')),
        );
        for (final status in ['99', '600', 'ok']) {
          expect(
            await refused(['--expect=$status']),
            contains('100 to 599'),
            reason: status,
          );
        }
        expect(
          await refused(['--body=a', '--body-file=${p.join(dir.path, 'b')}']),
          contains('--body or --body-file'),
        );
        expect(
          await refused(['--body-file=${p.join(dir.path, 'none.json')}']),
          allOf(contains('none.json'), contains('no such file')),
        );
        for (final option in [
          '--method=POST',
          '--body=x',
          '--expect=201',
          '--header=Accept: text/plain',
        ]) {
          expect(
            await usageMessage(() => stress([option])),
            contains('--path'),
            reason: option,
          );
        }
        expect(
          await usageMessage(
            () => stress(['--scenario-file=${p.join(dir.path, 'none.json')}']),
          ),
          allOf(contains('none.json'), contains('no such file')),
        );
        final bad = File(p.join(dir.path, 'bad.json'))
          ..writeAsStringSync(
            '{"scenarios": [{"name": "x", "path": "/", '
            '"expect": 700, "headers": {"Authorization": "Bearer post-token"}}]}',
          );
        message = await usageMessage(
          () => stress(['--scenario-file=${bad.path}']),
        );
        expect(message, allOf(contains('bad.json'), contains('100 to 599')));
        expect(message, isNot(contains('post-token')));
      });

      test('requests stay on the origin of --url', () async {
        final elsewhere = '127.0.0.1:${other.port}';
        for (final path in [
          '//$elsewhere/x',
          'http://$elsewhere/x',
          'https://127.0.0.1:${server.port}/x',
          '/a b',
          '/a\\b',
        ]) {
          final message = await usageMessage(() => stress(['--path=$path']));
          expect(message, contains('--path 1'), reason: path);
        }
        // The same origin written out in full is the same origin.
        expect(
          await stress([
            '--scenario=custom_1',
            '--path=http://127.0.0.1:${server.port}/api/ping',
          ]),
          0,
        );
        final file = File(p.join(dir.path, 'away.json'))
          ..writeAsStringSync(
            jsonEncode({
              'scenarios': [
                {'name': 'away', 'path': '/\\$elsewhere/x'},
              ],
            }),
          );
        expect(
          await usageMessage(
            () => stress([
              '--scenario-file=${file.path}',
              '--header=Authorization: Bearer post-token',
            ]),
          ),
          allOf(contains('away.json'), contains('"path"')),
        );
        expect(reached, 0);
      });

      test(
        'headers the client cannot send, and framing, are refused',
        () async {
          Future<String> refused(List<String> args) =>
              usageMessage(() => stress(['--path=/api/posts', ...args]));
          expect(
            await refused(['--header=X-Name: café']),
            allOf(contains('X-Name'), contains('printable ASCII')),
          );
          expect(
            await refused(['--header=Content-Length: 3']),
            contains('the client sets'),
          );
          expect(
            await refused(['--header=Transfer-Encoding: chunked']),
            contains('the client sets'),
          );
          expect(
            await refused(['--method=HEAD', '--body=x']),
            contains('HEAD'),
          );
          final method = await refused(['--method=a b post-token']);
          expect(method, contains('unknown method'));
          expect(method, isNot(contains('post-token')));
          final long = 'h' * 65;
          final header = await refused(['--header=$long: v']);
          expect(header, allOf(contains('--header 1'), isNot(contains(long))));
          final twice = await refused(['--header=X-A: 1', '--header=$long: 2']);
          expect(twice, isNot(contains(long)));
        },
      );

      test('a redirect is the status measured, and --header overrides the '
          'JSON defaults', () async {
        expect(await stress(['--scenario=custom_1', '--path=/api/moved']), 1);
        final private = p.join(dir.path, 'private.json');
        expect(
          await stress([
            '--scenario=custom_1',
            '--path=/api/moved',
            '--expect=302',
            '--header=ACCEPT: text/plain',
            '--header=content-type: text/csv',
            '--header=Authorization: Bearer post-token',
            '--json=$private',
          ]),
          0,
        );
        expect(reached, 0, reason: 'the token never left the origin');
        final scenarios =
            (jsonDecode(File(private).readAsStringSync())
                    as Map<String, Object?>)['scenarios']!
                as List<Object?>;
        expect((scenarios.single! as Map<String, Object?>)['headers'], {
          'accept': 'text/plain',
          'content-type': 'text/csv',
          'authorization': '[redacted]',
        });
      });

      test('--path with --method, --header, --body and --expect', () async {
        final body = File(p.join(dir.path, 'post.json'))
          ..writeAsStringSync('{"title": "From a file"}');
        final post = [
          '--scenario=custom_1',
          '--path=/api/posts',
          '--method=post',
          '--header=X-Trace: stress',
          '--expect=201',
        ];
        expect(
          await stress([
            ...post,
            '--header=Authorization: Bearer post-token',
            '--body={"title": "Hello"}',
          ]),
          0,
        );
        expect(
          await stress([
            ...post,
            '--header=Authorization: Bearer post-token',
            '--body-file=${body.path}',
          ]),
          0,
        );
        expect(
          await stress([...post, '--body={"title": "Hello"}']),
          1,
          reason: 'without its token the route answers 401',
        );
        expect(
          await stress([
            ...post,
            '--header=Authorization: Bearer post-token',
            '--body={"title": 1}',
          ]),
          1,
          reason: 'the body is sent as given: 422',
        );
        expect(
          await stress([
            '--scenario=custom_1',
            '--path=/api/posts',
            '--header=Authorization: Bearer post-token',
          ]),
          0,
          reason: 'an authenticated GET',
        );
      });

      test('a scenario file, with the token from --header, redacted in '
          'every output', () async {
        final file = File(p.join(dir.path, 'stress.json'))
          ..writeAsStringSync(
            jsonEncode({
              'scenarios': [
                {
                  'name': 'create_post',
                  'method': 'POST',
                  'path': '/api/posts',
                  'headers': {'X-Trace': 'stress'},
                  'body': {'title': 'Hello'},
                  'expect': [201],
                },
                {'name': 'list_posts', 'path': '/api/posts'},
              ],
            }),
          );
        final private = p.join(dir.path, 'private.json');
        final public = p.join(dir.path, 'public.json');
        final (code, output) = await captured([
          '--scenario=create_post,list_posts',
          '--scenario-file=${file.path}',
          '--header=Authorization: Bearer post-token',
          '--json=$private',
          '--export-public=$public',
        ]);
        expect(code, 0, reason: output);
        expect(output, contains('create_post'));
        expect(output, contains('Passed.'));
        final report = File(private).readAsStringSync();
        final scenarios =
            (jsonDecode(report) as Map<String, Object?>)['scenarios']!
                as List<Object?>;
        expect(scenarios.first, containsPair('method', 'POST'));
        expect(scenarios.first, containsPair('expected', [201]));
        expect(
          (scenarios.first! as Map<String, Object?>)['headers'],
          containsPair('authorization', '[redacted]'),
        );
        final shared = File(public).readAsStringSync();
        for (final (text, where) in [
          (output, 'output'),
          (report, 'private report'),
          (shared, 'public report'),
        ]) {
          expect(text, isNot(contains('post-token')), reason: where);
        }
        for (final secret in ['/api/posts', 'Hello', 'x-trace', 'Bearer']) {
          expect(shared, isNot(contains(secret)), reason: secret);
        }

        final (failed, failure) = await captured([
          '--scenario=create_post',
          '--scenario-file=${file.path}',
        ]);
        expect(failed, 1, reason: 'no token: 401 instead of 201');
        expect(failure, contains('unexpected statuses (expected 201)'));
      });
    });

    test(
      'a round sends exactly its requests, on one or more isolates',
      () async {
        const scenario = StressScenario(
          name: 'ping',
          description: '',
          path: '/api/ping',
        );
        for (final isolates in [1, 3]) {
          final result = await runStressRound(
            base,
            scenario,
            requests: 101,
            concurrency: 7,
            isolates: isolates,
          );
          expect(result.requests, 101);
          expect(result.statuses, {200: 101});
          expect(result.rps, greaterThan(0));
        }
      },
    );

    test('discovery follows no redirect', () async {
      final redirecting = await fakeApp(
        redirect: Uri.parse('http://127.0.0.1:${other.port}/elsewhere'),
        probesRedirect: true,
      );
      addTearDown(() => redirecting.close(force: true));
      final (scenarios, notes) = await discoverScenarios(
        Uri.parse('http://127.0.0.1:${redirecting.port}'),
      );
      expect(
        [for (final s in scenarios) s.name],
        ['ping', 'not_found', 'rate_limit'],
      );
      expect(reached, 0);
      expect(notes, [
        'health skipped: /up answered 302; the application redirects, give '
            '--url the address it redirects to.',
        'auth_me skipped: registering answered 303.',
      ]);
      for (final note in notes) {
        expect(note, isNot(contains('elsewhere')));
      }
    });

    test('discovery finds what the application has', () async {
      final (scenarios, notes) = await discoverScenarios(
        base,
        paths: ['/api/internal/orders'],
      );
      expect(
        [for (final s in scenarios) s.name],
        ['health', 'ping', 'not_found', 'auth_me', 'rate_limit', 'custom_1'],
      );
      expect(notes, isEmpty);
      final me = scenarios.firstWhere((s) => s.name == 'auth_me');
      expect(me.headers['authorization'], 'Bearer 1|secret-token-value');
    });

    test('the command: pass, fail, and a public report that hides the '
        'target', () async {
      final dir = Directory.systemTemp.createTempSync('stress_');
      addTearDown(() => deleteTempDirectory(dir));
      final private = p.join(dir.path, 'stress.json');
      final public = p.join(dir.path, 'public', 'stress.json');
      Future<int?> stress(List<String> args) =>
          DartisanRunner(() => throw StateError('not booted')).run([
            'test:stress',
            '--url=$base',
            '--rounds=2',
            '--requests=30',
            '--concurrency=4',
            '--isolates=1',
            '--warmup=5',
            '--cooldown=0',
            ...args,
          ]);

      expect(
        await stress([
          '--path=/api/internal/orders',
          '--json=$private',
          '--export-public=$public',
        ]),
        0,
      );
      final report = File(private).readAsStringSync();
      expect(report, contains('${server.port}'));
      final shared = File(public).readAsStringSync();
      for (final secret in [
        '127.0.0.1',
        '${server.port}',
        'secret-token-value',
        'example.test',
        '/api/internal',
        'Bearer',
      ]) {
        expect(shared, isNot(contains(secret)), reason: secret);
      }
      final scenarios =
          (jsonDecode(shared) as Map<String, Object?>)['scenarios']!
              as List<Object?>;
      expect(scenarios, hasLength(6));
      expect(
        scenarios.last,
        isNot(contains('path')),
        reason: 'custom routes are not published',
      );

      expect(
        await stress(['--scenario=ping,custom_1', '--path=/api/internal/boom']),
        1,
        reason: 'a 5xx fails the run',
      );
      expect(await stress(['--scenario=ping', '--max-p95=0']), 1);
    });
  });
}
