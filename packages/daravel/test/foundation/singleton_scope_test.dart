import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/scope_openers.dart';

/// Belongs to one request.
class Visitor {
  Visitor(this.name);
  final String name;
}

/// Lives as long as the isolate.
class Greeter {
  Greeter(this.visitor);
  final Visitor visitor;
}

/// Keeps the container and asks when it is used.
class LazyGreeter {
  LazyGreeter(this._container);
  final Container _container;
  String greet() => _container.make<Visitor>().name;
}

class Helper {
  Helper(this.visitor);
  final Visitor visitor;
}

Matcher _refuses(List<String> names) => throwsA(
  isA<ScopeRequiredException>().having(
    (error) => error.message,
    'message',
    allOf([for (final name in names) contains(name)]),
  ),
);

void main() {
  for (final MapEntry(key: name, value: open) in scopeOpeners.entries) {
    group('$name:', () => _tests(open));
  }
}

void _tests(ScopeOpener open) {
  late Container c;

  setUp(() {
    Container.setRoot(null);
    c = Container()..scoped<Visitor>((c) => Visitor(c.currentScope!.name));
  });

  group('a singleton made for the first time in a request', () {
    test('is refused a scoped binding, by the name of both', () async {
      c.singleton<Greeter>((c) => Greeter(c()));
      await open(c, 'A', (_) {
        expect(() => c.make<Greeter>(), _refuses(['Visitor', 'Greeter']));
      });
    });

    test('is refused one the request has made already', () async {
      c.singleton<Greeter>((c) => Greeter(c()));
      await open(c, 'A', (_) {
        expect(c.make<Visitor>().name, 'A');
        expect(() => c.make<Greeter>(), _refuses(['Visitor', 'Greeter']));
      });
    });

    test('is refused what the request put in its scope', () async {
      c.singleton<Greeter>((c) => Greeter(c.make<Visitor>(name: 'put')));
      await open(c, 'A', (scope) {
        scope.put(Visitor('A'), name: 'put');
        expect(() => c.make<Greeter>(), _refuses(['Visitor', 'Greeter']));
      });
    });

    test('is refused Scope.get and Scope.put', () async {
      c
        ..singleton<Greeter>((c) => Greeter(c.currentScope!.get<Visitor>()!))
        ..singleton<Helper>((c) {
          final visitor = Visitor('x');
          c.currentScope!.put<Visitor>(visitor);
          return Helper(visitor);
        });
      await open(c, 'A', (scope) {
        scope.put(Visitor('A'));
        expect(() => c.make<Greeter>(), _refuses(['Visitor', 'Greeter']));
        expect(() => c.make<Helper>(), _refuses(['Visitor', 'Helper']));
        expect(scope.get<Visitor>()!.name, 'A');
      });
    });

    test('is refused the request, the user and the context of it', () async {
      c
        ..singleton<Greeter>((_) => Greeter(Visitor(Request.current!.path)))
        ..singleton<Helper>(
          (_) => Helper(Visitor(AuthScope.state().toString())),
        )
        ..singleton<List<String>>((_) => [Context.get<String>('tenant')!]);
      await open(c, 'A', (scope) {
        scope.put<Request>(Request.fake(path: '/a'));
        Context.add('tenant', 'a');
        expect(() => c.make<Greeter>(), _refuses(['Request', 'Greeter']));
        expect(() => c.make<Helper>(), _refuses(['AuthState', 'Helper']));
        expect(
          () => c.make<List<String>>(),
          _refuses(['ContextRepository', 'List<String>']),
        );
      });
    });

    test('through a transient, which counts as the singleton', () async {
      c
        ..bind<Helper>((c) => Helper(c()))
        ..singleton<Greeter>((c) => Greeter(c.make<Helper>().visitor));
      await open(c, 'A', (_) {
        expect(c.make<Helper>().visitor.name, 'A');
        expect(
          () => c.make<Greeter>(),
          _refuses(['Visitor', 'Greeter', 'Helper']),
        );
      });
    });

    test('through a decorator, before and after it was made', () async {
      Greeter decorate(Greeter _, Container c) => Greeter(c());
      c
        ..singleton<Greeter>((_) => Greeter(Visitor('nobody')))
        ..extend<Greeter>(decorate);
      await open(c, 'A', (_) {
        expect(() => c.make<Greeter>(), _refuses(['Visitor', 'Greeter']));
      });
      c.singleton<Greeter>((_) => Greeter(Visitor('nobody')), name: 'made');
      final made = c.make<Greeter>(name: 'made');
      await open(c, 'A', (_) {
        expect(
          () => c.extend<Greeter>(decorate, name: 'made'),
          _refuses(['Visitor', 'Greeter']),
        );
        expect(c.make<Greeter>(name: 'made'), same(made));
      });
    });

    test('is not kept, and what comes after it is as before', () async {
      var refuse = true;
      c
        ..singleton<Greeter>(
          (c) => Greeter(refuse ? c.make<Visitor>() : Visitor('nobody')),
        )
        ..scoped<Helper>((c) => Helper(c()));
      await open(c, 'A', (_) {
        expect(() => c.make<Greeter>(), throwsA(isA<ScopeRequiredException>()));
        expect(c.resolved<Greeter>(), isNull);
        expect(c.make<Helper>().visitor.name, 'A');
        refuse = false;
        expect(c.make<Greeter>().visitor.name, 'nobody');
      });
    });
  });

  test(
    'work left behind makes no scoped instance once its scope is over',
    () async {
      var made = 0;
      c.scoped<Helper>((c) {
        made++;
        return Helper(Visitor('late'));
      });
      final gate = Completer<void>();
      final late = Completer<Object>();
      await open(c, 'A', (_) {
        unawaited(
          gate.future.then((_) {
            try {
              late.complete(c.make<Helper>());
            } on Object catch (error) {
              late.complete(error);
            }
          }),
        );
      });
      gate.complete();
      expect(await late.future, isA<StateError>());
      expect(made, 0, reason: 'nothing would dispose of it');
    },
  );

  test('a singleton that keeps the container asks in each request', () async {
    c.singleton<LazyGreeter>(LazyGreeter.new);
    final names = [
      for (final name in ['A', 'B'])
        await open(c, name, (_) => c.make<LazyGreeter>().greet()),
    ];
    expect(names, ['A', 'B']);
  });

  test('a scoped service may use a singleton made in its request', () async {
    c
      ..singleton<LazyGreeter>(LazyGreeter.new)
      ..scoped<Helper>((c) {
        c.make<LazyGreeter>();
        return Helper(c());
      });
    final helper = await open(c, 'A', (_) => c.make<Helper>());
    expect(helper.visitor.name, 'A');
  });

  test('a scope that a factory opens itself is its own', () async {
    String? seen;
    c.singleton<Greeter>((c) {
      c.runScoped('own', (_) {
        seen = c.make<Visitor>().name;
      });
      return Greeter(Visitor('nobody'));
    });
    await open(c, 'A', (_) => c.make<Greeter>());
    expect(seen, 'own');
  });

  test('the logger, the locale and queries work while one is made', () async {
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    app.container.singleton<Greeter>((c) {
      Log.withContext({'step': 'greeter'});
      Log.info('made');
      DB.totalQueryDuration;
      return Greeter(Visitor(currentLocale()));
    });
    await open(app.container, 'A', (_) {
      Context.add('tenant', 'a');
      expect(app.container.make<Greeter>().visitor.name, 'en');
      expect(
        app.container.make<Logger>().scopeContext,
        containsPair('step', 'greeter'),
      );
    });
  });

  test('a locale the request chose is not given to a singleton', () async {
    c.singleton<Greeter>((_) => Greeter(Visitor(currentLocale())));
    await open(c, 'A', (_) {
      setCurrentLocale('id');
      expect(() => c.make<Greeter>(), _refuses(['ActiveLocale', 'Greeter']));
    });
  });

  test('a binding may say that it keeps what the first scope has', () async {
    c
      ..singleton<Helper>((c) => Helper(c()), keepsScoped: true)
      ..singleton<Greeter>((c) => Greeter(c()));
    await open(c, 'A', (_) {
      expect(c.make<Helper>().visitor.name, 'A');
      expect(() => c.make<Greeter>(), throwsA(isA<ScopeRequiredException>()));
    });
    await open(c, 'B', (_) {
      expect(c.make<Helper>().visitor.name, 'A');
    });
    // Another singleton made for it is under the rule itself.
    final other = Container()
      ..scoped<Visitor>((_) => Visitor('A'))
      ..singleton<Greeter>((c) => Greeter(c()))
      ..singleton<Helper>(
        (c) => Helper(c.make<Greeter>().visitor),
        keepsScoped: true,
      );
    await open(other, 'A', (_) {
      expect(() => other.make<Helper>(), _refuses(['Visitor', 'Greeter']));
    });
  });
}
