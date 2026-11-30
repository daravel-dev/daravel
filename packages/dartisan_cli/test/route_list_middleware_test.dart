import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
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
}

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
