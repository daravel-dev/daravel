import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// How a request ends, whatever watches its time: nothing, a timer of its
/// own (under 2 s), the sweep, and the sweep with a token.
void main() {
  Future<List<String>> ends(
    Duration? timeout,
    CancelOnTimeout cancel, {
    required bool observerFails,
  }) async {
    final seen = <String>[];
    final reported = <String>[];
    final router = Router()
      ..get('/now', (_) => 'now')
      ..get('/later', (_) async {
        await null;
        return 'later';
      })
      ..get('/throws', (_) => throw const HttpException(409, 'now'))
      ..get('/fails', (_) async {
        await null;
        throw const HttpException(409, 'later');
      })
      ..get('/breaks', (_) async {
        await null;
        throw StateError('broken');
      })
      ..post('/body', (request) async => (await request.all()).length)
      ..compile(MiddlewareRegistry());
    final kernel =
        HttpKernel(
            router: router,
            middleware: MiddlewareRegistry(),
            exceptions: ExceptionHandler()
              ..report<Object>((error, _, _) => reported.add('$error')),
            cancelOnTimeout: cancel,
          )
          ..defaultTimeout = timeout
          ..observeRoute = (request, response) {
            seen.add('${request.path} ${response.status}');
            if (observerFails) {
              throw StateError('observer');
            }
          };
    final answers = <String>[];
    for (final request in [
      for (final path in ['/now', '/later', '/throws', '/fails', '/breaks'])
        for (final method in ['GET', 'HEAD'])
          Request.fake(method: method, path: path),
      Request.fake(method: 'POST', path: '/body', json: {'a': 1}),
      Request.fake(method: 'POST', path: '/body', form: {'a': '1', 'b': '2'}),
    ]) {
      final response = await kernel.handle(request);
      answers.add(
        '${request.method} ${request.path} ${response.status} '
        '${await response.bodyText()} ${response.exception}',
      );
    }
    return [...answers, '--', ...seen, '--', ...reported];
  }

  for (final observerFails in [false, true]) {
    test('alike with every time limit'
        '${observerFails ? ', and an observer that throws' : ''}', () async {
      final free = await ends(null, .observe, observerFails: observerFails);
      expect(free, contains(startsWith('GET /later ')));
      expect(
        free.where((line) => line.startsWith('GET /later 200')),
        hasLength(observerFails ? 0 : 1),
      );
      for (final timeout in const [
        Duration(seconds: 1),
        Duration(minutes: 1),
      ]) {
        for (final cancel in CancelOnTimeout.values) {
          expect(
            await ends(timeout, cancel, observerFails: observerFails),
            free,
            reason: '$timeout $cancel',
          );
        }
      }
    });
  }

  test('a late answer is not observed, the timeout has its own', () async {
    final seen = <int>[];
    final hold = Completer<void>();
    final router = Router()
      ..get('/held', (_) async {
        await hold.future;
        return 'late';
      })
      ..compile(MiddlewareRegistry());
    final kernel =
        HttpKernel(
            router: router,
            middleware: MiddlewareRegistry(),
            exceptions: ExceptionHandler(),
          )
          ..defaultTimeout = const Duration(seconds: 2)
          ..observeRoute = (request, response) => seen.add(response.status);
    final response = await kernel.handle(Request.fake(path: '/held'));
    expect(response.status, 503);
    hold.complete();
    await pumpEventQueue();
    expect(seen, isEmpty);
  });
}
