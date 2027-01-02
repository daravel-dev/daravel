import 'dart:async';

import 'package:meta/meta.dart' show internal;

import '../database/column_values.dart';
import '../database/database_manager.dart';
import '../database/orm/model.dart';
import '../database/orm/model_definition.dart';
import '../database/orm/keys.dart';
import '../database/orm/relations.dart';
import '../database/query_executor.dart';
import '../foundation/clock.dart';
import '../foundation/container.dart';

import '../http/http_exceptions.dart';
import '../http/middleware.dart';
import '../http/realtime.dart';
import '../http/request.dart';
import '../http/response.dart';
import '../validation/form_request.dart';
import '../validation/validated_data.dart';
import 'domain_pattern.dart';
import 'radix_tree.dart';
import 'resource_controller.dart';
import 'route_explanation.dart';
import '../support/str.dart';
import 'route_entry.dart';
import 'url_signer.dart';

/// Resolves a route parameter value into a bound object (`null` → 404 when
/// [Router.bind] was registered with `orFail`).
typedef RouteBinder = FutureOr<Object?> Function(String value, Request request);

final class _GroupAttributes {
  const _GroupAttributes({
    this.prefix = '',
    this.namePrefix = '',
    this.middleware = const <Object>[],
    this.wheres = const <String, RegExp>{},
    this.scopeBindings = false,
    this.domain,
  });

  final String prefix;
  final String namePrefix;
  final List<Object> middleware;
  final Map<String, RegExp> wheres;
  final bool scopeBindings;
  final String? domain;
}

/// Why a route does not answer ([Router._rejection]).
typedef _Rejection = ({
  Map<String, String> captured,
  ({String parameter, String value, RegExp pattern})? constraint,
});

final class _Binder {
  const _Binder(this.resolve, {required this.orFail});
  final RouteBinder resolve;
  final bool orFail;
}

/// Fluent router (BLUEPRINT_V2 §7.3.2). Routes are registered during boot and
/// compiled once into per-method [RadixTree]s.
final class Router {
  final List<RouteEntry> _routes = <RouteEntry>[];
  final Map<String, RadixTree<RouteEntry>> _trees =
      <String, RadixTree<RouteEntry>>{};
  final List<_GroupAttributes> _groups = <_GroupAttributes>[];
  final Map<String, RegExp> _patterns = <String, RegExp>{};
  final Map<String, _Binder> _binders = <String, _Binder>{};
  final Map<String, ModelDefinition<Model>> _models =
      <String, ModelDefinition<Model>>{};
  final List<RouteEntry> _fallbacks = <RouteEntry>[];
  bool _compiled = false;

  /// Base URL used for absolute URLs (set from `APP_URL` at boot).
  String baseUrl = 'http://localhost';

  bool _hasDomains = false;

  /// Signer used by [signedUrl] (set from `APP_KEY`, `APP_PREVIOUS_KEYS`
  /// and `SIGNED_URL_DECODED_KEY` at boot).
  UrlSigner? signer;

  static const List<String> _allMethods = <String>[
    'GET',
    'HEAD',
    'POST',
    'PUT',
    'PATCH',
    'DELETE',
    'OPTIONS',
  ];

  /// Whether [compile] has run.
  bool get isCompiled => _compiled;

  /// All registered routes in registration order.
  List<RouteEntry> get routes => List.unmodifiable(_routes);

  /// The fallback route registered last, if any. A group with a `domain` may
  /// have one of its own.
  RouteEntry? get fallbackRoute => _fallbacks.lastOrNull;

  /// Every fallback route: one per domain, and one without.
  @internal
  List<RouteEntry> get fallbackRoutes {
    // Decided when it is read: `RouteEntry.domain` may follow [fallback].
    final last = {
      for (final route in _fallbacks) route.domainPattern?.source: route,
    };
    return [
      for (final route in _fallbacks)
        if (identical(last[route.domainPattern?.source], route)) route,
    ];
  }

  /// Router-wide parameter patterns (`Route::pattern`).
  Map<String, RegExp> get patterns => Map.unmodifiable(_patterns);

  /// A `GET` (and `HEAD`) route: `router.get('/users/{id}', handler)`.
  RouteEntry get(String path, Handler handler) =>
      match(const <String>['GET', 'HEAD'], path, handler);

  /// A WebSocket endpoint: the route's middleware (`auth`, `throttle`, ...)
  /// runs first, then the connection is upgraded and [handler] gets the
  /// socket and the request (route parameters, `Auth.user()`) in the
  /// request's scope. A plain request gets `426 Upgrade Required`.
  /// A WebSocket route; [compress] true agrees to permessage-deflate (off
  /// by default: see [Response.webSocket] for its cost), and a client with
  /// more than [maxBufferedBytes] waiting to be sent is closed with
  /// [slowClientCode]. With
  /// [drainSpread] a shutting-down server closes these sockets at random
  /// moments within it instead of all at once. [maxPayloadBytes] limits a
  /// whole message (all its fragments), [assembleTimeout] how long one may
  /// take to arrive, [controlFrameBurst] and [controlFramesPerSecond] the
  /// PING/PONG frames a client may send.
  RouteEntry ws(
    String path,
    WebSocketHandler handler, {
    bool compress = false,
    int maxPayloadBytes = Response.defaultWebSocketMaxPayloadBytes,
    int maxBufferedBytes = Response.defaultWebSocketMaxBufferedBytes,
    int slowClientCode = 1008,
    Duration? drainSpread,
    Duration assembleTimeout = Response.defaultWebSocketAssembleTimeout,
    int controlFrameBurst = Response.defaultWebSocketControlFrameBurst,
    int controlFramesPerSecond =
        Response.defaultWebSocketControlFramesPerSecond,
  }) => match(const <String>['GET'], path, (request) {
    if (!isWebSocketUpgrade(request)) {
      return Response.json(
        const <String, Object?>{'message': 'Upgrade Required'},
        status: 426,
        headers: const <String, String>{'upgrade': 'websocket'},
      );
    }
    return Response.webSocket(
      handler,
      compress: compress,
      maxPayloadBytes: maxPayloadBytes,
      maxBufferedBytes: maxBufferedBytes,
      slowClientCode: slowClientCode,
      drainSpread: drainSpread,
      assembleTimeout: assembleTimeout,
      controlFrameBurst: controlFrameBurst,
      controlFramesPerSecond: controlFramesPerSecond,
    );
  })..markWebSocket();

  /// A `POST` route.
  RouteEntry post(String path, Handler handler) =>
      match(const <String>['POST'], path, handler);

  /// A `PUT` route.
  RouteEntry put(String path, Handler handler) =>
      match(const <String>['PUT'], path, handler);

  /// A `PATCH` route.
  RouteEntry patch(String path, Handler handler) =>
      match(const <String>['PATCH'], path, handler);

  /// A `DELETE` route.
  RouteEntry delete(String path, Handler handler) =>
      match(const <String>['DELETE'], path, handler);

  /// A `POST` route validated by [form], whose [handler] receives the
  /// validated input as the request's input type [D]:
  ///
  /// ```dart
  /// router.postValidated('/users', const StoreUserRequest(), users.store);
  ///
  /// Future<Object?> store(Request request, StoreUserInput data) async =>
  ///     UserResource(await User.createWith(name: data.name, ...));
  /// ```
  ///
  /// The same as `post(path, ...).validates(form)` (403 when [form] does not
  /// authorize, 422 when the input is invalid, the rules in OpenAPI), with
  /// [D] tied to [form]: a handler written for another request's input does
  /// not compile. The input reaches the handler through an unchecked cast
  /// (an input type is an extension type, erased at run time); it is safe
  /// because the signature makes [D] the input type of [form].
  RouteEntry postValidated<D extends ValidatedData>(
    String path,
    FormRequest<D> form,
    ValidatedHandler<D> handler,
  ) => post(path, _validated(handler)).validates(form)..markTyped();

  /// [postValidated] for `PUT`.
  RouteEntry putValidated<D extends ValidatedData>(
    String path,
    FormRequest<D> form,
    ValidatedHandler<D> handler,
  ) => put(path, _validated(handler)).validates(form)..markTyped();

  /// [postValidated] for `PATCH`.
  RouteEntry patchValidated<D extends ValidatedData>(
    String path,
    FormRequest<D> form,
    ValidatedHandler<D> handler,
  ) => patch(path, _validated(handler)).validates(form)..markTyped();

  /// [postValidated] for `DELETE`.
  RouteEntry deleteValidated<D extends ValidatedData>(
    String path,
    FormRequest<D> form,
    ValidatedHandler<D> handler,
  ) => delete(path, _validated(handler)).validates(form)..markTyped();

  /// The kernel validates before the handler runs (`.validates`), so the
  /// input is there; [D] is an extension type over it, so the cast holds.
  static Handler _validated<D extends ValidatedData>(
    ValidatedHandler<D> handler,
  ) =>
      (request) => handler(request, request.validated() as D);

  /// An `OPTIONS` route.
  RouteEntry options(String path, Handler handler) =>
      match(const <String>['OPTIONS'], path, handler);

  /// Registers [handler] for every standard method.
  RouteEntry any(String path, Handler handler) =>
      match(_allMethods, path, handler);

  /// Registers [handler] for the given [methods].
  RouteEntry match(List<String> methods, String path, Handler handler) {
    _ensureNotCompiled();
    RouteEntry.refuseWhileDeciding(this, 'A route was registered');
    final attributes = _current;
    final entry = RouteEntry(
      methods: methods
          .map((method) => method.toUpperCase())
          .toList(growable: false),
      path: joinPaths(attributes.prefix, path),
      handler: handler,
      middleware: attributes.middleware,
      namePrefix: attributes.namePrefix,
      wheres: attributes.wheres,
      scopeBindings: attributes.scopeBindings ? true : null,
      domain: attributes.domain,
    );
    _routes.add(entry);
    return entry;
  }

  /// Redirects [from] to [to] (`302` by default).
  RouteEntry redirect(String from, String to, {int status = 302}) =>
      any(from, (_) => Response.redirect(to, status: status));

  /// Permanent (`301`) redirect.
  RouteEntry permanentRedirect(String from, String to) =>
      redirect(from, to, status: 301);

  /// Registers the route used when nothing else matches a `GET` request.
  ///
  /// In a group with a `domain` it answers on the hosts of that domain only,
  /// with the parameters of the host, as in Laravel. The fallback of the
  /// request's own domain goes before the one without a domain. A second
  /// fallback of the same domain, or a second without one, replaces the
  /// first.
  RouteEntry fallback(Handler handler) {
    _ensureNotCompiled();
    RouteEntry.refuseWhileDeciding(this, 'A fallback route was registered');
    final entry = RouteEntry(
      methods: const <String>['GET', 'HEAD'],
      path: '/{fallbackPlaceholder*}',
      handler: handler,
      middleware: _current.middleware,
      namePrefix: _current.namePrefix,
      wheres: _current.wheres,
      scopeBindings: _current.scopeBindings ? true : null,
      domain: _current.domain,
    )..markFallback();
    _fallbacks.add(entry);
    return entry;
  }

  /// Registers routes with stacked [prefix], [name] prefix, [middleware] and
  /// parameter constraints ([where]).
  void group(
    void Function(Router router) routes, {
    String prefix = '',
    String name = '',
    List<Object> middleware = const <Object>[],
    Map<String, Object> where = const <String, Object>{},
    bool scopeBindings = false,
    String? domain,
  }) {
    _ensureNotCompiled();
    final parent = _current;
    _groups.add(
      _GroupAttributes(
        prefix: joinPaths(parent.prefix, prefix),
        namePrefix: '${parent.namePrefix}$name',
        middleware: <Object>[...parent.middleware, ...middleware],
        scopeBindings: parent.scopeBindings || scopeBindings,
        domain: domain ?? parent.domain,
        wheres: <String, RegExp>{
          ...parent.wheres,
          for (final entry in where.entries) entry.key: _toRegExp(entry.value),
        },
      ),
    );
    try {
      routes(this);
    } finally {
      _groups.removeLast();
    }
  }

  /// Router-wide constraint for every parameter named [param].
  void pattern(String param, Object regex) =>
      _patterns[param] = _toRegExp(regex);

  /// Registers `index`, `store`, `show`, `update` (PUT+PATCH) and `destroy`
  /// for [name] (`posts` → `/posts`, `/posts/{post}`), named `posts.index`
  /// etc. Nested names (`posts.comments`) produce nested paths.
  void apiResource(
    String name,
    ResourceController controller, {
    List<String>? only,
    List<String>? except,
    Map<String, String> parameters = const <String, String>{},
    List<Object> middleware = const <Object>[],
  }) => _resource(
    name,
    controller,
    actions: const <String>['index', 'store', 'show', 'update', 'destroy'],
    only: only,
    except: except,
    parameters: parameters,
    middleware: middleware,
  );

  /// Like [apiResource] plus `create` and `edit` for HTML forms.
  void resource(
    String name,
    WebResourceController controller, {
    List<String>? only,
    List<String>? except,
    Map<String, String> parameters = const <String, String>{},
    List<Object> middleware = const <Object>[],
  }) => _resource(
    name,
    controller,
    actions: const <String>[
      'index',
      'create',
      'store',
      'show',
      'edit',
      'update',
      'destroy',
    ],
    only: only,
    except: except,
    parameters: parameters,
    middleware: middleware,
  );

  void _resource(
    String name,
    ResourceController controller, {
    required List<String> actions,
    required List<String>? only,
    required List<String>? except,
    required Map<String, String> parameters,
    required List<Object> middleware,
  }) {
    final segments = name.split('.');
    final last = segments.last;
    final buffer = StringBuffer();
    for (final segment in segments.take(segments.length - 1)) {
      buffer.write(
        '/$segment/{${parameters[segment] ?? singularize(segment)}}',
      );
    }
    final base = '$buffer/$last';
    final param = parameters[last] ?? singularize(last);
    final item = '$base/{$param}';
    final selected = actions.where((action) {
      if (only != null && !only.contains(action)) {
        return false;
      }
      if (except != null && except.contains(action)) {
        return false;
      }
      return true;
    });
    for (final action in selected) {
      final entry = switch (action) {
        'index' => get(base, controller.index),
        'create' => get(
          '$base/create',
          (controller as WebResourceController).create,
        ),
        'store' => post(base, controller.store),
        'show' => get(item, controller.show),
        'edit' => get('$item/edit', (controller as WebResourceController).edit),
        'update' => match(
          const <String>['PUT', 'PATCH'],
          item,
          controller.update,
        ),
        'destroy' => delete(item, controller.destroy),
        _ => throw ArgumentError.value(
          action,
          'action',
          'Unknown resource action',
        ),
      };
      entry.name('$name.$action');
      if (middleware.isNotEmpty) {
        entry.middleware(middleware);
      }
    }
  }

  /// Resolves every route parameter named [param] through [resolver] after
  /// the route's [RunsBeforeBindings] middleware (authentication, rate
  /// limits) and before the rest; the result is available via
  /// `request.binding<T>()`. With [orFail], a `null` result renders a 404.
  void bind(String param, RouteBinder resolver, {bool orFail = true}) =>
      _binders[param] = _Binder(resolver, orFail: orFail);

  /// Route model binding: `{post}` becomes a `Post`, read with
  /// `request.binding<Post>('post')`, or a 404. Explicit, because a Dart
  /// handler has no parameter types to tell a model from an id.
  void bindModel<T extends Model>(
    String param,
    ModelDefinition<T> definition,
  ) => _models[param] = definition;

  /// Whether any route model binding is registered.
  bool get hasBindings => _binders.isNotEmpty || _models.isNotEmpty;

  /// Runs the binders for the matched route of [request], in path order.
  /// Answers the route's `missing` handler when it should reply instead.
  Future<Handler?> resolveBindings(Request request) async {
    final route = request.route;
    Object? previous;
    for (final MapEntry(:key, :value) in request.routeParams.entries) {
      final binder = _binders[key];
      final definition = _models[key];
      Object? bound;
      if (binder != null) {
        bound = await binder.resolve(value, request);
        if (bound == null && binder.orFail) {
          throw NotFoundHttpException(
            'No resource found for route parameter [$key] = "$value".',
          );
        }
      } else if (definition != null) {
        bound = await _findModel(route, key, value, definition, previous);
        if (bound == null) {
          final missing = route?.missingHandler;
          if (missing != null) {
            return missing;
          }
          throw ModelNotFoundException(definition.morphClass, [value]);
        }
      } else {
        previous = null;
        continue;
      }
      request.setBinding(key, bound);
      previous = bound;
    }
    return null;
  }

  Future<Model?> _findModel(
    RouteEntry? route,
    String param,
    String value,
    ModelDefinition<Model> definition,
    Object? parent,
  ) async {
    final column = route?.bindingFields[param] ?? definition.primaryKey;
    if (_isMalformedId(definition, column, value)) {
      return null;
    }
    final manager = Container.current.make<DatabaseManager>();
    final connection = definition.connection;
    final Object? key;
    // Whether the database may refuse the value as the column's type.
    var refusable = false;
    if (column == definition.primaryKey) {
      key = _keyValue(definition, column, value);
      // A key kept as text (uuid and string keys) may be refused by the
      // column, as `abc` by a PostgreSQL uuid; a ulid column is text. An
      // integer key was parsed, and may be too large for a 32-bit column.
      // No schema read here: the lookup's SQL stays the same.
      refusable =
          key is String && definition.keyType != KeyType.ulid ||
          key is int && (key > 0x7fffffff || key < -0x80000000);
    } else {
      // Another column (`{post:number}`): read the value as the column's
      // type, so a word for an integer column finds no row on every
      // database (PostgreSQL refused it with a 500, MySQL compared it as 0).
      final type = await ColumnValueTypes.of(
        manager,
        connection,
        definition.table,
        column,
      );
      key = type == null ? value : type.parse(value);
      refusable = type == null || type.kind == ColumnValueKind.other;
    }
    if (key == null) {
      return null;
    }
    final scoped = parent is Model && _scopes(route, param);
    final query = scoped
        ? _relationOn(parent, param).queryFor(parent, manager)
        : definition.query();
    if ((route?.includesTrashed ?? false) && definition.softDeletes) {
      query.withTrashed();
    }
    // Qualified: a BelongsToMany joins a pivot that has an `id` too.
    Future<Model?> find() =>
        query.where('${definition.table}.$column', key).first();
    if (!refusable) {
      return find();
    }
    try {
      // On PostgreSQL a refused statement aborts the transaction it is in:
      // inside one, the lookup runs in a savepoint.
      return manager.inTransactionOn(connection) &&
              manager.dialectOf(connection) == SqlDialect.postgres
          ? await manager.transaction(find, connection: connection)
          : await find();
    } on QueryException catch (error) {
      // A uuid, date or boolean column given a value of another shape: no
      // row, as for an integer column given a word.
      if (await manager.isDataException(error, connection: connection)) {
        return null;
      }
      rethrow;
    }
  }

  /// Whether the model of [param] is looked up through the model bound
  /// before it, when there is one.
  static bool _scopes(RouteEntry? route, String param) =>
      !(route?.preventsScopedBindings ?? false) &&
      ((route?.enforcesScopedBindings ?? false) ||
          (route?.bindingFields.containsKey(param) ?? false));

  /// The bindings [resolveBindings] would run for [route] with
  /// [parameters] (as the kernel binds them: default values included), in
  /// order, through the first refused key. This skips model lookups and
  /// `bind` resolvers but calls the model's `IdType.parse` for typed keys.
  List<RouteBindingExplanation> explainBindings(
    RouteEntry route,
    Map<String, String> parameters,
  ) {
    final explained = <RouteBindingExplanation>[];
    bool? previousIsModel = false;
    for (final MapEntry(:key, :value) in parameters.entries) {
      final binder = _binders[key];
      final definition = _models[key];
      if (binder != null) {
        explained.add(
          RouteBindingExplanation(
            parameter: key,
            value: value,
            orFail: binder.orFail,
          ),
        );
        // A custom resolver may return a model or another value.
        previousIsModel = null;
      } else if (definition != null) {
        final column = route.bindingFields[key] ?? definition.primaryKey;
        final refused =
            _isMalformedId(definition, column, value) ||
            column == definition.primaryKey &&
                _keyValue(definition, column, value) == null;
        explained.add(
          RouteBindingExplanation(
            parameter: key,
            value: value,
            model: definition,
            column: column,
            scoped: _scopes(route, key) ? previousIsModel : false,
            withTrashed: route.includesTrashed && definition.softDeletes,
            refused: refused,
            missingHandler: route.missingHandler != null,
          ),
        );
        if (refused) {
          break;
        }
        previousIsModel = true;
      } else {
        previousIsModel = false;
      }
    }
    return explained;
  }

  /// Whether [column] holds a UUID or a ULID and [value] is none: no row has
  /// it, and the database need not be asked
  /// (`HasUniqueStringIds::resolveRouteBindingQuery`).
  static bool _isMalformedId(
    ModelDefinition<Model> definition,
    String column,
    String value,
  ) => switch (column == definition.primaryKey
      ? definition.keyType
      : definition.uniqueIds[column]) {
    KeyType.uuid => !Str.isUuid(value),
    KeyType.ulid => !Str.isUlid(value),
    _ => false,
  };

  /// A word in an integer key can only miss, and PostgreSQL would refuse it.
  /// An integer is read as for an integer column that is no key.
  Object? _keyValue(
    ModelDefinition<Model> definition,
    String column,
    String value,
  ) {
    final idType = definition.idType;
    if (idType != null && column == definition.primaryKey) {
      try {
        return idType.parse(value);
      } on FormatException {
        return null;
      } on ArgumentError {
        return null;
      }
    }
    final integer =
        column == definition.primaryKey &&
        const {KeyType.autoInt, KeyType.manualInt}.contains(definition.keyType);
    return integer
        ? const ColumnValueType(ColumnValueKind.integer).parse(value)
        : value;
  }

  Relation<Model> _relationOn(Model parent, String param) {
    final definition = parent.modelDefinition;
    for (final name in {
      Str.plural(Str.camel(param)),
      Str.camel(param),
      Str.plural(param),
      param,
    }) {
      final relation = definition.relation(name);
      if (relation != null) {
        return relation;
      }
    }
    throw StateError(
      'Cannot scope route parameter [$param] on [${definition.table}]: '
      'declare the relation in ${parent.runtimeType}.definition.relations.',
    );
  }

  /// Builds the lookup trees and resolves middleware aliases. Validates that
  /// route names are unique. Optional parameters are expanded into one tree
  /// entry per prefix (`/posts/{id?}` → `/posts` and `/posts/{id}`).
  void compile(MiddlewareRegistry registry) {
    if (_compiling) {
      throw StateError(
        'Router.compile() was called while it compiles: a middleware '
        'factory must not compile its router.',
      );
    }
    _compiling = true;
    try {
      if (beforeCompile case final before?) {
        before(registry);
        beforeCompile = null;
      }
      _compile(registry);
    } on Object {
      // The routes it did not reach keep nothing of this attempt (what
      // withRouting(web:) expanded) for the next.
      forgetExpansions();
      rethrow;
    } finally {
      _compiling = false;
    }
  }

  bool _compiling = false;

  /// Drops what `withRouting(web:)` expanded on every route for its
  /// decision: the decision or the compile failed.
  @internal
  void forgetExpansions() {
    for (final route in [..._routes, ..._fallbacks]) {
      route.forgetExpansion();
    }
  }

  /// Runs once as the next [compile] starts, with its registry, and again
  /// on a compile after one it failed in: `withRouting(web:)` decides there
  /// whether to mount the web routes in the `web` group.
  @internal
  void Function(MiddlewareRegistry registry)? beforeCompile;

  /// Every route, the fallbacks last, in the order [compile] resolves them.
  @internal
  List<RouteEntry> get compileOrder {
    // A leaf tries its routes in order: the more specific goes first, as a
    // static segment does before a parameter. Otherwise `{tenant}.example.com`
    // would swallow `admin.example.com`, or a plain route any domain route.
    bool literal(RouteEntry route) =>
        route.domainPattern?.names.isEmpty ?? false;
    bool parameter(RouteEntry route) =>
        route.domainPattern?.names.isNotEmpty ?? false;
    return [
      for (final routes in [_routes, fallbackRoutes]) ...[
        ...routes.where(literal),
        ...routes.where(parameter),
        ...routes.where((route) => route.domainPattern == null),
      ],
    ];
  }

  /// The routes [_named] finds, by name; filled by [compile].
  Map<String, RouteEntry> _byName = const <String, RouteEntry>{};

  /// The route named [name], which is no fallback. A route may be named
  /// before the compile and renamed after it, so the index is only the
  /// first place to look.
  RouteEntry? _named(String name) {
    final indexed = _byName[name];
    if (indexed != null && indexed.routeName == name) {
      return indexed;
    }
    for (final route in _routes) {
      if (route.routeName == name) {
        return route;
      }
    }
    return null;
  }

  void _compile(MiddlewareRegistry registry) {
    _trees.clear();
    final names = <String>{};
    final byName = <String, RouteEntry>{};
    final all = compileOrder;
    _hasDomains = all.any((route) => route.domainPattern != null);
    _orderedFallbacks = [
      for (final route in all)
        if (route.isFallback) route,
    ];
    for (final route in all) {
      if (!route.takeEarlyResolution()) {
        route.resolveMiddleware(registry);
      }
      if (hasBindings) {
        route.ensureBindingsPrecedeReaders(
          (param) => _binders.containsKey(param) || _models.containsKey(param),
        );
      }
      final name = route.routeName;
      if (name != null && !names.add(name)) {
        throw StateError('Duplicate route name [$name].');
      }
      if (route.isFallback) {
        continue;
      }
      if (name != null) {
        byName[name] = route;
      }
      final spanning = route.spanningPatterns(_patterns);
      for (final method in route.methods) {
        final tree = _trees.putIfAbsent(
          method,
          () =>
              RadixTree<RouteEntry>()
                ..yields = (route, params) =>
                    route.hasNothingFor?.call(params) ?? false,
        );
        for (final variant in expandOptional(route.path)) {
          tree.insert(variant, route);
          if (spanning.isNotEmpty) {
            tree.insertSpanning(variant, route, spanning);
          }
        }
      }
    }
    _byName = byName;
    _compiled = true;
  }

  /// Looks up the route for [method] + [path], honouring constraints.
  /// `HEAD` goes where `GET` does, unless it finds a route for `HEAD` without
  /// `GET`. The fallback route of [host] (if any) answers `GET` requests that
  /// match nothing else.
  RouteMatch<RouteEntry>? lookup(String method, String path, {String? host}) {
    _ensureCompiled();
    return _lookupOn(method.toUpperCase(), path, _hostName(host));
  }

  /// [lookup] for [request], whose method is in upper case already. Its host
  /// is only read where a route has a domain.
  @internal
  RouteMatch<RouteEntry>? lookupFor(Request request) {
    _ensureCompiled();
    return _lookupOn(
      request.method,
      request.path,
      _hasDomains ? _hostName(request.host) : null,
    );
  }

  RouteMatch<RouteEntry>? _lookupOn(String method, String path, String? host) =>
      _lookupIn(method, path, host) ??
      (method == 'GET' || method == 'HEAD' ? _fallbackOn(host) : null);

  /// The fallback routes in the order they are asked: a literal domain, one
  /// with parameters, none.
  List<RouteEntry> _orderedFallbacks = const <RouteEntry>[];

  /// Whether a fallback route answers `GET` requests on [host].
  @internal
  bool hasFallbackOn(String? host) => _fallbackOn(_hostName(host)) != null;

  /// The fallback route that answers on [host], a normalized host name.
  RouteMatch<RouteEntry>? _fallbackOn(String? host) {
    for (final route in _orderedFallbacks) {
      final domain = route.domainPattern;
      if (domain == null) {
        return RouteMatch<RouteEntry>(route, const <String, String>{});
      }
      final captured = host == null ? null : domain.match(host);
      if (captured != null && route.matchesConstraints(captured, _patterns)) {
        return RouteMatch<RouteEntry>(route, captured);
      }
    }
    return null;
  }

  String? _hostName(String? host) =>
      host == null || !_hasDomains ? null : DomainPattern.normalize(host);

  /// The predicate of a lookup without a host, the common case: torn off
  /// once for the router, not a closure per lookup.
  late final MatchPredicate<RouteEntry> _acceptWithoutHost =
      _acceptsWithoutHost;

  /// A domain route needs a host.
  bool _acceptsWithoutHost(RouteEntry route, Map<String, String> params) =>
      route.domainPattern == null &&
      route.matchesConstraints(params, _patterns);

  RouteMatch<RouteEntry>? _lookupIn(String method, String path, String? host) {
    // The router's predicates only read the map.
    final accept = host == null
        ? _acceptWithoutHost
        : (RouteEntry route, Map<String, String> params) {
            final domain = route.domainPattern;
            if (domain == null) {
              return route.matchesConstraints(params, _patterns);
            }
            final captured = domain.match(host);
            return captured != null &&
                route.matchesConstraints({...captured, ...params}, _patterns);
          };
    final match = _find(method, path, accept);
    final domain = match?.value.domainPattern;
    if (match == null || domain == null || domain.names.isEmpty) {
      return match;
    }
    // Host parameters first, so a model from the host scopes those after it.
    return RouteMatch<RouteEntry>(match.value, {
      ...domain.match(host!)!,
      ...match.params,
    });
  }

  /// The first route of the trees that answers [method] and that [accept]
  /// takes for [path].
  RouteMatch<RouteEntry>? _find(
    String method,
    String path,
    MatchPredicate<RouteEntry> accept,
  ) {
    final tree = _trees[method];
    if (method != 'HEAD') {
      return tree?.lookupLiteral(path, accept) ??
          tree?.lookupTrusted(path, accept: accept);
    }
    for (final spans in const [false, true]) {
      final own = tree?.lookupTrusted(path, accept: accept, spans: spans);
      if (own != null && !own.value.methods.contains('GET')) {
        return own;
      }
      // Not every route for `GET` names `HEAD` (that of `match(['GET'])` does
      // not), so only among those for `GET` is it known which goes first.
      final get = _trees['GET']?.lookupTrusted(
        path,
        accept: accept,
        spans: spans,
      );
      if (get != null) {
        return get;
      }
    }
    return null;
  }

  /// Which of the captures [found] came from the host alone. Only
  /// explanations need this distinction. Replay the winning route in its tree
  /// to recover the path captures before merging, including a supplied
  /// optional parameter whose value happens to equal the host's.
  @internal
  Set<String> hostOnlyParameters(
    RouteEntry route,
    String path,
    Map<String, String> found,
  ) {
    final names = route.domainPattern?.names;
    if (names == null || names.isEmpty) {
      return const {};
    }
    if (route.isFallback) {
      return names.toSet();
    }
    final match = _trees[route.methods.first]!.lookupTrusted(
      path,
      // The way that the lookup took, not one that it refused before.
      accept: (candidate, params) =>
          identical(candidate, route) &&
          params.entries.every((entry) => found[entry.key] == entry.value),
    )!;
    return names.toSet()..removeAll(match.params.keys);
  }

  /// Why [route], reached by the path with [params], does not answer
  /// [host] (a normalized host name, `null` for none): its domain does not
  /// match, or a parameter fails its constraint; `null` when it answers.
  /// The check [lookup] makes (without allocating there), with the reason,
  /// for [candidates]. A rejection holds the parameters checked (the
  /// host's too) and the constraint that failed, `null` when the domain
  /// did not match.
  _Rejection? _rejection(
    RouteEntry route,
    Map<String, String> params,
    String? host,
  ) {
    final domain = route.domainPattern;
    var captured = params;
    if (domain != null) {
      final fromHost = host == null ? null : domain.match(host);
      if (fromHost == null) {
        return (captured: params, constraint: null);
      }
      captured = {...fromHost, ...params};
    }
    final failed = route.failedConstraint(captured, _patterns);
    return failed == null ? null : (captured: captured, constraint: failed);
  }

  /// The routes whose path has the shape of [path] that do not answer
  /// [method] on [host], and why: another method, a parameter that fails
  /// its constraint, or a domain that does not match. They are the routes
  /// [lookup] reaches in its trees, each once, in registration order;
  /// the fallback route is not among them. For `dartisan route:explain`
  /// of a request [lookup] does not match (or matches the fallback only).
  List<RouteCandidate> candidates(String method, String path, {String? host}) {
    _ensureCompiled();
    final upper = method.toUpperCase();
    final name = _hostName(host);
    // By route: one in several trees (GET and HEAD) is listed once, and
    // its reason is the same in each. Reached in several ways, its reason is
    // the method if that is all that is wrong in one of them.
    final found = <RouteEntry, RouteCandidate?>{};
    for (final tree in _trees.values) {
      // Every route the lookup reaches, none accepted: the tree's own walk.
      tree.lookupTrusted(
        path,
        accept: (route, params) {
          if (found.containsKey(route) && found[route] == null) {
            return false;
          }
          if (_rejection(route, params, name) case (
            :final captured,
            :final constraint,
          )) {
            found[route] = RouteCandidate(
              route: route,
              parameters: Map<String, String>.of(captured),
              rejection: constraint == null
                  ? RouteRejection.domain
                  : RouteRejection.constraint,
              parameter: constraint?.parameter,
              value: constraint?.value,
              pattern: constraint?.pattern.pattern,
            );
          } else if (!route.methods.contains(upper) &&
              !(upper == 'HEAD' && route.methods.contains('GET'))) {
            found[route] = null;
          }
          return false;
        },
      );
    }
    final order = {for (final (i, route) in _routes.indexed) route: i};
    return [
      for (final MapEntry(key: route, value: refused) in found.entries)
        refused ??
            RouteCandidate(
              route: route,
              parameters: _capturesOf(route, path, name),
              rejection: RouteRejection.method,
            ),
    ]..sort((a, b) => order[a.route]!.compareTo(order[b.route]!));
  }

  /// What [route] takes from [path] in the lookup of its own method, were it
  /// the only one.
  Map<String, String> _capturesOf(
    RouteEntry route,
    String path,
    String? host,
  ) => _trees[route.methods.first]!
      .lookupTrusted(
        path,
        accept: (candidate, params) =>
            identical(candidate, route) &&
            _rejection(route, params, host) == null,
      )!
      .params;

  /// Methods that have a route for [path] (used for `405` / `OPTIONS`).
  List<String> allowedMethods(String path, {String? host}) {
    _ensureCompiled();
    final name = _hostName(host);
    final allowed = <String>{};
    for (final method in _trees.keys) {
      if (_lookupIn(method, path, name) != null) {
        allowed.add(method);
      }
    }
    if (allowed.contains('GET')) {
      allowed.add('HEAD');
    }
    return <String>[
      for (final method in _allMethods)
        if (allowed.contains(method)) method,
      for (final method in allowed)
        if (!_allMethods.contains(method)) method,
    ];
  }

  /// Whether a route named [name] exists.
  bool has(String name) =>
      _named(name) != null ||
      fallbackRoutes.any((route) => route.routeName == name);

  /// Generates a path for the named route, substituting [params] and
  /// appending [query]. Optional parameters may be omitted; with [absolute]
  /// the [baseUrl] is prepended.
  ///
  /// An empty value of a parameter is a missing one, as in Laravel, because
  /// no route matches it. The slashes in the value of a wildcard stay
  /// slashes; its empty segments (`/a//b`) are left out, as the route
  /// receives it without them, so no path begins with `//`. A `.` or `..`
  /// segment, which a client resolves before it sends the request, is an
  /// [ArgumentError].
  ///
  /// The slashes in the value of a parameter whose constraint allows one
  /// (`where('any', '.*')`) stay slashes too, if the route answers that path
  /// with the same values. If it does not (another route does, or another
  /// parameter takes a part of the value), or the value has an empty, `.` or
  /// `..` segment (base64 may have `//`), they are escaped: the value comes
  /// back as it was.
  ///
  /// A route with a domain gets an absolute URL on its host. A parameter of
  /// that host must be one the route answers: one label of a host name that
  /// satisfies its `where`; any other is an [ArgumentError].
  String url(
    String name, {
    Map<String, Object?> params = const <String, Object?>{},
    Map<String, Object?> query = const <String, Object?>{},
    bool absolute = false,
  }) {
    final (:host, :path) = _target(name, params, query);
    if (host != null) {
      return '${_baseScheme()}://$host$path';
    }
    return absolute ? '${_trimmedBase()}$path' : path;
  }

  /// The host of the route named [name], `null` without a domain, and its
  /// path with the query.
  ({String? host, String path}) _target(
    String name,
    Map<String, Object?> params,
    Map<String, Object?> query,
  ) {
    final route =
        _named(name) ?? (throw ArgumentError('Route [$name] is not defined.'));
    final segments = <String>[];
    // The same with one segment for each parameter: its slashes escaped.
    final escaped = <String>[];
    final values = <String, String>{};
    for (final segment in RadixTree.splitPath(route.path)) {
      final paramName =
          RadixTree.paramName(segment) ?? RadixTree.wildcardName(segment);
      if (paramName == null) {
        segments.add(RadixTree.spelled(segment));
        escaped.add(segments.last);
        continue;
      }
      final isWildcard = RadixTree.wildcardName(segment) != null;
      final divide = isWildcard
          ? _restParts
          : route.maySpan(paramName, _patterns)
          ? _spanParts
          : _onePart;
      var parts = divide('${params[paramName] ?? ''}');
      if (parts.isEmpty) {
        parts = divide('${route.defaultValues[paramName] ?? ''}');
      }
      if (parts.isEmpty) {
        if (RadixTree.isOptional(segment)) {
          continue;
        }
        throw ArgumentError(
          'Missing required parameter [$paramName] for route [$name].',
        );
      }
      if (parts.contains('.') || parts.contains('..')) {
        throw ArgumentError.value(
          parts.join('/'),
          paramName,
          'The route [$name] has no URL for a path segment "." or "..": '
          'a client resolves it, escaped or not, to another path',
        );
      }
      values[paramName] = parts.join('/');
      final written = [for (final part in parts) Uri.encodeComponent(part)];
      segments.addAll(written);
      isWildcard ? escaped.addAll(written) : escaped.add(written.join('%2F'));
    }
    final domain = route.domainPattern;
    final host = domain?.fill(
      params,
      (parameter) => throw ArgumentError(
        'Missing required parameter [$parameter] for route [$name].',
      ),
    );
    if (domain != null) {
      _checkHost(route, name, domain, host!, values.keys.toSet());
    }
    var path = '/${segments.join('/')}';
    if (segments.length > escaped.length &&
        !_answers(route, path, host, values)) {
      path = '/${escaped.join('/')}';
    }
    final queryString = Uri(
      queryParameters: <String, String>{
        for (final entry in query.entries)
          if (entry.value != null) entry.key: '${entry.value}',
      },
    ).query;
    if (queryString.isNotEmpty) {
      path = '$path?$queryString';
    }
    return (host: host, path: path);
  }

  /// Whether [route] answers a request for [path], and with [values] for the
  /// parameters of its path: on [host], or on any where it has no domain. None
  /// does before the compile. Beside `GET` nobody asks for `HEAD`, which may
  /// have a route of its own there.
  bool _answers(
    RouteEntry route,
    String path,
    String? host,
    Map<String, String> values,
  ) {
    final name = _hostName(host);
    final methods = route.methods.contains('GET')
        ? route.methods.where((method) => method != 'HEAD')
        : route.methods;
    return methods.every((method) {
      final match = name != null
          ? _lookupIn(method, path, name)
          // The routes of every domain are asked: on its host one goes first.
          : _find(
              method,
              path,
              (other, params) => other.matchesConstraints(params, _patterns),
            );
      return match != null &&
          identical(match.value, route) &&
          route.parameterNames.every(
            (parameter) => match.params[parameter] == values[parameter],
          );
    });
  }

  /// The path segments that the value [text] of a parameter fills: one, and
  /// none for an empty value, which no route matches.
  static List<String> _onePart(String text) => [if (text.isNotEmpty) text];

  /// Those of a wildcard's value, without the empty ones, which a request's
  /// path is matched without too.
  static List<String> _restParts(String text) => [
    for (final part in text.split('/'))
      if (part.isNotEmpty) part,
  ];

  /// Those of a parameter whose constraint allows a slash. A value that would
  /// not come back as it is, for an empty segment (base64 has `//`, an address
  /// `https://`) or one that a client resolves, fills one, its slashes escaped.
  static List<String> _spanParts(String text) {
    final parts = text.split('/');
    return parts.any((part) => part.isEmpty || part == '.' || part == '..')
        ? _onePart(text)
        : parts;
  }

  /// Refuses a [host] on which [route] would not answer, read as a request
  /// for it is. A parameter that is also one of the path ([inPath]) is
  /// checked with the path's value there, not with the host's.
  void _checkHost(
    RouteEntry route,
    String name,
    DomainPattern domain,
    String host,
    Set<String> inPath,
  ) {
    final captured = domain.match(DomainPattern.normalize(host));
    if (captured == null) {
      throw ArgumentError.value(
        host,
        'params',
        'The route [$name] does not answer on this host',
      );
    }
    captured.removeWhere((parameter, _) => inPath.contains(parameter));
    final failed = route.failedConstraint(captured, _patterns);
    if (failed != null) {
      throw ArgumentError.value(
        failed.value,
        failed.parameter,
        'The route [$name] does not answer on this host: its constraint is '
        '${failed.pattern.pattern}',
      );
    }
  }

  /// Generates a signed URL (absolute by default) that
  /// `ValidateSignatureMiddleware` can verify; [expires] adds expiry.
  ///
  /// Refuses what [url] refuses, before anything is signed. `signature` and
  /// `expires` are reserved, as in Laravel: a [query] that holds one of them
  /// is an [ArgumentError].
  String signedUrl(
    String name, {
    Map<String, Object?> params = const <String, Object?>{},
    Map<String, Object?> query = const <String, Object?>{},
    Duration? expires,
    bool absolute = true,
  }) {
    final signer = this.signer;
    if (signer == null) {
      throw StateError(
        'Signed URLs require APP_KEY (run `dartisan key:generate`).',
      );
    }
    for (final reserved in const [
      UrlSigner.signatureParam,
      UrlSigner.expiresParam,
    ]) {
      if (query.containsKey(reserved)) {
        throw ArgumentError(
          '"$reserved" is reserved in the query of a signed URL (how long it '
              'is valid is `expires:`)',
          'query',
        );
      }
    }
    final (:host, :path) = _target(name, params, query);
    final signed = signer.sign(
      path,
      expires: expires == null ? null : Clock.now().add(expires),
      host: host == null ? null : DomainPattern.normalize(host),
    );
    if (host != null) {
      return '${_baseScheme()}://${host.toLowerCase()}$signed';
    }
    return absolute ? '${_trimmedBase()}$signed' : signed;
  }

  /// Whether [request] carries a valid signature produced by [signedUrl].
  bool hasValidSignature(Request request) =>
      signer?.verify(request.uri, host: request.signedHost) ?? false;

  /// Expands trailing optional parameters into every path variant.
  static List<String> expandOptional(String path) {
    final segments = RadixTree.splitPath(path);
    var optionalCount = 0;
    for (var i = segments.length - 1; i >= 0; i--) {
      if (RadixTree.isOptional(segments[i])) {
        optionalCount++;
      } else {
        break;
      }
    }
    for (var i = 0; i < segments.length - optionalCount; i++) {
      if (RadixTree.isOptional(segments[i])) {
        throw ArgumentError(
          'Optional parameters must be trailing in route "$path".',
        );
      }
    }
    final stripped = segments
        .map((s) => RadixTree.isOptional(s) ? '{${RadixTree.paramName(s)}}' : s)
        .toList();
    return <String>[
      for (var drop = 0; drop <= optionalCount; drop++)
        '/${stripped.take(stripped.length - drop).join('/')}',
    ];
  }

  /// Joins two path fragments into a normalized path (`/` for root).
  static String joinPaths(String base, String path) {
    final segments = <String>[
      ...RadixTree.splitPath(base),
      ...RadixTree.splitPath(path),
    ];
    return '/${segments.join('/')}';
  }

  /// The scheme of the URLs of routes with a domain.
  String _baseScheme() => Uri.parse(baseUrl).scheme;

  String _trimmedBase() => baseUrl.endsWith('/')
      ? baseUrl.substring(0, baseUrl.length - 1)
      : baseUrl;

  static RegExp _toRegExp(Object pattern) =>
      pattern is RegExp ? pattern : RegExp('^(?:$pattern)\$');

  _GroupAttributes get _current =>
      _groups.isEmpty ? const _GroupAttributes() : _groups.last;

  void _ensureNotCompiled() {
    if (_compiled) {
      throw StateError(
        'Routes cannot be registered after the router has been compiled.',
      );
    }
  }

  void _ensureCompiled() {
    if (!_compiled) {
      throw StateError('Router.compile() must run before matching routes.');
    }
  }
}

/// The URL of the route named [name] in the running application, for the
/// `Routes.*` builders `dartisan names:sync` writes: the [Router] of
/// [Container.current] (a request, a job, a command or a test), as
/// [Router.url]. Outside a booted application it throws a [StateError]
/// that says so.
String routeUrl(
  String name, {
  Map<String, Object?> params = const <String, Object?>{},
  Map<String, Object?> query = const <String, Object?>{},
  bool absolute = false,
}) {
  final router = Container.currentOrNull?.tryMake<Router>();
  if (router == null) {
    throw StateError(
      'The URL of route [$name] needs a booted Application (a request, a '
      'job, a command or a test): it comes from the router the '
      'application builds.',
    );
  }
  return router.url(name, params: params, query: query, absolute: absolute);
}
