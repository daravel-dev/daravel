import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/http/error_report.dart' show DebugQueryLog;
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// An error that names its own fix.
final class _SelfHelping implements Exception, ProvidesSolution {
  @override
  List<Solution> get solutions => const [
    Solution('Warm the cache', description: 'The cache was cold.'),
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
  final source = File('test/http/debug_error_page_test.dart');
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

  Future<Application> app({bool debug = true, SourceLocator? sources}) async {
    locator = _CountingLocator(sources ?? const PackageSourceLocator());
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'APP_NAME': 'Shop441',
          'APP_DEBUG': '$debug',
          'DB_DATABASE': ':memory:',
          'LOG_LEVEL': 'emergency',
        })
        .withExceptions((exceptions) {
          exceptions.sourceLocator = locator;
          exceptions.solution<_Custom>(
            (error, request) => [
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
            router.get('/unbound', (Request request) {
              App.make<_Unbound>();
              return 'unreachable';
            });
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

    test('an API client gets the JSON keys it had, and the report in more '
        'keys', () async {
      final response = await json(await app(), '/boom');
      expect(response.status, 500);
      expect(response.headers.first('content-type'), 'application/json');
      final body = response.jsonMap;
      expect(body['message'], 'Server Error');
      expect(body['exception'], 'StateError');
      expect(body['error'], 'Bad state: the widget broke');
      expect(body['trace'], isA<List<Object?>>());
      expect(body['file'], endsWith('debug_error_page_test.dart'));
      expect(body['line'], throwLine);
      final frames = (body['frames']! as List).cast<Map<String, Object?>>();
      final top = frames.firstWhere((frame) => frame['application'] == true);
      expect(top['line'], throwLine);
      expect(top['member'], isA<String>());
      final excerpt = (top['excerpt']! as List).cast<Map<String, Object?>>();
      expect(excerpt, hasLength(15), reason: 'seven lines on each side');
      expect(
        excerpt.firstWhere((line) => line['line'] == throwLine)['code'],
        contains("throw StateError('the widget broke');"),
      );
      final request = body['request']! as Map<String, Object?>;
      expect(request['method'], 'GET');
      expect(request['path'], '/boom');
      final headers = request['headers']! as Map<String, Object?>;
      expect(headers['x-trace'], 'visible-441');
      expect(headers['authorization'], '***');
      expect(headers['cookie'], '***');
      expect(headers['x-api-key'], '***');
      expect(request['route'], containsPair('name', 'boom'));
      final queries = (body['queries']! as List).cast<Map<String, Object?>>();
      expect(queries.single['sql'], 'SELECT 1 AS one_441');
      expect(body['solutions'], isEmpty);
      expect(jsonEncode(body), isNot(contains('secret-token-441')));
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
      // A client that takes both asks for JSON.
      final both = await TestClient(await app())
          .get('/boom', headers: {'accept': 'text/html, application/json'});
      expect(both.headers.first('content-type'), 'application/json');
    });

    test('the solutions of the error, of the registered providers and the '
        'built-in ones; a provider that fails is left out', () async {
      final application = await app();
      final custom = await json(application, '/custom');
      expect(custom.jsonMap['solutions'], [
        {
          'title': 'Fix the custom error',
          'description': 'Seen on /custom.',
          'command': 'dartisan custom:fix',
          'docs': 'https://daravel.dev/docs/errors',
        },
      ]);
      final page = (await html(application, '/custom')).body;
      expect(page, contains('Fix the custom error'));
      expect(page, contains('dartisan custom:fix'));

      final self = await json(application, '/self');
      expect(
        (self.jsonMap['solutions']! as List).single,
        containsPair('title', 'Warm the cache'),
      );

      final unbound = await json(application, '/unbound');
      final binding = (unbound.jsonMap['solutions']! as List).single as Map;
      expect(binding['title'], contains('_Unbound'));
      expect(binding['description'], contains('bootstrap/app.dart'));

      final table = await json(application, '/table');
      final migrate = (table.jsonMap['solutions']! as List).single as Map;
      expect(migrate['command'], 'dartisan migrate');
      expect(migrate['description'], contains('orders_441'));
    });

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
      // Too large even compacted: the exception alone.
      final crowded = await TestClient(application).get(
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
        for (final frame
            in (body['frames']! as List).cast<Map<String, Object?>>()) {
          expect(frame['excerpt'], isEmpty);
        }
      }
    });

    test('an HTTP error keeps its own response', () async {
      final response = await html(await app(), '/nowhere');
      expect(response.status, 404);
      expect(response.headers.first('content-type'), 'application/json');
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
