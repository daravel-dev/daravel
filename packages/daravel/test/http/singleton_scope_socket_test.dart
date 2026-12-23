import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Belongs to one request.
class _Visitor {
  _Visitor(this.name);
  final String name;
}

/// Lives as long as the isolate, and holds the visitor it was made for.
class _Greeter {
  _Greeter(this.visitor);
  final _Visitor visitor;
}

/// Lives as long as the isolate, and asks for the visitor when it is used.
class _LazyGreeter {
  _LazyGreeter(this._container);
  final Container _container;
  String greet() => _container.make<_Visitor>().name;
}

/// The scope a server opens for a request: the rules of a singleton and of
/// work left behind (foundation/singleton_scope_test.dart,
/// late_work_values_test.dart) hold in it, on every engine.
void main() {
  late HttpClient client;
  late ServerEngine engine;
  late Completer<void> gate;
  late Completer<String> late;

  setUp(() async {
    gate = Completer<void>();
    late = Completer<String>();
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withBindings(
          (c) => c
            ..scoped<_Visitor>((_) => _Visitor(Request.current!.path))
            ..singleton<_Greeter>((c) => _Greeter(c()))
            ..singleton<_LazyGreeter>(_LazyGreeter.new),
        )
        .withRouting(
          apiPrefix: '',
          api: (router) {
            router
              ..get('/greeter/{name}', (_) {
                try {
                  return App.make<_Greeter>().visitor.name;
                } on ScopeRequiredException {
                  return 'refused';
                }
              })
              ..get('/lazy/{name}', (_) async {
                final before = App.make<_LazyGreeter>().greet();
                await Future<void>.delayed(const Duration(milliseconds: 5));
                return '$before ${App.make<_LazyGreeter>().greet()}';
              })
              ..get('/leaves', (_) {
                unawaited(
                  gate.future.then((_) {
                    try {
                      late.complete(App.make<_LazyGreeter>().greet());
                    } on Object catch (error) {
                      late.complete('${error.runtimeType}');
                    }
                  }),
                );
                return 'left';
              })
              ..get('/opens', (_) async {
                gate.complete();
                return late.future;
              });
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    engine = ServerEngine(
      app,
      const ServeOptions(host: '127.0.0.1', port: 0, handleSignals: false),
      kernel: app.kernel,
      logger: Logger(handlers: []),
    );
    await engine.start();
    addTearDown(engine.stop);
    client = HttpClient();
    addTearDown(() => client.close(force: true));
  });

  Future<String> get(String path) async {
    final request = await client.getUrl(
      Uri.parse('http://127.0.0.1:${engine.port}$path'),
    );
    final response = await request.close();
    final body = await utf8.decodeStream(response);
    expect(response.statusCode, 200, reason: body);
    return body;
  }

  test('a singleton that takes a scoped service is refused in every request, '
      'not only in the first', () async {
    expect(await get('/greeter/a'), 'refused');
    expect(await get('/greeter/b'), 'refused');
  });

  test('a singleton that asks when it is used has the service of each '
      'request, side by side', () async {
    expect(await get('/lazy/first'), '/lazy/first /lazy/first');
    expect(await Future.wait([for (var i = 0; i < 8; i++) get('/lazy/$i')]), [
      for (var i = 0; i < 8; i++) '/lazy/$i /lazy/$i',
    ]);
  });

  test('work left behind has no scoped service, while another request '
      'runs', () async {
    expect(await get('/leaves'), 'left');
    expect(await get('/opens'), 'StateError');
  });
}
