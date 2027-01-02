import 'dart:async';
import 'dart:collection';

import 'package:meta/meta.dart';

import 'cancellation.dart';
import 'clock.dart';
import 'exceptions.dart';
import 'wait_marks.dart';

/// Builds an instance of [T] using the [Container].
typedef Factory<T extends Object> = T Function(Container container);

/// Identifies a binding: a [Type] plus an optional name for contextual bindings
/// (for example two `Disk` implementations registered as `local` and `s3`).
final class BindingKey {
  /// The binding of [type], or of the named binding [name].
  const BindingKey(this.type, [this.name]);

  /// The bound type.
  final Type type;

  /// The binding's name, for several bindings of one type.
  final String? name;

  @override
  bool operator ==(Object other) =>
      other is BindingKey && other.type == type && other.name == name;

  @override
  int get hashCode => name == null ? type.hashCode : Object.hash(type, name);

  @override
  String toString() => name == null ? '$type' : '$type(name: $name)';
}

/// Lifetime of a binding registered through a factory.
enum Lifetime {
  /// One instance per isolate, created lazily on first resolution.
  singleton,

  /// A fresh instance on every resolution.
  transient,

  /// One instance per active [Scope] (request, job, command, test).
  scoped,
}

final class _Binding {
  const _Binding(
    this.lifetime,
    this.factory, {
    this.keepsScoped = false,
    this.isFuture = false,
  });

  final Lifetime lifetime;
  final Factory<Object> factory;
  final bool keepsScoped;

  /// Whether it is bound as a `Future`, not as a class that implements one or
  /// as something wider: any future of the right value will do for it.
  final bool isFuture;
}

/// A singleton that is a future, from its making until it completes.
///
/// A future hands its error to no listener in another error zone, and each
/// request has one of its own: all but the first would wait for ever. So each
/// error zone gets a future of its own that ends as [made] does.
final class _PendingSingleton {
  _PendingSingleton(this.made, this.onEnd, {required this.isShared}) {
    _hear();
  }

  final Future<Object?> made;

  /// Told once how [made] ended.
  final void Function({required bool failed}) onEnd;

  /// Whether another future may stand for [made] ([_Binding.isFuture]).
  final bool isShared;

  /// The zone it was made in, whose error zone [made] is most likely of. No
  /// future tells: a factory may give one that was made elsewhere.
  final Zone _zone = Zone.current;

  final Completer<void> _ended = Completer<void>.sync();
  Object? _value;
  AsyncError? _failure;

  /// Those given out, by the error zone they are for.
  final Map<Zone, Future<Object?>> _given = {};

  /// Listens to [made] in the current zone. The first to hear of the end
  /// tells it to all.
  void _hear() {
    unawaited(
      made.then<void>(
        (value) => _end(value, null),
        onError: (Object error, StackTrace stackTrace) =>
            _end(null, AsyncError(error, stackTrace)),
      ),
    );
  }

  void _end(Object? value, AsyncError? failure) {
    if (_ended.isCompleted) {
      return;
    }
    _value = value;
    _failure = failure;
    onEnd(failed: failure != null);
    _ended.complete();
  }

  /// [made], for who asks in the current zone.
  Future<Object?> get forCaller {
    final errorZone = Zone.current.errorZone;
    if (!isShared || identical(errorZone, _zone.errorZone)) {
      return made;
    }
    return _given[errorZone] ??= _give(errorZone);
  }

  Future<Object?> _give(Zone errorZone) {
    // Around the request that asked first, [made] may be of here: a future
    // from the start of the application. When it is not, the zone of that
    // request is told of one that could not hear its error. So not among
    // requests, where that would be one report for each.
    for (Zone? zone = _zone; zone != null; zone = zone.parent) {
      if (identical(zone.errorZone, errorZone)) {
        _hear();
        break;
      }
    }
    // What a `SharedResult` does, whose value would have to be named here,
    // where only [made] knows its type: the first of none of its values is a
    // future of that type too. Not reported when nobody awaits it, as [made]
    // is not.
    return _zone
        .run(made.asStream)
        .take(0)
        .first
        .whenComplete(() => _ended.future)
        .catchError((Object _) {
          if (_failure case final failure?) {
            Error.throwWithStackTrace(failure.error, failure.stackTrace);
          }
          return _value;
        })
      ..ignore();
  }
}

/// A singleton while its factory runs. It outlives [scope], so nothing of
/// that scope may go into it: the next request would get it too.
///
/// Its factory runs in a zone that has this build where the caller's has the
/// scope. What the factory starts and leaves behind stays in that zone, and
/// finds no scope there once the factory has returned.
final class _SingletonBuild {
  _SingletonBuild(this.container, this.key, this.scope)
    : _start = container._resolutionStack.length;

  final Container container;
  final BindingKey key;

  /// The scope the singleton was asked for in, until it is made: the factory
  /// itself finds it, to be refused by name, and so do the records of the
  /// framework (a log line, the time of a query). A scope the factory opens
  /// itself is another one, and ends with what it made.
  Scope? scope;

  final int _start;

  Never refuse(BindingKey scoped) {
    final built = container._resolutionStack.skip(_start);
    throw ScopeRequiredException(
      scoped,
      singleton: key,
      path: [if (built.isEmpty) key, ...built, scoped],
    );
  }
}

/// What a zone holds of the container where it is not a [Scope], which names
/// its container itself: [container], and what lies around the zone.
final class _Place {
  _Place(this.container, this.within);

  final Container container;

  /// The [Scope] or the [_SingletonBuild] the zone is in, if any.
  final Object? within;
}

/// The IoC container (BLUEPRINT_V2 §7.1.1, ADR-001).
///
/// Resolution order of [make]: active [Scope] → explicit instances →
/// singletons → transients. Request/job/command/test scopes are created with
/// [runScoped], which stores the scope in the current [Zone]. [current]
/// resolves the container from the zone first and falls back to the
/// per-isolate root container registered by `Application.boot()`: of
/// several applications booted in one isolate, the one booted last that is
/// still running (#889).
final class Container {
  /// An empty container.
  Container();

  /// Where a zone has its [Scope] or its [_Place]. One value, not one for the
  /// container and one for the scope: every request makes such a zone, and a
  /// zone keeps its values in a map.
  static const Symbol _placeKey = #daravel.place;

  /// The [Scope] or the [_SingletonBuild] that [zone] is in, if any.
  static Object? _within(Zone zone) {
    final place = zone[_placeKey];
    return place is _Place ? place.within : place;
  }

  static Container? get _zoned => switch (Zone.current[_placeKey]) {
    final Scope scope => scope.container,
    final _Place place => place.container,
    _ => null,
  };

  /// The root containers of the applications booted in this isolate and
  /// not shut down, in boot order: the last one is the root.
  static final List<Container> _roots = [];

  final Map<BindingKey, Object> _instances = {};

  /// The singletons among [_bindings] that are futures and not there yet. Not
  /// in [_instances], so that what is there costs no look at whether it is.
  final Map<BindingKey, _PendingSingleton> _pending = {};
  final Map<BindingKey, _Binding> _bindings = {};
  final Map<BindingKey, BindingKey> _aliases = {};
  final Map<BindingKey, List<Object Function(Object, Container)>> _extenders =
      {};
  final Map<String, List<BindingKey>> _tags = {};
  final List<void Function(Object, Container)> _resolvingHooks = [];
  final Map<Type, void Function(Container)> _deferred = {};
  final List<BindingKey> _resolutionStack = [];

  /// The singleton being built now, if any. Factories are synchronous, so
  /// one field serves the isolate; the scope is the zone's, whichever
  /// container opened it, so it is not a field of one container.
  static _SingletonBuild? _building;

  // ---------------------------------------------------------------------------
  // Registration
  // ---------------------------------------------------------------------------

  /// Registers an already constructed [value] as a singleton instance. As
  /// every registration for [T], it takes the place of an [alias] of it.
  void instance<T extends Object>(T value, {String? name}) {
    final key = BindingKey(T, name);
    _aliases.remove(key);
    _bindings.remove(key);
    _pending.remove(key);
    _instances[key] = value;
  }

  /// Registers a lazily constructed singleton (one instance per isolate).
  ///
  /// The first request, job or command that asks for it builds it, and all
  /// later ones get the same instance. So [factory] is refused what belongs
  /// to that first one only, a [scoped] binding or a value of its [Scope]
  /// ([Scope.get], `Request.current`, the user) or ends with it
  /// ([Scope.onDispose]), with a [ScopeRequiredException]; what it builds from
  /// a [bind] counts as the singleton. Register the service with [scoped], or
  /// let it keep the container and ask when it is used:
  ///
  /// ```dart
  /// c.singleton((c) => Reports(c)); // later: _container.make<Tenant>()
  /// ```
  ///
  /// What [factory] starts and leaves running, an `async` body after its first
  /// `await` included, has no scope at all and is not cancelled with that
  /// request. It keeps the rest of its zone, a transaction and the zone its
  /// errors go to included: a loop belongs in `runDetached`. A singleton that
  /// is a `Future` is forgotten when it fails: every request that waits for it
  /// gets the error, and the next one builds it again. The error of one that
  /// nobody awaits is not reported. That is for a future the [factory] makes, or
  /// takes from the container: one made before, elsewhere, does not tell a
  /// request that it failed. Let a `SharedResult` hold that one, and give its
  /// `value`.
  ///
  /// With [keepsScoped] the factory may take them, also later, and every
  /// later request gets those of the first. It is not cancelled either, but the
  /// scope of the first still ends with it: what an `async` factory makes of
  /// the scope it makes before its first `await`.
  void singleton<T extends Object>(
    Factory<T> factory, {
    String? name,
    bool keepsScoped = false,
  }) =>
      _register<T>(Lifetime.singleton, factory, name, keepsScoped: keepsScoped);

  /// Registers a transient binding (a new instance on each [make]).
  void bind<T extends Object>(Factory<T> factory, {String? name}) =>
      _register<T>(Lifetime.transient, factory, name);

  /// Registers a scoped binding (one instance per active [Scope]).
  void scoped<T extends Object>(Factory<T> factory, {String? name}) =>
      _register<T>(Lifetime.scoped, factory, name);

  void _register<T extends Object>(
    Lifetime lifetime,
    Factory<T> factory,
    String? name, {
    bool keepsScoped = false,
  }) {
    final key = BindingKey(T, name);
    _aliases.remove(key);
    _instances.remove(key);
    _pending.remove(key);
    _bindings[key] = _Binding(
      lifetime,
      factory,
      keepsScoped: keepsScoped,
      isFuture: <Future<Never>>[] is List<T> && <T>[] is List<Future<Object?>>,
    );
  }

  /// Decorates the binding for [T]: [decorator] receives the resolved
  /// instance and returns the (wrapped) instance to use instead. Applies
  /// immediately to already-resolved instances.
  void extend<T extends Object>(
    T Function(T existing, Container container) decorator, {
    String? name,
  }) {
    final key = _canonical(BindingKey(T, name));
    final existing = _instances[key] ?? _pending[key]?.forCaller;
    if (existing != null) {
      final binding = _bindings[key];
      final made = _forSingleton(key, () => decorator(existing as T, this));
      if (binding == null) {
        // An [instance]: nothing would make it again.
        _instances[key] = made;
        return;
      }
      _keep(key, binding, made);
      if (made is! Future<Object?>) {
        return;
      }
      // One that fails is forgotten: the next is made from the binding, and
      // decorated then. Another registration is not decorated, as when this
      // one had been there already.
      _extenders
          .putIfAbsent(key, () => [])
          .add(
            (instance, container) => identical(_bindings[key], binding)
                ? decorator(instance as T, container)
                : instance,
          );
      return;
    }
    _extenders
        .putIfAbsent(key, () => [])
        .add((instance, container) => decorator(instance as T, container));
  }

  /// Makes `make<TAlias>()` resolve the binding registered for [TTarget]
  /// (for example an interface to its default implementation).
  void alias<TAlias extends Object, TTarget extends Object>({String? name}) {
    _aliases[BindingKey(TAlias, name)] = BindingKey(TTarget, name);
  }

  /// Adds the binding for [T] to [tag] so it can be resolved via [tagged].
  void tag<T extends Object>(String tag, {String? name}) {
    _tags.putIfAbsent(tag, () => []).add(BindingKey(T, name));
  }

  /// Resolves every binding registered under [tag], in registration order.
  List<Object> tagged(String tag) => [
    for (final key in _tags[tag] ?? const <BindingKey>[]) _makeByKey(key),
  ];

  /// Registers a callback invoked after any instance of [T] is constructed
  /// by the container (not for instances registered via [instance]). For a
  /// singleton it is part of the making: it gets nothing of the scope, as the
  /// factory does.
  void resolving<T extends Object>(
    void Function(T instance, Container container) hook,
  ) {
    _resolvingHooks.add((instance, container) {
      if (instance is T) {
        hook(instance, container);
      }
    });
  }

  /// Registers [register] to run lazily the first time any of [provides] is
  /// resolved (deferred service providers). It is refused what belongs to one
  /// request, as the factory of a [singleton]. It runs once: when it throws,
  /// each that asks gets that error.
  void deferred(
    List<Type> provides,
    void Function(Container container) register,
  ) {
    for (final type in provides) {
      _deferred[type] = register;
    }
  }

  /// Whether a binding or instance exists for [T] (and [name]).
  bool bound<T extends Object>({String? name}) {
    final key = _canonical(BindingKey(T, name));
    // One of [_pending] has its binding.
    return _instances.containsKey(key) ||
        _bindings.containsKey(key) ||
        _deferred.containsKey(key.type);
  }

  /// Removes the binding and any cached instance for [T] (and [name]).
  void forget<T extends Object>({String? name}) {
    final key = BindingKey(T, name);
    _instances.remove(key);
    _pending.remove(key);
    _bindings.remove(key);
    _extenders.remove(key);
    _aliases.remove(key);
  }

  BindingKey _canonical(BindingKey key) {
    var current = key;
    var hops = 0;
    while (true) {
      final target = _aliases[current];
      if (target == null) {
        return current;
      }
      if (++hops > 32) {
        throw StateError('Alias cycle detected starting at [$key].');
      }
      current = target;
    }
  }

  // ---------------------------------------------------------------------------
  // Resolution
  // ---------------------------------------------------------------------------

  /// Resolves [T]; throws [BindingResolutionException] when unknown.
  T make<T extends Object>({String? name}) =>
      _makeByKey(BindingKey(T, name)) as T;

  /// [make] with [T] inferred from where the value goes, so a factory
  /// names no types: `c.singleton((c) => OrderService(c(), c()))`.
  T call<T extends Object>({String? name}) => make<T>(name: name);

  Object _makeByKey(BindingKey requested) {
    final key = _canonical(requested);
    final scope = currentScope;

    if (scope != null) {
      // What the scope was given under the alias itself is nearer.
      final scopedInstance =
          (identical(key, requested) ? null : scope._given(requested)) ??
          scope._get(key);
      if (scopedInstance != null) {
        if (_building != null) {
          scope._refuseSingleton(key);
        }
        return scopedInstance;
      }
    }

    final existing = _instances[key];
    if (existing != null) {
      return existing;
    }

    final binding = _bindings[key];
    if (binding == null) {
      final register = _deferred[key.type];
      if (register != null) {
        _registerDeferred(key, register);
        // Re-resolve: the provider may have registered an alias for the key.
        return _makeByKey(requested);
      }
    }
    if (binding == null) {
      throw BindingResolutionException(key, scope: scope?.name);
    }

    switch (binding.lifetime) {
      case .singleton:
        if (_pending[key] case final pending?) {
          return pending.forCaller;
        }
        final created = _buildSingleton(key, binding);
        _keep(key, binding, created);
        return created;
      case .transient:
        return _build(key, binding);
      case .scoped:
        if (scope == null) {
          final late = _within(Zone.current);
          if (late is _SingletonBuild) {
            // One that this work makes is the one that asks.
            _building?.refuse(key);
            throw ScopeRequiredException(
              key,
              singleton: late.key,
              path: [late.key, ..._resolutionStack, key],
            );
          }
          throw ScopeRequiredException(key);
        }
        scope
          .._refuseSingleton(key)
          // Before the factory: nothing would dispose of what it opens.
          .._ensureActive();
        final created = _build(key, binding);
        scope._put(key, created);
        (scope._made ??= {}).add(key);
        return created;
    }
  }

  /// Like [make] but returns `null` instead of throwing when [T] is unknown.
  /// One that is known and needs something that is not throws as [make] does.
  T? tryMake<T extends Object>({String? name}) {
    try {
      return make<T>(name: name);
    } on BindingResolutionException {
      if (bound<T>(name: name)) {
        rethrow;
      }
      return null;
    }
  }

  /// Returns the cached singleton/instance for [T] without constructing it.
  T? resolved<T extends Object>({String? name}) {
    final key = _canonical(BindingKey(T, name));
    return (_instances[key] ?? _pending[key]?.forCaller) as T?;
  }

  /// Runs [build], which makes the singleton [key] or decorates it, in a zone
  /// without the scope of the caller: what it goes on with later (after an
  /// `await`, in a timer, a stream) belongs to no request, as the singleton
  /// does not. The rest of the caller's zone stays, a transaction and the
  /// zone its errors go to included, or who awaits a future it gives would
  /// wait for ever; but not its cancellation, which is of that request only.
  T _forSingleton<T>(BindingKey key, T Function() build) {
    final outer = _building;
    final scope = currentScope;
    if (_bindings[key]?.keepsScoped ?? false) {
      _building = null;
      try {
        final values = <Object?, Object?>{
          ...?CancellationToken.uncancellableValues,
          // Where the factory of another singleton asks, the zone has no scope
          // to go on with.
          if (scope != null && !identical(_within(Zone.current), scope))
            _placeKey: _Place(_zoned!, scope),
        };
        return values.isEmpty ? build() : runZoned(build, zoneValues: values);
      } finally {
        _building = outer;
      }
    }
    final building = _building = _SingletonBuild(this, key, scope);
    final values = <Object?, Object?>{
      ...?CancellationToken.uncancellableValues,
      // Also in what another singleton left running: this one asks from here.
      if (_within(Zone.current) != null) _placeKey: _Place(_zoned!, building),
    };
    try {
      return values.isEmpty ? build() : runZoned(build, zoneValues: values);
    } finally {
      building.scope = null;
      _building = outer;
    }
  }

  /// Keeps [made] as the singleton [key], unless its [binding] was replaced or
  /// taken away meanwhile: what the factory itself put there stays. A future
  /// is among [_pending] until it completes, and forgotten when it fails: a
  /// later request builds its own.
  void _keep(BindingKey key, _Binding binding, Object made) {
    if (!identical(_bindings[key], binding)) {
      if (made is Future<Object?>) {
        made.ignore();
      }
      return;
    }
    if (made is! Future<Object?>) {
      _pending.remove(key);
      _instances[key] = made;
      return;
    }
    _instances.remove(key);
    late final _PendingSingleton pending;
    pending = _PendingSingleton(made, ({required failed}) {
      if (identical(_pending[key], pending)) {
        _pending.remove(key);
        if (!failed) {
          _instances[key] = made;
        }
      }
    }, isShared: binding.isFuture);
    _pending[key] = pending;
  }

  // Not in [_makeByKey], where a closure would cost every call an allocation.
  Object _buildSingleton(BindingKey key, _Binding binding) =>
      _forSingleton(key, () => _build(key, binding));

  Object _build(BindingKey key, _Binding binding) {
    if (_resolutionStack.contains(key)) {
      throw CircularDependencyException([..._resolutionStack, key]);
    }
    _resolutionStack.add(key);
    try {
      var instance = binding.factory(this);
      for (final extender
          in _extenders[key] ?? const <Object Function(Object, Container)>[]) {
        instance = extender(instance, this);
      }
      for (final hook in _resolvingHooks) {
        hook(instance, this);
      }
      return instance;
    } finally {
      _resolutionStack.removeLast();
    }
  }

  /// Runs [register], the deferred provider of [key]. What it registers stays,
  /// so it takes nothing of a scope, as the factory of a singleton.
  ///
  /// It runs once, also when it fails: a second time it would decorate and tag
  /// again what it has registered. The next that asks gets the same error.
  void _registerDeferred(BindingKey key, void Function(Container) register) {
    final types = [
      for (final MapEntry(:key, :value) in _deferred.entries)
        if (identical(value, register)) key,
    ];
    types.forEach(_deferred.remove);
    try {
      _forSingleton(key, () => register(this));
    } on Object catch (error, stackTrace) {
      Never again(Container _) => Error.throwWithStackTrace(error, stackTrace);
      for (final type in types) {
        _deferred.putIfAbsent(type, () => again);
      }
      rethrow;
    }
  }

  /// Builds each registered singleton anew, as its first [make] does, by its
  /// key; what is made is not kept. For the tests that build every one of
  /// them inside a request.
  @internal
  Map<BindingKey, Object Function()> get singletonFactories => {
    for (final MapEntry(:key, :value) in _bindings.entries)
      if (value.lifetime == Lifetime.singleton)
        key: () => _buildSingleton(key, value),
  };

  /// Makes each registered singleton that is not made yet, except those with
  /// `keepsScoped`, and answers what the others threw, by their key. One that
  /// is a future has [within] to fail.
  @internal
  Future<Map<BindingKey, Object>> buildSingletons({
    Duration within = const Duration(seconds: 5),
  }) async {
    final failed = <BindingKey, Object>{};
    while (true) {
      final next = _deferred.entries
          .where((entry) => !failed.containsKey(BindingKey(entry.key)))
          .firstOrNull;
      if (next == null) {
        break;
      }
      try {
        _registerDeferred(BindingKey(next.key), next.value);
      } on Object catch (error) {
        // Its other types get the same error, each in its turn.
        failed[BindingKey(next.key)] = error;
      }
    }
    for (final MapEntry(:key, :value) in _bindings.entries.toList()) {
      if (value.lifetime == Lifetime.singleton && !value.keepsScoped) {
        try {
          final made = _makeByKey(key);
          if (made is Future<Object?>) {
            await made.then<void>((_) {}).timeout(within, onTimeout: () {});
          }
        } on Object catch (error) {
          failed[key] = error;
        }
      }
    }
    return failed;
  }

  // ---------------------------------------------------------------------------
  // Scopes & zones
  // ---------------------------------------------------------------------------

  /// The [Scope] of the current zone, if any. Do not keep it: ask again when
  /// it is needed.
  Scope? get currentScope => Scope.current;

  /// Runs [body] with this container as [Container.current] in a child zone,
  /// without a [Scope]: what boot uses so facades (`App`, `Config`, `env`)
  /// work while providers boot and routes register, before [setRoot].
  R runBound<R>(R Function() body) => runZoned(
    body,
    zoneValues: <Object?, Object?>{
      _placeKey: _Place(this, _within(Zone.current)),
    },
  );

  /// Runs [body] inside a new [Scope] named [scopeName].
  ///
  /// The scope and this container are stored in a child [Zone] so that
  /// facades and [Container.current] resolve them from anywhere inside
  /// [body], including across `await` boundaries. The scope is disposed when
  /// [body] completes. Uncaught asynchronous errors (fire-and-forget futures)
  /// never terminate the isolate. With [onUncaughtError] every one of them
  /// goes there and the call completes with what [body] gives, once it has
  /// finished. Without it, one raised while [body] still runs fails the call
  /// at once (the body keeps running); later ones are printed.
  ///
  /// [holdOpen], called with what [body] returned, may give a future that
  /// keeps the scope alive after the call completes: the caller gets the
  /// result at once and the scope is disposed when that future completes
  /// (`Application.handle` holds a request's scope while its streamed body
  /// is read, as the server engine does). One that may fail is made in the
  /// zone of that call, or its failure is not heard. It is not called when [body]
  /// failed, nor when a stray error has already failed the call, whose
  /// result then reaches nobody: the scope is disposed at once. If
  /// [holdOpen] itself throws, the scope is disposed and the call fails
  /// with what it threw.
  Future<R> runScoped<R>(
    String scopeName,
    FutureOr<R> Function(Scope scope) body, {
    void Function(Object error, StackTrace stackTrace)? onUncaughtError,
    Future<void>? Function(R result)? holdOpen,
  }) => runScopedWith(
    const <Object?, Object?>{},
    scopeName,
    body,
    onUncaughtError: onUncaughtError,
    holdOpen: holdOpen,
  );

  /// [runScoped], in a zone that has [zoneValues] too.
  @internal
  Future<R> runScopedWith<R>(
    Map<Object?, Object?> zoneValues,
    String scopeName,
    FutureOr<R> Function(Scope scope) body, {
    void Function(Object error, StackTrace stackTrace)? onUncaughtError,
    Future<void>? Function(R result)? holdOpen,
  }) {
    final scope = Scope._(scopeName, this);
    final completer = Completer<R>();

    void reportUncaught(Object error, StackTrace stackTrace) {
      if (onUncaughtError != null) {
        onUncaughtError(error, stackTrace);
      } else {
        Zone.root.print(
          '[daravel] Uncaught error in scope "$scopeName": $error\n$stackTrace',
        );
      }
    }

    unawaited(
      runZonedGuarded<Future<void>>(
        () async {
          late final R result;
          Object? failure;
          StackTrace? failureTrace;
          try {
            result = await body(scope);
          } catch (error, stackTrace) {
            failure = error;
            failureTrace = stackTrace;
          }
          // No hold for a result nobody receives: once a stray error has
          // failed the call, what the hold waits for (a streamed body being
          // read) never happens and the scope would stay open for good.
          Future<void>? hold;
          if (failure == null && holdOpen != null && !completer.isCompleted) {
            try {
              hold = holdOpen(result);
            } catch (error, stackTrace) {
              failure = error;
              failureTrace = stackTrace;
            }
            if (hold != null && completer.isCompleted) {
              // A stray error raised inside [holdOpen] failed the call.
              hold.ignore();
              hold = null;
            }
          }
          if (hold != null) {
            // The caller gets the result now; the scope lives on until
            // [hold] completes (a streamed body being read).
            if (!completer.isCompleted) {
              completer.complete(result);
            }
            try {
              await hold;
            } catch (error, stackTrace) {
              reportUncaught(error, stackTrace);
            }
          }
          // Dispose before releasing the caller so that per-scope resources are
          // gone by the time `await runScoped(...)` resumes.
          try {
            if (!scope._disposeEmpty()) {
              await scope.dispose();
            }
          } catch (error, stackTrace) {
            reportUncaught(error, stackTrace);
          }
          if (completer.isCompleted) {
            return;
          }
          if (failure != null) {
            completer.completeError(failure, failureTrace);
          } else {
            completer.complete(result);
          }
        },
        (error, stackTrace) {
          // With a handler, a stray error is only reported: failing the
          // caller here released it while the body kept running (a job
          // retried beside itself, a worker isolate torn down mid-job).
          if (onUncaughtError == null && !completer.isCompleted) {
            completer.completeError(error, stackTrace);
          } else {
            reportUncaught(error, stackTrace);
          }
        },
        zoneValues: <Object?, Object?>{_placeKey: scope, ...zoneValues},
      ),
    );

    return completer.future;
  }

  /// [runScopedWith] for a [body] whose end nobody waits for: without a
  /// future when it is done at once. The scope then ends a microtask later,
  /// as it does after an `await`, so that what [body] left to one finds it.
  ///
  /// What [body] fails with goes to [onFailure], outside the scope and once
  /// that has ended; everything else to [onUncaughtError].
  ///
  /// Every request comes this way: no map is made for its zone but the one the
  /// zone makes.
  @internal
  void startScopedWith(
    Map<Object?, Object?>? zoneValues,
    String scopeName,
    FutureOr<void> Function(Scope scope) body, {
    required void Function(Object error, StackTrace stackTrace) onUncaughtError,
    required void Function(Object error, StackTrace stackTrace) onFailure,
  }) {
    final scope = Scope._(scopeName, this);
    final outer = Zone.current;
    runZonedGuarded<void>(
      () {
        FutureOr<void> pending;
        try {
          pending = body(scope);
        } catch (error, stackTrace) {
          pending = Future<void>.error(error, stackTrace);
        }
        if (pending is Future<void>) {
          // Nearly every scope has nothing to dispose of: no `await` for it.
          pending.then<void>(
            (_) => scope._disposeEmpty()
                ? null
                : _end(scope, null, outer, onUncaughtError, onFailure),
            onError: (Object error, StackTrace stackTrace) => _end(
              scope,
              Future<void>.error(error, stackTrace),
              outer,
              onUncaughtError,
              onFailure,
            ),
          );
          return;
        }
        // Only what the scope is to dispose of needs its zone.
        final zone = Zone.current;
        Zone.root.scheduleMicrotask(() {
          if (!scope._disposeEmpty()) {
            zone.run(
              () => _end(scope, null, outer, onUncaughtError, onFailure),
            );
          }
        });
      },
      onUncaughtError,
      zoneValues: _ScopeValues(scope, zoneValues),
    );
  }

  /// The end of a [scope] of [startScopedWith], once [pending] has come.
  static Future<void> _end(
    Scope scope,
    Future<void>? pending,
    Zone outer,
    void Function(Object error, StackTrace stackTrace) onUncaughtError,
    void Function(Object error, StackTrace stackTrace) onFailure,
  ) async {
    Object? failure;
    StackTrace? failureTrace;
    if (pending != null) {
      try {
        await pending;
      } catch (error, stackTrace) {
        failure = error;
        failureTrace = stackTrace;
      }
    }
    try {
      if (!scope._disposeEmpty()) {
        await scope.dispose();
      }
    } catch (error, stackTrace) {
      onUncaughtError(error, stackTrace);
    }
    if (failure != null) {
      outer.runBinaryGuarded(onFailure, failure, failureTrace!);
    }
  }

  /// A zone forked from [Zone.root] whose only value is this container: no
  /// scope, no cancellation token, no transaction, no query capture of
  /// whoever forks it. For [runDetached].
  Zone forkDetached(ZoneSpecification specification) => Zone.root.fork(
    specification: specification,
    zoneValues: <Object?, Object?>{_placeKey: _Place(this, null)},
  );

  /// The container of the current zone, falling back to the isolate root.
  static Container get current {
    final zoned = _zoned;
    if (zoned != null) {
      return zoned;
    }
    final root = rootOrNull;
    if (root == null) {
      throw StateError(
        'No Daravel container is active. Boot an Application (or call '
        'Container.setRoot) before using facades.',
      );
    }
    return root;
  }

  /// [current], or `null` where no container is active.
  static Container? get currentOrNull => _zoned ?? rootOrNull;

  /// The per-isolate root container, if one has been registered.
  static Container? get rootOrNull => _roots.isEmpty ? null : _roots.last;

  /// Registers (or clears, with `null`) the per-isolate root container, in
  /// place of every root registered before, those of applications that
  /// are still booted included: shutting one down later brings none back.
  static void setRoot(Container? container) {
    _roots.clear();
    if (container != null) {
      _roots.add(container);
    }
  }

  /// Makes [container] the root, over the roots of the applications booted
  /// before it (`Application.boot()`).
  @internal
  static void pushRoot(Container container) {
    _roots
      ..remove(container)
      ..add(container);
  }

  /// Takes [container] out of the roots wherever it is
  /// (`Application.shutdown()`): the root is again that of the application
  /// booted last of those still running, if any.
  @internal
  static void removeRoot(Container container) => _roots.remove(container);
}

/// Per-request/job/command/test storage created by [Container.runScoped].
final class Scope {
  Scope._(this.name, this.container)
    : openedAt = name == 'request' || frameworkNames.contains(name)
          ? null
          : Clock.now();

  /// Scope name, e.g. `request`, `job`, `command`, `test`.
  final String name;

  /// The owning container.
  final Container container;

  /// The scope of the current zone, if any.
  @internal
  static Scope? get current => switch (Container._within(Zone.current)) {
    final Scope scope => scope,
    final _SingletonBuild building => building.scope,
    _ => null,
  };

  /// The scopes the current zone is in, from the innermost out; one may come
  /// several times in a row.
  @internal
  static Iterable<Scope> get around sync* {
    for (Zone? zone = Zone.current; zone != null; zone = zone.parent) {
      if (Container._within(zone) case final Scope scope) {
        yield scope;
      }
    }
  }

  /// The job or the scheduled task that runs in the scope, by its name: what
  /// [name] (`job`, `schedule`) does not say. Null in every other scope, that
  /// of a worker around its jobs, also named `job`, included.
  @internal
  String? work;

  /// The names of the framework's own scopes; any other is the application's.
  @internal
  static const Set<String> frameworkNames = {
    'request',
    'job',
    'command',
    'schedule',
    'schema:diff',
  };

  /// When the scope was opened, if the application named it: a request pays
  /// for no time that nobody asks for.
  @internal
  final DateTime? openedAt;

  static final Object _loopKey = Object();

  /// The scope in which the innermost loop around the current code runs that
  /// may never end (a queue worker, the scheduler): what is asked in that
  /// scope by the loop, not by what runs beside it, is no unit of anything.
  @internal
  static Scope? get looping => Zone.current[_loopKey] as Scope?;

  /// Runs [body], such a loop, in the current scope ([looping]). What it throws
  /// before its first `await` is in the future as well.
  @internal
  static Future<T> loop<T>(Future<T> Function() body) =>
      runZoned(() async => body(), zoneValues: {_loopKey: current});

  /// The last opened of the waits the scope's work has open.
  @internal
  WaitMark? lastWait;

  /// Throws a [StateError] in what the factory of a singleton left running,
  /// for the calls that write [what] to the current scope and, where there is
  /// none, for the whole isolate: said there it is of one request still, and
  /// would reach every other.
  @internal
  static void ensureNotLeftBySingleton(String what) {
    if (Container._within(Zone.current) case final _SingletonBuild build
        when build.scope == null) {
      throw StateError(
        '$what belongs to one request, job or command, and this runs on after '
        'the factory of the singleton [${build.key}], which has none.',
      );
    }
  }

  /// What the scope holds, the last put first: a request has two or three of
  /// them, found sooner so than a map is made. Null once there are [_many].
  _Held? _held;

  /// All of them, when there are more than [_few].
  Map<BindingKey, Object>? _many;

  static const int _few = 8;

  List<FutureOr<void> Function()>? _disposers;
  bool _disposed = false;

  /// Whether [dispose] has already run.
  bool get disposed => _disposed;

  /// Those it holds that a [Container.scoped] binding made, which
  /// nobody [put] there. Null until there is one: most requests have none.
  Set<BindingKey>? _made;

  Object? _get(BindingKey key) {
    if (_many case final many?) {
      return many[key];
    }
    final hash = key.hashCode;
    for (var one = _held; one != null; one = one.next) {
      if (one.hash == hash && one.key == key) {
        return one.value;
      }
    }
    return null;
  }

  /// [_get], for what was [put] only: what a binding made is not nearer than
  /// the alias that took its place since.
  Object? _given(BindingKey key) => switch (_get(key)) {
    final given? when !(_made?.contains(key) ?? false) => given,
    _ => null,
  };

  void _put(BindingKey key, Object value, {bool isKept = false}) {
    _ensureActive();
    if (_many case final many?) {
      if (!isKept || !many.containsKey(key)) {
        many[key] = value;
      }
      return;
    }
    final hash = key.hashCode;
    var count = 0;
    for (var one = _held; one != null; one = one.next) {
      if (one.hash == hash && one.key == key) {
        if (!isKept) {
          one.value = value;
        }
        return;
      }
      count++;
    }
    if (count < _few) {
      _held = _Held(hash, key, value, _held);
      return;
    }
    final many = _many = {key: value};
    for (var one = _held; one != null; one = one.next) {
      many[one.key] = one.value;
    }
    _held = null;
  }

  /// Throws [ScopeRequiredException] when a singleton is being built in this
  /// scope: it must not keep [key] of it.
  void _refuseSingleton(BindingKey key) {
    final building = Container._building;
    if (building != null && identical(building.scope, this)) {
      building.refuse(key);
    }
  }

  /// Returns the scoped instance of [T], if one was created or [put].
  ///
  /// Throws a [ScopeRequiredException] in the factory of a singleton, which
  /// outlives this scope ([Container.singleton]).
  T? get<T extends Object>({String? name}) {
    final key = BindingKey(T, name);
    _refuseSingleton(key);
    return _get(key) as T?;
  }

  /// Stores [instance] as the scoped instance of [T]. Not in the factory of
  /// a singleton, as [get].
  void put<T extends Object>(T instance, {String? name}) {
    final key = BindingKey(T, name);
    _refuseSingleton(key);
    _put(key, instance);
    _made?.remove(key);
  }

  /// [get] for the framework's records of the work itself (the log context,
  /// the time spent in queries), which go into no instance: a factory of a
  /// singleton may log and query.
  @internal
  T? record<T extends Object>() => _get(BindingKey(T)) as T?;

  /// [put], for what [record] reads.
  @internal
  void putRecord<T extends Object>(T instance) => _put(BindingKey(T), instance);

  /// [putRecord] under [key], unless there is one: that one stays.
  @internal
  void putFirstRecord(BindingKey key, Object instance) =>
      _put(key, instance, isKept: true);

  /// Registers a callback executed (LIFO) when the scope is disposed. Not in
  /// the factory of a singleton, as [get]: it would end what later requests
  /// still use.
  void onDispose(FutureOr<void> Function() callback) {
    _refuseSingleton(const BindingKey(Scope));
    _ensureActive();
    (_disposers ??= []).add(callback);
  }

  /// [dispose], done at once: only for a scope nothing registered a
  /// callback with, else `false`.
  bool _disposeEmpty() {
    if (_disposers != null) {
      return false;
    }
    _disposed = true;
    _forget();
    return true;
  }

  void _forget() {
    _held = null;
    _many = null;
  }

  /// Runs all dispose callbacks in reverse order. A failing callback does not
  /// prevent the others from running; failures are collected into a
  /// [ScopeDisposeException].
  Future<void> dispose() async {
    if (_disposed) {
      return;
    }
    _disposed = true;
    final errors = <Object>[];
    for (final disposer in _disposers?.reversed ?? const <Never>[]) {
      try {
        await disposer();
      } catch (error) {
        errors.add(error);
      }
    }
    _disposers = null;
    _forget();
    if (errors.isNotEmpty) {
      throw ScopeDisposeException(name, errors);
    }
  }

  void _ensureActive() {
    if (_disposed) {
      throw StateError('Scope "$name" is already disposed.');
    }
  }
}

/// One thing a [Scope] holds.
final class _Held {
  _Held(this.hash, this.key, this.value, this.next);

  /// That of [key].
  final int hash;
  final BindingKey key;
  Object value;
  final _Held? next;
}

/// The values of the zone of a scope, for [Zone.fork], which goes through them
/// once and keeps a map of its own. So a scope needs no map made for that,
/// unless its zone gets more values than the scope's: those come in one.
final class _ScopeValues extends UnmodifiableMapBase<Object?, Object?> {
  _ScopeValues(this._scope, this._more);

  final Scope _scope;
  final Map<Object?, Object?>? _more;

  @override
  void forEach(void Function(Object? key, Object? value) action) {
    _more?.forEach(action);
    action(Container._placeKey, _scope);
  }

  @override
  Iterable<Object?> get keys => [...?_more?.keys, Container._placeKey];

  @override
  Object? operator [](Object? key) => switch (key) {
    Container._placeKey => _scope,
    _ => _more?[key],
  };
}
