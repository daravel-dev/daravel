import 'dart:async';
import 'dart:collection';

import 'package:meta/meta.dart' show internal;

import '../foundation/cancellation.dart';
import '../foundation/past_deadline.dart';
import '../foundation/slashes.dart';
import '../foundation/config.dart';
import '../foundation/container.dart';
import '../foundation/wait_marks.dart';
import '../logging/logger.dart';
import '../routing/route_entry.dart';
import '../routing/route_explanation.dart';
import '../routing/route_suggestions.dart';
import '../routing/router.dart';
import '../server/ready_timeout.dart';
import '../validation/form_request.dart';
import 'body_limit_refusal.dart';
import 'cancel_on_timeout.dart';
import 'exception_handler.dart';
import 'headers.dart';
import 'http_exceptions.dart';
import 'middleware/body_limits.dart';
import 'middleware.dart';
import 'middleware_chain.dart';
import 'multipart.dart';
import 'request.dart';
import 'response.dart';
import 'serve_clock.dart';

/// Laravel's `SubstituteBindings`, in the place [RouteEntry] gives it.
final class _SubstituteBindings implements MiddlewareStep {
  const _SubstituteBindings(this._router);

  final Router _router;

  @override
  Future<Response> handle(Request request, Next next) =>
      runStep(this, request, next);

  @override
  Future<Response?> before(Request request) async {
    final missing = await _router.resolveBindings(request);
    return missing == null
        ? null
        : HttpKernel.toResponse(await missing(request), request);
  }

  @override
  Response after(Request request, Response response) => response;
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
    this.cancelOnTimeout = CancelOnTimeout.observe,
    this.onTimeout,
    this.onOverrun,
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
  /// application's `APP_DEBUG`, but never in production, also not where
  /// `APP_ALLOW_DEBUG_IN_PRODUCTION` lets it boot, nor with
  /// `APP_ENV=testing`, where a test compares the body. Kept apart from
  /// `ExceptionHandler.debug`, which an application can turn on by hand
  /// anywhere.
  @internal
  bool namesRoutes = false;

  /// Sees the answer of every route (`withUpstream(shadowSampleRate:)`).
  void Function(Request request, Response response)? observeRoute;

  /// What happens to the work of a request past its timeout
  /// (`HTTP_CANCEL_ON_TIMEOUT`).
  final CancelOnTimeout cancelOnTimeout;

  /// Called for a request that ran past its timeout, with the mode
  /// (`observe`, `enforce`) and what its work waited on: `query`, `transaction`,
  /// `http`, `lock`, `after_commit`, `sync_job`, or `handler` for none of
  /// them (the application counts them in `http_request_timeouts_total`).
  final void Function(String mode, String waitingOn)? onTimeout;

  /// Called when the work of such a request has ended after all, with how
  /// long it ran past the timeout (the application records it in
  /// `http_request_overrun_seconds`).
  final void Function(String mode, Duration overrun)? onOverrun;

  /// Looks for timeouts that have passed, as it does every second, now: for
  /// tests, which hold the [ServeClock].
  @internal
  void expirePassed() => _deadlines.expirePassed();

  late final _Deadlines _deadlines = _Deadlines(
    onExpired: _reportTimeout,
    onLate: _reportOverrun,
    observed: _observed,
    rendered: _rendered,
  );
  late final Middleware _bindings = _SubstituteBindings(router);

  /// The global middleware around [_dispatch], put together for the list
  /// [_globalLayers]: the registry gives another list once it changed.
  MiddlewareChain? _global;
  List<Middleware>? _globalLayers;

  MiddlewareChain _globalChain() {
    final layers = middleware.orderedGlobal;
    final chain = _global;
    if (chain != null && identical(layers, _globalLayers)) {
      return chain;
    }
    _globalLayers = layers;
    return _global = MiddlewareChain(
      layers,
      _dispatch,
      answer: _itself,
      rescue: exceptions.handle,
      finish: _finish,
    );
  }

  static Response _itself(Object? response, Request request) =>
      _sendable(response! as Response);

  /// [response], unless a header of it cannot be sent: that is an error of
  /// whoever made it, and thrown here, so that the error page goes out
  /// through the middleware around it (CORS, security headers).
  static Response _sendable(Response response) {
    final name = response.headers.unsendable(allowsDelete: true);
    if (name == null || response.webSocket != null) {
      return response;
    }
    response.letGoOfBody();
    throw Headers.unsendableError(name);
  }

  /// Handles a single request and always yields a response.
  Future<Response> handle(Request request) async =>
      (await respond(request))..isOwn = false;

  /// [handle], for the server: the response itself when nothing on its way
  /// had to wait.
  @internal
  FutureOr<Response> respond(Request request) {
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
    return _globalChain().run(request);
  }

  static Response _finish(Request request, Response answer) {
    var response = answer;
    request.answeredStatus = response.status;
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

  /// Whether [terminate] has anything to do for [request].
  @internal
  bool needsTerminate(Request request) {
    if (request.hasDeferred) {
      return true;
    }
    for (final layer in middleware.orderedGlobal) {
      if (layer is TerminableMiddleware) {
        return true;
      }
    }
    final route = request.route;
    if (route != null) {
      for (final layer in route.resolvedMiddleware) {
        if (layer is TerminableMiddleware) {
          return true;
        }
      }
    }
    return false;
  }

  /// Runs `terminate()` of every terminable middleware that applied to the
  /// request plus the callbacks registered with [Request.defer]. Errors are
  /// reported and never propagate.
  Future<void> terminate(Request request, Response response) async {
    if (!needsTerminate(request)) {
      return;
    }
    response.isOwn = false;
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

  FutureOr<Response> _dispatch(Request request) {
    try {
      final match = router.lookupFor(request);
      // BodyLimitsMiddleware as global middleware saw a body over its limit
      // and left the answer to the route's bodyLimit.
      final overLimit = bodyRefusalDeferred(request);
      if (match == null) {
        if (overLimit) {
          return payloadTooLargeResponse();
        }
        final forward = unmatched;
        if (forward != null) {
          return _rendered(request, forward(request));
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
      final timeout = route.timeoutDuration ?? defaultTimeout;
      // Around the route only: the global middleware, `terminate()` and the
      // deferred callbacks belong to the answer, which the client gets.
      final token = timeout != null && cancelOnTimeout == .enforce
          ? request.cancellation
          : null;
      final layers = _routeMiddleware(route, request.routeParams);
      final chain = token == null
          ? _routeChain(route, layers)
          : _cancellableChain(route, layers, token, timeout!);
      final response = timeout == null
          ? chain.run(request)
          : _deadlines.guard(chain, timeout, request, token);
      if (response is! Response) {
        return timeout == null
            ? _rendered(request, response, observed: true)
            : response;
      }
      _observed(request, response);
      return response;
    } catch (error, stackTrace) {
      return exceptions.handle(error, stackTrace, request);
    }
  }

  void _observed(Request request, Response response) {
    if (observeRoute case final observe?) {
      response.isOwn = false;
      observe(request, response);
    }
  }

  /// [pending], with its failure rendered; a route's is [observed].
  Future<Response> _rendered(
    Request request,
    Future<Response> pending, {
    bool observed = false,
  }) async {
    try {
      final response = await pending;
      if (observed) {
        _observed(request, response);
      }
      return response;
    } catch (error, stackTrace) {
      return exceptions.handle(error, stackTrace, request);
    }
  }

  /// The chain of [route] with [layers], kept on the route: put together
  /// again when the layers are others (the router compiled again) or
  /// another kernel dispatches it.
  MiddlewareChain _routeChain(RouteEntry route, List<Middleware> layers) {
    if (route.chain
        case (:final kernel, layers: final known, :final MiddlewareChain chain)
        when identical(kernel, this) && identical(known, layers)) {
      return chain;
    }
    final chain = _newRouteChain(route, layers, exceptions.handle);
    route.chain = (kernel: this, layers: layers, chain: chain);
    return chain;
  }

  MiddlewareChain _cancellableChain(
    RouteEntry route,
    List<Middleware> layers,
    CancellationToken token,
    Duration timeout,
  ) => _newRouteChain(
    route,
    layers,
    (error, stackTrace, req) =>
        _rescueCancellable(token, timeout, error, stackTrace, req),
  );

  static MiddlewareChain _newRouteChain(
    RouteEntry route,
    List<Middleware> layers,
    Rescue rescue,
  ) => MiddlewareChain(
    layers,
    (request) {
      if (route.formRequest != null || route.declaredRules != null) {
        return _validateDeclared(route, request).then((_) {
          request.handlerBegan = true;
          return route.handler(request);
        });
      }
      request.handlerBegan = true;
      return route.handler(request);
    },
    answer: _answer,
    rescue: rescue,
  );

  /// The response a handler's [result] stands for.
  static FutureOr<Response> _answer(Object? result, Request request) =>
      switch (result) {
        PreparedResponsable() =>
          result
              .prepare(request)
              .then((_) => _sendable(toResponse(result, request))),
        // The application's, whatever it does with it.
        Response() || Responsable() => _sendable(toResponse(result, request)),
        _ => toResponse(result, request)..isOwn = true,
      };

  /// The answer to [error] of a route under [token]. A handler that ends
  /// because its request was cancelled has not failed: that is not
  /// reported. Its client got the 503 of the [timeout] already; the same
  /// words are for a repeat with its `Idempotency-Key`. Anything else is
  /// reported, by a handler that may need a query for it, cancelled or not.
  Future<Response> _rescueCancellable(
    CancellationToken token,
    Duration timeout,
    Object error,
    StackTrace stackTrace,
    Request request,
  ) async => token.isCancelled && error is OperationCancelledException
      ? Response.json({
          'message': _Deadlines._timedOut(timeout).message,
        }, status: 503)
      : await CancellationToken.uncancellable(
          () => exceptions.handle(error, stackTrace, request),
        );

  /// Reports a request at its timeout, while its work still runs (and, in
  /// `enforce`, just before it is cancelled): from then on nobody waits for
  /// that work, which keeps its connection and may still commit. Called in
  /// the request's zone.
  void _reportTimeout(Request request, Duration timeout) {
    final wait = WaitMark.telling(Scope.current);
    final waitingOn = wait?.kind.label ?? 'handler';
    final outcome = cancelOnTimeout == .enforce
        ? 'work was cancelled'
        : 'work still runs';
    logger?.warning(
      '${_routeText(request)} timed out after ${_seconds(timeout)} and its '
      '$outcome: ${wait == null ? 'in the handler' : 'waiting on '
                '$waitingOn [${wait.name}] for ${_seconds(wait.waited)}'}',
      <String, Object?>{
        'request_id': request.id,
        'waiting_on': waitingOn,
        if (wait != null) ...{
          'waiting_on_name': wait.name,
          'waited_ms': wait.waited.inMilliseconds,
        },
      },
    );
    onTimeout?.call(cancelOnTimeout.name, waitingOn);
  }

  /// How soon cancelled work ends when all is well.
  static const Duration _promptly = Duration(seconds: 1);

  /// Reports that the work of a request [_reportTimeout] told of has ended.
  /// Cancelled work that ended at once is only counted: that is what the
  /// cancel is for.
  void _reportOverrun(Request request, Duration overrun) {
    if (cancelOnTimeout == .observe || overrun >= _promptly) {
      logger?.warning(
        'The work of ${_routeText(request)} ended ${_seconds(overrun)} after '
        'its timeout',
        <String, Object?>{
          'request_id': request.id,
          'overrun_ms': overrun.inMilliseconds,
        },
      );
    }
    onOverrun?.call(cancelOnTimeout.name, overrun);
  }

  /// The method and the route's pattern: not the path, which may hold what
  /// a log should not.
  static String _routeText(Request request) =>
      '${request.methodText} ${request.route?.path ?? 'unmatched'}';

  /// Why the work of a request is cancelled.
  static PastDeadline _pastTimeout(Duration timeout) =>
      PastDeadline('the request ran past its timeout of ${_seconds(timeout)}');

  static String _seconds(Duration duration) =>
      '${(duration.inMicroseconds / 1e6).toStringAsFixed(1)}s';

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
  /// captured [params], and the route's non-null default values. Bindings
  /// are resolved in this order, and one may be looked up through the one
  /// before it: a default of the path stands in its place there, and one
  /// the path does not name (`/posts/{post}` with a default `blog`) first.
  static Map<String, String> _boundParameters(
    RouteEntry route,
    Map<String, String> params,
  ) {
    final defaults = route.defaultValues;
    if (defaults.isEmpty) {
      return params;
    }
    final inPath = route.parameterNames;
    return <String, String>{
      for (final MapEntry(:key, :value) in defaults.entries)
        if (value != null && !params.containsKey(key) && !inPath.contains(key))
          key: '$value',
      ...params,
      for (final name in inPath)
        if (defaults[name] case final value? when !params.containsKey(name))
          name: '$value',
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
    final fallbackRegistered = router.hasFallbackOn(host);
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
    final hostOnly = router.hostOnlyParameters(route, path, match.params);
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

  static const BindingKey _logContext = BindingKey(LogContext);

  /// One that is there already stays: of a request handled inside another.
  static void _bindLogContext(Request request) {
    // Null without a container (a bare kernel in unit tests).
    final scope = Scope.current;
    if (scope == null || scope.disposed) {
      return;
    }
    // Read now, also for the application: the request may have other headers
    // by the time it asks.
    final id = request.id;
    final trace = request.traceContext;
    scope.putFirstRecord(
      _logContext,
      LogContext.lazy(
        () => <String, Object?>{
          'request_id': id,
          // The W3C trace context, under OpenTelemetry's names; never the
          // tracestate.
          if (trace != null) ...<String, Object?>{
            'trace_id': trace.traceId,
            'span_id': trace.spanId,
            'parent_span_id': trace.parentId,
          },
        },
      ),
    );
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
///
/// The answer never waits for the work, nor for a report: [onExpired] is
/// told once every expired request has its answer, then the request's token
/// is cancelled, and [onLate] is told when the work ends after all. The
/// token has the same deadline, so that a running query is stopped then,
/// and not up to a second later; whichever notices first gives the answer.
/// Work that ended in time never sees its token cancelled: a stream its
/// handler returned may run for hours.
final class _Deadlines {
  _Deadlines({
    required this.onExpired,
    required this.onLate,
    required this.observed,
    required this.rendered,
  });

  /// A request that ran past its timeout, its work still running.
  final void Function(Request request, Duration timeout) onExpired;

  /// The end of that work, and how long after the timeout it came.
  final void Function(Request request, Duration overrun) onLate;

  /// Told of a response that was waited for and came in time.
  final void Function(Request request, Response response) observed;

  /// A response that was waited for, [observed], or that of its failure.
  final Future<Response> Function(
    Request request,
    Future<Response> pending, {
    bool observed,
  })
  rendered;

  static const Duration _coarseFrom = Duration(seconds: 2);
  static const Duration _interval = Duration(seconds: 1);

  final LinkedList<_Deadline> _pending = LinkedList<_Deadline>();
  Timer? _sweeper;

  /// [chain] with [request], for [timeout] at most. A response it gives at once
  /// came in time: only one that is waited for is watched, and it is
  /// [observed] and never fails.
  ///
  /// The functions for what comes later are made in methods of their own: here
  /// every request would pay for what they hold.
  FutureOr<Response> guard(
    MiddlewareChain chain,
    Duration timeout,
    Request request,
    CancellationToken? token,
  ) {
    final short = timeout < _coarseFrom;
    if (!short) {
      // Before the work: one that holds up the isolate past its timeout and
      // waits only then finds the sweep due.
      _sweeper ??= _startSweeper();
    }
    if (token == null && short) {
      final work = chain.run(request);
      return work is Response ? work : _timed(work, timeout, request);
    }
    final deadline = _Deadline(
      this,
      ServeClock.read() + timeout.inMicroseconds,
      timeout,
      request,
      token,
      Zone.current,
    );
    if (token == null) {
      final response = chain.start(request, deadline);
      if (response != null) {
        return response;
      }
      _pending.add(deadline);
      return deadline.result.future;
    }
    return _cancellable(chain, timeout, request, token, deadline);
  }

  Timer _startSweeper() =>
      Zone.root.run(() => Timer.periodic(_interval, _sweep));

  /// [work], for a [timeout] too short for the sweep.
  Future<Response> _timed(
    Future<Response> work,
    Duration timeout,
    Request request,
  ) => rendered(
    request,
    work.timeout(
      timeout,
      onTimeout: () {
        final at = ServeClock.read();
        void ended() => _late(request, at);
        work.then((_) => ended(), onError: (Object _) => ended());
        _report(request, timeout);
        throw _timedOut(timeout);
      },
    ),
    observed: true,
  );

  /// [chain] with [request], stopped by [token] at the [deadline].
  Future<Response> _cancellable(
    MiddlewareChain chain,
    Duration timeout,
    Request request,
    CancellationToken token,
    _Deadline deadline,
  ) {
    if (timeout < _coarseFrom) {
      deadline.timer = Timer(timeout, () => _expire([deadline]));
    }
    // Pending before the handler starts, whose first query needs to know
    // the time it has. One stopped at the deadline says so before the sweep
    // looks.
    _pending.add(deadline);
    token.expireIn(timeout, null, onPassed: () => _expire([deadline]));
    token
        .run(() async => chain.run(request))
        .then(deadline.answered, onError: deadline.failed);
    return deadline.result.future;
  }

  /// Answers the request of [deadline] with what [error] is rendered as, in
  /// its own zone and never before this turn ends.
  void _fail(_Deadline deadline, Object error, StackTrace stackTrace) =>
      deadline.result.complete(
        deadline.zone.run(
          () => rendered(
            deadline.request,
            Future<Response>.error(error, stackTrace),
          ),
        ),
      );

  /// The work of [deadline] ended: whether that was in time.
  bool _finished(_Deadline deadline) {
    if (deadline.leave()) {
      deadline.timer?.cancel();
      deadline.token?.disarm();
      return true;
    }
    _late(deadline.request, deadline.at);
    return false;
  }

  void _sweep(Timer timer) {
    if (_pending.isEmpty) {
      timer.cancel();
      _sweeper = null;
      return;
    }
    expirePassed();
  }

  void expirePassed() {
    final now = ServeClock.read();
    _expire([
      for (final deadline in _pending)
        if (deadline.at <= now) deadline,
    ]);
  }

  /// Answers the requests of [deadlines] that have no answer yet, all of
  /// them before the first report, then cancels their work.
  void _expire(List<_Deadline> deadlines) {
    final expired = [
      for (final deadline in deadlines)
        if (deadline.leave()) deadline,
    ];
    for (final deadline in expired) {
      deadline.timer?.cancel();
      _fail(deadline, _timedOut(deadline.timeout), StackTrace.current);
    }
    for (final deadline in expired) {
      // In the request's zone, which has its open waits and log context.
      deadline.zone.run(() {
        _report(deadline.request, deadline.timeout);
        // After the report, which reads what the work waits on.
        deadline.token?.cancel(HttpKernel._pastTimeout(deadline.timeout));
      });
    }
  }

  /// A report that throws must neither keep the others from theirs nor
  /// end the isolate from the sweep's timer.
  void _report(Request request, Duration timeout) {
    try {
      onExpired(request, timeout);
    } on Object catch (error, stackTrace) {
      Zone.current.print(
        '[daravel] Reporting a timeout failed: $error\n$stackTrace',
      );
    }
  }

  void _late(Request request, int at) {
    try {
      onLate(request, Duration(microseconds: ServeClock.read() - at));
    } on Object catch (error, stackTrace) {
      Zone.current.print(
        '[daravel] Reporting a timeout failed: $error\n$stackTrace',
      );
    }
  }

  static ServiceUnavailableHttpException _timedOut(Duration timeout) =>
      ServiceUnavailableHttpException(
        'The request did not complete within ${readyTimeoutText(timeout)}.',
      );
}

/// A request and the time it has, while its work is waited for.
final class _Deadline extends LateAnswer with LinkedListEntry<_Deadline> {
  _Deadline(
    this.deadlines,
    this.at,
    this.timeout,
    this.request,
    this.token,
    this.zone,
  );

  final _Deadlines deadlines;

  /// By [ServeClock].
  final int at;
  final Duration timeout;
  final Request request;

  /// What the request's work runs under, when it is to be cancelled.
  final CancellationToken? token;

  /// The request's zone; the sweep runs outside any request.
  final Zone zone;

  /// For a timeout the sweep is too coarse for.
  Timer? timer;

  /// Completed as the last thing of a turn, or with a future: what waits for
  /// it may go on at once.
  late final Completer<Response> result = Completer<Response>.sync();

  /// The work ended with [response].
  @override
  void answered(Response response) {
    if (deadlines._finished(this)) {
      try {
        deadlines.observed(request, response);
      } catch (error, stackTrace) {
        deadlines._fail(this, error, stackTrace);
        return;
      }
      result.complete(response);
    }
  }

  @override
  void failed(Object error, StackTrace stackTrace) {
    if (deadlines._finished(this)) {
      deadlines._fail(this, error, stackTrace);
    }
  }

  /// Takes it off the pending ones: whether it was still among them.
  bool leave() {
    if (list == null) {
      return false;
    }
    unlink();
    return true;
  }
}
