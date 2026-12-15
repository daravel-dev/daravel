import 'dart:async';

import '../http/middleware.dart';
import '../http/request.dart';
import '../validation/form_request.dart';
import '../validation/validated_data.dart';
import 'domain_pattern.dart';
import 'radix_tree.dart';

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
    _domain = DomainPattern(pattern);
    return this;
  }

  static Map<String, String> _bindingFieldsOf(String path) {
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
  final List<Object> _excluded = <Object>[];
  final String _namePrefix;
  final Map<String, RegExp> _wheres;
  final Map<String, Object?> _defaults = <String, Object?>{};
  String? _name;
  List<Middleware> _resolved = const <Middleware>[];
  List<Object>? _active;
  List<Object>? _running;
  List<Middleware>? _withBindings;
  Duration? _timeout;
  int? _bodyLimitBytes;
  bool _isFallback = false;
  bool _isWebSocket = false;
  String? _summary;
  List<String> _tags = const <String>[];
  FormRequest? _formRequest;
  Map<String, Object>? _rules;
  RouteResponse? _response;
  String? _action;

  /// The form request validating this route ([validates]).
  FormRequest? get formRequest => _formRequest;

  /// Inline validation rules of this route ([rules]).
  Map<String, Object>? get declaredRules => _rules;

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
  /// [middleware]), in the order they were registered. A middleware group
  /// that loses an entry is written out as the entries it keeps. Before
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
    _middleware.addAll(entries);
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
    if (T != Middleware) {
      _excluded.add(T);
    }
    _excluded.addAll(excluded);
    return this;
  }

  /// Constrains [param] to [pattern] (anchored automatically).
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
  RouteEntry validates(FormRequest request) {
    _formRequest = request;
    return this;
  }

  /// Like [validates] with inline rules (`request.validate(rules)`).
  RouteEntry rules(Map<String, Object> rules) {
    _rules = Map.unmodifiable(rules);
    return this;
  }

  /// Documents the response: [schema] is the JSON Schema of one item (for
  /// example one resource's `toArray`), [shape] says how it is returned
  /// (`{"data": item}`, a collection or one of Laravel's paginators) and
  /// [name] registers it under `components/schemas`.
  RouteEntry returns(
    Map<String, Object?> schema, {
    String? name,
    ResponseShape shape = .item,
    int? status,
  }) {
    _response = RouteResponse(schema, name: name, shape: shape, status: status);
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

  /// Marks this route as a WebSocket endpoint. Called by `Router.ws`.
  void markWebSocket() => _isWebSocket = true;

  /// Whether every captured parameter satisfies this route's constraints
  /// (and the router-wide [globalPatterns] for unconstrained parameters).
  bool matchesConstraints(
    Map<String, String> params, [
    Map<String, RegExp> globalPatterns = const <String, RegExp>{},
  ]) {
    for (final entry in params.entries) {
      final pattern = _wheres[entry.key] ?? globalPatterns[entry.key];
      if (pattern != null && !pattern.hasMatch(entry.value)) {
        return false;
      }
    }
    return true;
  }

  /// Resolves aliases into instances, without what [withoutMiddleware]
  /// leaves out, each middleware once (see [middleware]). Called by
  /// `Router.compile`.
  void resolveMiddleware(MiddlewareRegistry registry) {
    final without = _Excluded(registry, _excluded, this);
    final running = <Middleware>[];
    final entries = <Object>[];
    final leaves = <Object>[];
    final seen = <_Member>[];
    for (final declared in _middleware) {
      final members = registry.expand(declared);
      final kept = <_Member>[];
      for (final member in members) {
        if (without.names(member.middleware, member.parameters) ||
            seen.any((earlier) => _sameMiddleware(earlier, member))) {
          continue;
        }
        seen.add(member);
        kept.add(member);
      }
      running.addAll(kept.map((member) => member.middleware));
      leaves.addAll(kept.map((member) => member.entry));
      // A group that loses an entry is written out as the ones it keeps.
      if (kept.length == members.length) {
        entries.add(declared);
      } else {
        entries.addAll(kept.map((member) => member.entry));
      }
    }
    _resolved = List.unmodifiable(registry.applyPriority(running));
    _active = List.unmodifiable(entries);
    _running = List.unmodifiable(leaves);
    _withBindings = null;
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
typedef _Member = ({Object entry, Middleware middleware, String? parameters});

/// What the entries of [RouteEntry.withoutMiddleware] name, as Laravel's
/// `Router::resolveMiddleware` compares them: a class with its parameters,
/// a class whatever its parameters, or an instance.
final class _Excluded {
  _Excluded(
    MiddlewareRegistry registry,
    List<Object> entries,
    RouteEntry route,
  ) {
    for (final entry in entries) {
      if (entry is Type) {
        _classes.add(entry);
        continue;
      }
      for (final named in _expand(registry, entry, route)) {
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
