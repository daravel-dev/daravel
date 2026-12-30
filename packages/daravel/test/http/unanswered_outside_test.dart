import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A store of the maintenance state that answers when the test says so.
final class _Store implements MaintenanceModeDriver {
  _Store(this.reads);

  final List<Future<Map<String, Object?>?> Function()> reads;
  int asked = 0;

  @override
  Future<Map<String, Object?>?> read() =>
      reads[asked < reads.length ? asked++ : reads.length - 1]();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A page of its own that fails while it is made.
final class _BrokenPage extends HttpException {
  _BrokenPage() : super(404, 'Missing');

  int rendered = 0;

  @override
  Response? render(Request request) {
    rendered++;
    throw StateError('layout unavailable');
  }
}

/// What the outside owes and never gives must not keep an answer back.
void main() {
  Future<Never> never() => Completer<Never>().future;

  group('a maintenance store that does not answer', () {
    PreventRequestsDuringMaintenance reading(_Store store) =>
        PreventRequestsDuringMaintenance.using(
          store,
          except: {'/up'},
          checkInterval: Duration.zero,
          readTimeout: const Duration(milliseconds: 20),
        );

    Future<int> ask(PreventRequestsDuringMaintenance layer, String path) async {
      try {
        final response = await layer
            .handle(Request.fake(path: path), (_) async => Response())
            .timeout(const Duration(seconds: 5));
        return response.status;
      } on HttpException catch (e) {
        return e.status;
      }
    }

    test('at the first read: 503, the health route open, and the site is back '
        'with the store', () async {
      final layer = reading(_Store([never, never, () async => null]));

      expect(await ask(layer, '/orders'), 503);
      expect(await ask(layer, '/up'), 200);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      await ask(layer, '/orders');
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(await ask(layer, '/orders'), 200);
    });

    test('later: the state read last stays, and is read again', () async {
      final store = _Store([
        () async => null,
        never,
        () async => const <String, Object?>{},
      ]);
      final layer = reading(store);

      expect(await ask(layer, '/orders'), 200);
      expect(await ask(layer, '/orders'), 200, reason: 'the read hangs');
      await Future<void>.delayed(const Duration(milliseconds: 60));
      await ask(layer, '/orders');
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(await ask(layer, '/orders'), 503, reason: 'down was seen');
    });
  });

  group('a reporter', () {
    Future<Response> answer(ExceptionHandler exceptions, Object error) =>
        exceptions
            .handle(error, StackTrace.current, Request.fake(path: '/x'))
            .timeout(const Duration(seconds: 5));

    test('that never ends keeps the answer back for its time only, and the '
        'next error not at all', () async {
      final heard = <Object>[];
      final exceptions = ExceptionHandler()
        ..reportTimeout = const Duration(milliseconds: 300)
        ..report<Object>((error, stack, request) => never())
        ..report<Object>((error, stack, request) => heard.add(error));
      const gone = ServiceUnavailableHttpException();

      expect((await answer(exceptions, gone)).status, 503);
      final watch = Stopwatch()..start();
      expect((await answer(exceptions, gone)).status, 503);

      expect(watch.elapsedMilliseconds, lessThan(250));
      expect(heard, [gone, gone], reason: 'the other reporter hears of each');
    });

    test('that fails does not take the place of the error', () async {
      final heard = <Object>[];
      final lines = StringBuffer();
      final exceptions = ExceptionHandler()
        ..logger = Logger(out: lines, err: lines)
        ..report<Object>((error, stack, request) => throw StateError('offline'))
        ..report<Object>(
          (error, stack, request) async => throw StateError('offline'),
        )
        ..report<Object>((error, stack, request) => heard.add(error));
      const missing = NotFoundHttpException();

      expect((await answer(exceptions, missing)).status, 404);
      expect(heard, [missing]);
      expect('$lines', contains('reporter'));
      expect('$lines', contains('offline'));
    });
  });

  group('the page of an exception that fails', () {
    test('is made once', () async {
      final error = _BrokenPage();

      final response = await ExceptionHandler().handle(
        error,
        StackTrace.current,
        Request.fake(path: '/missing'),
      );

      expect(response.status, 404);
      expect(error.rendered, 1);
    });
  });
}
