import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

final class Stamp implements Middleware {
  const Stamp();
  @override
  Future<Response> handle(Request request, Next next) => next(request);
}

Application listedApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withMiddleware(
          (middleware) => middleware.group('limits', const <Object>[
            'throttle:60,1',
            'throttle:burst',
          ]),
        )
        .withRouting(
          web: (router) {
            router.group((r) {
              r.get('/all', (_) => 'ok').name('all');
              r
                  .get('/one-throttle', (_) => 'ok')
                  .name('one-throttle')
                  .middleware(['throttle:1,1'])
                  .withoutMiddleware(['throttle:60,1']);
              r
                  .get('/no-can', (_) => 'ok')
                  .name('no-can')
                  .middleware(['can:write'])
                  .withoutMiddleware(['can:read', const Stamp()]);
              r.get('/bare', (_) => 'ok').name('bare').withoutMiddleware<Stamp>(
                ['limits', 'can:read'],
              );
            }, middleware: ['limits', 'can:read', const Stamp()]);
          },
        )
        .create();

Future<(int, String)> routeList(List<String> args) async {
  // ignore: close_sinks (stdout of the zone, never opened)
  final out = _Capture();
  final code = await IOOverrides.runZoned(
    () => DartisanRunner(listedApp).execute(['route:list', ...args]),
    stdout: () => out,
  );
  return (code, '${out.buffer}');
}

void main() {
  test('route:list --json: the middleware that run on each route', () async {
    final (code, text) = await routeList(['--json', '--path=/']);
    expect(code, 0);
    final middleware = {
      for (final route
          in (jsonDecode(text) as List<Object?>).cast<Map<String, Object?>>())
        if (route['name'] case final String name) name: route['middleware'],
    };
    expect(middleware['all'], ['limits', 'can:read', 'Stamp']);
    // The group lost an entry: the ones it keeps are written out.
    expect(middleware['one-throttle'], [
      'throttle:burst',
      'can:read',
      'Stamp',
      'throttle:1,1',
    ]);
    expect(middleware['no-can'], ['limits', 'can:write']);
    expect(middleware['bare'], isEmpty);
  });

  test('route:list: the table shows them too', () async {
    final (code, text) = await routeList(['--name=one-throttle']);
    expect(code, 0);
    expect(text, contains('throttle:burst, can:read, Stamp, throttle:1,1'));
    expect(text, isNot(contains('throttle:60,1')));
    expect(text, isNot(contains('limits')));
  });

  group('the other readers of the routes', () {
    late Application app;

    setUpAll(() async {
      app = listedApp();
      await app.boot();
    });

    tearDownAll(() => app.shutdown());

    const kept = ['throttle:burst', 'can:read', 'Stamp', 'throttle:1,1'];

    test('mcp:serve lists the middleware that run', () async {
      final response = (await McpServer(app).handle({
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'tools/call',
        'params': {
          'name': 'routes',
          'arguments': {'path': '/one-throttle'},
        },
      }))!;
      final result = response['result']! as Map<String, Object?>;
      expect(result['isError'], isNot(true));
      final text =
          ((result['content']! as List<Object?>).single!
                  as Map<String, Object?>)['text']!
              as String;
      final routes = jsonDecode(text) as List<Object?>;
      expect((routes.single! as Map<String, Object?>)['middleware'], kept);
    });

    test('daragic:export lists the middleware that run', () async {
      final dam = await buildDam(app, only: {'routes'});
      final routes = (dam['routes']! as List<Object?>)
          .cast<Map<String, Object?>>();
      final route = routes.singleWhere(
        (route) => route['name'] == 'one-throttle',
      );
      expect(route['middleware'], kept);
    });
  });

  group('client:flutter', () {
    late Application app;

    setUpAll(() async {
      app = guardedApp(Directory.systemTemp.path);
      await app.boot();
    });

    tearDownAll(() => app.shutdown());

    /// The doc line of the operation for [path] in the generated client.
    String operationDoc(String path) => docLine(
      generateClient(
        app.router.routes,
        packageName: 'demo_client',
        baseUrl: 'http://127.0.0.1:8000',
      ).files.values,
      path,
    );

    test('an auth left out: the operation needs no token', () {
      expect(operationDoc('/closed'), endsWith(', needs a token.'));
      expect(operationDoc('/open'), isNot(contains('needs a token')));
    });

    test('an auth a group brings in: the operation needs a token, whether '
        'the route keeps the whole group or not', () {
      expect(operationDoc('/whole'), endsWith(', needs a token.'));
      expect(operationDoc('/less'), endsWith(', needs a token.'));
      expect(operationDoc('/none'), isNot(contains('needs a token')));
    });

    test('an auth in a group inside a group: the operation needs a '
        'token', () {
      expect(operationDoc('/nested'), endsWith(', needs a token.'));
      expect(operationDoc('/nested-no-can'), endsWith(', needs a token.'));
    });
  });

  group('the commands', () {
    late Directory base;

    setUp(() => base = Directory.systemTemp.createTempSync('route_docs'));

    tearDown(() => base.deleteSync(recursive: true));

    Future<int> run(List<String> args) => IOOverrides.runZoned(
      () => DartisanRunner(() => guardedApp(base.path)).execute(args),
      stdout: _Capture.new,
    );

    test('openapi:generate documents an auth that a group brings in', () async {
      final output = p.join(base.path, 'openapi.json');
      expect(await run(['openapi:generate', '--output=$output']), 0);
      final document =
          jsonDecode(File(output).readAsStringSync()) as Map<String, Object?>;
      final paths = document['paths']! as Map<String, Object?>;
      Map<String, Object?> operation(String path) =>
          (paths[path]! as Map<String, Object?>)['get']!
              as Map<String, Object?>;
      Iterable<String> errors(String path) =>
          (operation(path)['responses']! as Map<String, Object?>).keys.where(
            (status) => status != '200',
          );
      expect(operation('/whole'), contains('security'));
      expect(errors('/whole'), ['401', '429']);
      expect(operation('/less'), contains('security'));
      expect(errors('/less'), ['401']);
      expect(operation('/none'), isNot(contains('security')));
      expect(operation('/nested'), contains('security'));
      expect(errors('/nested'), ['401', '403']);
    });

    test('client:flutter: an auth that a group brings in needs a '
        'token', () async {
      final output = p.join(base.path, 'client');
      expect(
        await run(['client:flutter', '--output=$output', '--prefix=/']),
        0,
      );
      final sources = [
        for (final file in Directory(output).listSync(recursive: true))
          if (file is File && file.path.endsWith('.dart'))
            file.readAsStringSync(),
      ];
      expect(docLine(sources, '/whole'), endsWith(', needs a token.'));
      expect(docLine(sources, '/less'), endsWith(', needs a token.'));
      expect(docLine(sources, '/nested'), endsWith(', needs a token.'));
      expect(docLine(sources, '/none'), isNot(contains('needs a token')));
    });
  });
}

/// Routes whose `auth` comes from a middleware group, from a group inside
/// a group (`outer` = [`inner`, `can:read`], `inner` = [`auth:api`]), or
/// from the route's group itself.
Application guardedApp(String basePath) =>
    Application.configure(basePath: basePath)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withMiddleware(
          (middleware) => middleware
            ..group('guarded', const <Object>['auth', 'throttle:60,1'])
            ..group('inner', const <Object>['auth:api'])
            ..group('outer', const <Object>['inner', 'can:read']),
        )
        .withRouting(
          web: (router) {
            router.group((r) {
              r.get('/closed', (_) => 'ok').name('closed');
              r.get('/open', (_) => 'ok').name('open').withoutMiddleware([
                'auth',
              ]);
            }, middleware: ['auth']);
            router.group((r) {
              r.get('/whole', (_) => 'ok').name('whole');
              r.get('/less', (_) => 'ok').name('less').withoutMiddleware([
                'throttle:60,1',
              ]);
              r.get('/none', (_) => 'ok').name('none').withoutMiddleware([
                'guarded',
              ]);
            }, middleware: ['guarded']);
            router.group((r) {
              r.get('/nested', (_) => 'ok').name('nested');
              r
                  .get('/nested-no-can', (_) => 'ok')
                  .name('nested-no-can')
                  .withoutMiddleware(['can:read']);
            }, middleware: ['outer']);
          },
        )
        .create();

/// The doc line of the `GET` operation for [path] in [sources].
String docLine(Iterable<String> sources, String path) => [
  for (final source in sources)
    for (final line in source.split('\n'))
      if (line.trim().startsWith('/// `GET $path`')) line.trim(),
].single;

/// Collects what a command prints.
final class _Capture implements Stdout {
  final StringBuffer buffer = StringBuffer();

  @override
  void write(Object? object) => buffer.write(object);

  @override
  void writeln([Object? object = '']) => buffer.writeln(object);

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
