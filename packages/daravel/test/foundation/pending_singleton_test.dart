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

  test('a request gets one future, however often it asks', () async {
    final asked = request(
      c,
      () => identical(c.make<Future<Client>>(), c.make<Future<Client>>()),
    );
    expect(await asked, isTrue);
    connecting.complete(Client());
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
