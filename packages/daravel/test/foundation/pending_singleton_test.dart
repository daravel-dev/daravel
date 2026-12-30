import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

class Client {}

final class FastClient extends Client {}

/// A service that can be awaited, and is no plain future.
final class Warmup implements Future<Client> {
  Warmup(this._ready);
  final Future<Client> _ready;
  final String name = 'warmup';

  @override
  Future<R> then<R>(
    FutureOr<R> Function(Client value) onValue, {
    Function? onError,
  }) => _ready.then<R>(onValue, onError: onError);

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A connection under way. It succeeds or fails in the zone of who waits for
/// it: a completer that failed in the zone of the test would tell nobody.
final class Connecting {
  final Completer<void> _ended = Completer<void>();
  Client? _client;
  Object? _error;
  StackTrace? _trace;

  void complete(Client client) {
    _client = client;
    _ended.complete();
  }

  void completeError(Object error, [StackTrace? trace]) {
    _error = error;
    _trace = trace;
    _ended.complete();
  }

  Future<Client> get future async {
    await _ended.future;
    if (_error case final error?) {
      Error.throwWithStackTrace(error, _trace ?? StackTrace.current);
    }
    return _client!;
  }
}

/// Long enough for whatever is to happen at once, on a busy machine too.
const Duration ceiling = Duration(seconds: 5);

/// What [ask] gives in a request of its own.
Future<Object?> request(Container c, FutureOr<Object?> Function() ask) =>
    c.runScoped<Object?>('request', (_) async {
      try {
        return await Future<Object?>.sync(ask).timeout(ceiling);
      } on TimeoutException {
        return 'waits for ever';
      } on Object catch (error) {
        return error;
      }
    });

/// A singleton that is a `Future`, asked for by several requests while it is
/// not there yet. Each request has an error zone of its own.
void main() {
  late Container c;
  late Connecting connecting;
  late int built;

  setUp(() {
    c = Container();
    built = 0;
    connecting = Connecting();
    c.singleton<Future<Client>>((_) async {
      built++;
      return connecting.future;
    });
  });

  test('one that fails gives its error to every request that waits', () async {
    final waiting = [
      for (var i = 0; i < 20; i++) request(c, () => c.make<Future<Client>>()),
    ];
    connecting.completeError(const FormatException('database is down'));

    expect(await Future.wait(waiting), everyElement(isFormatException));
    expect(built, 1);
  });

  test('with the trace of what failed', () async {
    final trace = StackTrace.fromString('where it broke');
    final traces = [
      for (var i = 0; i < 3; i++)
        c.runScoped<Object?>('request', (_) async {
          try {
            return await c.make<Future<Client>>().timeout(ceiling);
          } on Object catch (_, stackTrace) {
            return '$stackTrace';
          }
        }),
    ];
    connecting.completeError(const FormatException('no'), trace);
    expect(await Future.wait(traces), everyElement(contains('where it broke')));
  });

  test('the next that asks after a failure builds it again', () async {
    final waiting = [
      for (var i = 0; i < 3; i++) request(c, () => c.make<Future<Client>>()),
    ];
    connecting.completeError(const FormatException('no'));
    await Future.wait(waiting);
    connecting = Connecting()..complete(Client());

    expect(await request(c, () => c.make<Future<Client>>()), isA<Client>());
    expect(built, 2);
  });

  test('one that asks as it is told of the failure builds it again', () async {
    final again = [
      for (var i = 0; i < 3; i++)
        request(c, () async {
          try {
            return await c.make<Future<Client>>().timeout(ceiling);
          } on FormatException {
            return c.make<Future<Client>>();
          }
        }),
    ];
    final broken = connecting;
    connecting = Connecting()..complete(Client());
    broken.completeError(const FormatException('no'));

    final clients = await Future.wait(again);
    expect(clients, everyElement(isA<Client>()));
    expect(clients.toSet(), hasLength(1));
    expect(built, 2);
  });

  test('one that succeeds is one value for all, and one future', () async {
    final waiting = [
      for (var i = 0; i < 3; i++) request(c, () => c.make<Future<Client>>()),
    ];
    final client = FastClient();
    connecting.complete(client);
    expect(await Future.wait(waiting), everyElement(same(client)));

    late final Future<Client> first;
    late final Future<Client> second;
    await request(c, () => first = c.make());
    await request(c, () => second = c.make());
    expect(second, same(first));
    expect(built, 1);
  });

  test('each request gets one future, however often it asks', () async {
    for (var i = 0; i < 3; i++) {
      final asked = request(c, () async {
        final made = c.make<Future<Client>>();
        await Future<void>.value();
        return identical(c.make<Future<Client>>(), made) &&
            identical(c.resolved<Future<Client>>(), made);
      });
      expect(await asked, isTrue, reason: 'request $i');
    }
    connecting.complete(Client());
  });

  /// [ask] outside of any request.
  Future<Object?> outside(Future<Object?> Function() ask) async {
    try {
      return await ask().timeout(ceiling);
    } on TimeoutException {
      return 'waits for ever';
    } on Object catch (error) {
      return error;
    }
  }

  test('a future made outside of the request that asks first gives its error '
      'to who asks there, and by that to the other requests', () async {
    final told = Completer<List<Object?>>();
    // In a zone of its own: it hears of each that was given the future itself
    // and could not be told.
    // ignore: unawaited_futures
    runZonedGuarded(() async {
      final ready = Completer<Client>();
      c.singleton<Future<Client>>((_) {
        built++;
        return built == 1 ? ready.future : Future.value(Client());
      });
      unawaited(
        c.runScoped<Object?>('request', (_) => c.make<Future<Client>>()),
      );
      final second = request(c, () => c.make<Future<Client>>());
      final here = outside(() => c.make<Future<Client>>());
      ready.completeError(const FormatException('no'));
      told.complete([
        await here,
        await second,
        await request(c, () => c.make<Future<Client>>()),
      ]);
    }, (_, _) {});
    expect(await told.future, [
      isFormatException,
      isFormatException,
      isA<Client>(),
    ]);
  });

  test('one that a request makes gives its error outside of it too', () async {
    final first = c.runScoped<Object?>('request', (_) async {
      try {
        return await c.make<Future<Client>>();
      } on Object catch (error) {
        return error;
      }
    }, onUncaughtError: (_, _) {});
    final here = outside(() => c.make<Future<Client>>());
    connecting.completeError(const FormatException('no'));
    expect(await first, isFormatException);
    expect(await here, isFormatException);
  });

  for (final (name, change, then) in [
    (
      'instance',
      (Container c, Client other) =>
          c.instance<Future<Client>>(Future.value(other)),
      true,
    ),
    (
      'singleton',
      (Container c, Client other) =>
          c.singleton<Future<Client>>((_) async => other),
      true,
    ),
    (
      'forget',
      (Container c, Client other) => c.forget<Future<Client>>(),
      false,
    ),
  ]) {
    test('a factory that calls $name for its own key has the last word, and '
        'the error of its future is not reported', () async {
      final other = FastClient();
      c.singleton<Future<Client>>((c) {
        change(c, other);
        return connecting.future;
      });
      final stray = <Object>[];
      await c.runScoped<void>('request', (_) async {
        unawaited(c.make<Future<Client>>());
        connecting.completeError(const FormatException('no'));
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }, onUncaughtError: (error, _) => stray.add(error));
      expect(stray, isEmpty);
      expect(c.bound<Future<Client>>(), then);
      if (then) {
        expect(await request(c, () => c.make<Future<Client>>()), same(other));
      }
    });
  }

  test('extend to a value while the future is on its way keeps it', () async {
    c.singleton<Object>((_) => connecting.future);
    unawaited(request(c, () => c.make<Object>()));
    c.extend<Object>((_, _) => 'decorated');
    connecting.complete(Client());
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(c.make<Object>(), 'decorated');
  });

  test('who asks in passing has no error to answer for', () async {
    final stray = <Object>[];
    Future<void> ask() => c.runScoped<void>('request', (_) async {
      // Warms it up, and awaits nothing.
      unawaited(c.make<Future<Client>>());
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }, onUncaughtError: (error, _) => stray.add(error));

    final asked = [ask(), ask(), ask()];
    connecting.completeError(const FormatException('no'));
    await Future.wait(asked);
    expect(stray, isEmpty);
  });

  test('resolved and bound know it while it is on its way', () async {
    unawaited(request(c, () => c.make<Future<Client>>()));
    expect(c.bound<Future<Client>>(), isTrue);
    final seen = request(c, () => c.resolved<Future<Client>>()!);
    connecting.completeError(const FormatException('no'));
    expect(await seen, isFormatException);
    expect(c.resolved<Future<Client>>(), isNull);
  });

  test('extend while it is on its way decorates it', () async {
    final first = request(c, () => c.make<Future<Client>>());
    final decorated = request(c, () {
      c.extend<Future<Client>>((made, _) async {
        await made;
        return FastClient();
      });
      return c.make<Future<Client>>();
    });
    final after = request(c, () => c.make<Future<Client>>());
    connecting.complete(Client());
    expect(await first, isNot(isA<FastClient>()));
    expect(await decorated, isA<FastClient>());
    expect(await after, isA<FastClient>());
  });

  test('extend holds for the next one when the one on its way fails', () async {
    final first = request(c, () => c.make<Future<Client>>());
    c.extend<Future<Client>>((made, _) async {
      await made;
      return FastClient();
    });
    connecting.completeError(StateError('refused'));
    expect(await first, isA<StateError>());
    await pumpEventQueue();
    connecting = Connecting()..complete(Client());
    expect(await request(c, () => c.make<Future<Client>>()), isA<FastClient>());
    expect(built, 2);
  });

  test('extend holds for the next one when its own future fails', () async {
    connecting.complete(Client());
    await request(c, () => c.make<Future<Client>>());
    var tries = 0;
    c.extend<Future<Client>>((made, _) async {
      await made;
      return ++tries == 1 ? throw StateError('refused') : FastClient();
    });
    expect(await request(c, () => c.make<Future<Client>>()), isA<StateError>());
    await pumpEventQueue();
    expect(await request(c, () => c.make<Future<Client>>()), isA<FastClient>());
    expect(tries, 2);
  });

  test('what decorated one that was made does not decorate the next '
      'registration', () async {
    connecting.complete(Client());
    await request(c, () => c.make<Future<Client>>());
    c.extend<Future<Client>>((made, _) async {
      await made;
      return FastClient();
    });
    expect(await request(c, () => c.make<Future<Client>>()), isA<FastClient>());
    final other = Client();
    c.singleton<Future<Client>>((_) async => other);
    expect(await request(c, () => c.make<Future<Client>>()), same(other));
    // One that was there before anything was made stays, as in Laravel.
    final early = Container()
      ..singleton<Future<Client>>((_) async => Client())
      ..extend<Future<Client>>((made, _) async => FastClient())
      ..singleton<Future<Client>>((_) async => other);
    expect(await early.make<Future<Client>>(), isA<FastClient>());
  });

  for (final fails in [false, true]) {
    test('one replaced on its way stays replaced when it '
        '${fails ? 'fails' : 'succeeds'}', () async {
      final waits = request(c, () => c.make<Future<Client>>());
      final other = FastClient();
      c.instance<Future<Client>>(Future.value(other));
      fails
          ? connecting.completeError(const FormatException('no'))
          : connecting.complete(Client());
      expect(await waits, fails ? isFormatException : isA<Client>());
      expect(await request(c, () => c.make<Future<Client>>()), same(other));

      connecting = Connecting();
      c.singleton<Future<Client>>((_) async => connecting.future);
      final old = request(c, () => c.make<Future<Client>>());
      c.forget<Future<Client>>();
      fails
          ? connecting.completeError(const FormatException('no'))
          : connecting.complete(Client());
      await old;
      expect(c.bound<Future<Client>>(), isFalse);
      expect(c.resolved<Future<Client>>(), isNull);
    });
  }

  test('by an alias, and as a future of the type it was made with', () async {
    c
      ..singleton<Future<FastClient>>((_) async {
        await connecting.future;
        return FastClient();
      })
      ..alias<Future<Object>, Future<FastClient>>();
    final waiting = [
      for (var i = 0; i < 3; i++)
        request(c, () {
          final made = c.make<Future<Object>>();
          expect(made, isA<Future<FastClient>>());
          return made;
        }),
    ];
    connecting.completeError(const FormatException('no'));
    expect(await Future.wait(waiting), everyElement(isFormatException));
  });

  test(
    'a service that is a future of its own kind is given as it is',
    () async {
      c
        ..singleton<Warmup>((_) => Warmup(connecting.future))
        ..singleton<Object>((c) => Warmup(connecting.future));
      unawaited(request(c, () => c.make<Warmup>()));
      unawaited(request(c, () => c.make<Object>()));
      final names = request(
        c,
        () => [c.make<Warmup>().name, (c.make<Object>() as Warmup).name],
      );
      expect(await names, ['warmup', 'warmup']);
      connecting.complete(Client());
    },
  );

  test('one that is built from another gives its error on', () async {
    c.singleton<Future<String>>(
      (c) async => 'on ${await c.make<Future<Client>>()}',
    );
    final waiting = [
      request(c, () => c.make<Future<Client>>()),
      for (var i = 0; i < 3; i++) request(c, () => c.make<Future<String>>()),
    ];
    connecting.completeError(const FormatException('no'));
    expect(await Future.wait(waiting), everyElement(isFormatException));
  });

  for (final keepsScoped in [false, true]) {
    test('the first request that is given up does not end it for the others'
        '${keepsScoped ? ', with keepsScoped' : ''}', () async {
      c.singleton<Future<Client>>((_) async {
        await connecting.future;
        CancellationToken.current?.throwIfCancelled();
        return Client();
      }, keepsScoped: keepsScoped);
      final token = CancellationToken();
      final first = token.run(() => request(c, () => c.make<Future<Client>>()));
      final second = request(c, () => c.make<Future<Client>>());
      token.cancel('timed out');
      connecting.complete(Client());
      expect(await second, isA<Client>());
      expect(await first, isA<Client>());
    });
  }

  test('keepsScoped still has the scope, also after an await', () async {
    c
      ..scoped<StringBuffer>((_) => StringBuffer('of the first'))
      ..singleton<Future<String>>((c) async {
        await connecting.future;
        return '${c.make<StringBuffer>()}';
      }, keepsScoped: true);
    final token = CancellationToken();
    final made = token.run(() => request(c, () => c.make<Future<String>>()));
    connecting.complete(Client());
    expect(await made, 'of the first');
  });
}
