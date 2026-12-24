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

/// A future that is none of Dart's own.
final class _Own<T> implements Future<T> {
  _Own(T Function() get) : _future = Future<T>.microtask(get);

  final Future<T> _future;

  @override
  Future<R> then<R>(
    FutureOr<R> Function(T value) onValue, {
    Function? onError,
  }) => _future.then<R>(onValue, onError: onError);

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// How a value comes: as it is, as a future, or as an [_Own].
enum _Coming {
  now,
  later,
  own;

  FutureOr<T> call<T>(T Function() get) => switch (this) {
    now => get(),
    later => Future<T>(get),
    own => _Own<T>(get),
  };
}

/// Who waits for a chain that was started.
final class _Late extends LateAnswer {
  final Completer<Response> _told = Completer<Response>();
  bool _isStarted = false;

  FutureOr<Response> of(MiddlewareChain chain, Request request) {
    final response = chain.start(request, this);
    expect(_told.isCompleted, isFalse, reason: 'told before start came back');
    _isStarted = true;
    return response ?? _told.future;
  }

  // A second call of either fails the completer.
  @override
  void answered(Response response) {
    expect(_isStarted, isTrue);
    _told.complete(response);
  }

  @override
  void failed(Object error, StackTrace stackTrace) {
    expect(_isStarted, isTrue);
    _told.completeError(error, stackTrace);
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

  test('whatever the core and its answer are waited for, what was started is '
      'told once, of the same', () async {
    final random = Random(134);
    for (var round = 0; round < 3000; round++) {
      final trace = <String>[];
      final steps = <Middleware>[
        for (var i = 0; i < random.nextInt(3); i++)
          _Step('s$i', _Way.pick(random), trace, waits: random.nextInt(6) == 0),
      ];
      final coreThrows = random.nextInt(4) == 0;
      final answerThrows = random.nextInt(4) == 0;
      final rescueThrows = random.nextInt(4) == 0;
      final hasFinish = random.nextBool();
      final finishThrows = random.nextInt(4) == 0;
      final request = Request.fake(method: 'GET', path: '/');
      MiddlewareChain chain(_Coming core, _Coming answer) => MiddlewareChain(
        steps,
        (request) => core<Object?>(() {
          trace.add('core');
          return coreThrows ? throw StateError('core') : 'body';
        }),
        answer: (result, request) => answer(() {
          trace.add('answer');
          return answerThrows
              ? throw StateError('answer')
              : Response.text('$result');
        }),
        rescue: (error, stack, request) async {
          trace.add('rescue $error');
          return rescueThrows
              ? throw StateError('rescue of ($error)')
              : Response.text('$error', status: 500);
        },
        finish: hasFinish
            ? (request, response) {
                trace.add('finish ${response.status}');
                if (finishThrows) {
                  throw StateError('finish');
                }
                return response.withHeader('x-finish', '1');
              }
            : null,
      );

      (String, List<String>)? expected;
      for (final core in _Coming.values) {
        for (final answer in _Coming.values) {
          final reason = 'round $round: $core $answer';
          for (final isStarted in [false, true]) {
            trace.clear();
            final made = chain(core, answer);
            final outcome = await _outcome(
              () => isStarted ? _Late().of(made, request) : made.run(request),
            );
            expected ??= (outcome, trace.toList());
            expect(outcome, expected.$1, reason: reason);
            expect(trace, expected.$2, reason: reason);
          }
        }
      }
    }
  });

  test('a finish that throws is a future that fails, never a throw', () async {
    for (final core in _Coming.values) {
      MiddlewareChain chain() => MiddlewareChain(
        const [],
        (request) => core<Object?>(() => 'body'),
        answer: (result, request) => Response.text('$result'),
        rescue: (error, stack, request) async => Response(status: 500),
        finish: (request, response) => throw StateError('finish'),
      );
      final ran = chain().run(Request.fake());
      await expectLater(ran, throwsStateError, reason: '$core');
      final started = _Late().of(chain(), Request.fake());
      await expectLater(started, throwsStateError, reason: '$core');
    }
  }, timeout: const Timeout(Duration(seconds: 10)));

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
