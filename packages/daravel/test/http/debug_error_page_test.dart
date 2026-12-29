import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart' show sha256;
import 'package:daravel/daravel.dart';
import 'package:daravel/src/http/error_report.dart' show DebugQueryLog;
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

import 'support/engine.dart';

/// An error that names its own fix.
final class _SelfHelping implements Exception, ProvidesSolution {
  @override
  List<Solution> get solutions => [
    const Solution('Warm the cache', description: 'The cache was cold.'),
    Solution(
      'Not a link',
      description: 'A docs URI that is not http(s).',
      docs: Uri.parse('javascript:alert(441)'),
    ),
  ];
}

final class _Custom implements Exception {}

/// Nothing binds it.
abstract interface class _Unbound {}

/// Counts what it is asked to read.
final class _CountingLocator implements SourceLocator {
  _CountingLocator(this._inner);

  final SourceLocator _inner;
  int reads = 0;
  final List<Uri> asked = [];

  @override
  List<String>? lines(Uri uri) {
    reads++;
    asked.add(uri);
    return _inner.lines(uri);
  }
}

final class _NoSource implements SourceLocator {
  const _NoSource();

  @override
  List<String>? lines(Uri uri) => null;
}

final class _Throwing implements SourceLocator {
  const _Throwing();

  @override
  List<String>? lines(Uri uri) => throw const FileSystemException('gone');
}

const _secrets = [
  'secret-token-441',
  'cookie-value-441',
  'api-key-441',
  'query-token-441',
];

const _headers = {
  'authorization': 'Bearer secret-token-441',
  'cookie': 'session=cookie-value-441',
  'x-api-key': 'api-key-441',
  'x-trace': 'visible-441',
};

/// #441: the APP_DEBUG error page (Ignition's), as HTML for a browser and
/// as more JSON keys for an API client; nothing of it without APP_DEBUG.
void main() {
  // By the package, as daravel_native runs this file too.
  final source = File.fromUri(
    Isolate.resolvePackageUriSync(Uri.parse('package:daravel/daravel.dart'))!
        .resolve('../test/http/debug_error_page_test.dart'),
  );
  // The line of the throw in /boom (the text is split so that this line
  // does not match).
  final throwLine =
      source.readAsLinesSync().indexWhere(
        (line) =>
            line.trim() ==
            'throw StateError('
                "'the widget broke');",
      ) +
      1;

  late _CountingLocator locator;
  var providerCalls = 0;

  Future<Application> app({
    bool debug = true,
    SourceLocator? sources,
    Map<String, String> env = const {},
  }) async {
    locator = _CountingLocator(sources ?? const PackageSourceLocator());
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'APP_NAME': 'Shop441',
          'APP_DEBUG': '$debug',
          'DB_DATABASE': ':memory:',
          'LOG_LEVEL': 'emergency',
          ...env,
        })
        .withExceptions((exceptions) {
          exceptions.sourceLocator = locator;
          exceptions.solution<_Custom>(
            (error, request) => [
              if (++providerCalls > 0)
                Solution(
                  'Fix the custom error',
                  description: 'Seen on ${request.path}.',
                  command: 'dartisan custom:fix',
                  docs: Uri.parse('https://daravel.dev/docs/errors'),
                ),
            ],
          );
          exceptions.solution<_Custom>((error, request) => throw 'broken');
        })
        .withRouting(
          web: (router) {
            router
                .get('/boom', (Request request) async {
                  await DB.select('SELECT 1 AS one_441');
                  throw StateError('the widget broke');
                })
                .name('boom');
            router.get(
              '/xss',
              (Request request) =>
                  throw StateError('<script>alert(441)</script>'),
            );
            router.get(
              '/huge',
              (Request request) => throw StateError('x' * 1000000),
            );
            router.get('/custom', (Request request) => throw _Custom());
            router.get('/log', (Request request) async {
              await DB.select('SELECT 2 AS two_441');
              return {'kept': DebugQueryLog.current() != null};
            });
            router.get('/many', (Request request) async {
              final long = 'y' * 2100;
              for (var i = 0; i < 100; i++) {
                await DB.select("SELECT '$long' AS v$i");
              }
              throw StateError('after many queries');
            });
            router.get('/self', (Request request) => throw _SelfHelping());
            router.get('/bound', (Request request) async {
              await DB.select('SELECT ? AS secret_441, ? AS n', [
                // Built here: the page shows this source line.
                ['\$2y', '\$10\$', 'abcdefghijklmnopqrstuv'].join(),
                7,
              ]);
              throw StateError('after a bound query');
            });
            router.get(
              '/reset/{token}/{page}',
              (Request request) => throw StateError('in a reset'),
            );
            router.get(
              '/api/short/{id}/{token}',
              (Request request) => throw StateError('in a short one'),
            );
            router.get(
              '/pair/{token}',
              (Request request) => throw StateError('in a pair'),
            );
            router.get(
              '/tree/{token*}',
              (Request request) => throw StateError('in a tree'),
            );
            router.get('/forbidden', (Request request) {
              abort(403, 'Not yours.');
            });
            router.get('/unbound', (Request request) {
              App.make<_Unbound>();
              return 'unreachable';
            });
            router.get('/crypt', (_) => Crypt.encryptString('a value'));
            router.get('/signed', (_) => App.make<Router>().signedUrl('boom'));
            router.get('/table', (Request request) async {
              await DB.table('orders_441').get();
              return 'unreachable';
            });
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    return app;
  }

  Future<TestResponse> html(Application app, String path) =>
      TestClient(app)
          .get(path, headers: {..._headers, 'accept': 'text/html,*/*'});

  Future<TestResponse> json(Application app, String path) =>
      TestClient(app)
          .get(path, headers: {..._headers, 'accept': 'application/json'});

  group('with APP_DEBUG', () {
    test('a browser gets the error page: the exception, the failing line '
        'with its source, the request with its secrets hidden, the route, '
        'the queries and the application', () async {
      final response = await html(
        await app(),
        '/boom?page=2&token=query-token-441',
      );
      expect(response.status, 500);
      expect(response.headers.first('content-type'), startsWith('text/html'));
      expect(response.headers.first('cache-control'), 'no-store');
      final body = response.body;
      expect(body, startsWith('<!DOCTYPE html>'));
      expect(body, contains('StateError'));
      expect(body, contains('the widget broke'));
      expect(body, contains('debug_error_page_test.dart:$throwLine'));
      expect(
        body,
        contains(escapeHtml("throw StateError('the widget broke');")),
        reason: 'the source around the failing line',
      );
      expect(
        body,
        contains(escapeHtml("await DB.select('SELECT 1 AS one_441');")),
        reason: 'the lines before it',
      );
      expect(body, contains('GET'));
      expect(body, contains('/boom'));
      expect(body, contains('page=2'));
      expect(body, contains('visible-441'));
      expect(body, contains('boom'), reason: 'the route name');
      expect(body, contains('SELECT 1 AS one_441'), reason: 'the query log');
      expect(body, contains('Shop441'));
      expect(body, contains(daravelVersion));
      expect(body, contains('testing'));
      expect(body, contains('Copy as Markdown'));
      for (final secret in _secrets) {
        expect(body, isNot(contains(secret)), reason: secret);
      }
      expect(locator.reads, greaterThan(0));
      expect(
        locator.asked.where((uri) => uri.scheme == 'dart'),
        isEmpty,
        reason: "the SDK's frames are not read",
      );
    });

    test(
      'the page holds the same report as Markdown, for an assistant',
      () async {
        final body = (await html(await app(), '/boom')).body;
        final markdown = RegExp(
          r'<textarea id="markdown"[^>]*>([\s\S]*?)</textarea>',
        ).firstMatch(body)![1]!;
        final text = _unescape(markdown);
        expect(text, startsWith('# StateError: Bad state: the widget broke'));
        expect(text, contains('debug_error_page_test.dart:$throwLine'));
        expect(text, contains("throw StateError('the widget broke');"));
        expect(text, contains('## Stack trace'));
        expect(text, contains('## Request'));
        expect(text, contains('`GET /boom`'));
        expect(text, contains('## Queries'));
        expect(text, contains('SELECT 1 AS one_441'));
        for (final secret in _secrets) {
          expect(text, isNot(contains(secret)), reason: secret);
        }
      },
    );

    test('an API client gets the JSON keys it had, and the frames as file '
        'and line: no source, request, queries or solutions', () async {
      final response = await json(
        await app(),
        '/boom?page=2&token=query-token-441',
      );
      expect(response.status, 500);
      expect(response.headers.first('content-type'), 'application/json');
      final body = response.jsonMap;
      expect(body.keys, [
        'message',
        'exception',
        'error',
        'trace',
        'file',
        'line',
        'frames',
      ]);
      expect(body['message'], 'Server Error');
      expect(body['exception'], 'StateError');
      expect(body['error'], 'Bad state: the widget broke');
      expect(body['trace'], isA<List<Object?>>());
      expect(body['file'], endsWith('debug_error_page_test.dart'));
      expect(body['line'], throwLine);
      final frames = (body['frames']! as List).cast<Map<String, Object?>>();
      for (final frame in frames) {
        expect(frame.keys, ['file', 'line', 'column', 'member', 'application']);
      }
      final top = frames.firstWhere((frame) => frame['application'] == true);
      expect(top['line'], throwLine);
      expect(top['member'], isA<String>());
      expect(locator.reads, 0, reason: 'no source is read for JSON');
      final text = jsonEncode(body);
      expect(text, isNot(contains('SELECT 1 AS one_441')), reason: 'queries');
      expect(text, isNot(contains('visible-441')), reason: 'the request');
      expect(text, isNot(contains('Shop441')), reason: 'the application');
      for (final secret in _secrets) {
        expect(text, isNot(contains(secret)), reason: secret);
      }
      expect(
        frames.where(
          (frame) =>
              frame['application'] == false &&
              '${frame['file']}'.startsWith('package:daravel/'),
        ),
        isNotEmpty,
        reason: "the framework's frames are told apart",
      );
      // A client that does not ask for HTML (curl's */*, or nothing)
      // gets JSON.
      for (final accept in ['*/*', null]) {
        final plain = await TestClient(await app())
            .get('/boom', headers: {'accept': ?accept});
        expect(
          plain.headers.first('content-type'),
          'application/json',
          reason: '$accept',
        );
      }
      // A client that takes both gets the one it prefers.
      for (final (accept, type) in [
        ('application/json, text/html', 'application/json'),
        ('text/html;q=0.5, application/json', 'application/json'),
        ('text/html, application/json', 'text/html; charset=utf-8'),
      ]) {
        final both = await TestClient(await app())
            .get('/boom', headers: {'accept': accept});
        expect(both.headers.first('content-type'), type, reason: accept);
      }
    });

    test('the solutions of the error, of the registered providers and the '
        'built-in ones; a provider that fails is left out', () async {
      final application = await app();
      final page = (await html(application, '/custom')).body;
      expect(page, contains('Fix the custom error'));
      expect(page, contains('Seen on /custom.'));
      expect(page, contains('dartisan custom:fix'));
      expect(page, contains('https://daravel.dev/docs/errors'));
      final calls = providerCalls;
      expect(
        (await json(application, '/custom')).jsonMap,
        isNot(contains('solutions')),
        reason: 'solutions are for the page',
      );
      expect(providerCalls, calls, reason: 'no provider runs for JSON');

      final self = (await html(application, '/self')).body;
      expect(self, contains('Warm the cache'));

      final unbound = (await html(application, '/unbound')).body;
      expect(unbound, contains('_Unbound'));
      expect(unbound, contains('bootstrap/app.dart'));

      final table = (await html(application, '/table')).body;
      expect(table, contains('dartisan migrate'));
      expect(table, contains('orders_441'));
    });

    test('a missing APP_KEY: what to run', () async {
      final application = await app();
      for (final path in ['/crypt', '/signed']) {
        final page = (await html(application, path)).body;
        expect(page, contains('Generate an application key'), reason: path);
        expect(page, contains('dartisan key:generate'), reason: path);
        expect(
          (await json(application, path)).jsonMap,
          isNot(contains('solutions')),
        );
      }
      final other = (await html(application, '/boom')).body;
      expect(other, isNot(contains('key:generate')));
    });

    test('a key that cannot be used, which the boot lets pass among '
        'APP_PREVIOUS_KEYS only: where to look, and no new APP_KEY', () async {
      final application = await app(
        env: {
          'APP_KEY': Encrypter.generateKey(),
          'APP_PREVIOUS_KEYS': 'base64:not-a-key-441!',
        },
      );
      final page = (await html(application, '/crypt')).body;
      expect(page, contains('Correct the application keys'));
      expect(page, isNot(contains('Generate an application key')));
      expect(page, isNot(contains('not-a-key-441')));
    });

    test('the page runs only its own script: the policy names its hash, '
        'and forbids base, forms and framing', () async {
      final page = await html(await app(), '/boom');
      final policy = page.headers.first('content-security-policy')!;
      final script = RegExp(r'<script>([\s\S]*?)</script>')
          .firstMatch(page.body)![1]!;
      final hash = base64.encode(sha256.convert(utf8.encode(script)).bytes);
      expect(policy, contains("script-src 'sha256-$hash'"));
      expect(policy, isNot(contains("script-src 'unsafe-inline'")));
      expect(policy, contains("style-src 'unsafe-inline'"));
      expect(policy, contains("base-uri 'none'"));
      expect(policy, contains("form-action 'none'"));
      expect(policy, contains("frame-ancestors 'none'"));
      expect(policy, startsWith("default-src 'none'"));
      expect(
        script,
        contains('.catch(fallback)'),
        reason: 'a refused clipboard selects the text instead',
      );
    });

    test(
      'bindings show as types and lengths, never values; secret route '
      'parameters are masked; a docs link that is not http(s) is text',
      () async {
        final application = await app();
        final bound = (await html(application, '/bound')).body;
        expect(bound, contains('SELECT ? AS secret_441, ? AS n'));
        expect(bound, isNot(contains(r'$2y$10$abcdefghijklmnopqrstuv')));
        expect(bound, contains('string(29)'));
        expect(bound, contains('int'));
        final markdown = _unescape(
          RegExp(r'<textarea id="markdown"[^>]*>([\s\S]*?)</textarea>')
              .firstMatch(bound)![1]!,
        );
        expect(markdown, isNot(contains(r'$2y$10$')));
        expect(markdown, contains('string(29)'));

        final reset = (await html(application, '/reset/tok-secret-441/3')).body;
        expect(reset, isNot(contains('tok-secret-441')));
        expect(reset, contains('***'));
        expect(reset, contains('&quot;page&quot;:&quot;3&quot;'));

        // Encoded otherwise, across segments, or inside a query value.
        for (final (path, secret) in [
          ('/pair/7-pair-secret-441', 'pair-secret-441'),
          ('/pair/7-pair%21secret-441', 'pair!secret-441'),
          ('/reset/tok!secret-441/3?ref=x-tok%21secret-441', 'tok!secret-441'),
          ('/reset/%74ok-secret-441/3', 'tok-secret-441'),
          ('/reset/tok%3Fsecret-441/3', 'tok?secret-441'),
          ('/tree/a-secret/b-secret-441', 'a-secret/b-secret-441'),
        ]) {
          final page = await html(application, path);
          expect(page.status, 500, reason: path);
          expect(page.body, isNot(contains(secret)), reason: path);
          expect(page.body, isNot(contains('secret-441')), reason: path);
          expect(page.body, isNot(contains('%74ok')), reason: path);
          expect(page.body, contains('***'), reason: path);
        }

        // Written two ways at once, beside bytes that are no text, encoded
        // twice (a URL inside the URL), and a wildcard's value split
        // otherwise than the path.
        for (final path in [
          '/reset/tok!secret-441/3?ref=tok!secret-441-tok%21secret-441',
          // The native engine refuses it: 400, before any page.
          if (testEngine == 'io')
            '/reset/tok!secret-441/3?ref=tok%21secret-441%FF',
          '/reset/tok%2Fsecret-441/3?next=%2Fpair%2F7-tok%252Fsecret-441',
          '/reset/tok%20secret-441/3?next=%2Fpair%3Fx%3Dtok%2Bsecret-441',
          '/tree/a-secret//b-secret-441',
          '/tree/a-secret%2Fmid-secret/b-secret-441',
        ]) {
          final page = await html(application, path);
          expect(page.status, 500, reason: path);
          expect(page.body, isNot(contains('secret-441')), reason: path);
          expect(page.body, contains('***'), reason: path);
        }

        // A short one encoded in the path: its segment, decoded.
        final encoded = (await html(application, '/reset/a%21b/3')).body;
        expect(encoded, isNot(contains('a%21b')));
        expect(encoded, contains('/reset/***/3'));

        // A short secret masks its own segment or value only: not the id,
        // the port, `api`, a query key or another value.
        for (final token in ['5', 'a']) {
          final page = (await TestClient(application).get(
            '/api/short/15/$token?page=a5&$token=1&next=$token',
            headers: {
              ..._headers,
              'accept': 'text/html,*/*',
              'host': 'localhost:8085',
            },
          )).body;
          expect(
            page,
            contains(
              'http://localhost:8085/api/short/15/***'
              '?page=a5&amp;$token=1&amp;next=***',
            ),
            reason: token,
          );
        }

        final self = (await html(application, '/self')).body;
        expect(self, contains('javascript:alert(441)'));
        expect(self, isNot(contains('href="javascript:')));
        final custom = (await html(application, '/custom')).body;
        expect(
          custom,
          contains('href="https://daravel.dev/docs/errors"'),
          reason: 'an https link stays a link',
        );
      },
    );

    test('the message is escaped, and a huge one keeps the page under '
        '256 KiB', () async {
      final application = await app();
      final xss = (await html(application, '/xss')).body;
      expect(xss, isNot(contains('<script>alert(441)</script>')));
      expect(xss, contains(escapeHtml('<script>alert(441)</script>')));
      final huge = await html(application, '/huge');
      expect(huge.status, 500);
      expect(huge.bodyBytes.length, lessThanOrEqualTo(256 * 1024));
      expect(huge.body, contains('StateError'));
      // A hundred long queries: the page is compacted, not cut to nothing.
      final many = await html(application, '/many');
      expect(many.bodyBytes.length, lessThanOrEqualTo(256 * 1024));
      expect(many.body, contains('<h2>Stack trace</h2>'));
      expect(many.body, contains('after many queries'));
      // Too large even compacted: the exception alone. The headers that
      // make it so are above the server's own limits, lifted here; in
      // process, as the socket transport's engine keeps its default limits.
      final crowded =
          await TestClient(
            await app(
              env: const {
                'HTTP_MAX_HEADER_BYTES': '0',
                'HTTP_MAX_HEADERS': '0',
              },
            ),
            transport: TestTransport.inProcess,
          ).get(
            '/boom',
            headers: {
              'accept': 'text/html',
              for (var i = 0; i < 150; i++) 'x-filler-$i': 'z' * 2000,
            },
          );
      expect(crowded.bodyBytes.length, lessThanOrEqualTo(256 * 1024));
      expect(crowded.body, contains('the widget broke'));
    });

    test('without the sources (a compiled executable) the frames come '
        'without excerpts, and a failing read changes nothing', () async {
      for (final sources in const [_NoSource(), _Throwing()]) {
        final application = await app(sources: sources);
        final page = await html(application, '/boom');
        expect(page.status, 500);
        expect(page.body, contains('debug_error_page_test.dart:$throwLine'));
        expect(page.body, isNot(contains(escapeHtml("throw StateError("))));
        final body = (await json(application, '/boom')).jsonMap;
        expect(body['line'], throwLine);
      }
    });

    test('an HTTP error keeps its own response (but for a request no route '
        'answers: debug_route_miss_test.dart)', () async {
      final response = await html(await app(), '/forbidden');
      expect(response.status, 403);
      expect(response.headers.first('content-type'), 'application/json');
      expect(response.jsonMap, {'message': 'Not yours.'});
    });
  });

  test('without APP_DEBUG nothing changes and no source is read', () async {
    final application = await app(debug: false);
    for (final path in ['/boom', '/custom', '/unbound', '/table', '/xss']) {
      for (final send in [html, json]) {
        final response = await send(application, path);
        expect(response.status, 500, reason: path);
        expect(response.headers.first('content-type'), 'application/json');
        expect(response.body, '{\n    "message": "Server Error"\n}');
      }
    }
    expect(locator.reads, 0);
    final log = await json(application, '/log');
    expect(log.jsonMap, {'kept': false}, reason: 'no query is kept');
  });

  test('with APP_DEBUG the queries of the request are kept', () async {
    final log = await json(await app(), '/log');
    expect(log.jsonMap, {'kept': true});
  });

  group('PackageSourceLocator', () {
    const sources = PackageSourceLocator();

    test('reads a file or a package URI, and gives null for what it cannot '
        'read', () {
      expect(sources.lines(source.absolute.uri), source.readAsLinesSync());
      expect(
        sources.lines(Uri.parse('package:daravel/daravel.dart')),
        contains(startsWith('export ')),
      );
      expect(sources.lines(Uri.parse('file:///nowhere/441.dart')), isNull);
      expect(sources.lines(Uri.parse('package:no_such_441/a.dart')), isNull);
      expect(sources.lines(Uri.parse('dart:core')), isNull);
    });
  });
}

String _unescape(String html) => html
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&quot;', '"')
    .replaceAll('&#039;', "'")
    .replaceAll('&amp;', '&');
