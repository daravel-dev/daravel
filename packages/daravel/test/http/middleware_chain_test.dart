import 'dart:async';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/http/middleware_chain.dart';
import 'package:test/test.dart';

/// What a layer does with a request and with the response.
enum _Way {
  pass,
  answer,
  throwBefore,
  throwAfter;

  static _Way pick(Random random) => switch (random.nextInt(10)) {
    0 => answer,
    1 => throwBefore,
    2 => throwAfter,
    _ => pass,
  };
}

final class _Layer implements Middleware {
  _Layer(this.name, this.way, this.trace, {required this.waits});

  final String name;
  final _Way way;
  final List<String> trace;
  final bool waits;

  @override
  Future<Response> handle(Request request, Next next) async {
    trace.add('$name>');
    if (waits) {
      await Future<void>.value();
    }
    if (way == _Way.throwBefore) {
      throw StateError('$name before');
    }
    if (way == _Way.answer) {
      return Response.text(name);
    }
    final response = await next(request);
    trace.add('<$name ${response.status} ${response.exception}');
    if (way == _Way.throwAfter) {
      throw StateError('$name after');
    }
    return response.withHeader('x-$name', '${response.headers.names.length}');
  }
}

final class _Step implements MiddlewareStep {
  _Step(this.name, this.way, this.trace, {required this.waits});

  final String name;
  final _Way way;
  final List<String> trace;
  final bool waits;

  @override
  Future<Response> handle(Request request, Next next) =>
      runStep(this, request, next);

  @override
  FutureOr<Response?> before(Request request) =>
      waits ? Future<void>.value().then((_) => _before()) : _before();

  Response? _before() {
    trace.add('$name>');
    if (way == _Way.throwBefore) {
      throw StateError('$name before');
    }
    return way == _Way.answer ? Response.text(name) : null;
  }

  @override
  Response after(Request request, Response response) {
    trace.add('<$name ${response.status} ${response.exception}');
    if (way == _Way.throwAfter) {
      throw StateError('$name after');
    }
    return response.withHeader('x-$name', '${response.headers.names.length}');
  }
}

Future<String> _outcome(FutureOr<Response> Function() run) async {
  try {
    final response = await run();
    return '${response.status} ${await response.bodyText()} '
        '${response.headers} ${response.exception}';
  } on Object catch (error) {
    return 'failed: $error';
  }
}

void main() {
  test('a chain does what the pipeline does, in the same order', () async {
    final random = Random(133);
    for (var round = 0; round < 4000; round++) {
      final trace = <String>[];
      final layers = <Middleware>[
        for (var i = 0; i < random.nextInt(6); i++)
          random.nextInt(3) > 0
              ? _Step(
                  's$i',
                  _Way.pick(random),
                  trace,
                  waits: random.nextInt(4) == 0,
                )
              : _Layer(
                  'l$i',
                  _Way.pick(random),
                  trace,
                  waits: random.nextInt(4) == 0,
                ),
      ];
      final coreThrows = random.nextInt(4) == 0;
      final coreWaits = random.nextBool();
      final answerThrows = random.nextInt(8) == 0;
      // A rescue that throws: always, or for one of the errors only.
      final rescueThrows = switch (random.nextInt(4)) {
        0 => '',
        1 => 'before',
        _ => null,
      };
      // And not for what it threw itself: it answers when asked again.
      final rescueThrowsOnce = random.nextBool();
      Object core(Request request) {
        trace.add('core');
        if (coreThrows) {
          throw StateError('core');
        }
        return 'body';
      }

      Response answer(Object? result, Request request) =>
          answerThrows ? throw StateError('answer') : Response.text('$result');
      Future<Response> rescue(
        Object error,
        StackTrace stack,
        Request request,
      ) async {
        trace.add('rescue $error');
        if (rescueThrows != null &&
            '$error'.contains(rescueThrows) &&
            !(rescueThrowsOnce && '$error'.contains('rescue of'))) {
          throw StateError('rescue of ($error)');
        }
        return Response.text('$error', status: 500);
      }

      final request = Request.fake(method: 'GET', path: '/');
      final expected = await _outcome(
        () => MiddlewarePipeline.run(
          layers,
          request,
          (request) async => answer(core(request), request),
          rescue: rescue,
        ),
      );
      final expectedTrace = trace.toList();
      trace.clear();
      final chain = MiddlewareChain(
        layers,
        coreWaits ? (request) async => core(request) : core,
        answer: answer,
        rescue: rescue,
      );
      // Twice: a chain keeps nothing of a request.
      for (var run = 0; run < 2; run++) {
        expect(
          await _outcome(() => chain.run(request)),
          expected,
          reason: 'round $round: $expectedTrace',
        );
        expect(trace, expectedTrace, reason: 'round $round');
        trace.clear();
      }

      // With a finish: one more frame around it, which asks the rescue once
      // more.
      Response finish(Request finished, Response response) {
        trace.add('finish ${response.status} ${response.exception}');
        expect(finished, same(request));
        return response.withHeader('x-finish', '1');
      }

      final expectedEnd = await _outcome(() async {
        Response response;
        try {
          response = await chain.run(request);
        } catch (error, stackTrace) {
          response = await rescue(error, stackTrace, request);
        }
        return finish(request, response);
      });
      final expectedEndTrace = trace.toList();
      trace.clear();
      final finishing = MiddlewareChain(
        layers,
        coreWaits ? (request) async => core(request) : core,
        answer: answer,
        rescue: rescue,
        finish: finish,
      );
      expect(
        await _outcome(() => finishing.run(request)),
        expectedEnd,
        reason: 'round $round: $expectedEndTrace',
      );
      expect(trace, expectedEndTrace, reason: 'round $round');
    }
  });

  test('with nothing to wait for, the response comes at once', () {
    final trace = <String>[];
    final chain = MiddlewareChain(
      [
        _Step('a', _Way.pass, trace, waits: false),
        _Step('b', _Way.pass, trace, waits: false),
      ],
      (request) => 'body',
      answer: (result, request) => Response.text('$result'),
      rescue: (error, stack, request) async => Response(status: 500),
    );
    final response = chain.run(Request.fake(method: 'GET', path: '/'));
    expect(response, isA<Response>());
    expect((response as Response).headers.names, containsAll(['x-a', 'x-b']));
    expect(trace, ['a>', 'b>', '<b 200 null', '<a 200 null']);
  });

  test('a layer may hand on another request', () async {
    final other = Request.fake(method: 'PUT', path: '/other');
    final chain = MiddlewareChain(
      [
        FunctionalMiddleware((request, next) => next(other)),
        const RequestIdMiddleware(),
      ],
      (request) => '${request.method} ${request.path}',
      answer: (result, request) => Response.text('$result ${request.path}'),
      rescue: (error, stack, request) async => Response(status: 500),
    );
    final response = await chain.run(Request.fake(method: 'GET', path: '/'));
    expect(await response.bodyText(), 'PUT /other /other');
    expect(response.headers.first('x-request-id'), other.id);
  });

  test('a step that shares the headers of a response gives none to the next '
      'to change', () async {
    final shared = Response.text('for everyone');
    for (final again in <Response Function(Response)>[
      (response) => response.withStatus(202),
      (response) => response.withBody(const EmptyBody()),
      (response) => response.withException('x'),
    ]) {
      final chain = MiddlewareChain(
        [const RequestIdMiddleware(), _Again(again)],
        (request) => shared,
        answer: (result, request) => result! as Response,
        rescue: (error, stack, request) async => Response(status: 500),
      );
      final request = Request.fake();
      final response = await chain.run(request);
      expect(response.headers.first('x-request-id'), request.id);
      expect(shared.headers.names, ['content-type']);
    }
  });
}

final class _Again implements MiddlewareStep {
  _Again(this.again);

  final Response Function(Response response) again;

  @override
  Future<Response> handle(Request request, Next next) =>
      runStep(this, request, next);

  @override
  Response? before(Request request) => null;

  @override
  Response after(Request request, Response response) => again(response);
}
