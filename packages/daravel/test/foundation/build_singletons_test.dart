import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Belongs to one request.
class Visitor {}

/// Lives as long as the isolate.
class Greeter {
  Greeter(this.visitor);
  final Object visitor;
}

class UsesGreeter {
  UsesGreeter(this.greeter);
  final Greeter greeter;
}

class Clock {}

class Listener {}

class Late {
  Late(this.request);
  final Request request;
}

/// `Application.buildSingletons` names, before the first request, every
/// singleton that this request would find refused.
void main() {
  late Directory base;

  setUp(() => base = Directory.systemTemp.createTempSync('daravel_build'));
  tearDown(() => base.deleteSync(recursive: true));

  Future<Application> appWith(void Function(Container c) bindings) async {
    final app = Application.configure(basePath: base.path)
        .withEnv({
          'APP_ENV': 'testing',
          'APP_KEY': 'base64:${'A' * 42}E=',
          'DB_DATABASE': ':memory:',
        })
        .withBindings(bindings)
        .create();
    addTearDown(app.shutdown);
    await app.boot();
    return app;
  }

  test('nothing is wrong with an application without its own', () async {
    final app = await appWith((_) {});
    expect(await app.buildSingletons(), isEmpty);
  });

  test('names each singleton that takes what belongs to a request', () async {
    final app = await appWith(
      (c) => c
        ..scoped<Visitor>((_) => Visitor())
        ..singleton<Greeter>((c) => Greeter(c<Visitor>()))
        ..singleton<UsesGreeter>((c) => UsesGreeter(c()))
        ..singleton<Greeter>((_) => Greeter(Request.current!), name: 'request')
        ..singleton<Clock>((_) => Clock())
        ..deferred([
          Late,
        ], (c) => c.singleton<Late>((c) => Late(c.make<Request>()))),
    );
    final failed = await app.buildSingletons();
    expect(failed.keys.map((key) => '$key').toSet(), {
      '${const BindingKey(Greeter)}',
      '${const BindingKey(UsesGreeter)}',
      '${const BindingKey(Greeter, 'request')}',
      '${const BindingKey(Late)}',
    });
    expect(failed.values, everyElement(isA<ScopeRequiredException>()));
    expect(
      (failed[const BindingKey(UsesGreeter)]! as ScopeRequiredException)
          .singleton,
      const BindingKey(Greeter),
    );
    // What could be built is what the application uses from now on.
    expect(app.container.resolved<Clock>(), same(app.container.make<Clock>()));
  });

  test('names one that asks after its first await, and does not wait for one '
      'that never ends', () async {
    final app = await appWith(
      (c) => c
        ..scoped<Visitor>((_) => Visitor())
        ..singleton<Future<Greeter>>((c) async {
          await Future<void>.delayed(Duration.zero);
          return Greeter(c<Visitor>());
        })
        ..singleton<Future<Clock>>((_) async => Clock())
        ..singleton<Future<Listener>>((_) => Completer<Listener>().future),
    );
    final failed = await app.buildSingletons();
    expect(failed.keys, [const BindingKey(Future<Greeter>)]);
    expect(
      (failed.values.single as ScopeRequiredException).singleton,
      const BindingKey(Future<Greeter>),
    );
  });

  test('a deferred provider that fails is named too, and the rest is still '
      'made', () async {
    final app = await appWith(
      (c) => c
        ..deferred([Late, Listener], (_) => throw StateError('no setting'))
        ..scoped<Visitor>((_) => Visitor())
        ..singleton<Greeter>((c) => Greeter(c<Visitor>())),
    );
    final failed = await app.buildSingletons();
    expect(failed[const BindingKey(Late)], isStateError);
    expect(failed[const BindingKey(Listener)], isStateError);
    expect(failed[const BindingKey(Greeter)], isA<ScopeRequiredException>());
    expect(failed, hasLength(3));
  });

  test('a deferred provider that one which fails has registered still '
      'runs', () async {
    final app = await appWith(
      (c) => c.deferred([Late, Listener], (c) {
        c.deferred([Late, Clock], (c) => c.singleton<Clock>((_) => Clock()));
        throw StateError('no setting');
      }),
    );
    final failed = await app.buildSingletons();
    expect(
      failed.keys,
      unorderedEquals(const [BindingKey(Late), BindingKey(Listener)]),
    );
    expect(app.container.resolved<Clock>(), isNotNull);
  });

  test(
    'leaves alone what is made already, and what may keep a scope',
    () async {
      var built = 0;
      final app = await appWith(
        (c) => c
          ..scoped<Visitor>((_) => Visitor())
          ..singleton<Clock>((_) {
            built++;
            return Clock();
          })
          ..singleton<Greeter>((c) {
            built++;
            return Greeter(c<Visitor>());
          }, keepsScoped: true),
      );
      final clock = app.container.make<Clock>();
      expect(await app.buildSingletons(), isEmpty);
      expect(built, 1);
      expect(app.container.make<Clock>(), same(clock));
      expect(app.container.resolved<Greeter>(), isNull);
    },
  );

  test('a factory that fails is named with its error, and an error of what '
      'it started does not end the call', () async {
    final app = await appWith(
      (c) => c
        ..singleton<Clock>((_) => throw StateError('no clock'))
        ..singleton<Listener>((_) {
          unawaited(Future<void>.error(StateError('no broker')));
          return Listener();
        }),
    );
    final failed = await app.buildSingletons();
    expect(failed, hasLength(1));
    expect(failed[const BindingKey(Clock)], isStateError);
  });
}
