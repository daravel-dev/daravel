import 'dart:async';

import 'package:meta/meta.dart';

import 'middleware.dart';
import 'request.dart';
import 'response.dart';

/// A middleware that needs no `next`: it looks at the request, may answer
/// it, and may change the response. [MiddlewareChain] runs several of them
/// without a future or a closure for each. Its `handle` is [runStep], so a
/// step called as any other middleware does the same.
@internal
abstract interface class MiddlewareStep implements Middleware {
  /// The answer to [request], or null to go on. A failure is thrown.
  FutureOr<Response?> before(Request request);

  /// What becomes of [response], for a [request] that [before] let through:
  /// the response itself or a copy of its own, that nothing else has. It
  /// changes the headers in place only where [Response.isOwn] says so.
  Response after(Request request, Response response);
}

/// `handle` of a [MiddlewareStep].
@internal
Future<Response> runStep(
  MiddlewareStep step,
  Request request,
  Next next,
) async {
  final answer = step.before(request);
  return (answer is Future<Response?> ? await answer : answer) ??
      step.after(request, await next(request));
}

/// Turns an exception into a response (`ExceptionHandler.handle`).
typedef Rescue = Future<Response> Function(
  Object error,
  StackTrace stack,
  Request request,
);

/// What stands in the middle of a [MiddlewareChain]: the dispatch of the
/// router, or the handler of a route. Its result goes through the chain's
/// `answer`.
typedef ChainCore = FutureOr<Object?> Function(Request request);

/// Who gets a response that [MiddlewareChain.start] could not give at once: of
/// one call of it, and no second one.
abstract base class LateAnswer {
  /// Whether the chain tells it itself.
  bool _isTold = false;

  /// The response.
  void answered(Response response);

  /// What [MiddlewareChain.run] would have failed with.
  void failed(Object error, StackTrace stackTrace);
}

/// A list of middleware around a core, put together once and run for every
/// request: what `MiddlewarePipeline.run` does with a `rescue`, in the same
/// order. An exception becomes a response at the layer that threw it, the
/// layers around that one see the response, and one the rescue itself
/// throws goes to the next layer out.
///
/// Neighbouring [MiddlewareStep]s share one frame with what they stand
/// around. As long as nothing in it waits, the chain gives its response at
/// once, with no future at all.
///
/// Whether something waits is asked of the response: `is Response`, a class
/// nothing extends, is one comparison, and `is Future<Response>` a search.
final class MiddlewareChain {
  /// [middleware] in order (first = outermost) around [core], whose result
  /// [answer] makes a response of. [finish] is asked last, with the response
  /// to the request that [run] got: also with one of the [rescue], asked
  /// again when it threw for the outermost layer.
  factory MiddlewareChain(
    List<Middleware> middleware,
    ChainCore core, {
    required FutureOr<Response> Function(Object? result, Request request)
    answer,
    required Rescue rescue,
    Response Function(Request request, Response response)? finish,
  }) {
    var steps = <MiddlewareStep>[];
    // From the inside out: a frame is the steps in front of a layer that
    // takes `next`, or of the core.
    var inner = core;
    FutureOr<Response> Function(Object?, Request)? convert = answer;
    var frame = MiddlewareChain._(const [], inner, convert, rescue);
    void close() => frame = MiddlewareChain._(
      List.unmodifiable(steps.reversed),
      inner,
      convert,
      rescue,
    );

    for (final layer in middleware.reversed) {
      if (layer is MiddlewareStep) {
        steps.add(layer);
        continue;
      }
      close();
      frame._isInner = true;
      final next = frame._next;
      steps = <MiddlewareStep>[];
      inner = (request) => layer.handle(request, next);
      convert = null;
    }
    close();
    return frame.._finish = finish;
  }

  MiddlewareChain._(this._steps, this._inner, this._answer, this._rescue);

  final List<MiddlewareStep> _steps;
  final ChainCore _inner;

  /// Null where [_inner] is a middleware, which gives a response.
  final FutureOr<Response> Function(Object? result, Request request)? _answer;
  final Rescue _rescue;

  /// Whether a middleware stands around this frame, which gets what the
  /// frame answers.
  bool _isInner = false;

  /// Of the outermost frame only.
  Response Function(Request request, Response response)? _finish;

  /// This frame as the `next` of the layer around it.
  Future<Response> _next(Request request) {
    final response = run(request);
    return response is Response ? Future<Response>.value(response) : response;
  }

  /// The response to [request]. It never throws: it is a future that fails
  /// when the rescue of the outermost layer throws, and with a finish when
  /// it throws again.
  FutureOr<Response> run(Request request) => _run(request, null);

  /// [run] for [late], which hears of a response that was waited for: null
  /// then. Without a future from the chain to it.
  Response? start(Request request, LateAnswer late) {
    final response = _run(request, late);
    if (response is Response) {
      return response;
    }
    if (!late._isTold) {
      response.then(late.answered, onError: late.failed);
    }
    return null;
  }

  FutureOr<Response> _run(Request request, LateAnswer? late) {
    final steps = _steps;
    var at = 0;
    Response? answer;
    try {
      for (; at < steps.length; at++) {
        final result = steps[at].before(request);
        if (result is Future<Response?>) {
          return _ended(request, _resume(request, at, result));
        }
        if (result != null) {
          answer = result;
          break;
        }
      }
      if (answer == null) {
        final result = _inner(request);
        if (result is Future<Object?>) {
          return _whenAnswered(request, result, late);
        }
        final convert = _answer;
        if (convert == null) {
          answer = result as Response;
        } else {
          final response = convert(result, request);
          if (response is! Response) {
            return _whenAnswered(request, response, late, isAnswer: true);
          }
          answer = response;
        }
      }
    } catch (error, stackTrace) {
      return _ended(request, _rescued(request, at, error, stackTrace));
    }
    return _ended(request, _back(request, at, answer));
  }

  /// [response], finished. A finish that throws is a future that fails, as it
  /// is after a response that was waited for: a [LateAnswer] hears of it.
  FutureOr<Response> _ended(Request request, FutureOr<Response> response) {
    final finish = _finish;
    if (finish == null) {
      return response;
    }
    if (response is! Response) {
      return _finishLater(request, response, finish);
    }
    try {
      return finish(request, response);
    } catch (error, stackTrace) {
      return Future<Response>.error(error, stackTrace);
    }
  }

  Future<Response> _finishLater(
    Request request,
    Future<Response> pending,
    Response Function(Request request, Response response) finish,
  ) async {
    Response response;
    try {
      response = await pending;
    } catch (error, stackTrace) {
      response = await _rescue(error, stackTrace, request);
    }
    return finish(request, response);
  }

  /// [run] from the step [at], whose answer [pending] is waited for.
  Future<Response> _resume(
    Request request,
    int at,
    Future<Response?> pending,
  ) async {
    final steps = _steps;
    var step = at;
    Response? answer;
    try {
      answer = await pending;
      while (answer == null && ++step < steps.length) {
        final result = steps[step].before(request);
        answer = result is Future<Response?> ? await result : result;
      }
      answer ??= await _answered(request, _inner(request));
    } catch (error, stackTrace) {
      return _rescued(request, step, error, stackTrace);
    }
    return _back(request, step, answer);
  }

  /// [run] from the core, whose [pending] result is waited for: finished
  /// too, and [late] told, so that nothing around it has to wait once more.
  ///
  /// A listener and no `await`: nearly every request comes by here twice, and
  /// what follows seldom waits again.
  Future<Response> _whenAnswered(
    Request request,
    Future<Object?> pending,
    LateAnswer? late, {
    bool isAnswer = false,
  }) {
    late?._isTold = true;
    try {
      return pending.then<Response>(
        (result) => _whenGiven(request, result, late, isAnswer: isAnswer),
        onError: (Object error, StackTrace stackTrace) => _told(
          request,
          _rescued(request, _steps.length, error, stackTrace),
          late,
        ),
      );
    } catch (_) {
      // Not a future of Dart's own: [_run] answers for it.
      late?._isTold = false;
      rethrow;
    }
  }

  /// [_whenAnswered] from the [result] on, which [isAnswer] when a response
  /// was made of it already.
  FutureOr<Response> _whenGiven(
    Request request,
    Object? result,
    LateAnswer? late, {
    required bool isAnswer,
  }) {
    FutureOr<Response> response;
    try {
      final convert = _answer;
      final answer = isAnswer || convert == null
          ? result! as Response
          : convert(result, request);
      response = answer is Response
          ? _back(request, _steps.length, answer)
          : _whenConverted(request, answer);
    } catch (error, stackTrace) {
      response = _rescued(request, _steps.length, error, stackTrace);
    }
    return _told(request, response, late);
  }

  Future<Response> _whenConverted(
    Request request,
    Future<Response> pending,
  ) async {
    final Response answer;
    try {
      answer = await pending;
    } catch (error, stackTrace) {
      return _rescued(request, _steps.length, error, stackTrace);
    }
    // Rescues what its own steps throw: once is enough.
    return _back(request, _steps.length, answer);
  }

  /// [response], finished, once [late] was told of it.
  FutureOr<Response> _told(
    Request request,
    FutureOr<Response> response,
    LateAnswer? late,
  ) {
    final ended = _ended(request, response);
    if (late == null) {
      return ended;
    }
    if (ended is! Response) {
      return _tell(late, ended);
    }
    late.answered(ended);
    return ended;
  }

  static Future<Response> _tell(
    LateAnswer late,
    Future<Response> pending,
  ) async {
    final Response last;
    try {
      last = await pending;
    } catch (error, stackTrace) {
      late.failed(error, stackTrace);
      // Nobody waits for this one.
      return Response();
    }
    late.answered(last);
    return last;
  }

  Future<Response> _answered(Request request, FutureOr<Object?> pending) async {
    final result = pending is Future<Object?> ? await pending : pending;
    return _answer == null
        ? result as Response
        : await _answer(result, request);
  }

  /// [answer], as the steps in front of the one [at] leave it: the last of
  /// them first.
  FutureOr<Response> _back(Request request, int at, Response answer) {
    var response = answer;
    for (var i = at - 1; i >= 0; i--) {
      try {
        final left = _steps[i].after(request, response);
        if (!identical(left, response)) {
          // A copy, which the next step may change; not one that shares the
          // headers of the application's, as `withStatus` makes.
          response = left
            ..isOwn =
                response.isOwn || !identical(left.headers, response.headers);
        }
      } catch (error, stackTrace) {
        return _rescued(request, i, error, stackTrace);
      }
    }
    if (_isInner) {
      response.isOwn = false;
    }
    return response;
  }

  /// The response after the step [at] (the core, past the last one) threw
  /// [error]. A rescue that throws is the failure of the step in front of
  /// it, as its `next` throwing would be.
  Future<Response> _rescued(
    Request request,
    int at,
    Object error,
    StackTrace stackTrace,
  ) async {
    var failure = error;
    var trace = stackTrace;
    for (var i = at; ; i--) {
      final Response response;
      try {
        response = (await _rescue(
          failure,
          trace,
          request,
        )).withException(failure);
      } catch (error, stackTrace) {
        if (i == 0) {
          rethrow;
        }
        failure = error;
        trace = stackTrace;
        continue;
      }
      return _back(request, i, response);
    }
  }
}
