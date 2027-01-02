import 'dart:async';

import 'package:meta/meta.dart';

import '../http/middleware.dart';
import '../http/request.dart';
import '../support/idempotent_middleware.dart';
import '../validation/form_request.dart';
import '../validation/validated_data.dart';
import 'domain_pattern.dart';
import 'radix_tree.dart';
import 'route_explanation.dart';

/// A route handler. May return a `Response`, a `Responsable`, a JSON-able
/// value (`Map`, `List`, `num`, `bool`, `JsonSerializable`), a `String`
/// (text) or `null` (empty 200).
typedef Handler = FutureOr<Object?> Function(Request request);

/// A route handler that receives the validated input [D] of the route's
/// form request (`Router.postValidated` and its relatives).
typedef ValidatedHandler<D extends ValidatedData> = FutureOr<Object?> Function(
  Request request,
  D data,
);

/// Well-known parameter patterns (Laravel `whereNumber`, `whereUuid`, ...).
abstract final class RoutePatterns {
  /// Digits only.
  static final RegExp number = RegExp(r'^[0-9]+$');

  /// Letters only.
  static final RegExp alpha = RegExp(r'^[a-zA-Z]+$');

  /// Letters and digits only.
  static final RegExp alphaNumeric = RegExp(r'^[a-zA-Z0-9]+$');

  /// A UUID.
  static final RegExp uuid = RegExp(
    r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
  );

  /// A ULID.
  static final RegExp ulid = RegExp(
    r'^[0-7][0-9A-HJKMNP-TV-Za-hjkmnp-tv-z]{25}$',
  );
}

/// A registered route with fluent configuration (BLUEPRINT_V2 §7.3.2).
final class RouteEntry {
  /// A route; `router.get()` and its siblings create it.
  RouteEntry({
    required this.methods,
    required this.path,
    required this.handler,
    List<Object> middleware = const <Object>[],
    this._namePrefix = '',
    Map<String, RegExp> wheres = const <String, RegExp>{},
    this._scopeBindings,
    String? domain,
  }) : _middleware = List<Object>.of(middleware),
       _inherited = middleware.length,
       _wheres = Map<String, RegExp>.of(wheres),
       _domain = domain == null ? null : DomainPattern(domain),
       _pathFields = _bindingFieldsOf(path);

  /// The columns of `{post:slug}` segments, by parameter. A column goes
  /// into SQL, so only an identifier is accepted.
  Map<String, String> get bindingFields {
    final domain = _domain;
    return domain == null || domain.fields.isEmpty
        ? _pathFields
        : {...domain.fields, ..._pathFields};
  }

  final Map<String, String> _pathFields;
  DomainPattern? _domain;

  /// The host pattern, `null` for any host.
  DomainPattern? get domainPattern => _domain;

  /// Serves this route on [pattern] only: `admin.example.com`, or
  /// `{tenant}.example.com` with the parameter in `request.routeParams`.
  RouteEntry domain(String pattern) {
    _ensureNotDeciding();
    _domain = DomainPattern(pattern);
    return this;
  }

  static final RegExp _oneParameter = RegExp(r'^\{[^{}]+\}$');
  static final RegExp _mixed = RegExp(r'[{}]|^:.*[.:]');

  static Map<String, String> _bindingFieldsOf(String path) {
    for (final segment in RadixTree.splitPath(path)) {
      if (_mixed.hasMatch(segment) && !_oneParameter.hasMatch(segment)) {
        throw ArgumentError(
          'A path segment is fixed text or one parameter, but "$segment" in '
          'the route "$path" is more than that. Take the whole segment as '
          "one parameter (`{file}`), give its form with `where('file', "
          "r'...')`, and divide the value in the handler.",
        );
      }
    }
    final fields = <String, String>{};
    for (final match in RegExp(r'\{([^{}:]+):([^{}]*)\}').allMatches(path)) {
      final column = match[2]!.replaceFirst(RegExp(r'\?$'), '');
      if (!RegExp(r'^[A-Za-z_]\w*$').hasMatch(column)) {
        throw ArgumentError.value(path, 'path', 'Invalid binding column');
      }
      fields[match[1]!] = column;
    }
    return Map.unmodifiable(fields);
  }

  bool? _scopeBindings;
  bool _withTrashed = false;
  Handler? _missing;

  /// `scopeBindings()`: each bound model is looked up through the one before
  /// it, so `/users/{user}/posts/{post}` is a 404 for another user's post.
  RouteEntry scopeBindings() {
    _scopeBindings = true;
    return this;
  }

  /// Turns scoping off, also the one a `{post:slug}` column implies.
  RouteEntry withoutScopedBindings() {
    _scopeBindings = false;
    return this;
  }

  /// Binds soft deleted models too.
  RouteEntry withTrashed() {
    _withTrashed = true;
    return this;
  }

  /// Runs [handler] instead of the 404 when a model is missing.
  RouteEntry missing(Handler handler) {
    _missing = handler;
    return this;
  }

  /// Whether nested model bindings must belong to their parent.
  bool get enforcesScopedBindings => _scopeBindings ?? false;

  /// Whether nested model bindings are not scoped.
  bool get preventsScopedBindings => _scopeBindings == false;

  /// Whether model bindings include soft deleted models.
  bool get includesTrashed => _withTrashed;

  /// The handler answering when a bound model is missing.
  Handler? get missingHandler => _missing;

  /// Upper-cased HTTP methods served by this route.
  final List<String> methods;

  /// Normalized path (`/api/users/{id}`), optional markers preserved.
  final String path;

  /// The handler.
  final Handler handler;

  final List<Object> _middleware;

  /// How many entries of [_middleware], from the start, a group around
  /// the route brought in ([mountIn] too); the rest are the route's own.
  int _inherited;
  List<RouteMiddlewareSource> _sources = const <RouteMiddlewareSource>[];
  final List<Object> _excluded = <Object>[];
  final String _namePrefix;
  final Map<String, RegExp> _wheres;
  final Map<String, Object?> _defaults = <String, Object?>{};
  String? _name;
  List<Middleware> _resolved = const <Middleware>[];
  List<Object>? _active;
  List<Object>? _running;
  List<Middleware>? _withBindings;

  /// What the kernel that dispatches the route last put together for it,
  /// and from which layers.
  @internal
  ({Object kernel, List<Middleware> layers, Object chain})? chain;

  Duration? _timeout;
  int? _bodyLimitBytes;
  bool _isFallback = false;
  bool _isWebSocket = false;
  String? _summary;
  List<String> _tags = const <String>[];
  FormRequest? _formRequest;
  bool _isTyped = false;
  Map<String, Object>? _rules;
  RouteResponse? _response;
  IdempotentMiddleware? _idempotency;
  String? _action;

  /// The form request validating this route ([validates]).
  FormRequest? get formRequest => _formRequest;

  /// Inline validation rules of this route ([rules]).
  Map<String, Object>? get declaredRules => _rules;

  /// The option [idempotent] set, or `null`.
  IdempotentMiddleware? get idempotency => _idempotency;

  /// The declared response ([returns]).
  RouteResponse? get declaredResponse => _response;

  /// The controller action this route stands for ([action]), such as
  /// `PostController@store` (Laravel's route action; written to the OpenAPI
  /// document as `x-daravel-action` and answered by `mcp:serve`).
  String? get actionName => _action;

  /// The rules describing this route's input: the inline [rules], or those
  /// of the [validates] form request evaluated against an empty request
  /// (for documentation; `null` when none are declared or the form
  /// request's rules need a real request).
  Map<String, Object>? documentedRules() {
    final inline = _rules;
    if (inline != null) {
      return inline;
    }
    final form = _formRequest;
    if (form == null) {
      return null;
    }
    try {
      return form.rules(Request.fake(method: methods.first, path: path));
    } on Object {
      return null;
    }
  }

  /// The route name (including any group prefix), if set.
  String? get routeName => _name;

  /// Middleware entries as registered (instances or aliases).
  List<Object> get middlewareEntries => List.unmodifiable(_middleware);

  /// The entries of the middleware that run on this route:
  /// [middlewareEntries] without what [withoutMiddleware] leaves out and
  /// without a middleware an earlier entry already runs (see
  /// [middleware]), in the order they run. A middleware group that loses
  /// an entry, or whose entries do not run in a row, is written out as the
  /// entries it keeps. Before
  /// `Router.compile` resolves them, [middlewareEntries] as registered.
  List<Object> get activeMiddlewareEntries => _active ?? middlewareEntries;

  /// The route middleware that run on this route (global middleware and the
  /// bindings the kernel adds at request time not included), one entry
  /// each, in the order they were registered: the alias as it is written
  /// (`'auth:api'`,
  /// `'throttle:60,1'`) or the instance, with every middleware group, also
  /// a group inside a group, written out as its members, without what
  /// [withoutMiddleware] leaves out and each middleware once (see
  /// [middleware]). `Router.compile` records it while it resolves the
  /// middleware, so reading it calls no middleware factory.
  /// Before the routes compile, [middlewareEntries] as registered (group
  /// names not written out).
  List<Object> get runningMiddlewareEntries => _running ?? middlewareEntries;

  /// Middleware resolved at compile time.
  List<Middleware> get resolvedMiddleware => _resolved;

  /// Every middleware the route names, one entry each, in the order they
  /// were registered (a group's before the route's own), with where it
  /// comes from and whether it runs: what [withoutMiddleware] leaves out
  /// and what an earlier entry already runs are here too. `Router.compile`
  /// records it while it resolves the middleware, so reading it calls no
  /// middleware factory; empty before the routes compile. Global
  /// middleware and the bindings the kernel adds are not included
  /// (`HttpKernel.explain` adds them).
  List<RouteMiddlewareSource> get middlewareSources => _sources;

  /// Parameter constraints (`where`).
  Map<String, RegExp> get constraints => Map.unmodifiable(_wheres);

  /// Default values for optional parameters.
  Map<String, Object?> get defaultValues => _defaults.isEmpty
      ? const <String, Object?>{}
      : Map.unmodifiable(_defaults);

  /// Per-route handler timeout (overrides the server default).
  Duration? get timeoutDuration => _timeout;

  /// Per-route body limit in bytes: it replaces the limits of
  /// `BodyLimitsMiddleware` and the engine, and may be larger than
  /// `HTTP_MAX_BODY`.
  int? get bodyLimitBytes => _bodyLimitBytes;

  /// Whether this is the fallback route.
  bool get isFallback => _isFallback;

  /// Whether this is a WebSocket endpoint ([Router.ws]).
  bool get isWebSocket => _isWebSocket;

  /// Short description (OpenAPI `summary`).
  String? get summaryText => _summary;

  /// Tags (OpenAPI `tags`).
  List<String> get tagList => _tags;

  /// Parameter names in order of appearance (optional markers stripped).
  List<String> get parameterNames => <String>[
    for (final segment in RadixTree.splitPath(path))
      ?RadixTree.paramName(segment) ?? RadixTree.wildcardName(segment),
  ];

  /// Names of the optional parameters.
  List<String> get optionalParameterNames => <String>[
    for (final segment in RadixTree.splitPath(path))
      if (RadixTree.isOptional(segment)) RadixTree.paramName(segment)!,
  ];

  /// Assigns a name (prefixed by the enclosing group name prefix).
  RouteEntry name(String name) {
    _name = '$_namePrefix$name';
    return this;
  }

  /// Puts [entries] before the middleware the route names, as a group
  /// around it would: `withRouting(web:)` mounts the web routes in the
  /// `web` group once they are registered, as `Router.compile` starts.
  @internal
  void mountIn(List<Object> entries) {
    _ensureNotDeciding();
    // The group the decision expanded for this route is what it runs: its
    // factories are not asked again.
    final candidate = _candidate;
    _candidate = null;
    final known =
        candidate != null &&
            entries.length == 1 &&
            entries.single == candidate.group
        ? candidate.members
        : null;
    _middleware.insertAll(0, entries);
    _inherited += entries.length;
    _expanded?.insertAll(0, [
      if (known != null) known else for (final _ in entries) null,
    ]);
  }

  /// The routers whose routes `withRouting(web:)` decides on now, and
  /// those routes (see [whileDeciding]); more than one when a factory
  /// compiles another application's routes.
  static final _decisions = <({Object router, Set<RouteEntry> routes})>[];

  /// Runs [decide], the decision of `withRouting(web:)` on the [routes] of
  /// [router], during which one of them that changes ([middleware],
  /// [withoutMiddleware], [mountIn]) throws, and so does a route
  /// registered on [router]: what was decided on must be what runs.
  /// Middleware factories run then, and must not change those routes;
  /// another router is theirs to change.
  @internal
  static T whileDeciding<T>(
    Object router,
    Iterable<RouteEntry> routes,
    T Function() decide,
  ) {
    _decisions.add((router: router, routes: Set.identity()..addAll(routes)));
    try {
      return decide();
    } finally {
      _decisions.removeLast();
    }
  }

  void _ensureNotDeciding([String? what]) {
    if (_decisions.any((decision) => decision.routes.contains(this))) {
      _refuse(what ?? 'The route $path changed');
    }
  }

  /// Throws, saying that [what] happened, while [whileDeciding] runs on
  /// the routes of [router].
  @internal
  static void refuseWhileDeciding(Object router, String what) {
    if (_decisions.any((decision) => identical(decision.router, router))) {
      _refuse(what);
    }
  }

  static Never _refuse(String what) => throw StateError(
    '$what while withRouting(web:) decided whether to mount the web '
    "routes in the 'web' group: a middleware factory runs then, and "
    'middleware factories must not change routes.',
  );

  /// Appends route middleware (instances, aliases or groups).
  ///
  /// A route runs each middleware once, where it first comes (an outer
  /// group's before the route's own), as Laravel's
  /// `Router::uniqueMiddleware` keeps one of each: the middleware of a
  /// group named again (`'web'` inside the `web` routes of
  /// `withRouting`), an instance listed again, and an alias listed again
  /// with the same parameters (`'throttle:60,1'` twice; `'throttle:30,1'`
  /// is another) run once. Two closures ([FunctionalMiddleware]) are two
  /// middleware, unless they are the same object.
  ///
  /// Daravel's own rules, where Laravel compares the resolved class names
  /// as written: an instance equal to an earlier one of its class (`==`)
  /// counts as the same (Laravel: only the same object), alias parameters
  /// are compared trimmed (`'throttle:60, 1'` is `'throttle:60,1'`; in
  /// Laravel both run), and two aliases of one class are two middleware
  /// unless they hand out the same instance (Laravel resolves both to the
  /// class and keeps one).
  RouteEntry middleware(List<Object> entries) {
    _ensureNotDeciding();
    _middleware.addAll(entries);
    _expanded?.addAll([for (final _ in entries) null]);
    return this;
  }

  /// Leaves middleware out of this route, also what a group of an outer
  /// `router.group` or a middleware group brought in
  /// (`.withoutMiddleware(['csrf'])` on a webhook inside `web`). Each of
  /// [excluded] leaves out what it names, as in Laravel:
  ///
  /// - an alias with parameters (`'throttle:60,1'`): the middleware of its
  ///   class with those parameters, so `'throttle:1,1'` stays. The
  ///   parameters are compared as the alias gets them, split at the commas
  ///   and trimmed;
  /// - an alias without parameters (`'throttle'`), the type [T] or a `Type`
  ///   in the list: every middleware of that class, whatever its
  ///   parameters. It is the class itself, not the classes that extend
  ///   it, which Laravel names too;
  /// - an instance: that instance, or one of its class equal to it (`==`);
  /// - a group name: what each entry of the group names.
  ///
  /// An alias names the class it builds: two aliases of one class name each
  /// other's entries (`'throttle.strict:2,1'` leaves out `'throttle:2,1'`
  /// when both build a `ThrottleMiddleware`), and a bare alias names its
  /// whole class even when it was registered as one configured instance
  /// (`'auth.admin'`, the alias of `AuthenticateMiddleware(['admin'])`,
  /// leaves out `'auth'` as well).
  ///
  /// A closure ([FunctionalMiddleware]) counts as a class of its own. Its
  /// alias names it only when the alias hands out that same closure object
  /// (an alias whose factory builds a new closure per call names none), and
  /// the closure itself names it; the type
  /// (`.withoutMiddleware<FunctionalMiddleware>()`) leaves out every
  /// closure.
  ///
  /// An entry left out stays out, also when [middleware] adds it after this
  /// call, and global middleware is not touched. An alias or group that is
  /// not registered, and an alias that builds nothing from what it is given
  /// (`'can'` without an ability), are refused when the routes compile.
  RouteEntry withoutMiddleware<T extends Middleware>([
    List<Object> excluded = const <Object>[],
  ]) {
    _ensureNotDeciding();
    if (T != Middleware) {
      _excluded.add(T);
    }
    _excluded.addAll(excluded);
    return this;
  }

  /// Constrains [param] to [pattern] (anchored automatically).
  ///
  /// A pattern that allows a slash lets [param] take several segments, as
  /// in Laravel: `/app/{any}` with `where('any', '.*')` answers every path
  /// under `/app/`. A route with a more specific path goes before it.
  RouteEntry where(String param, Object pattern) {
    _wheres[param] = pattern is RegExp ? pattern : RegExp('^(?:$pattern)\$');
    return this;
  }

  /// Constrains [param] to digits.
  RouteEntry whereNumber(String param) => where(param, RoutePatterns.number);

  /// Constrains [param] to letters.
  RouteEntry whereAlpha(String param) => where(param, RoutePatterns.alpha);

  /// Constrains [param] to letters and digits.
  RouteEntry whereAlphaNumeric(String param) =>
      where(param, RoutePatterns.alphaNumeric);

  /// Constrains [param] to a UUID.
  RouteEntry whereUuid(String param) => where(param, RoutePatterns.uuid);

  /// Constrains [param] to a ULID.
  RouteEntry whereUlid(String param) => where(param, RoutePatterns.ulid);

  /// Constrains [param] to one of [values].
  RouteEntry whereIn(String param, List<String> values) =>
      where(param, RegExp('^(?:${values.map(RegExp.escape).join('|')})\$'));

  /// Default values for optional parameters that were not supplied.
  RouteEntry defaults(Map<String, Object?> values) {
    _defaults.addAll(values);
    return this;
  }

  /// Sets a handler timeout; the kernel answers `503` when exceeded.
  RouteEntry timeout(Duration duration) {
    _timeout = duration;
    return this;
  }

  /// Sets the maximum body size accepted by this route. It replaces the
  /// limits of `BodyLimitsMiddleware` and the engine (`HTTP_MAX_BODY`,
  /// `HTTP_MAX_JSON_BODY`, `HTTP_MAX_FORM_BODY`) and may be larger than
  /// any of them.
  RouteEntry bodyLimit(int bytes) {
    _bodyLimitBytes = bytes;
    return this;
  }

  /// OpenAPI metadata: short summary.
  RouteEntry summary(String text) {
    _summary = text;
    return this;
  }

  /// OpenAPI metadata: tags.
  RouteEntry tags(List<String> tags) {
    _tags = List.unmodifiable(tags);
    return this;
  }

  /// Validates every request with [request] before the handler runs (after
  /// the route middleware), like a type-hinted `FormRequest` in Laravel:
  /// `authorize()` false answers 403, invalid input 422. The handler reads
  /// the result with `request.validated()`. The rules also document the
  /// route (`dartisan openapi:generate`, generated clients).
  ///
  /// Of two form requests the last one counts. A route of
  /// `Router.postValidated` and its relatives refuses one of another class
  /// than its own: its handler takes the input of that one. One of the same
  /// class counts, also where that class takes its rules from its constructor.
  RouteEntry validates(FormRequest request) {
    if (_isTyped && request.runtimeType != _formRequest.runtimeType) {
      throw StateError(
        'The handler of route [${methods.join('|')} $path] takes the input '
        'of ${_formRequest.runtimeType}, so ${request.runtimeType} cannot '
        'validate it. Register the route with that form request and a '
        'handler of its input.',
      );
    }
    _formRequest = request;
    return this;
  }

  /// Like [validates] with inline rules (`request.validate(rules)`). Beside a
  /// form request they do not run: they only document the input.
  RouteEntry rules(Map<String, Object> rules) {
    _rules = Map.unmodifiable(rules);
    return this;
  }

  /// Makes a repeated request safe: one that comes again with the same
  /// `Idempotency-Key` header is answered what the first one was (with
  /// `Idempotency-Replayed: true`) and does not run again, so a phone that
  /// lost the answer to `POST /orders` can send it again without a second
  /// order. The client of `dartisan client:flutter` does so by itself.
  ///
  /// - The key is optional; with [required], a request without one is a
  ///   400, as is a malformed key.
  /// - One key runs the handler at most once, whatever it answers but a 4xx.
  ///   An answer below 400 is kept, and so is a 5xx once the handler began
  ///   (it may have written before it failed): to try that again needs a new
  ///   key. After a 4xx, or a failure before the handler, the next request
  ///   runs.
  /// - The answer is kept for [ttl], for one user of one guard, route,
  ///   method and host. A guest is its client address. An application that finds
  ///   its tenant in another way, such as a header, must return it from
  ///   [scope], or give it to `IdempotentMiddleware.tellApart` in the
  ///   middleware that finds it, or users of two tenants with one id share
  ///   their answers.
  /// - The same key with another path, query or body is a 422, and one
  ///   whose first request still runs a 409 with `Retry-After`.
  /// - When the cache [store] (`CACHE_STORE` by default) cannot be reached,
  ///   the answer is a 503 and the handler does not run. A store of your
  ///   own that takes an error for a miss must implement
  ///   `StrictReadCacheStore`, or the handler runs again.
  /// - When what the store kept of the answer is damaged, a repeat is a 409
  ///   without `Retry-After` until [ttl] ends: whether the first request did
  ///   its work is not known.
  ///
  /// It runs after every other middleware of the route, wherever it is
  /// named: a stored answer is only for who may still ask for it, and the
  /// headers and cookies those middleware add are made anew. It runs before
  /// [validates]: the first request may have made the repeat invalid (a
  /// `unique` rule), which must get the answer and not a 422. The
  /// `authorize` of that form request is asked again before a repeat gets
  /// the stored answer; a check inside the handler is not.
  ///
  /// Not for a route whose result is the session (login, logout,
  /// two-factor): a stored answer does not hold the new session.
  ///
  /// It is not exactly-once: the answer is stored after the handler, not in
  /// its database transaction. When the process dies in between, a repeat
  /// after [lockFor] (two seconds or more) runs the handler again. A store
  /// that is down then is tried until it is back, and the key stays taken.
  RouteEntry idempotent({
    bool required = false,
    Duration ttl = const Duration(hours: 24),
    Duration lockFor = const Duration(seconds: 30),
    String? store,
    FutureOr<String?> Function(Request request)? scope,
  }) {
    _ensureNotDeciding();
    if (methods.every(const {'GET', 'HEAD', 'OPTIONS'}.contains)) {
      throw ArgumentError(
        'Route [${methods.join('|')} $path] only reads: repeating it is safe '
        'without idempotent().',
      );
    }
    // A store may count in whole seconds (`database`): a lock of one second
    // can end right after it was taken, before it is extended.
    if (ttl < const Duration(seconds: 1) ||
        lockFor < const Duration(seconds: 2)) {
      throw ArgumentError(
        'idempotent() of route [$path] needs a ttl of at least one second and '
        'a lockFor of at least two.',
      );
    }
    _idempotency = IdempotentMiddleware(
      required: required,
      ttl: ttl,
      lockFor: lockFor,
      store: store,
      scope: scope,
    );
    return this;
  }

  /// Documents the response: [schema] is the JSON Schema of one item (for
  /// example one resource's `toArray`), [shape] says how it is returned
  /// (`{"data": item}`, a collection or one of Laravel's paginators) and
  /// [name] registers it under `components/schemas`.
  ///
  /// So a `JsonResource` answers, under the key that `ResourceWrapping` has.
  /// What does not follow that key, the route has to say:
  /// - a `JsonApiResource` always has `data`: give its [contentType],
  ///   `application/vnd.api+json`;
  /// - a list or a paginator that is no resource is [raw]: `[item, ...]`, or
  ///   `{"current_page": 1, "data": [item, ...], ...}` without `meta`;
  /// - after `ResourceWrapping.disable()`, what has `additional` or
  ///   `withMeta` data beside it is under `data`: give the schema of the whole
  ///   body, with `shape: .raw`.
  RouteEntry returns(
    Map<String, Object?> schema, {
    String? name,
    ResponseShape shape = .item,
    int? status,
    String? contentType,
    bool raw = false,
  }) {
    _response = RouteResponse(
      schema,
      name: name,
      shape: shape,
      status: status,
      contentType: contentType,
      raw: raw,
    );
    return this;
  }

  /// Documents a response that is a file, not JSON (`Response.download`,
  /// `Response.file`, `Excel.download`, a stream): OpenAPI describes a
  /// [contentType] body (`format: binary`) with `Content-Disposition`, and
  /// `dartisan client:flutter` returns its bytes and file name (`ApiFile`)
  /// instead of decoding JSON.
  RouteEntry returnsFile({
    String contentType = 'application/octet-stream',
    int? status,
  }) {
    _response = RouteResponse(
      RouteResponse.binarySchema,
      shape: .raw,
      status: status,
      contentType: contentType,
    );
    return this;
  }

  /// Names the controller action this route stands for
  /// (`PostController@store`), as Laravel's route action does.
  RouteEntry action(String action) {
    _action = action;
    return this;
  }

  /// Marks this route as the fallback. Called by `Router.fallback`.
  void markFallback() => _isFallback = true;

  /// Marks the handler as one that takes the input of the form request the
  /// route has. Called by `Router.postValidated` and its relatives.
  @internal
  void markTyped() => _isTyped = true;

  /// Marks this route as a WebSocket endpoint. Called by `Router.ws`.
  void markWebSocket() => _isWebSocket = true;

  /// Set for a `{path*}` that can tell beforehand that it has nothing for a
  /// path, as `withStatic` for a file that is not there: a route of the same
  /// place whose parameter takes several segments answers it then.
  @internal
  bool Function(Map<String, String> params)? hasNothingFor;

  /// Whether the constraint of [param] may allow a slash, so that the
  /// parameter takes several segments of a path.
  @internal
  bool maySpan(String param, Map<String, RegExp> globalPatterns) {
    final pattern = _wheres[param] ?? globalPatterns[param];
    return pattern != null && _mayMatchSlash(pattern.pattern);
  }

  /// The constraints of the parameters that [maySpan], by parameter, each
  /// for the whole text.
  @internal
  Map<String, RegExp> spanningPatterns(Map<String, RegExp> globalPatterns) {
    if (_wheres.isEmpty && globalPatterns.isEmpty) {
      return const <String, RegExp>{};
    }
    return {
      for (final param in parameterNames)
        if (maySpan(param, globalPatterns))
          param: _whole(_wheres[param] ?? globalPatterns[param]!),
    };
  }

  static RegExp _whole(RegExp pattern) => RegExp(
    '^(?:${pattern.pattern})\$',
    caseSensitive: pattern.isCaseSensitive,
    multiLine: pattern.isMultiLine,
    unicode: pattern.isUnicode,
    dotAll: pattern.isDotAll,
  );

  static final RegExp _patternPart = RegExp(
    r'\\.|\[(?:\\.|[^\]\\])*\]|.',
    dotAll: true,
  );
  static final RegExp _classRange = RegExp(r'([^\\])-\\?(.)', dotAll: true);

  /// An escape for characters among which a slash may be: `\S`, `\x2F`.
  static final RegExp _wideEscape = RegExp(r'\\[SDWPpxuc0]');

  /// Whether a text with a slash may match [source]. Yes where that is not
  /// plain: the pattern itself then decides, for each path.
  static bool _mayMatchSlash(String source) {
    for (final match in _patternPart.allMatches(source)) {
      final part = match[0]!;
      if (part.startsWith('[^')) {
        if (!part.contains('/')) {
          return true;
        }
      } else if (part == '.' ||
          part.contains('/') ||
          part.contains(_wideEscape)) {
        return true;
      } else if (part.length > 2 && part.startsWith('[')) {
        for (final range in _classRange.allMatches(part, 1)) {
          if (range[1]!.compareTo('/') <= 0 && range[2]!.compareTo('/') >= 0) {
            return true;
          }
        }
      }
    }
    return false;
  }

  /// Whether every captured parameter satisfies this route's constraints
  /// (and the router-wide [globalPatterns] for unconstrained parameters).
  bool matchesConstraints(
    Map<String, String> params, [
    Map<String, RegExp> globalPatterns = const <String, RegExp>{},
  ]) {
    // The lookup's hot path: nothing allocated (failedConstraint is the
    // same check, for route:explain).
    if (params.isEmpty || _wheres.isEmpty && globalPatterns.isEmpty) {
      return true;
    }
    for (final entry in params.entries) {
      final pattern = _wheres[entry.key] ?? globalPatterns[entry.key];
      if (pattern != null && !pattern.hasMatch(entry.value)) {
        return false;
      }
    }
    return true;
  }

  /// The first captured parameter that does not satisfy this route's
  /// constraint (or the router-wide [globalPatterns] for an unconstrained
  /// parameter), with its value and that constraint; `null` when every one
  /// does. The same check as [matchesConstraints], which the lookup makes
  /// without allocating; this one is for `Router.candidates`.
  @internal
  ({String parameter, String value, RegExp pattern})? failedConstraint(
    Map<String, String> params, [
    Map<String, RegExp> globalPatterns = const <String, RegExp>{},
  ]) {
    for (final entry in params.entries) {
      final pattern = _wheres[entry.key] ?? globalPatterns[entry.key];
      if (pattern != null && !pattern.hasMatch(entry.value)) {
        return (parameter: entry.key, value: entry.value, pattern: pattern);
      }
    }
    return null;
  }

  /// Resolves aliases into instances, without what [withoutMiddleware]
  /// leaves out, each middleware once (see [middleware]). Called by
  /// `Router.compile`.
  void resolveMiddleware(MiddlewareRegistry registry) {
    _ensureNotDeciding('The route $path was resolved');
    _resolveMiddleware(registry);
  }

  /// The middleware priority when [entryRunningGroup] decided on the
  /// route, which the compile applies: a later factory's does not.
  List<Type>? _priorityAtTurn;

  /// Whether [resolveForCompile] resolved the route for the next compile.
  bool _resolvedEarly = false;

  /// Resolves the route now, at its turn in the compile's order, for the
  /// next `Router.compile` to keep: `withRouting(web:)` resolves the
  /// routes it does not mount while it decides, as the compile would.
  @internal
  void resolveForCompile(MiddlewareRegistry registry) {
    _resolveMiddleware(registry);
    _resolvedEarly = true;
  }

  /// Whether [resolveForCompile] resolved the route for this compile; the
  /// next one resolves it again.
  @internal
  bool takeEarlyResolution() {
    final early = _resolvedEarly;
    _resolvedEarly = false;
    return early;
  }

  void _resolveMiddleware(MiddlewareRegistry registry) {
    final running = <Middleware>[];
    final entries = <Object>[];
    final leaves = <({Object entry, int from})>[];
    // What entryRunningGroup expanded is what runs: a factory is not
    // asked again, and may not answer otherwise. What withoutMiddleware
    // leaves out is decided here, on all the route names now.
    final excluded = _expandExcluded(registry);
    final expanded = _expand(registry);
    final resolved = _resolve(expanded, _Excluded(_excluded, excluded));
    final sources = <RouteMiddlewareSource>[];
    for (final (i, (:declared, :members, :kept, :statuses))
        in resolved.indexed) {
      final group = declared is String && registry.groups.contains(declared)
          ? declared
          : null;
      for (final (j, member) in members.indexed) {
        sources.add(
          RouteMiddlewareSource(
            entry: member.entry,
            middleware: member.middleware,
            declared: declared,
            fromGroup: i < _inherited,
            group: group,
            status: statuses[j],
          ),
        );
      }
      running.addAll(kept.map((member) => member.middleware));
      leaves.addAll(kept.map((member) => (entry: member.entry, from: i)));
    }
    final priority = _priorityAtTurn;
    _priorityAtTurn = null;
    final ordered = registry.applyPriorityOrder(
      priority ?? registry.priorityOrder,
      MiddlewareRegistry.inLaravelOrder(running),
    );
    // Each middleware runs once, so the instance finds its entry.
    final entryOf = Map<Middleware, ({Object entry, int from})>.identity()
      ..addEntries([
        for (final (i, layer) in running.indexed) MapEntry(layer, leaves[i]),
      ]);
    final inOrder = [for (final layer in ordered) entryOf[layer]!];
    for (var at = 0; at < inOrder.length;) {
      final (:declared, :members, :kept, statuses: _) =
          resolved[inOrder[at].from];
      final whole =
          kept.length == members.length &&
          at + kept.length <= inOrder.length &&
          kept.indexed.every(
            (member) =>
                identical(ordered[at + member.$1], member.$2.middleware),
          );
      entries.add(whole ? declared : inOrder[at].entry);
      at += whole ? kept.length : 1;
    }
    final last = _idempotency;
    if (last != null) {
      entries.add(last);
      sources.add(
        RouteMiddlewareSource(
          entry: last,
          middleware: last,
          declared: last,
          fromGroup: false,
          group: null,
          status: MiddlewareStatus.runs,
        ),
      );
    }
    // After the priority: authentication always comes before it.
    _resolved = List.unmodifiable([...ordered, ?last]);
    _active = List.unmodifiable(entries);
    _running = List.unmodifiable([
      for (final leaf in inOrder) leaf.entry,
      ?last,
    ]);
    _sources = List.unmodifiable(sources);
    _withBindings = null;
  }

  /// The members each entry of [_middleware] stands for, as
  /// [entryRunningGroup] expanded them, for the next [resolveMiddleware];
  /// `null` for an entry added since ([mountIn], [middleware]).
  List<List<_Member>?>? _expanded;

  /// The same for the entries of [withoutMiddleware].
  List<List<_Member>?>? _excludedExpanded;

  /// Drops what [entryRunningGroup] expanded: the decision or
  /// `Router.compile` failed, and the next compile expands the route again.
  @internal
  void forgetExpansion() {
    _resolvedEarly = false;
    _priorityAtTurn = null;
    _expanded = null;
    _excludedExpanded = null;
    _candidate = null;
  }

  /// The group [entryRunningGroup] expanded to decide on this route, and
  /// its members, for [mountIn] to keep.
  ({String group, List<_Member> members})? _candidate;

  /// The members each entry the route names stands for: those
  /// [entryRunningGroup] expanded, the others expanded now. Takes them, so
  /// the next call expands again.
  List<List<_Member>> _expand(MiddlewareRegistry registry) {
    final known = _expanded;
    _expanded = null;
    _candidate = null;
    final expanded = <List<_Member>>[];
    // A factory that changes the route fails the iteration, as it always
    // did.
    for (final entry in _middleware) {
      final i = expanded.length;
      expanded.add(
        (known != null && i < known.length ? known[i] : null) ??
            registry.expand(entry),
      );
    }
    return expanded;
  }

  /// What each entry of [withoutMiddleware] stands for, as [_expand] does
  /// for the entries; a type stands for nothing to expand. Expanded before
  /// the entries, so a factory of one that adds middleware to the route
  /// adds it before the route is expanded.
  List<List<_Member>> _expandExcluded(MiddlewareRegistry registry) {
    final known = _excludedExpanded;
    _excludedExpanded = null;
    final expanded = <List<_Member>>[];
    for (final entry in _excluded) {
      final i = expanded.length;
      expanded.add(
        (known != null && i < known.length ? known[i] : null) ??
            switch (entry) {
              Type() => const <_Member>[],
              _ => _Excluded._expand(registry, entry, this),
            },
      );
    }
    return expanded;
  }

  /// Each entry the route names, with the members it stands for
  /// ([expanded], in order) and the ones that run: not left out by
  /// [withoutMiddleware], and not one an earlier entry runs already.
  List<_Resolved> _resolve(List<List<_Member>> expanded, _Excluded without) {
    final seen = <_Member>[];
    return [
      for (var i = 0; i < expanded.length; i++)
        () {
          final declared = _middleware[i];
          final members = expanded[i];
          final kept = <_Member>[];
          final statuses = <MiddlewareStatus>[];
          for (final member in members) {
            if (without.names(member.middleware, member.parameters)) {
              statuses.add(MiddlewareStatus.excluded);
              continue;
            }
            if (seen.any((earlier) => _sameMiddleware(earlier, member))) {
              statuses.add(MiddlewareStatus.duplicate);
              continue;
            }
            seen.add(member);
            kept.add(member);
            statuses.add(MiddlewareStatus.runs);
          }
          return (
            declared: declared,
            members: members,
            kept: kept,
            statuses: statuses,
          );
        }(),
    ];
  }

  /// The first entry of this route that would run a middleware of the
  /// [group] itself, as the route runs it ([resolveMiddleware]: what
  /// [withoutMiddleware] leaves out does not count, and one middleware is
  /// the same instance, one equal to it, or the same alias with the same
  /// parameters); for an empty group, the entry that names it (directly or
  /// through groups). `null` when there is none. For
  /// `withRouting(web:)`, before the routes compile.
  @internal
  Object? entryRunningGroup(MiddlewareRegistry registry, String group) {
    // In the compile's order: what the route leaves out, then the group it
    // would be mounted in, then its own entries.
    final excluded = _expandExcluded(registry);
    final members = registry.expand(group);
    // Kept for the compile: what is decided on is what runs.
    _excludedExpanded = List<List<_Member>?>.of(excluded);
    _candidate = (group: group, members: members);
    if (members.isEmpty) {
      bool reaches(Object entry, Set<String> visited) =>
          entry is String &&
          registry.groups.contains(entry) &&
          visited.add(entry) &&
          (entry == group ||
              registry
                  .groupEntries(entry)
                  .any((inner) => reaches(inner, visited)));
      // Read before the route's factories run, as its entries expand.
      final named = _middleware
          .where((entry) => reaches(entry, <String>{}))
          .firstOrNull;
      final candidate = _candidate;
      _expanded = List<List<_Member>?>.of(_expand(registry));
      _candidate = candidate;
      // After the route's own factories, as the compile applies it.
      _priorityAtTurn = registry.priorityOrder;
      return named;
    }
    final candidate = _candidate;
    final expanded = _expand(registry);
    final resolved = _resolve(expanded, _Excluded(_excluded, excluded));
    _expanded = List<List<_Member>?>.of(expanded);
    _candidate = candidate;
    _priorityAtTurn = registry.priorityOrder;
    for (final (:declared, members: _, :kept, statuses: _) in resolved) {
      if (kept.any(
        (member) => members.any((other) => _sameMiddleware(member, other)),
      )) {
        return declared;
      }
    }
    return null;
  }

  /// Whether [a] and [b] stand for one middleware, which a route runs
  /// once (see [middleware]): the same instance or one of its class equal
  /// to it (`==`), or the same alias with the same parameters
  /// (`'throttle:60,1'` twice, even when its factory builds a new instance
  /// each time).
  static bool _sameMiddleware(_Member a, _Member b) {
    if (identical(a.middleware, b.middleware) ||
        (a.middleware.runtimeType == b.middleware.runtimeType &&
            a.middleware == b.middleware)) {
      return true;
    }
    final (first, second) = (a.entry, b.entry);
    return first is String &&
        second is String &&
        _aliasName(first) == _aliasName(second) &&
        a.parameters == b.parameters;
  }

  static String _aliasName(String entry) {
    final colon = entry.indexOf(':');
    return colon == -1 ? entry : entry.substring(0, colon);
  }

  /// Throws a [StateError] when a middleware that reads a parameter
  /// [isBound] says is bound runs before the bindings, which only an
  /// application's own middleware priority brings about: it would get the
  /// text of the path, and `can` refuse everybody without a word why.
  @internal
  void ensureBindingsPrecedeReaders(bool Function(String param) isBound) {
    final at = _resolved.lastIndexWhere((m) => m is RunsBeforeBindings);
    for (final layer in _resolved.take(at + 1)) {
      if (layer is! RunsAfterBindings) {
        continue;
      }
      for (final param in layer.boundParameters) {
        if (parameterNames.contains(param) && isBound(param)) {
          throw StateError(
            'The route [${methods.join('|')} $path] runs '
            '${layer.runtimeType} before its bindings: it would read the '
            'text of {$param} instead of what is bound to it, as the '
            'bindings run after ${_resolved[at].runtimeType}. The order '
            'comes from middleware.priority() in withMiddleware(): list '
            '${_resolved[at].runtimeType} before ${layer.runtimeType} there, '
            'or leave ${layer.runtimeType} out of it.',
          );
        }
      }
    }
  }

  /// [resolvedMiddleware] with [bindings] in its place: after the last
  /// [RunsBeforeBindings]. Computed once per route.
  List<Middleware> middlewareWithBindings(Middleware bindings) {
    if (_withBindings case final cached?) {
      return cached;
    }
    final at = _resolved.lastIndexWhere((m) => m is RunsBeforeBindings) + 1;
    return _withBindings = List.unmodifiable(<Middleware>[
      ..._resolved.take(at),
      bindings,
      ..._resolved.skip(at),
    ]);
  }

  @override
  String toString() =>
      'RouteEntry(${methods.join('|')} $path'
      '${_name == null ? '' : ' name=$_name'})';
}

/// One middleware a route's entry stands for ([MiddlewareRegistry.expand]).
/// An entry a route names, the members it stands for, those it runs, and
/// what became of each member (in the order of the members).
typedef _Resolved = ({
  Object declared,
  List<_Member> members,
  List<_Member> kept,
  List<MiddlewareStatus> statuses,
});

typedef _Member = ({Object entry, Middleware middleware, String? parameters});

/// What the entries of [RouteEntry.withoutMiddleware] name, as Laravel's
/// `Router::resolveMiddleware` compares them: a class with its parameters,
/// a class whatever its parameters, or an instance.
final class _Excluded {
  /// What [entries] leave out, each standing for the members of
  /// [expanded] at its index (one entry added since is not counted).
  _Excluded(List<Object> entries, List<List<_Member>> expanded) {
    for (var i = 0; i < expanded.length; i++) {
      final entry = entries[i];
      if (entry is Type) {
        _classes.add(entry);
        continue;
      }
      for (final named in expanded[i]) {
        final middleware = named.middleware;
        if (named.parameters case final parameters?) {
          _parameterised.add((middleware, parameters));
        } else if (named.entry is Middleware ||
            middleware is FunctionalMiddleware) {
          _instances.add(middleware);
        } else {
          _classes.add(middleware.runtimeType);
        }
      }
    }
  }

  /// What [entry] stands for. An alias whose factory refuses what it is
  /// given with an `ArgumentError` (`'can'` without an ability) names
  /// nothing: the error says which route and alias, and the forms that name
  /// what it meant. Any other error, and an error from a member of a group
  /// name, passes through as it is.
  static List<({Object entry, Middleware middleware, String? parameters})>
  _expand(MiddlewareRegistry registry, Object entry, RouteEntry route) {
    try {
      return registry.expand(entry);
    } on ArgumentError catch (error, stack) {
      // RangeError and IndexError are ArgumentErrors too: a factory bug,
      // not a refusal.
      if (error.runtimeType != ArgumentError ||
          entry is! String ||
          registry.groups.contains(entry)) {
        rethrow;
      }
      final colon = entry.indexOf(':');
      final alias = colon == -1 ? entry : entry.substring(0, colon);
      final (every, one) = alias == 'can'
          ? ('.withoutMiddleware<AuthorizeMiddleware>()', "'can:ability'")
          : ('.withoutMiddleware<TheMiddleware>()', "'$alias:parameters'");
      // The factory's own words, without the `Invalid argument(s):` prefix
      // the new error adds again.
      final cause = switch (error.message) {
        final String message => message,
        _ => '$error',
      };
      Error.throwWithStackTrace(
        ArgumentError(
          'Route [${route.methods.join('|')} ${route.path}] cannot leave out '
          '[$entry]: the alias builds no middleware from it ($cause). Name '
          'the type to leave out every middleware of its class ($every), or '
          'the alias with the parameters of one entry ($one) to leave out '
          'that entry.',
        ),
        stack,
      );
    }
  }

  final Set<Type> _classes = <Type>{};
  final List<Middleware> _instances = <Middleware>[];
  final List<(Middleware, String)> _parameterised = <(Middleware, String)>[];

  /// Whether [middleware], built from an alias with [parameters] (`null`
  /// without), is left out.
  bool names(Middleware middleware, String? parameters) =>
      _classes.contains(middleware.runtimeType) ||
      _instances.any(
        (named) =>
            identical(named, middleware) ||
            (named.runtimeType == middleware.runtimeType &&
                named == middleware),
      ) ||
      (parameters != null &&
          _parameterised.any(
            (named) =>
                named.$2 == parameters && _sameClass(named.$1, middleware),
          ));

  /// Closures all share one type, so each is a class of its own.
  static bool _sameClass(Middleware named, Middleware middleware) =>
      named is FunctionalMiddleware
      ? identical(named, middleware)
      : named.runtimeType == middleware.runtimeType;
}

/// How a route returns its item schema (see [RouteEntry.returns]).
enum ResponseShape {
  /// `{"data": item}` (a `JsonResource`).
  item,

  /// The item itself, without a `data` wrapper.
  raw,

  /// `{"data": [item, ...]}` (`JsonResource.collection` of a list).
  collection,

  /// `{"data": [...], "links": {...}, "meta": {...}}` from `paginate()`.
  paginated,

  /// The same envelope from `simplePaginate()`.
  simplePaginated,

  /// The same envelope from `cursorPaginate()`.
  cursorPaginated,
}

/// A documented route response (see [RouteEntry.returns]).
final class RouteResponse {
  /// A documented response of the route.
  const RouteResponse(
    this.schema, {
    this.name,
    this.shape = ResponseShape.item,
    this.status,
    this.contentType,
    this.raw = false,
  });

  /// The schema of a file body: `{"type": "string", "format": "binary"}`.
  static const Map<String, Object?> binarySchema = {
    'type': 'string',
    'format': 'binary',
  };

  /// JSON Schema of one item.
  final Map<String, Object?> schema;

  /// The media type of the body, when it is not `application/json`
  /// (see [RouteEntry.returnsFile]).
  final String? contentType;

  /// Whether the route returns the item, the list or the paginator itself
  /// and no resource (see [RouteEntry.returns]).
  final bool raw;

  /// Whether the body is a file: a [binarySchema] returned as is, or a
  /// [contentType] other than JSON.
  bool get isFile {
    final type = contentType;
    if (type != null) {
      return !_isJson(type);
    }
    return shape == ResponseShape.raw &&
        schema['type'] == 'string' &&
        schema['format'] == 'binary';
  }

  static bool _isJson(String type) {
    final media = type.split(';').first.trim().toLowerCase();
    return media == 'application/json' || media.endsWith('+json');
  }

  /// Component name (`components/schemas/<name>`), when set.
  final String? name;

  /// The JSON shape of the body.
  final ResponseShape shape;

  /// Status code; defaults to 201 for POST, 200 otherwise.
  final int? status;
}
