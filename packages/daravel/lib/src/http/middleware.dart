import 'dart:async';

import 'package:meta/meta.dart';

import '../foundation/container.dart';
import '../routing/router.dart';
import '../support/request_id.dart';
import 'middleware/trust_proxies.dart';
import 'middleware_chain.dart';
import 'request.dart';
import 'response.dart';

/// Continues the pipeline with [request] and yields the downstream response.
typedef Next = Future<Response> Function(Request request);

/// Builds a middleware from alias parameters (`'throttle:60,1'` → `[60, 1]`).
typedef MiddlewareFactory = Middleware Function(List<String> params);

/// Onion-style middleware (BLUEPRINT_V2 §7.2.4).
abstract interface class Middleware {
  /// Handles [request]: return a response, or call [next] to continue.
  Future<Response> handle(Request request, Next next);
}

/// Middleware with work to do after the response has been sent to the
/// client (Laravel's `terminate()`), such as flushing logs or metrics.
abstract interface class TerminableMiddleware implements Middleware {
  /// Runs after the response is sent (Laravel's terminable middleware).
  FutureOr<void> terminate(Request request, Response response);
}

/// Route middleware that runs before route bindings, as the entries above
/// `SubstituteBindings` in Laravel's `$middlewarePriority` (the same from 8
/// to 13): cookies, the session, authentication and rate limits. So a guest
/// gets 401 rather than a 404 that tells which records exist, and a binder
/// can use the authenticated user. The bindings run right after the last of
/// these on a route, or first when it has none.
abstract interface class RunsBeforeBindings implements Middleware {}

/// Middleware that reads what the route bindings bound, as `can` does (the
/// entries below `SubstituteBindings` in Laravel's `$middlewarePriority`).
/// It runs after every [RunsBeforeBindings] of its route, wherever the
/// route names it.
abstract interface class RunsAfterBindings implements Middleware {
  /// The names of the route parameters it reads.
  List<String> get boundParameters;
}

/// The middleware before the bindings that Laravel's `$middlewarePriority`
/// names, in the order they run on a route ([PrioritizedMiddleware]).
enum MiddlewarePriority {
  /// Laravel's `EncryptCookies`.
  encryptCookies,

  /// Laravel's `StartSession`.
  startSession,

  /// Laravel's `AuthenticatesRequests` (`auth`).
  authenticate,

  /// Laravel's `ThrottleRequests` (`throttle`).
  throttle,

  /// Laravel's `AuthenticatesSessions` (`auth.session`).
  authenticateSession,
}

/// Route middleware with a place in Laravel's order: on a route it runs
/// before those with a later [priority], in whatever order the route names
/// them. A middleware of an application that authenticates in place of
/// `auth` implements this, as one in Laravel implements
/// `AuthenticatesRequests`.
abstract interface class PrioritizedMiddleware implements RunsBeforeBindings {
  /// Its place.
  MiddlewarePriority get priority;
}

/// Middleware backed by a closure.
final class FunctionalMiddleware implements Middleware {
  /// Middleware from a function: `FunctionalMiddleware((request, next) =>
  /// ...)`.
  const FunctionalMiddleware(this._handler);

  final Future<Response> Function(Request request, Next next) _handler;

  @override
  Future<Response> handle(Request request, Next next) =>
      _handler(request, next);
}

/// Runs a list of middleware around a core handler.
final class MiddlewarePipeline {
  const MiddlewarePipeline._();

  /// Executes [middleware] in order (first = outermost) around [core].
  ///
  /// With [rescue], an exception becomes a response at the layer that
  /// threw it, as `Illuminate\Pipeline\Pipeline::carry()`, so every outer
  /// middleware still finishes: the session is saved, cookies are
  /// encrypted, rate limit headers are added. A `try` around `next`
  /// therefore catches nothing: look at [Response.exception] instead.
  static Future<Response> run(
    List<Middleware> middleware,
    Request request,
    Next core, {
    Future<Response> Function(Object error, StackTrace stack, Request req)?
    rescue,
  }) {
    Next guarded(Next step) => rescue == null
        ? step
        : (Request req) async {
            try {
              return await step(req);
            } catch (error, stackTrace) {
              return (await rescue(
                error,
                stackTrace,
                req,
              )).withException(error);
            }
          };
    var next = guarded(core);
    for (final layer in middleware.reversed) {
      final downstream = next;
      next = guarded((Request req) => layer.handle(req, downstream));
    }
    return next(request);
  }
}

/// Global middleware stack, aliases, groups and priority, configured via
/// `ApplicationBuilder.withMiddleware`.
///
/// Route middleware entries may be [Middleware] instances, alias names
/// (`'auth'`), parameterised aliases (`'throttle:60,1'`) or group names.
final class MiddlewareRegistry {
  final List<Middleware> _global = <Middleware>[];
  final Map<String, MiddlewareFactory> _aliases = <String, MiddlewareFactory>{};
  final Map<String, List<Object>> _groups = <String, List<Object>>{};
  List<Type> _priority = const <Type>[];

  /// Whether a POST may become PUT, PATCH or DELETE, as in Laravel. Turn it
  /// off for a POST route that streams a form body with
  /// `request.bodyStream()`: the override reads form bodies.
  bool methodOverride = true;

  /// Global middleware in execution order.
  List<Middleware> get global => List.unmodifiable(_global);

  /// The proxies [trustProxies] set (`['*']` for every peer), or null to
  /// read `TRUSTED_PROXIES`.
  List<String>? get trustedProxies => _trustedProxies;
  List<String>? _trustedProxies;

  /// The headers [trustProxies] set, or null to read `TRUSTED_HEADERS`.
  Set<ForwardedHeader>? get trustedHeaders => _trustedHeaders;
  Set<ForwardedHeader>? _trustedHeaders;

  /// Trusts the proxies [at] for the forwarded [headers], as Laravel's
  /// `$middleware->trustProxies(at:, headers:)`: `'*'` for every peer, or
  /// addresses and CIDR ranges (a list, or a comma-separated string). The
  /// application mounts a [TrustProxiesMiddleware] first in the global
  /// stack (after metrics), unless it mounts one itself in the global
  /// stack: one in a group or on a route runs as well. What is not given
  /// here comes from `TRUSTED_PROXIES` and `TRUSTED_HEADERS`; an empty
  /// [at] trusts no proxy, whatever `TRUSTED_PROXIES` says. A bad address
  /// throws a [FormatException] here.
  void trustProxies({Object? at, Set<ForwardedHeader>? headers}) {
    if (at != null) {
      _trustedProxies = List.unmodifiable(
        TrustProxiesMiddleware.parseProxies(at),
      );
    }
    if (headers != null) {
      _trustedHeaders = Set.unmodifiable(headers);
    }
  }

  List<Middleware>? _ordered;

  /// [global] sorted by priority; computed once, not per request.
  List<Middleware> get orderedGlobal =>
      _ordered ??= List.unmodifiable(applyPriority(_global));

  /// Registered alias names.
  Iterable<String> get aliases => _aliases.keys;

  /// Registered group names.
  Iterable<String> get groups => _groups.keys;

  /// The entries of group [name] (alias strings or middleware), or empty.
  List<Object> groupEntries(String name) =>
      List.unmodifiable(_groups[name] ?? const <Object>[]);

  /// Appends [middleware] to the global stack.
  void use(List<Middleware> middleware) {
    _global.addAll(middleware);
    _ordered = null;
  }

  /// Inserts [middleware] at the front of the global stack.
  void prepend(Middleware middleware) {
    _global.insert(0, middleware);
    _ordered = null;
  }

  /// Inserts [middleware] right after the first global middleware of type
  /// [T] (or at the front when none exists).
  void insertAfter<T extends Middleware>(Middleware middleware) {
    final index = _global.indexWhere((m) => m is T);
    _global.insert(index + 1, middleware);
    _ordered = null;
  }

  /// Removes every global middleware of type [T].
  void remove<T extends Middleware>() {
    _global.removeWhere((m) => m is T);
    _ordered = null;
  }

  /// Where a guest is sent, as [redirectGuestsTo] set it.
  String? Function(Request request)? _guestRedirect;

  /// Sends a guest that the `auth` middleware refuses to [target] when the
  /// request does not expect JSON (Laravel's `redirectGuestsTo`): a path or
  /// URL, or a `String? Function(Request request)` that picks one (`null`
  /// keeps the `401`). Without it, a guest goes to the route named `login`
  /// when there is one, as in Laravel, and gets the `401` otherwise. A
  /// request that expects JSON always gets the `401`.
  void redirectGuestsTo(Object target) {
    _guestRedirect = switch (target) {
      final String path => (_) => path,
      final String? Function(Request) resolve => resolve,
      _ => throw ArgumentError.value(
        target,
        'target',
        'A path, or a String? Function(Request request)',
      ),
    };
  }

  /// Where [redirectGuestsTo] sends the guest of [request], or `null` when
  /// it was not called or its function gives none.
  String? guestRedirect(Request request) => _guestRedirect?.call(request);

  /// Whether [redirectGuestsTo] was called.
  bool get redirectsGuests => _guestRedirect != null;

  /// Registers an alias resolving to a fixed instance (`'auth'`).
  void alias(String name, Middleware middleware) =>
      _aliases[name] = (_) => middleware;

  /// Registers an alias whose instance is built from parameters
  /// (`'throttle:60,1'` → `factory(['60', '1'])`).
  void aliasFactory(String name, MiddlewareFactory factory) =>
      _aliases[name] = factory;

  /// Registers a named group of entries (`'api'` → `[...]`).
  void group(String name, List<Object> entries) =>
      _groups[name] = List<Object>.of(entries);

  /// Orders resolved middleware by type: types listed here run first, in
  /// this order; other middleware keeps its relative order afterwards: on a
  /// route the one of Laravel's `$middlewarePriority`
  /// ([PrioritizedMiddleware], [RunsAfterBindings]), which needs no call.
  void priority(List<Type> order) {
    _priority = List<Type>.of(order);
    _ordered = null;
  }

  /// Resolves a single entry (instance, alias, `alias:params` or group).
  List<Middleware> resolve(Object entry) => <Middleware>[
    for (final member in expand(entry)) member.middleware,
  ];

  /// The middleware [entry] stands for, one by one: an instance or an alias
  /// gives one, a group one for each of its entries (and of the groups
  /// among them). Each comes with the `entry` that names it (the instance,
  /// or the alias as it is written), the `middleware` it resolves to and
  /// the `parameters` of the alias as its factory gets them, joined again
  /// (`'60,1'` for `'throttle:60, 1'`): `null` for an instance and for an
  /// alias written without `:`.
  List<({Object entry, Middleware middleware, String? parameters})> expand(
    Object entry,
  ) {
    if (entry is Middleware) {
      return [(entry: entry, middleware: entry, parameters: null)];
    }
    if (entry is String) {
      final group = _groups[entry];
      if (group != null) {
        return [for (final item in group) ...expand(item)];
      }
      final separator = entry.indexOf(':');
      final name = separator == -1 ? entry : entry.substring(0, separator);
      final params = separator == -1
          ? const <String>[]
          : entry
                .substring(separator + 1)
                .split(',')
                .map((p) => p.trim())
                .toList();
      final factory = _aliases[name];
      if (factory == null) {
        throw StateError(
          'Unknown middleware alias or group [$entry]. Register it with '
          "middleware.alias('$name', ...) or middleware.group('$name', [...]) "
          'in withMiddleware().',
        );
      }
      return [
        (
          entry: entry,
          middleware: factory(params),
          parameters: separator == -1 ? null : params.join(','),
        ),
      ];
    }
    throw ArgumentError.value(
      entry,
      'entry',
      'Expected a Middleware instance, an alias or a group name.',
    );
  }

  /// Resolves every entry and applies the configured [priority].
  List<Middleware> resolveAll(List<Object> entries) {
    final resolved = <Middleware>[
      for (final entry in entries) ...resolve(entry),
    ];
    return applyPriority(resolved);
  }

  /// Stable-sorts [middleware] so prioritised types come first.
  List<Middleware> applyPriority(List<Middleware> middleware) =>
      applyPriorityOrder(_priority, middleware);

  /// [middleware] of a route in the order of Laravel's
  /// `$middlewarePriority`, as its `SortedMiddleware` makes it: one that has
  /// to run before the last one named so far goes right before that one, and
  /// what the list does not name stays where it was written. A
  /// [RunsBeforeBindings] without a place in the list only goes before a
  /// [RunsAfterBindings].
  @internal
  static List<Middleware> inLaravelOrder(List<Middleware> middleware) {
    final after = MiddlewarePriority.values.length;
    final sorted = List<Middleware>.of(middleware);
    var last = 0;
    var lastRank = -1;
    for (var i = 0; i < sorted.length; i++) {
      final layer = sorted[i];
      final int rank;
      if (layer is PrioritizedMiddleware) {
        rank = layer.priority.index;
      } else if (layer is RunsAfterBindings) {
        rank = after;
      } else if (layer is RunsBeforeBindings && lastRank == after) {
        rank = after - 1;
      } else {
        continue;
      }
      if (rank < lastRank) {
        sorted
          ..removeAt(i)
          ..insert(last, layer);
        // From the start again, as Laravel does: it may have to go further.
        i = -1;
        last = 0;
        lastRank = -1;
        continue;
      }
      last = i;
      lastRank = rank;
    }
    return sorted;
  }

  /// The order [priority] set last; a later call sets another list, so
  /// this one stays as it is.
  @internal
  List<Type> get priorityOrder => _priority;

  /// [applyPriority] with [order], a [priorityOrder] taken earlier.
  @internal
  List<Middleware> applyPriorityOrder(
    List<Type> order,
    List<Middleware> middleware,
  ) {
    if (order.isEmpty) {
      return middleware;
    }
    int rank(Middleware m) {
      final index = order.indexOf(m.runtimeType);
      return index == -1 ? order.length : index;
    }

    final indexed = middleware.indexed.toList()
      ..sort((a, b) {
        final byRank = rank(a.$2).compareTo(rank(b.$2));
        return byRank != 0 ? byRank : a.$1.compareTo(b.$1);
      });
    return <Middleware>[for (final (_, m) in indexed) m];
  }
}

/// Echoes the request id as `x-request-id` on every response.
///
/// The id is [Request.id], which the server generates for every request
/// with `RequestId.generate`. An `X-Request-Id` header from the client is
/// not read: the response carries the server's id, never the client's.
/// The one exception is opt-in: with `REQUEST_ID_TRUST_HEADER` set, a
/// valid id that a proxy `TrustProxiesMiddleware` trusts sent in that
/// header replaces the server's ([Request.applyForwardedId]); the response
/// then carries the proxy's. The kernel puts the same id in the log
/// context as `request_id`, with or without this middleware.
final class RequestIdMiddleware implements MiddlewareStep {
  /// Creates the middleware; it holds no state.
  const RequestIdMiddleware();

  @override
  Future<Response> handle(Request request, Next next) =>
      runStep(this, request, next);

  @internal
  @override
  Response? before(Request request) => null;

  @internal
  @override
  Response after(Request request, Response response) {
    final id = request.id;
    if (response.isOwn) {
      RequestId.isLast(id)
          ? response.headers.setOwn('x-request-id', id)
          : response.headers.setChecked('x-request-id', id);
      return response;
    }
    return response.withHeader('x-request-id', id);
  }
}

/// Where a guest is sent (Laravel's `redirect()->guest()` target), or
/// `null` to answer `401`: never for a request that expects JSON; else
/// [redirectTo] (an `AuthenticationException`'s own), the target of
/// [MiddlewareRegistry.redirectGuestsTo], or the route named `login`.
String? guestRedirectFor(Request request, {String? redirectTo}) {
  if (request.expectsJson) {
    return null;
  }
  if (redirectTo != null) {
    return redirectTo;
  }
  // Once per request: the `auth` middleware asks, then the renderer.
  final known = request.attributes[_guestRedirectAttribute];
  if (known is (String?,)) {
    return known.$1;
  }
  final container = Container.currentOrNull;
  final registry = container?.tryMake<MiddlewareRegistry>();
  final router = container?.tryMake<Router>();
  final target = registry != null && registry.redirectsGuests
      ? registry.guestRedirect(request)
      : router != null && router.has('login')
      ? router.url('login')
      : null;
  request.attributes[_guestRedirectAttribute] = (target,);
  return target;
}

const String _guestRedirectAttribute = 'daravel.guest_redirect';
