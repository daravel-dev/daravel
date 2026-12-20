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

final class Post extends Model {
  static final ModelDefinition<Post> definition = ModelDefinition<Post>(
    table: 'posts',
    factory: Post.new,
    timestamps: false,
    morphClass: 'App\\Models\\Post',
  );
  @override
  ModelDefinition<Post> get modelDefinition => definition;
}

/// Fails a boot for inspection, as a provider that needs the database
/// at boot would: route:explain boots as route:list does.
final class NeedsFullBoot extends ServiceProvider {
  NeedsFullBoot();
  @override
  void boot(Container container) {
    if (container.make<Application>().inspecting) {
      throw StateError('booted for inspection');
    }
  }
}

Application explainedApp({bool fallback = false}) =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'APP_URL': 'http://example.test',
          'DB_DATABASE': ':memory:',
        })
        .withLogLevel(LogLevel.critical)
        .withProviders([NeedsFullBoot()])
        .withMiddleware(
          (middleware) => middleware
            ..alias('stamp', const Stamp())
            ..group('stack', const <Object>['stamp']),
        )
        .withRouting(
          web: (router) {
            router.bindModel('post', Post.definition);
            router.group((r) {
              r
                  .get('/posts/{post}', (_) => 'ok')
                  .name('posts.show')
                  .action('PostController@show')
                  .whereNumber('post');
              r.post('/posts', (_) => 'ok').name('posts.store');
            }, middleware: ['stack']);
            router
                .get('/admin', (_) => 'ok')
                .name('admin')
                .domain('admin.example.test');
            if (fallback) {
              router.fallback((_) => 'fallback');
            }
          },
        )
        .create();

Future<(int, String, String)> explain(
  List<String> args, {
  bool fallback = false,
}) async {
  // ignore: close_sinks (stdout of the zone, never opened)
  final out = _Capture();
  // ignore: close_sinks (stderr of the zone, never opened)
  final err = _Capture();
  final code = await IOOverrides.runZoned(
    () =>
        DartisanRunner(() => explainedApp(fallback: fallback))
            .execute(['route:explain', ...args]),
    stdout: () => out,
    stderr: () => err,
  );
  return (code, '${out.buffer}', '${err.buffer}');
}

void main() {
  test(
    'a match: exit 0, the route, parameters, bindings, middleware',
    () async {
      final (code, text, _) = await explain(['get', '/posts/12']);
      expect(code, 0);
      expect(text, contains('posts.show'));
      expect(text, contains('GET|HEAD'));
      expect(text, contains('/posts/{post}'));
      expect(text, contains('PostController@show'));
      expect(text, contains('post = 12'));
      expect(text, contains(RoutePatterns.number.pattern));
      expect(text, contains(r'App\Models\Post by id'));
      expect(text, contains('stamp'));
      expect(text, contains("group 'stack'"));
      expect(text, contains('SubstituteBindings'));
    },
  );

  test('--json: the explanation of the kernel, exit 0', () async {
    final (code, text, _) = await explain(['GET', '/posts/12', '--json']);
    expect(code, 0);
    final json = jsonDecode(text) as Map<String, Object?>;
    expect(json['outcome'], 'matched');
    // Without --host, the host of APP_URL.
    expect(json['request'], {
      'method': 'GET',
      'path': '/posts/12',
      'host': 'example.test',
      'hostFrom': 'APP_URL',
    });
    expect((json['route']! as Map<String, Object?>)['name'], 'posts.show');
    expect(json['bindings'], hasLength(1));
  });

  test('the host it assumed, and where from', () async {
    final (_, fromApp, _) = await explain(['GET', '/posts/12']);
    expect(fromApp, contains('(host example.test, from APP_URL)'));
    final (_, fromOption, _) = await explain([
      'GET',
      '/admin',
      '--host=admin.example.test',
    ]);
    expect(fromOption, contains('(host admin.example.test, from --host)'));
    final (_, fromUrl, _) = await explain([
      'GET',
      'http://admin.example.test/admin',
    ]);
    expect(fromUrl, contains('(host admin.example.test, from the URL)'));
  });

  test('the fallback route answering: exit 1, and said so', () async {
    final (code, text, _) = await explain(['GET', '/nowhere'], fallback: true);
    expect(code, 1);
    expect(text, contains('answered by the fallback route'));
    final (json, out, _) = await explain([
      'GET',
      '/nowhere',
      '--json',
    ], fallback: true);
    expect(json, 1);
    expect((jsonDecode(out) as Map<String, Object?>)['outcome'], 'fallback');
  });

  test('405: exit 1, the allowed methods and the candidates', () async {
    final (code, text, _) = await explain(['DELETE', '/posts']);
    expect(code, 1);
    expect(text, contains('405'));
    expect(text, contains('POST'));
    expect(text, contains('posts.store'));
  });

  test('404: exit 1, the constraint that failed', () async {
    final (code, text, _) = await explain(['GET', '/posts/abc']);
    expect(code, 1);
    expect(text, contains('404'));
    expect(text, contains('post = "abc"'));
    expect(text, contains(RoutePatterns.number.pattern));
    expect(text, contains('No fallback route'));
  });

  test('--host: a domain route matches, and misses on another', () async {
    final (hit, _, _) = await explain([
      'GET',
      '/admin',
      '--host=admin.example.test',
    ]);
    expect(hit, 0);
    final (miss, text, _) = await explain(['GET', '/admin']);
    expect(miss, 1);
    expect(text, contains('admin.example.test'));
    expect(text, contains('domain'));
  });

  test('a full URL gives the host and drops the query', () async {
    final (code, text, _) = await explain([
      'GET',
      'http://admin.example.test/admin?x=1',
      '--json',
    ]);
    expect(code, 0);
    final json = jsonDecode(text) as Map<String, Object?>;
    expect(json['request'], {
      'method': 'GET',
      'path': '/admin',
      'host': 'admin.example.test',
      'hostFrom': 'the URL',
    });
  });

  test('--json of a miss exits 1 too', () async {
    final (code, text, _) = await explain(['GET', '/nothing', '--json']);
    expect(code, 1);
    expect((jsonDecode(text) as Map<String, Object?>)['outcome'], 'notFound');
  });

  test('a method and a path are required', () async {
    final (code, _, _) = await explain(['GET']);
    expect(code, 64);
  });

  test('run_command of mcp:serve offers it', () {
    expect(mcpOfferedCommands, contains('route:explain'));
  });
}

final class _Capture implements Stdout {
  final StringBuffer buffer = StringBuffer();

  @override
  void write(Object? object) => buffer.write(object);

  @override
  void writeln([Object? object = '']) => buffer.writeln(object);

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
