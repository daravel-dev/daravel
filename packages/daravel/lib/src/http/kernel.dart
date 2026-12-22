import 'dart:async';

import 'package:meta/meta.dart' show internal;

import '../foundation/slashes.dart';
import '../foundation/config.dart';
import '../foundation/container.dart';
import '../logging/logger.dart';
import '../routing/route_entry.dart';
import '../routing/route_explanation.dart';
import '../routing/route_suggestions.dart';
import '../routing/router.dart';
import '../validation/form_request.dart';
import 'body_limit_refusal.dart';
import 'exception_handler.dart';
import 'headers.dart';
import 'http_exceptions.dart';
import 'middleware/body_limits.dart';
import 'middleware.dart';
import 'multipart.dart';
import 'request.dart';
import 'response.dart';

/// Laravel's `SubstituteBindings`, in the place [RouteEntry] gives it.
final class _SubstituteBindings implements Middleware {
  const _SubstituteBindings(this._router);

  final Router _router;

  @override
  Future<Response> handle(Request request, Next next) async {
    final missing = await _router.resolveBindings(request);
    return missing == null
        ? next(request)
        : HttpKernel.toResponse(await missing(request), request);
  }
}

/// Orchestrates the request lifecycle (BLUEPRINT_V2 §5.4):
/// global middleware → routing → route middleware → handler → response
/// conversion, with exception rendering at both the route and global layers,
/// per-route timeouts and a terminate phase after the response is sent.
final class HttpKernel {
  /// A kernel dispatching through [router] with the global [middleware];
  /// [exceptions] renders failures.
  HttpKernel({
    required this.router,
    required this.middleware,
    required this.exceptions,
    this.logger,
    this.multipartLimits = const MultipartLimits(),
    this.maxInputVars = Request.defaultMaxInputVars,
    this.jsonMaxDepth = Request.defaultJsonMaxDepth,
    this.jsonBodyLimit = BodyLimits.json,
    this.formBodyLimit = BodyLimits.form,
    this.requestIdTrustHeader,
  });

  /// The routes.
  final Router router;

  /// The global middleware and the aliases routes refer to.
  final MiddlewareRegistry middleware;

  /// Turns exceptions into responses.
  final ExceptionHandler exceptions;

  /// Logs requests and failures.
  final Logger? logger;

  /// Given to every request before the middleware runs
  /// ([Request.multipartLimits]): the application's `HTTP_MULTIPART_*`, the
  /// same for a served request and one from the test client.
  final MultipartLimits multipartLimits;

  /// The most query or URL-encoded form pairs per request
  /// ([Request.maxInputVars]): the application's `HTTP_MAX_INPUT_VARS`;
  /// `null` for no limit.
  final int? maxInputVars;

  /// Given to every request before the middleware runs
  /// ([Request.jsonMaxDepth]): the application's `HTTP_JSON_MAX_DEPTH`,
  /// the same for a served request and one from the test client.
  final int? jsonMaxDepth;

  /// Given to every request before the middleware runs
  /// ([Request.requestIdTrustHeader]): the application's
  /// `REQUEST_ID_TRUST_HEADER`, read by `TrustProxiesMiddleware` for a
  /// trusted peer; `null`, the default, for none.
  final String? requestIdTrustHeader;

  /// The largest JSON body, given to every JSON request before the
  /// middleware runs (`HTTP_MAX_JSON_BODY`, 1 MiB; `null` none of its
  /// own). It lowers the request's limit and never raises it, so a smaller
  /// `HTTP_MAX_BODY` still applies. `BodyLimitsMiddleware`, set later,
  /// replaces it with its own limit, which never exceeds `HTTP_MAX_BODY`
  /// either; a route's `bodyLimit` replaces them all and may be larger.
  final int? jsonBodyLimit;

  /// The largest form body (`HTTP_MAX_FORM_BODY`), as [jsonBodyLimit].
  final int? formBodyLimit;

  /// Default handler timeout applied when a route sets none (`null` = none).
  Duration? defaultTimeout;

  /// Answers requests no route matches, for any method, instead of the
  /// 404 or 405 (`withUpstream`: the strangler fig proxy). The global
  /// middleware still applies; route middleware, of course, does not.
  Future<Response> Function(Request request)? unmatched;

  /// Whether a 404 or 405 may name routes to the client: the
  /// application's `APP_DEBUG`, which production refuses to boot with.
  /// Kept apart from `ExceptionHandler.debug`, which an application can
  /// turn on by hand anywhere.
  @internal
  bool namesRoutes = false;

  /// Sees the answer of every route (`withUpstream(shadowSampleRate:)`).
  void Function(Request request, Response response)? observeRoute;

  final _Deadlines _deadlines = _Deadlines();
  late final Middleware _bindings = _SubstituteBindings(router);

  /// Handles a single request and always yields a response.
  Future<Response> handle(Request request) async {
    _bindLogContext(request);
    request.requestIdTrustHeader = requestIdTrustHeader;
    request.multipartLimits = multipartLimits;
    request.maxInputVars = maxInputVars;
    request.jsonMaxDepth = jsonMaxDepth;
    // What the request arrived with (HTTP_MAX_BODY) is the ceiling of
    // BodyLimitsMiddleware: kept before the type limits lower it.
    recordArrivedBodyLimit(request);
    // JSON and form bodies get their own limit (1 MiB by default), for a
    // served request and one from the test client alike; enforced when the
    // body is read (the declared length first, then while reading).
    final typed = BodyLimits.forType(
      request,
      json: jsonBodyLimit,
      form: formBodyLimit,
    );
    if (typed != null) {
      final current = request.maxBodyBytes;
      request.maxBodyBytes = current == null || typed < current
          ? typed
          : current;
    }
    Response response;
    try {
      response = await MiddlewarePipeline.run(
        middleware.orderedGlobal,
        request,
        _dispatch,
        rescue: exceptions.handle,
      );
    } catch (error, stackTrace) {
      response = await exceptions.handle(error, stackTrace, request);
    }
    // Last, after every middleware (compression, cache headers) has seen the
    // body a GET would get: HEAD answers the same headers without it. The
    // method on the wire decides, as it does for the socket: a request
    // made a HEAD by overrideMethod alone keeps its body, and a HEAD on
    // the wire that the application made another method keeps its
    // response here: its body is left out where it is written
    // (Response.writeTo).
    if (request.method == 'HEAD' && request.originalMethod == 'HEAD') {
      if (response.webSocket != null) {
        response = Response.json(const <String, Object?>{
          'message': 'Upgrade Required',
        }, status: 426).withHeader('upgrade', 'websocket');
      }
      return response.withoutBody();
    }
    return response;
  }

  /// Runs `terminate()` of every terminable middleware that applied to the
  /// request plus the callbacks registered with [Request.defer]. Errors are
  /// reported and never propagate.
  Future<void> terminate(Request request, Response response) async {
    final layers = <Middleware>[
      // The same order as the request went through them.
      ...middleware.orderedGlobal,
      ...?request.route?.resolvedMiddleware,
    ];
    for (final layer in layers) {
      if (layer is TerminableMiddleware) {
        try {
          await layer.terminate(request, response);
        } catch (error, stackTrace) {
          logger?.error(
            'terminate() of ${layer.runtimeType} failed',
            error: error,
            stackTrace: stackTrace,
            context: <String, Object?>{'request_id': request.id},
          );
        }
      }
    }
    for (final callback in request.takeDeferred()) {
      try {
        await callback();
      } catch (error, stackTrace) {
        logger?.error(
          'Deferred callback failed',
          error: error,
          stackTrace: stackTrace,
          context: <String, Object?>{'request_id': request.id},
        );
      }
    }
  }

  Future<Response> _dispatch(Request request) async {
    try {
      final match = router.lookup(
        request.method,
        request.path,
        host: request.host,
      );
      // BodyLimitsMiddleware as global middleware saw a body over its limit
      // and left the answer to the route's bodyLimit.
      final overLimit = bodyRefusalDeferred(request);
      if (match == null) {
        if (overLimit) {
          return payloadTooLargeResponse();
        }
        final forward = unmatched;
        if (forward != null) {
          return await forward(request);
        }
        final allowed = router.allowedMethods(request.path, host: request.host);
        // Laravel 8 threw both without the route (`{"message": ""}`).
        final legacy = currentLaravelCompat() <= 8;
        switch (_missOutcome(request.method, allowed)) {
          case RouteOutcome.automaticOptions:
            return Response(
              headers: Headers(<String, Object>{'allow': allowed.join(', ')}),
            );
          case RouteOutcome.methodNotAllowed:
            final error = MethodNotAllowedHttpException(
              allowed,
              'The ${request.methodText} method is not supported for '
              '${legacy ? 'this route' : 'route ${_label(request)}'}. '
              'Supported methods: ${allowed.join(', ')}.',
            );
            if (namesRoutes) {
              exceptions.routeMissed(
                error,
                () => methodNotAllowedSolutions(
                  router,
                  request.method,
                  request.path,
                  allowed,
                  host: request.host,
                ),
              );
            }
            throw error;
          case _:
            final error = NotFoundHttpException(
              legacy ? '' : 'The route ${_label(request)} could not be found.',
            );
            if (namesRoutes) {
              exceptions.routeMissed(
                error,
                () => routeNotFoundSolutions(
                  router,
                  request.method,
                  request.path,
                  host: request.host,
                ),
              );
            }
            throw error;
        }
      }
      final route = match.value;
      request.bindMatchedRoute(route, _boundParameters(route, match.params));
      final limit = route.bodyLimitBytes;
      if (limit != null) {
        request.maxBodyBytes = limit;
      }
      if (overLimit) {
        final declared = request.contentLength;
        final allowed = request.maxBodyBytes;
        if (declared != null && allowed != null && declared > allowed) {
          return payloadTooLargeResponse();
        }
      }
      // A body read before routing (the global middleware: a form parsed
      // for its `_method`) was read under the limits then; it must fit the
      // route's too.
      request.enforceLimitOnBodyRead();
      Future<Response> run() => MiddlewarePipeline.run(
        _routeMiddleware(route, request.routeParams),
        request,
        (req) async {
          if (route.formRequest != null || route.declaredRules != null) {
            await _validateDeclared(route, req);
          }
          final result = await route.handler(req);
          if (result is PreparedResponsable) {
            await result.prepare(req);
          }
          return toResponse(result, req);
        },
        rescue: exceptions.handle,
      );
      final timeout = route.timeoutDuration ?? defaultTimeout;
      final response = timeout == null
          ? await run()
          : await _deadlines.guard(run(), timeout);
      observeRoute?.call(request, response);
      return response;
    } catch (error, stackTrace) {
      return exceptions.handle(error, stackTrace, request);
    }
  }

  /// The route middleware of [route] for a request bound with [params]:
  /// with the bindings in their place when there are any to resolve.
  List<Middleware> _routeMiddleware(
    RouteEntry route,
    Map<String, String> params,
  ) {
    if (!router.hasBindings) {
      return route.resolvedMiddleware;
    }
    final layers = route.middlewareWithBindings(_bindings);
    // An earlier middleware may supply parameters before binding runs.
    // Skip the layer only when it would run first with nothing to bind.
    if (params.isEmpty && identical(layers.first, _bindings)) {
      return route.resolvedMiddleware;
    }
    return layers;
  }

  /// The middleware [_routeMiddleware] gives [route] for [params], built
  /// without its cache: the cache keeps the bindings layer of the first
  /// kernel that dispatches the route, which an explanation must not be.
  ///
  /// One layer can differ. Without parameters and with the bindings first,
  /// they have nothing to do: they are left out here, and by the kernel
  /// that owns the cache, but any other kernel of the router runs the
  /// owner's layer, which then does nothing.
  List<Middleware> _explainedMiddleware(
    RouteEntry route,
    Map<String, String> params,
  ) {
    final resolved = route.resolvedMiddleware;
    if (!router.hasBindings) {
      return resolved;
    }
    final at = resolved.lastIndexWhere((m) => m is RunsBeforeBindings) + 1;
    if (params.isEmpty && at == 0) {
      return resolved;
    }
    return [...resolved.take(at), _bindings, ...resolved.skip(at)];
  }

  /// The parameters a request matched to [route] is bound with: the
  /// captured [params] over the route's non-null default values.
  static Map<String, String> _boundParameters(
    RouteEntry route,
    Map<String, String> params,
  ) {
    final defaults = route.defaultValues;
    return defaults.isEmpty
        ? params
        : <String, String>{
            for (final entry in defaults.entries)
              if (entry.value != null) entry.key: '${entry.value}',
            ...params,
          };
  }

  /// What the kernel answers a request no route matches, of [method]
  /// (upper-cased, as `Request.method` is), when routes answer the path
  /// with [allowed] (and no upstream takes it).
  static RouteOutcome _missOutcome(String method, List<String> allowed) {
    if (allowed.isEmpty) {
      return RouteOutcome.notFound;
    }
    return method == 'OPTIONS'
        ? RouteOutcome.automaticOptions
        : RouteOutcome.methodNotAllowed;
  }

  /// Explains how [handle] routes [method] and [path] (without its query)
  /// on [host]. Uses the router's lookup and the kernel's middleware order.
  /// A match lists the parameters, evaluated constraints and bindings up to
  /// the first refused key. A miss lists rejected candidates, allowed methods
  /// and whether a fallback or upstream answers.
  ///
  /// Skips middleware, handlers, custom resolvers and framework binding
  /// queries. Typed primary keys still use the application's `IdType.parse`.
  /// Pass the method and host as they would be after global middleware
  /// processes a form's `_method` or a trusted proxy's forwarded host.
  RouteExplanation explain(String method, String path, {String? host}) {
    final upper = method.toUpperCase();
    final explained = <MiddlewareExplanation>[
      for (final layer in middleware.orderedGlobal)
        MiddlewareExplanation(
          label: '${layer.runtimeType}',
          middleware: layer,
          origin: MiddlewareOrigin.global,
          status: MiddlewareStatus.runs,
        ),
    ];
    final match = router.lookup(upper, path, host: host);
    final allowed = router.allowedMethods(path, host: host);
    final candidates = match == null || match.value.isFallback
        ? router.candidates(upper, path, host: host)
        : const <RouteCandidate>[];
    final fallbackRegistered = router.fallbackRoute != null;
    if (match == null) {
      return RouteExplanation(
        method: upper,
        path: path,
        host: host,
        outcome: unmatched != null
            ? RouteOutcome.upstream
            : _missOutcome(upper, allowed),
        route: null,
        parameters: const <String, String>{},
        parameterDetails: const <RouteParameterExplanation>[],
        bindings: const <RouteBindingExplanation>[],
        middleware: explained,
        allowedMethods: allowed,
        candidates: candidates,
        fallbackRegistered: fallbackRegistered,
      );
    }
    final route = match.value;
    final params = _boundParameters(route, match.params);
    final bindings = router.hasBindings
        ? router.explainBindings(route, params)
        : const <RouteBindingExplanation>[];
    var status = MiddlewareStatus.runs;
    final sources = route.middlewareSources;
    String label(Object entry) =>
        entry is String ? entry : '${entry.runtimeType}';
    for (final layer in _explainedMiddleware(route, params)) {
      if (layer is _SubstituteBindings) {
        explained.add(
          MiddlewareExplanation(
            label: 'SubstituteBindings',
            middleware: layer,
            origin: MiddlewareOrigin.bindings,
            status: MiddlewareStatus.runs,
          ),
        );
        if (bindings.lastOrNull?.refused ?? false) {
          status = MiddlewareStatus.unreachable;
        }
        continue;
      }
      final source = sources
          .where(
            (source) =>
                source.status == MiddlewareStatus.runs &&
                identical(source.middleware, layer),
          )
          .firstOrNull;
      explained.add(
        MiddlewareExplanation(
          label: label(source?.entry ?? layer),
          middleware: layer,
          origin: source != null && source.fromGroup
              ? MiddlewareOrigin.group
              : MiddlewareOrigin.route,
          group: source?.group,
          status: status,
        ),
      );
    }
    for (final source in sources) {
      if (source.status != MiddlewareStatus.runs) {
        explained.add(
          MiddlewareExplanation(
            label: label(source.entry),
            middleware: source.middleware,
            origin: source.fromGroup
                ? MiddlewareOrigin.group
                : MiddlewareOrigin.route,
            group: source.group,
            status: source.status,
          ),
        );
      }
    }
    final hostOnly = router.hostOnlyParameters(route, path);
    final patterns = router.patterns;
    final constraints = route.constraints;
    return RouteExplanation(
      method: upper,
      path: path,
      host: host,
      outcome: route.isFallback ? RouteOutcome.fallback : RouteOutcome.matched,
      route: route,
      parameters: params,
      parameterDetails: [
        for (final MapEntry(:key, :value) in params.entries)
          if (!match.params.containsKey(key))
            RouteParameterExplanation(
              name: key,
              value: value,
              source: RouteParameterSource.defaultValue,
            )
          else
            RouteParameterExplanation(
              name: key,
              value: value,
              source: hostOnly.contains(key)
                  ? RouteParameterSource.host
                  : RouteParameterSource.path,
              constraint: (constraints[key] ?? patterns[key])?.pattern,
              constraintFromPattern:
                  !constraints.containsKey(key) && patterns.containsKey(key),
            ),
      ],
      bindings: bindings,
      middleware: explained,
      allowedMethods: allowed,
      candidates: candidates,
      fallbackRegistered: fallbackRegistered,
    );
  }

  /// Runs the validation declared with `.validates()` / `.rules()` and keeps
  /// the result for `request.validated()`.
  static Future<void> _validateDeclared(
    RouteEntry route,
    Request request,
  ) async {
    final form = route.formRequest;
    final rules = route.declaredRules;
    if (form != null) {
      request.attributes[Request.validatedAttribute] = await FormRequest.run(
        form,
        request,
      );
    } else if (rules != null) {
      request.attributes[Request.validatedAttribute] = await request.validate(
        rules,
      );
    }
  }

  static void _bindLogContext(Request request) {
    try {
      final scope = Container.current.currentScope;
      if (scope != null && scope.get<LogContext>() == null) {
        // The W3C trace context, under OpenTelemetry's names; never the
        // tracestate.
        final trace = request.traceContext;
        scope.put<LogContext>(
          LogContext(<String, Object?>{
            'request_id': request.id,
            if (trace != null) ...<String, Object?>{
              'trace_id': trace.traceId,
              'span_id': trace.spanId,
              'parent_span_id': trace.parentId,
            },
          }),
        );
      }
    } on StateError {
      // No container (bare kernel in unit tests).
    }
  }

  /// Converts a handler result into a [Response].
  static Response toResponse(Object? result, Request request) {
    switch (result) {
      case Response():
        return result;
      case Responsable():
        return result.toResponse(request);
      case null:
        return Response();
      case String():
        return Response.text(result);
      case Map<Object?, Object?>() ||
          List<Object?>() ||
          num() ||
          bool() ||
          JsonSerializable():
        return Response.json(result);
      default:
        throw StateError(
          'Route handler returned an unsupported value of type '
          '${result.runtimeType}. Return a Response, Responsable, Map, List, '
          'String, num, bool, JsonSerializable or null.',
        );
    }
  }

  static String _label(Request request) {
    // Laravel's Request::path(): trimmed of slashes, '/' for the root.
    final trimmed = trimSlashes(request.path);
    return trimmed.isEmpty ? '/' : trimmed;
  }
}

/// Request timeouts without a timer per request.
///
/// A `Future.timeout` creates and cancels a timer for every request, and
/// cancelling the earliest timer makes the VM reschedule its wake-up: at
/// thousands of requests per second that cost about 15% of throughput.
/// Long timeouts (the 30 s default) are instead tracked in one set and
/// checked once a second by a single timer, so they fire within a second of
/// their deadline. Short timeouts keep a precise timer.
final class _Deadlines {
  static const Duration _coarseFrom = Duration(seconds: 2);
  static const Duration _interval = Duration(seconds: 1);
  static final Stopwatch _clock = Stopwatch()..start();

  final Set<_Deadline> _pending = <_Deadline>{};
  Timer? _sweeper;

  Future<Response> guard(Future<Response> work, Duration timeout) {
    if (timeout < _coarseFrom) {
      return work.timeout(timeout, onTimeout: () => throw _timedOut(timeout));
    }
    final deadline = _Deadline(
      _clock.elapsedMicroseconds + timeout.inMicroseconds,
      timeout,
    );
    _pending.add(deadline);
    _sweeper ??= Zone.root.run(() => Timer.periodic(_interval, _sweep));
    work.then(
      (response) {
        if (_pending.remove(deadline)) {
          deadline.result.complete(response);
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        if (_pending.remove(deadline)) {
          deadline.result.completeError(error, stackTrace);
        }
      },
    );
    return deadline.result.future;
  }

  void _sweep(Timer timer) {
    if (_pending.isEmpty) {
      timer.cancel();
      _sweeper = null;
      return;
    }
    final now = _clock.elapsedMicroseconds;
    final expired = [
      for (final deadline in _pending)
        if (deadline.at <= now) deadline,
    ];
    for (final deadline in expired) {
      _pending.remove(deadline);
      deadline.result.completeError(
        _timedOut(deadline.timeout),
        StackTrace.current,
      );
    }
  }

  static ServiceUnavailableHttpException _timedOut(Duration timeout) =>
      ServiceUnavailableHttpException(
        'The request did not complete within ${timeout.inSeconds}s.',
      );
}

final class _Deadline {
  _Deadline(this.at, this.timeout);

  /// Microseconds on [_Deadlines._clock].
  final int at;
  final Duration timeout;
  final Completer<Response> result = Completer<Response>();
}
