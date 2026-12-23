import '../database/orm/model.dart';
import '../database/orm/model_definition.dart';
import '../http/middleware.dart';
import 'route_entry.dart';

/// What the kernel does with a request ([RouteExplanation.outcome]).
enum RouteOutcome {
  /// A route answers it.
  matched,

  /// No route matches a `GET` or `HEAD` request: the fallback route
  /// (`Router.fallback`) answers it.
  fallback,

  /// No route matches an `OPTIONS` request, but routes answer other
  /// methods of the path: the kernel answers `200` with `Allow`.
  automaticOptions,

  /// Routes answer the path, not with this method: `405`.
  methodNotAllowed,

  /// No route answers the path: `404`.
  notFound,

  /// No route matches and `withUpstream` forwards the request to the
  /// upstream application, which answers instead of the `404` or `405`.
  upstream,
}

/// Why a route of the request's path shape did not answer it
/// ([RouteCandidate.rejection]).
enum RouteRejection {
  /// It answers other methods.
  method,

  /// A parameter does not match its constraint (`where`, or a router-wide
  /// `Router.pattern`).
  constraint,

  /// Its domain does not match the host.
  domain,
}

/// Where a parameter of the matched route comes from.
enum RouteParameterSource {
  /// A segment of the path.
  path,

  /// A parameter of the route's domain (`{tenant}.example.com`).
  host,

  /// The default value of an optional parameter (`RouteEntry.defaults`).
  defaultValue,
}

/// Whether a configured middleware runs for the request.
enum MiddlewareStatus {
  /// It runs.
  runs,

  /// `RouteEntry.withoutMiddleware` leaves it out.
  excluded,

  /// An earlier entry already names the same middleware.
  duplicate,

  /// A refused model key stops dispatch before this layer.
  unreachable,
}

/// Where a middleware of a request comes from
/// ([MiddlewareExplanation.origin]).
enum MiddlewareOrigin {
  /// The global middleware (`withMiddleware`, `MiddlewareRegistry.use`),
  /// for every request.
  global,

  /// A `Router.group` around the route, or the `web` group
  /// `withRouting(web:)` mounts its routes in.
  group,

  /// The route's own `RouteEntry.middleware`.
  route,

  /// The route model bindings (Laravel's `SubstituteBindings`), which the
  /// kernel runs after the last `RunsBeforeBindings` middleware.
  bindings,
}

/// One middleware a route names, as `Router.compile` resolved it
/// ([RouteEntry.middlewareSources]): what runs, what
/// `withoutMiddleware` left out, and what ran once already.
final class RouteMiddlewareSource {
  /// One middleware of a route, recorded by `Router.compile`.
  const RouteMiddlewareSource({
    required this.entry,
    required this.middleware,
    required this.declared,
    required this.fromGroup,
    required this.group,
    required this.status,
  });

  /// The alias as written (`'throttle:60,1'`) or the instance.
  final Object entry;

  /// The middleware [entry] resolved to.
  final Middleware middleware;

  /// The entry the route or its group names: [entry] itself, or the
  /// middleware group (`'web'`) that holds it.
  final Object declared;

  /// Whether a `Router.group` around the route (or the `web` group of
  /// `withRouting(web:)`) names it, rather than the route itself.
  final bool fromGroup;

  /// The middleware group ([declared]) that holds it, or `null`.
  final String? group;

  /// Whether it runs, and why not.
  final MiddlewareStatus status;
}

/// A route of the request's path shape that did not answer it, and why
/// ([RouteExplanation.candidates]).
final class RouteCandidate {
  /// A route rejected for [rejection].
  const RouteCandidate({
    required this.route,
    required this.parameters,
    required this.rejection,
    this.parameter,
    this.value,
    this.pattern,
  });

  /// The route.
  final RouteEntry route;

  /// What its path captured.
  final Map<String, String> parameters;

  /// Why it did not answer.
  final RouteRejection rejection;

  /// The parameter whose constraint failed ([RouteRejection.constraint]).
  final String? parameter;

  /// The value of [parameter].
  final String? value;

  /// The constraint [value] does not match.
  final String? pattern;

  /// For `toJson` of the explanation.
  Map<String, Object?> toJson() => <String, Object?>{
    'name': route.routeName,
    'methods': route.methods,
    'uri': route.path,
    'domain': route.domainPattern?.source,
    'rejection': rejection.name,
    if (rejection == RouteRejection.constraint) ...<String, Object?>{
      'parameter': parameter,
      'value': value,
      'pattern': pattern,
    },
  };
}

/// A parameter of the matched route ([RouteExplanation.parameterDetails]).
final class RouteParameterExplanation {
  /// A parameter with its value, origin and constraint.
  const RouteParameterExplanation({
    required this.name,
    required this.value,
    required this.source,
    this.constraint,
    this.constraintFromPattern = false,
  });

  /// The name.
  final String name;

  /// The value the route gets.
  final String value;

  /// Where [value] comes from.
  final RouteParameterSource source;

  /// The constraint checked at lookup, or `null` for defaults and
  /// unconstrained captures.
  final String? constraint;

  /// Whether [constraint] is a router-wide `Router.pattern` rather than
  /// the route's own `where`.
  final bool constraintFromPattern;

  /// For `toJson` of the explanation.
  Map<String, Object?> toJson() => <String, Object?>{
    'name': name,
    'value': value,
    'source': source.name,
    'constraint': constraint,
    'constraintFrom': constraint == null
        ? null
        : constraintFromPattern
        ? 'pattern'
        : 'route',
  };
}

/// A binding described by `Router.explainBindings` without looking up a
/// model or invoking a resolver. Typed keys use the model's `IdType.parse`.
final class RouteBindingExplanation {
  /// A binding of [parameter].
  const RouteBindingExplanation({
    required this.parameter,
    required this.value,
    this.model,
    this.column,
    this.scoped = false,
    this.withTrashed = false,
    this.refused = false,
    this.missingHandler = false,
    this.orFail = true,
  });

  /// The route parameter.
  final String parameter;

  /// Its value.
  final String value;

  /// The model of `Router.bindModel`; `null` for a `Router.bind` resolver.
  final ModelDefinition<Model>? model;

  /// The column the model is looked up by: the `{post:slug}` column, or
  /// the primary key.
  final String? column;

  /// Whether the model is looked up through the model bound before it
  /// (`scopeBindings`, or a `{post:slug}` column after a bound model).
  /// `null` when this depends on a custom resolver returning a model.
  final bool? scoped;

  /// Whether soft deleted models are found too (`withTrashed`).
  final bool withTrashed;

  /// Whether [value] cannot be the primary key ([column] is it, and an
  /// integer or typed key does not parse). Binding stops before the model
  /// lookup and the request gets a `404` or the [missingHandler] response.
  final bool refused;

  /// Whether the route has a `RouteEntry.missing` handler, which answers
  /// instead of the `404` when the model is missing.
  final bool missingHandler;

  /// For a `Router.bind` resolver, whether a `null` result answers `404`.
  final bool orFail;

  /// For `toJson` of the explanation.
  Map<String, Object?> toJson() => <String, Object?>{
    'parameter': parameter,
    'value': value,
    'model': model?.morphClass,
    'table': model?.table,
    'column': column,
    'scoped': scoped,
    'withTrashed': withTrashed,
    'refused': refused,
    'missingHandler': missingHandler,
    'orFail': orFail,
  };
}

/// One middleware of a request ([RouteExplanation.middleware]).
final class MiddlewareExplanation {
  /// A middleware with its [origin] and [status].
  const MiddlewareExplanation({
    required this.label,
    required this.middleware,
    required this.origin,
    required this.status,
    this.group,
  });

  /// The alias as written (`'throttle:60,1'`), or the type of an instance.
  final String label;

  /// The middleware.
  final Middleware middleware;

  /// Where it comes from.
  final MiddlewareOrigin origin;

  /// The middleware group that holds it (`'web'`), or `null`.
  final String? group;

  /// Whether it runs, and why not.
  final MiddlewareStatus status;

  /// For `toJson` of the explanation.
  Map<String, Object?> toJson() => <String, Object?>{
    'middleware': label,
    'origin': origin.name,
    'group': group,
    'status': status.name,
  };
}

/// Why a request matches a route, misses, or runs the middleware it runs,
/// from the router's own lookup and the kernel's own middleware
/// resolution (`HttpKernel.explain`, `dartisan route:explain`).
final class RouteExplanation {
  /// An explanation; `HttpKernel.explain` builds it.
  const RouteExplanation({
    required this.method,
    required this.path,
    required this.host,
    required this.outcome,
    required this.route,
    required this.parameters,
    required this.parameterDetails,
    required this.bindings,
    required this.middleware,
    required this.allowedMethods,
    required this.candidates,
    required this.fallbackRegistered,
  });

  /// The request's method, upper-cased.
  final String method;

  /// The request's path.
  final String path;

  /// The request's host, `null` when none was given.
  final String? host;

  /// What the kernel does with the request.
  final RouteOutcome outcome;

  /// The route that answers ([RouteOutcome.matched]) or the fallback route
  /// ([RouteOutcome.fallback]); `null` otherwise.
  final RouteEntry? route;

  /// The parameters the route gets, default values included, in the order
  /// the bindings resolve them.
  final Map<String, String> parameters;

  /// [parameters] with their origin and constraint.
  final List<RouteParameterExplanation> parameterDetails;

  /// Bindings in order, up to and including the first refused key.
  final List<RouteBindingExplanation> bindings;

  /// The configured middleware in order, including any made unreachable
  /// by a refused binding, followed by those the route
  /// names that do not run ([MiddlewareStatus.excluded] and
  /// [MiddlewareStatus.duplicate]).
  final List<MiddlewareExplanation> middleware;

  /// The methods routes answer the path with (`Allow` of a `405`).
  final List<String> allowedMethods;

  /// For a request no route answers ([outcome] is not
  /// [RouteOutcome.matched]): the routes of the path's shape and why each
  /// did not answer.
  final List<RouteCandidate> candidates;

  /// Whether a fallback route answers on the host; it answers `GET` and
  /// `HEAD` requests only.
  final bool fallbackRegistered;

  /// Whether a route answers ([RouteOutcome.matched]).
  bool get isMatch => outcome == RouteOutcome.matched;

  /// The status the kernel answers without running a route: `200` for
  /// [RouteOutcome.automaticOptions], `405` and `404`; `null` when a route,
  /// the fallback or the upstream answers.
  int? get status => switch (outcome) {
    RouteOutcome.automaticOptions => 200,
    RouteOutcome.methodNotAllowed => 405,
    RouteOutcome.notFound => 404,
    RouteOutcome.matched ||
    RouteOutcome.fallback ||
    RouteOutcome.upstream => null,
  };

  /// A description of [route]'s action: its `RouteEntry.action`, else
  /// `Closure` (a WebSocket route: `WebSocket`).
  static String actionOf(RouteEntry route) =>
      route.actionName ?? (route.isWebSocket ? 'WebSocket' : 'Closure');

  /// The explanation as JSON. `dartisan route:explain --json` adds
  /// `request.hostFrom` to identify the source of the host.
  Map<String, Object?> toJson() {
    final route = this.route;
    return <String, Object?>{
      'request': <String, Object?>{
        'method': method,
        'path': path,
        'host': host,
      },
      'outcome': outcome.name,
      'status': status,
      'route': route == null
          ? null
          : <String, Object?>{
              'name': route.routeName,
              'methods': route.methods,
              'uri': route.path,
              'action': actionOf(route),
              'domain': route.domainPattern?.source,
              'fallback': route.isFallback,
            },
      'parameters': [for (final p in parameterDetails) p.toJson()],
      'bindings': [for (final b in bindings) b.toJson()],
      'middleware': [for (final m in middleware) m.toJson()],
      'allowedMethods': allowedMethods,
      'candidates': [for (final c in candidates) c.toJson()],
      'fallback': <String, Object?>{
        'registered': fallbackRegistered,
        'answers': outcome == RouteOutcome.fallback,
      },
    };
  }
}
