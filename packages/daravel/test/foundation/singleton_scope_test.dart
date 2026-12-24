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

/// Needs nothing.
class Clock {
  const Clock();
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

    test('is refused Scope.onDispose, which would end it with the first '
        'request', () async {
      final closed = <String>[];
      void closes(Container c, String what) =>
          c.currentScope!.onDispose(() => closed.add(what));
      c
        ..bind<Helper>((c) {
          closes(c, 'transient');
          return Helper(Visitor('nobody'));
        })
        ..singleton<LazyGreeter>((c) {
          c.make<Helper>();
          return LazyGreeter(c);
        })
        ..singleton<Greeter>((c) {
          closes(c, 'singleton');
          return Greeter(Visitor('nobody'));
        });
      await open(c, 'A', (_) {
        expect(() => c.make<Greeter>(), _refuses(['Greeter', 'Scope']));
        expect(
          () => c.make<LazyGreeter>(),
          _refuses(['LazyGreeter -> Helper -> Scope']),
        );
        c.make<Helper>();
      });
      expect(closed, ['transient'], reason: 'the one of the request itself');
    });

    test('may use Scope.onDispose of a scope it opens, and with '
        'keepsScoped', () async {
      final closed = <String>[];
      c
        ..singleton<Future<Greeter>>(
          (c) => c.runScoped('own', (scope) {
            scope.onDispose(() => closed.add('own'));
            return Greeter(Visitor('nobody'));
          }),
        )
        ..singleton<Helper>((c) {
          c.currentScope!.onDispose(() => closed.add('kept'));
          return Helper(Visitor('nobody'));
        }, keepsScoped: true);
      await open(c, 'A', (_) async {
        await c.make<Future<Greeter>>();
        expect(closed, ['own']);
        c.make<Helper>();
      });
      expect(closed, ['own', 'kept']);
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

  group('what a factory goes on with after it has returned', () {
    final late = throwsA(
      isA<ScopeRequiredException>().having(
        (error) => '${error.path}',
        'path',
        '[Future<Greeter>, Visitor]',
      ),
    );

    test('has no scope: an async factory after its first await', () async {
      c.singleton<Future<Greeter>>((c) async {
        await Future<void>.delayed(Duration.zero);
        return Greeter(c.make<Visitor>());
      });
      for (final name in ['A', 'B']) {
        await open(c, name, (_) async {
          c.make<Visitor>();
          await expectLater(c.make<Future<Greeter>>(), late);
        });
      }
    });

    test('is made again for the next when its future fails, and kept when '
        'it does not', () async {
      var tries = 0;
      c.singleton<Future<Greeter>>((_) async {
        await Future<void>.delayed(Duration.zero);
        if (tries++ == 0) {
          throw const FormatException('not yet');
        }
        return Greeter(Visitor('nobody'));
      });
      final seen = <Object>[];
      for (final name in ['A', 'B', 'C']) {
        await open(c, name, (_) async {
          try {
            seen.add(
              await c.make<Future<Greeter>>().timeout(
                const Duration(seconds: 5),
              ),
            );
          } on Object catch (error) {
            seen.add(error);
          }
        });
      }
      expect(seen, [isFormatException, isA<Greeter>(), same(seen[1])]);
      expect(tries, 2);
    });

    test('nor its first part, whose refusal names both', () async {
      c.singleton<Future<Greeter>>((c) async => Greeter(c.make<Visitor>()));
      await open(c, 'A', (_) async {
        await expectLater(
          c.make<Future<Greeter>>(),
          _refuses(['Visitor', 'Greeter']),
        );
      });
    });

    final starts = <String, void Function(void Function() work)>{
      'a timer': (work) => Timer(Duration.zero, work),
      'a microtask': scheduleMicrotask,
      'a future': (work) => unawaited(Future(work)),
      'a stream': (work) =>
          Stream.fromFuture(Future.value(1)).listen((_) => work()),
    };
    // What builds a singleton, or is part of it.
    final makes = <String, void Function(Container c, void Function() start)>{
      'a factory': (c, start) => c.singleton<Helper>((_) {
        start();
        return Helper(Visitor('nobody'));
      }),
      'a decorator': (c, start) => c
        ..singleton<Helper>((_) => Helper(Visitor('nobody')))
        ..extend<Helper>((helper, _) {
          start();
          return helper;
        }),
      'a hook': (c, start) => c
        ..singleton<Helper>((_) => Helper(Visitor('nobody')))
        ..resolving<Helper>((_, _) => start()),
      'a transient of the factory': (c, start) => c
        ..bind<Visitor>((_) {
          start();
          return Visitor('nobody');
        }, name: 'part')
        ..singleton<Helper>((c) => Helper(c.make<Visitor>(name: 'part'))),
      'a deferred registration': (c, start) => c.deferred([Helper], (c) {
        start();
        c.singleton<Helper>((_) => Helper(Visitor('nobody')));
      }),
    };
    for (final MapEntry(key: what, value: make) in makes.entries) {
      for (final MapEntry(key: how, value: start) in starts.entries) {
        test('$how that $what starts', () async {
          final seen = Completer<List<Object?>>();
          make(
            c,
            () => start(() {
              Object? made;
              try {
                made = c.make<Visitor>();
              } on Object catch (error) {
                made = error;
              }
              seen.complete([
                Container.current,
                c.currentScope,
                Request.current,
                made,
              ]);
            }),
          );
          await open(c, 'A', (scope) async {
            scope.put<Request>(Request.fake(path: '/a'));
            c
              ..make<Visitor>()
              ..make<Helper>();
            // The request goes on, with its own scope.
            expect(await seen.future, [
              same(c),
              isNull,
              isNull,
              isA<ScopeRequiredException>(),
            ]);
            expect(c.make<Visitor>().name, 'A');
          });
        });
      }
    }

    test('has the rest of the zone it was asked for in, and its error comes '
        'to who asked', () async {
      final key = Object();
      c.singleton<Future<Greeter>>((_) async {
        await Future<void>.delayed(Duration.zero);
        throw FormatException('${Zone.current[key]}');
      });
      await open(
        c,
        'A',
        (_) => runZoned(
          () => expectLater(
            c.make<Future<Greeter>>().timeout(const Duration(seconds: 5)),
            throwsFormatException,
          ),
          zoneValues: {key: 'around'},
        ),
      );
    });

    test('is not cancelled with the request that asked first', () async {
      final gate = Completer<void>();
      c.singleton<Future<Greeter>>((_) async {
        await gate.future;
        CancellationToken.current?.throwIfCancelled();
        return Greeter(Visitor('nobody'));
      });
      final token = CancellationToken();
      late final Future<Greeter> made;
      await open(c, 'A', (_) {
        token.run(() => made = c.make<Future<Greeter>>());
      });
      token.cancel('too late');
      gate.complete();
      expect((await made).visitor.name, 'nobody');
    });

    test('is not cancelled with work that has no scope either', () async {
      c.singleton<Future<Greeter>>((_) async {
        await Future<void>.delayed(Duration.zero);
        CancellationToken.current?.throwIfCancelled();
        return Greeter(Visitor('nobody'));
      });
      final token = CancellationToken();
      final made = token.run(() => c.make<Future<Greeter>>());
      token.cancel('timeout');
      expect(await made, isA<Greeter>());
    });

    test('may open a scope of its own', () async {
      final seen = Completer<String>();
      c.singleton<Helper>((c) {
        Timer.run(
          () => c.runScoped('own', (_) {
            seen.complete(c.make<Visitor>().name);
          }),
        );
        return Helper(Visitor('nobody'));
      });
      await open(c, 'A', (_) async {
        c.make<Helper>();
        expect(await seen.future, 'own');
      });
    });

    test('names the singleton that asks, not the one it was left by', () async {
      final seen = Completer<Object>();
      c
        ..singleton<Helper>((c) => Helper(c.make<Visitor>()))
        ..singleton<LazyGreeter>((c) {
          Timer(Duration.zero, () {
            try {
              c.make<Helper>();
            } on Object catch (error) {
              seen.complete(error);
            }
          });
          return LazyGreeter(c);
        });
      await open(c, 'A', (_) async {
        c.make<LazyGreeter>();
        expect(
          await seen.future,
          isA<ScopeRequiredException>().having(
            (error) => '${error.path}',
            'path',
            '[Helper, Visitor]',
          ),
        );
      });
    });

    test('names the one that asks when that is made after an await', () async {
      Future<List<String>> pathOf<T extends Object>() async {
        final paths = <String>[];
        await open(c, 'A', (_) async {
          try {
            await (c.make<Future<T>>() as Future<Object?>);
          } on ScopeRequiredException catch (error) {
            paths.addAll(['${error.singleton}', '${error.path}']);
          }
        });
        return paths;
      }

      c
        ..singleton<Helper>((c) => Helper(c.make()), keepsScoped: true)
        ..singleton<Future<LazyGreeter>>((c) async {
          await Future<void>.value();
          c.make<Helper>();
          return LazyGreeter(c);
        })
        ..singleton<Future<Greeter>>((c) async {
          await Future<void>.value();
          return Greeter(c.make());
        })
        ..singleton<Future<Clock>>((c) async {
          await Future<void>.value();
          await c.make<Future<Greeter>>();
          return const Clock();
        });
      expect(await pathOf<LazyGreeter>(), [
        'Future<LazyGreeter>',
        '[Future<LazyGreeter>, Helper, Visitor]',
      ]);
      expect(await pathOf<Clock>(), [
        'Future<Greeter>',
        '[Future<Greeter>, Visitor]',
      ]);
    });

    test('writes nothing for the whole isolate, and may read', () async {
      final writes = <String, void Function()>{
        'Context': () => Context.add('who', 'A'),
        'Context.addHidden': () => Context.addHidden('who', 'A'),
        'Log.withContext': () => Log.withContext({'who': 'A'}),
        'setCurrentLocale': () => setCurrentLocale('xx'),
      };
      final locale = currentLocale;
      c.instance<Logger>(Logger());
      final refused = <String>[];
      c.singleton<Future<Greeter>>((_) async {
        await Future<void>.delayed(Duration.zero);
        for (final MapEntry(:key, :value) in writes.entries) {
          try {
            value();
          } on StateError catch (error) {
            expect(error.message, contains('Future<Greeter>'));
            refused.add(key);
          }
        }
        expect(Context.get<String>('who'), isNull);
        expect(currentLocale, locale);
        return Greeter(Visitor('nobody'));
      });
      await open(c, 'A', (_) => c.make<Future<Greeter>>());
      expect(refused, writes.keys);
      expect(Context.has('who'), isFalse);
      expect(currentLocale, locale);
    });

    test('is made again when a decorated future fails', () async {
      var tries = 0;
      c.singleton<Future<Greeter>>((_) async => Greeter(Visitor('nobody')));
      final seen = <Object>[];
      for (final name in ['A', 'B']) {
        await open(c, name, (_) async {
          if (name == 'A') {
            await c.make<Future<Greeter>>();
            c.extend<Future<Greeter>>((made, _) async {
              final greeter = await made;
              return tries++ == 0 ? throw const FormatException('no') : greeter;
            });
          }
          try {
            seen.add(
              await c.make<Future<Greeter>>().timeout(
                const Duration(seconds: 5),
              ),
            );
          } on Object catch (error) {
            seen.add(error);
          }
        });
      }
      expect(seen, [isFormatException, isA<Greeter>()]);
    });

    test('an instance that is a future is not made again: extend keeps it, '
        'and its error is heard', () async {
      final heard = <Object>[];
      await runZonedGuarded(() async {
        c
          ..instance<Future<Greeter>>(Future.error(const FormatException('no')))
          ..extend<Future<Greeter>>((made, _) => made.then((it) => it));
        await Future<void>.delayed(Duration.zero);
      }, (error, _) => heard.add(error));
      expect(c.bound<Future<Greeter>>(), isTrue);
      expect(heard, [isFormatException]);
    });

    test('keepsScoped keeps the zones a factory opened around it', () async {
      final caught = Completer<Object>();
      c
        ..singleton<Helper>((c) {
          scheduleMicrotask(() => throw const FormatException('late'));
          return Helper(c.make<Visitor>());
        }, keepsScoped: true)
        ..singleton<LazyGreeter>((c) {
          runZonedGuarded(
            () => c.make<Helper>(),
            (error, _) => caught.complete(error),
          );
          return LazyGreeter(c);
        });
      await open(c, 'A', (_) async {
        c.make<LazyGreeter>();
        expect(c.make<Helper>().visitor.name, 'A');
        expect(
          await caught.future.timeout(const Duration(seconds: 5)),
          isFormatException,
        );
      });
    });

    test('keeps the scope with keepsScoped, also below a singleton '
        'without it', () async {
      Future<Helper> later(Container c) async {
        await Future<void>.delayed(Duration.zero);
        return Helper(c.make<Visitor>());
      }

      c
        ..singleton<Future<Helper>>(later, keepsScoped: true)
        ..singleton<Helper>((c) => Helper(c()), keepsScoped: true)
        ..singleton<LazyGreeter>((c) {
          c
            ..make<Helper>()
            ..make<Future<Helper>>();
          return LazyGreeter(c);
        });
      await open(c, 'A', (_) async {
        c.make<LazyGreeter>();
        expect(c.make<Helper>().visitor.name, 'A');
        expect((await c.make<Future<Helper>>()).visitor.name, 'A');
      });
    });
  });

  group('a deferred registration', () {
    test('is refused what belongs to the request, in every one', () async {
      c.deferred([Greeter, Helper], (c) {
        final visitor = c.make<Visitor>();
        c.instance<Greeter>(Greeter(visitor));
      });
      for (final name in ['A', 'B']) {
        await open(c, name, (_) {
          expect(() => c.make<Greeter>(), _refuses(['Visitor', 'Greeter']));
          expect(() => c.make<Helper>(), _refuses(['Visitor', 'Greeter']));
        });
      }
    });

    test('may register what each request makes for itself', () async {
      c.deferred([Helper], (c) => c.scoped<Helper>((c) => Helper(c())));
      final names = [
        for (final name in ['A', 'B'])
          await open(c, name, (_) => c.make<Helper>().visitor.name),
      ];
      expect(names, ['A', 'B']);
    });

    test('that fails runs once, and each that asks gets its error', () async {
      var tries = 0;
      c.deferred([Greeter, Helper], (c) {
        tries++;
        c.extend<LazyGreeter>((made, _) => made);
        throw const FormatException('not here');
      });
      for (final name in ['A', 'B']) {
        await open(c, name, (_) {
          expect(() => c.make<Greeter>(), throwsFormatException);
          expect(() => c.make<Helper>(), throwsFormatException);
          expect(c.bound<Greeter>(), isTrue);
        });
      }
      expect(tries, 1, reason: 'what it registered before stays');
      c.instance<Greeter>(Greeter(Visitor('nobody')));
      expect(c.make<Greeter>().visitor.name, 'nobody');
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
