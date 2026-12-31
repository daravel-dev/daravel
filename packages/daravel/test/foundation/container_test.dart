import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

class Counter {
  Counter() {
    instances++;
  }

  static int instances = 0;
  int value = 0;
}

class A {
  A(this.b);
  final B b;
}

class B {
  B(this.a);
  final A a;
}

final B _noB = B(_NoA());

class _NoA implements A {
  @override
  B get b => throw UnimplementedError();
}

void main() {
  extraTests();
  setUp(() {
    Counter.instances = 0;
    Container.setRoot(null);
  });

  group('lifetimes', () {
    test('singleton is created once and cached', () {
      final c = Container()..singleton<Counter>((_) => Counter());
      expect(identical(c.make<Counter>(), c.make<Counter>()), isTrue);
      expect(Counter.instances, 1);
      expect(c.resolved<Counter>(), isNotNull);
    });

    test('transient creates a new instance each time', () {
      final c = Container()..bind<Counter>((_) => Counter());
      expect(identical(c.make<Counter>(), c.make<Counter>()), isFalse);
      expect(Counter.instances, 2);
    });

    test('instance returns the registered object', () {
      final counter = Counter();
      final c = Container()..instance<Counter>(counter);
      expect(identical(c.make<Counter>(), counter), isTrue);
      expect(c.bound<Counter>(), isTrue);
    });

    test('named bindings are independent from the default binding', () {
      final c = Container()
        ..singleton<Counter>((_) => Counter(), name: 'a')
        ..singleton<Counter>((_) => Counter(), name: 'b');
      expect(
        identical(c.make<Counter>(name: 'a'), c.make<Counter>(name: 'b')),
        isFalse,
      );
      expect(
        () => c.make<Counter>(),
        throwsA(isA<BindingResolutionException>()),
      );
      expect(c.tryMake<Counter>(), isNull);
    });

    test('scoped bindings cannot be resolved outside a scope', () {
      final c = Container()..scoped<Counter>((_) => Counter());
      expect(() => c.make<Counter>(), throwsA(isA<ScopeRequiredException>()));
    });

    test('tryMake tells of a dependency that is missing, not of T', () {
      final missing = throwsA(
        isA<BindingResolutionException>().having(
          (e) => e.key,
          'key',
          const BindingKey(Counter),
        ),
      );
      final c = Container()
        ..bind<B>((c) {
          c.make<Counter>();
          return B(A(c.make<B>()));
        });
      expect(c.tryMake<A>(), isNull);
      expect(() => c.tryMake<B>(), missing);
      // The same type, asked of another container by the factory of this one.
      final other = Container();
      c.bind<Counter>((_) => other.make<Counter>());
      expect(() => c.tryMake<Counter>(), missing);
    });

    test('circular dependencies are detected', () {
      final c = Container()
        ..singleton<A>((c) => A(c.make<B>()))
        ..singleton<B>((c) => B(c.make<A>()));
      expect(() => c.make<A>(), throwsA(isA<CircularDependencyException>()));
    });

    test('forget removes bindings and instances', () {
      final c = Container()..singleton<Counter>((_) => Counter());
      c.make<Counter>();
      c.forget<Counter>();
      expect(c.bound<Counter>(), isFalse);
    });
  });

  group('scopes', () {
    test('only one that the application names takes the time', () async {
      final c = Container();
      for (final name in ['request', 'command', 'job', 'schedule']) {
        await c.runScoped(name, (scope) {
          // ignore: invalid_use_of_internal_member
          expect(scope.openedAt, isNull, reason: name);
        });
      }
      await c.runScoped('import', (scope) {
        // ignore: invalid_use_of_internal_member
        expect(scope.openedAt, isNotNull);
      });
    });

    test('a loop that throws before its first await is a failed '
        'future', () async {
      // ignore: invalid_use_of_internal_member
      final loop = Scope.loop<void>(() => throw StateError('no queue'));
      await expectLater(loop, throwsStateError);
    });

    test('scoped instances are shared inside a scope and isolated across '
        '200 concurrent scopes', () async {
      final c = Container()..scoped<Counter>((_) => Counter());
      final results = await Future.wait(
        List<Future<bool>>.generate(
          200,
          (i) => c.runScoped<bool>('request', (scope) async {
            final first = c.make<Counter>()..value = i;
            await Future<void>.delayed(Duration(milliseconds: i % 7));
            final second = c.make<Counter>();
            return identical(first, second) &&
                second.value == i &&
                identical(scope.get<Counter>(), first);
          }),
        ),
      );
      expect(results.every((ok) => ok), isTrue);
      expect(Counter.instances, 200);
    });

    test('another container in a scope changes neither what is current there '
        'nor the scope', () async {
      final app = Container();
      final other = Container();
      final seen = <String, (Container, Scope?)>{};
      void look(String where) =>
          seen[where] = (Container.current, app.currentScope);
      other
        ..singleton<A>((c) {
          look('its singleton');
          return A(_noB);
        })
        ..singleton<B>((c) {
          look('its singleton that keeps scoped values');
          return _noB;
        }, keepsScoped: true);
      app.singleton<Counter>((c) {
        look('a singleton');
        other.make<B>();
        return Counter();
      });
      late final Scope scope;
      await app.runScoped('test', (own) async {
        scope = own;
        look('the scope');
        other.make<A>();
        app.make<Counter>();
        other.runBound(() => look('bound'));
        await other.runScoped('test', (inner) {
          expect(Container.current, same(other));
          expect(other.currentScope, same(inner));
          app.runBound(() {
            expect(Container.current, same(app));
            expect(app.currentScope, same(inner));
          });
        });
        look('after them');
      });
      expect(seen, {
        'the scope': (app, scope),
        'its singleton': (app, scope),
        'a singleton': (app, scope),
        'its singleton that keeps scoped values': (app, scope),
        'bound': (other, scope),
        'after them': (app, scope),
      });
    });

    test('a scope finds what it holds, however much that is', () async {
      final container = Container()
        ..scoped<Counter>((c) => Counter(), name: 'made');
      for (final count in [0, 1, 2, 7, 8, 9, 30]) {
        await container.runScoped('test', (scope) {
          final made = container.make<Counter>(name: 'made');
          for (var i = 0; i < count; i++) {
            scope
              ..put<String>('first $i', name: 'n$i')
              ..put<int>(i, name: 'n$i')
              // Takes the place of the one before it.
              ..put<String>('$i', name: 'n$i');
            for (var j = 0; j <= i; j++) {
              expect(scope.get<String>(name: 'n$j'), '$j', reason: '$count');
              expect(scope.get<int>(name: 'n$j'), j, reason: '$count');
            }
            expect(scope.get<String>(name: 'n${i + 1}'), isNull);
            expect(scope.get<double>(name: 'n$i'), isNull);
          }
          expect(scope.get<String>(), isNull);
          expect(container.make<Counter>(name: 'made'), same(made));
        });
      }
    });

    test('dispose callbacks run LIFO after the body completes', () async {
      final c = Container();
      final order = <String>[];
      Scope? captured;
      await c.runScoped<void>('test', (scope) async {
        captured = scope;
        scope.onDispose(() => order.add('first'));
        scope.onDispose(() async {
          await Future<void>.delayed(Duration.zero);
          order.add('second');
        });
      });
      expect(order, <String>['second', 'first']);
      expect(captured!.disposed, isTrue);
    });

    test('errors thrown by the body propagate to the caller', () async {
      final c = Container();
      await expectLater(
        c.runScoped<void>('test', (_) async => throw StateError('boom')),
        throwsStateError,
      );
    });

    group('a scope nobody waits for', () {
      Future<List<String>> run(
        FutureOr<void> Function(Scope scope) body,
      ) async {
        final events = <String>[];
        final c = Container();
        c.startScopedWith(
          {#mine: 'mine'},
          'test',
          (scope) {
            expect(c.currentScope, same(scope));
            expect(Zone.current[#mine], 'mine');
            scope.onDispose(() {
              expect(Zone.current[#mine], 'mine');
              events.add('disposed');
            });
            return body(scope);
          },
          onUncaughtError: (error, _) => events.add('uncaught $error'),
          onFailure: (error, _) =>
              events.add('failed $error, scope ${c.currentScope?.name}'),
        );
        events.add('returned');
        await pumpEventQueue();
        return events;
      }

      test('ends once its body has', () async {
        expect(await run((_) {}), ['returned', 'disposed']);
        expect(await run((_) async {}), ['returned', 'disposed']);
        expect(await run((_) => Future<void>.delayed(Duration.zero)), [
          'returned',
          'disposed',
        ]);
      });

      test('fails outside, once it has ended', () async {
        const failed = ['returned', 'disposed', 'failed boom, scope null'];
        expect(await run((_) => throw 'boom'), failed);
        expect(await run((_) async => throw 'boom'), failed);
      });

      test('tells of stray errors and of a disposer that throws', () async {
        expect(
          await run((scope) {
            unawaited(Future<void>.error('stray'));
            scope.onDispose(() => throw 'disposer');
          }),
          ['returned', 'uncaught stray', 'disposed', startsWith('uncaught ')],
        );
      });
    });

    test('an uncaught async error before completion fails the scope', () async {
      final c = Container();
      await expectLater(
        c.runScoped<int>('test', (_) async {
          unawaited(
            Future<void>.delayed(Duration.zero, () => throw StateError('late')),
          );
          await Future<void>.delayed(const Duration(milliseconds: 10));
          return 42;
        }),
        throwsStateError,
      );
    });

    test(
      'an uncaught async error after completion is reported, not fatal',
      () async {
        final c = Container();
        Object? reported;
        final result = await c.runScoped<int>('test', (_) async {
          unawaited(
            Future<void>.delayed(
              const Duration(milliseconds: 10),
              () => throw StateError('after'),
            ),
          );
          return 7;
        }, onUncaughtError: (error, _) => reported = error);
        expect(result, 7);
        await Future<void>.delayed(const Duration(milliseconds: 40));
        expect(reported, isA<StateError>());
      },
    );

    test(
      'Container.current prefers the zone container, then the root',
      () async {
        expect(() => Container.current, throwsStateError);
        final root = Container();
        Container.setRoot(root);
        expect(identical(Container.current, root), isTrue);

        final other = Container();
        await other.runScoped<void>('x', (_) async {
          expect(identical(Container.current, other), isTrue);
          await Future<void>.delayed(Duration.zero);
          expect(identical(Container.current, other), isTrue);
        });
        expect(identical(Container.current, root), isTrue);
      },
    );
  });
}

abstract interface class Greeter {
  String greet();
}

final class EnglishGreeter implements Greeter {
  @override
  String greet() => 'hello';
}

final class LoudGreeter implements Greeter {
  LoudGreeter(this.inner);
  final Greeter inner;
  @override
  String greet() => inner.greet().toUpperCase();
}

void extraTests() {
  group('extend / alias / tag / resolving / deferred', () {
    test('extend decorates lazily built and already built instances', () {
      final c = Container()..singleton<EnglishGreeter>((_) => EnglishGreeter());
      c.extend<EnglishGreeter>((g, _) => EnglishGreeter());
      final first = c.make<EnglishGreeter>();
      c.alias<Greeter, EnglishGreeter>();
      expect(identical(c.make<Greeter>(), first), isTrue);

      c.singleton<Greeter>((_) => EnglishGreeter(), name: 'loud');
      c.extend<Greeter>((g, _) => LoudGreeter(g), name: 'loud');
      expect(c.make<Greeter>(name: 'loud').greet(), 'HELLO');
    });

    test('alias resolves to the target binding', () {
      final c = Container()
        ..singleton<EnglishGreeter>((_) => EnglishGreeter())
        ..alias<Greeter, EnglishGreeter>();
      expect(c.bound<Greeter>(), isTrue);
      expect(identical(c.make<Greeter>(), c.make<EnglishGreeter>()), isTrue);
    });

    test('tagged resolves every binding under a tag', () {
      final c = Container()
        ..singleton<EnglishGreeter>((_) => EnglishGreeter())
        ..singleton<Greeter>((_) => LoudGreeter(EnglishGreeter()), name: 'loud')
        ..tag<EnglishGreeter>('greeters')
        ..tag<Greeter>('greeters', name: 'loud');
      final greeters = c.tagged('greeters').cast<Greeter>();
      expect(greeters.map((g) => g.greet()), ['hello', 'HELLO']);
      expect(c.tagged('none'), isEmpty);
    });

    test('resolving hooks run for built instances only', () {
      final seen = <String>[];
      final c = Container()
        ..resolving<Greeter>((g, _) => seen.add(g.greet()))
        ..bind<Greeter>((_) => EnglishGreeter())
        ..instance<EnglishGreeter>(EnglishGreeter());
      c.make<Greeter>();
      c.make<EnglishGreeter>();
      expect(seen, ['hello']);
    });

    test('deferred registration runs once on first resolution', () {
      var registrations = 0;
      final c = Container()
        ..deferred([Greeter, EnglishGreeter], (c) {
          registrations++;
          c.singleton<EnglishGreeter>((_) => EnglishGreeter());
          c.alias<Greeter, EnglishGreeter>();
        });
      expect(c.bound<Greeter>(), isTrue);
      expect(c.make<Greeter>().greet(), 'hello');
      c.make<EnglishGreeter>();
      expect(registrations, 1);
    });

    test('a binding or an instance takes the place of an alias', () {
      Container aliased() => Container()
        ..singleton<EnglishGreeter>((_) => EnglishGreeter())
        ..alias<Greeter, EnglishGreeter>();
      final loud = LoudGreeter(EnglishGreeter());
      for (final (name, replace) in <(String, void Function(Container))>[
        ('instance', (c) => c.instance<Greeter>(loud)),
        ('singleton', (c) => c.singleton<Greeter>((_) => loud)),
        ('bind', (c) => c.bind<Greeter>((_) => loud)),
        ('scoped', (c) => c.scoped<Greeter>((_) => loud)),
      ]) {
        final c = aliased();
        replace(c);
        c.runScoped('test', (_) {
          expect(c.make<Greeter>(), same(loud), reason: name);
          expect(c.make<EnglishGreeter>().greet(), 'hello', reason: name);
        });
      }
    });

    test('resolved finds what was made by an alias', () {
      final c = Container()
        ..singleton<EnglishGreeter>((_) => EnglishGreeter())
        ..alias<Greeter, EnglishGreeter>();
      expect(c.resolved<Greeter>(), isNull);
      final made = c.make<Greeter>();
      expect(c.resolved<Greeter>(), same(made));
    });

    test('what a scope was given under an alias is made in it', () async {
      final c = Container()
        ..singleton<EnglishGreeter>((_) => EnglishGreeter())
        ..alias<Greeter, EnglishGreeter>();
      final own = LoudGreeter(EnglishGreeter());
      await c.runScoped('request', (scope) {
        scope.put<Greeter>(own);
        expect(c.make<Greeter>(), same(own));
        expect(c.make<EnglishGreeter>().greet(), 'hello');
      });
      expect(c.make<Greeter>().greet(), 'hello');
    });

    test('what a scoped binding made does not outlast its alias', () async {
      final c = Container()
        ..singleton<EnglishGreeter>((_) => EnglishGreeter())
        ..scoped<Greeter>((c) => LoudGreeter(EnglishGreeter()));
      await c.runScoped('request', (scope) {
        expect(c.make<Greeter>(), isA<LoudGreeter>());
        c.alias<Greeter, EnglishGreeter>();
        expect(c.make<Greeter>(), isA<EnglishGreeter>());
        final own = LoudGreeter(EnglishGreeter());
        scope.put<Greeter>(own);
        expect(c.make<Greeter>(), same(own));
      });
    });
  });
}
